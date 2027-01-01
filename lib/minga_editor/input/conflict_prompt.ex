defmodule MingaEditor.Input.ConflictPrompt do
  @moduledoc """
  Input handler for the file-changed-on-disk conflict prompt.

  When a buffer's file has been modified externally and the user hasn't responded yet, this handler consumes input and answers the active conflict. Keyboard shortcuts and clicks on offered minibuffer choices use the same buffer operations.
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  import Bitwise

  alias Minga.Buffer
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.ModalOverlay.Conflict, as: ConflictPayload

  # An answer is a letter pressed without Control, Alt or Command.
  @chord_mods 0x0E
  @escape 27

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(
        %{shell_runtime: %{state: %{modal: {:conflict, %ConflictPayload{buffer: buf}}}}} = state,
        cp,
        mods
      )
      when not is_pid(buf) do
    retire_and_route(state, buf, cp, mods)
  end

  def handle_key(
        %{
          shell_runtime: %{state: %{modal: {:conflict, %ConflictPayload{buffer: buf} = conflict}}}
        } =
          state,
        cp,
        mods
      ) do
    if Process.alive?(buf) do
      handle_conflict_key(state, conflict, cp, mods)
    else
      retire_and_route(state, buf, cp, mods)
    end
  end

  def handle_key(state, _cp, _mods) do
    {:passthrough, state}
  end

  @doc "Executes a choice already resolved for the active conflict by the semantic target path."
  @spec activate(state(), ConflictPayload.t(), ConflictPayload.request()) :: state()
  def activate(state, conflict, request) do
    {_disposition, next} = answer(state, conflict, request)
    next
  end

  @spec handle_conflict_key(state(), ConflictPayload.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp handle_conflict_key(state, conflict, cp, mods) when band(mods, @chord_mods) == 0 do
    case ConflictPayload.key_request(conflict, cp) do
      nil -> {:handled, state}
      request -> answer(state, conflict, request)
    end
  end

  defp handle_conflict_key(state, _conflict, _cp, _mods), do: {:handled, state}

  @spec answer(state(), ConflictPayload.t(), ConflictPayload.request()) ::
          MingaEditor.Input.Handler.result()
  defp answer(state, conflict, request) do
    case conflict_storage(conflict.buffer) do
      :local -> handle_local_request(state, conflict, request)
      {:remote, _, _} -> remote_conflict_key(state, conflict, request)
      {:error, reason} -> handle_conflict_call_exit(state, conflict, reason)
    end
  end

  defp conflict_storage(buffer) do
    Buffer.storage(buffer)
  catch
    :exit, reason -> {:error, reason}
  end

  defp remote_conflict_key(state, conflict, request) do
    next =
      state
      |> ModalWorkflow.resolve_conflict(conflict.buffer, resume_pending_confirm?: false)
      |> NoticeWorkflow.dismiss()
      |> MingaEditor.Commands.BufferManagement.request_remote(conflict.buffer, request, request)
      |> FileEventHandler.recheck_deferred_conflicts()

    {:handled, next}
  end

  @spec handle_local_request(state(), ConflictPayload.t(), ConflictPayload.request()) ::
          MingaEditor.Input.Handler.result()
  defp handle_local_request(state, %ConflictPayload{buffer: buf} = conflict, :force_save) do
    resolve_conflict_buffer(state, conflict, fn name ->
      case Buffer.force_save(buf) do
        :ok ->
          {:handled,
           state
           |> ModalWorkflow.resolve_conflict(buf, resume_pending_confirm?: false)
           |> NoticeWorkflow.publish("Wrote #{name}")
           |> FileEventHandler.recheck_deferred_conflicts()}

        {:error, reason} ->
          publish_conflict_error(state, conflict, "#{name} save failed: #{inspect(reason)}")
      end
    end)
  end

  defp handle_local_request(state, %ConflictPayload{buffer: buf} = conflict, :reload) do
    resolve_conflict_buffer(state, conflict, fn name ->
      case Buffer.reload(buf) do
        :ok ->
          {:handled,
           state
           |> ModalWorkflow.resolve_conflict(buf, resume_pending_confirm?: false)
           |> NoticeWorkflow.publish("#{name} reloaded (changed on disk)")
           |> FileEventHandler.recheck_deferred_conflicts()}

        {:error, reason} ->
          publish_conflict_error(state, conflict, "#{name} reload failed: #{inspect(reason)}")
      end
    end)
  end

  defp handle_local_request(
         state,
         %ConflictPayload{buffer: buf} = conflict,
         :acknowledge_disk_change
       ) do
    Buffer.acknowledge_disk_change(buf)

    {:handled,
     state
     |> ModalWorkflow.resolve_conflict(buf, resume_pending_confirm?: false)
     |> NoticeWorkflow.dismiss()
     |> FileEventHandler.recheck_deferred_conflicts()}
  catch
    :exit, reason -> handle_conflict_call_exit(state, conflict, reason)
  end

  @spec resolve_conflict_buffer(
          state(),
          ConflictPayload.t(),
          (String.t() -> MingaEditor.Input.Handler.result())
        ) :: MingaEditor.Input.Handler.result()
  defp resolve_conflict_buffer(state, %ConflictPayload{buffer: buf} = conflict, fun) do
    name = Path.basename(Buffer.file_path(buf) || "buffer")
    fun.(name)
  catch
    :exit, reason -> handle_conflict_call_exit(state, conflict, reason)
  end

  @spec handle_conflict_call_exit(state(), ConflictPayload.t(), term()) ::
          MingaEditor.Input.Handler.result()
  defp handle_conflict_call_exit(state, %ConflictPayload{buffer: buf} = conflict, reason) do
    if is_pid(buf) and Process.alive?(buf) do
      name = Path.basename(conflict.path)
      publish_conflict_error(state, conflict, "#{name} conflict check failed: #{inspect(reason)}")
    else
      retire_and_route(state, buf, 0, 0)
    end
  end

  @spec publish_conflict_error(state(), ConflictPayload.t(), String.t()) ::
          MingaEditor.Input.Handler.result()
  defp publish_conflict_error(state, conflict, message) do
    updated =
      state
      |> ModalWorkflow.transition({:conflict, ConflictPayload.with_notice(conflict, message)})
      |> NoticeWorkflow.publish(message)

    {:handled, updated}
  end

  @spec retire_and_route(state(), term(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp retire_and_route(state, buf, cp, mods) do
    next = retire_stale_conflict(state, buf)

    cond do
      match?(%{shell_runtime: %{state: %{modal: {:conflict, %ConflictPayload{}}}}}, next) ->
        {:handled, next}

      cp == @escape and band(mods, @chord_mods) == 0 ->
        {:handled, next}

      true ->
        {:passthrough, next}
    end
  end

  @spec retire_stale_conflict(state(), term()) :: state()
  defp retire_stale_conflict(state, buf) do
    state
    |> ModalWorkflow.resolve_conflict(buf, resume_pending_confirm?: false)
    |> NoticeWorkflow.dismiss()
    |> FileEventHandler.recheck_deferred_conflicts()
  end

  @impl true
  @spec handle_paste(state(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(
        %{shell_runtime: %{state: %{modal: {:conflict, %ConflictPayload{buffer: buf}}}}} = state,
        _text
      ) do
    if is_pid(buf) and Process.alive?(buf),
      do: {:handled, state},
      else: retire_and_route(state, buf, 0, 0)
  end

  def handle_paste(state, _text), do: {:passthrough, state}
end
