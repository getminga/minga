defmodule MingaEditor.Agent.SessionOrganization do
  @moduledoc "Changes the organization of the exact displayed local saved Agent session."

  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionTarget
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations}

  @type origin :: %{target: ConnectionTarget.t()}
  @type change :: {:rename, String.t()} | {:archive, boolean()} | :toggle_archive
  @type result :: :ok | {:ok, String.t()} | {:error, term()}

  @doc "Captures the exact displayed local conversation."
  @spec origin(State.t()) :: origin() | nil
  def origin(
        %State{
          shell_runtime: runtime,
          workspace: %{
            agent_ui: %{
              connection: %{
                target: %ConnectionTarget{session: session} = target,
                persistent_drafts?: true
              }
            }
          }
        } = state
      )
      when node(session) == node() do
    case active_session(state, runtime) do
      ^session -> %{target: target}
      _other -> nil
    end
  end

  def origin(_state), do: nil

  @doc "Captures an organization origin for a live local conversation by session ID and PID, even when it is in the background."
  @spec origin_for(State.t(), String.t(), pid()) :: origin() | nil
  def origin_for(%State{} = state, session_id, session)
      when is_binary(session_id) and is_pid(session) and node(session) == node() do
    case origin(state) do
      %{target: %ConnectionTarget{session: ^session}} = displayed ->
        displayed

      _other ->
        background_origin(state, session_id, session)
    end
  end

  def origin_for(_state, _session_id, _session), do: nil

  @spec background_origin(State.t(), String.t(), pid()) :: origin() | nil
  defp background_origin(state, session_id, session) do
    case Conversations.fetch(state, session_id) do
      {:ok,
       %Conversation{
         session: ^session,
         remote_session: nil,
         ui: %{
           connection: %{
             target: %ConnectionTarget{session: ^session} = target,
             persistent_drafts?: true
           }
         }
       }} ->
        if Process.alive?(session), do: %{target: target}

      _not_live ->
        nil
    end
  end

  @doc "Returns whether `displayed` still names either the focused local session or a live local conversation in `state`."
  @spec origin_current?(State.t(), origin()) :: boolean()
  def origin_current?(
        %State{} = state,
        %{target: %ConnectionTarget{session: session, session_id: session_id}} = displayed
      )
      when is_pid(session) and is_binary(session_id) do
    origin(state) == displayed or origin_for(state, session_id, session) == displayed
  end

  def origin_current?(%State{} = state, displayed), do: origin(state) == displayed

  @spec active_session(State.t(), Runtime.t()) :: pid() | nil
  defp active_session(state, runtime) do
    with id when is_binary(id) <- Conversations.focused_id(state),
         {:ok, %Conversation{session: session}} <- Conversations.fetch(state, id) do
      session
    else
      _none -> Runtime.active_session(runtime)
    end
  end

  @doc "Toggles archive status on the exact displayed local saved Agent session."
  @spec toggle_archive(State.t()) :: State.t()
  def toggle_archive(state) do
    case origin(state) do
      nil ->
        NoticeWorkflow.publish(state, "Open a saved local agent to change its archive status.")

      displayed ->
        start(state, displayed, :toggle_archive)
    end
  end

  @doc "Schedules one metadata update without blocking the editor or retargeting after a switch."
  @spec start(State.t(), origin(), change()) :: State.t()
  def start(state, %{target: target} = displayed, change) do
    editor = self()

    work = fn ->
      {resolved_change, result} = apply_change(target, change)
      send(editor, {:agent_session_organization_result, displayed, resolved_change, result})
    end

    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, _worker} ->
        state

      {:error, _reason} ->
        NoticeWorkflow.publish(state, "Could not start the session metadata update.")
    end
  end

  @doc false
  @spec receive_result(State.t(), origin(), change(), result()) :: State.t()
  def receive_result(state, displayed, change, result) do
    if origin_current?(state, displayed) do
      state =
        if result == :ok or match?({:ok, _}, result) do
          MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.refresh_after_session_change(
            state
          )
        else
          state
        end

      state |> NoticeWorkflow.publish(message(change, result)) |> MingaEditor.schedule_render(16)
    else
      state
    end
  end

  @spec apply_change(ConnectionTarget.t(), change()) :: {change(), result()}
  defp apply_change(target, :toggle_archive) do
    case Session.toggle_archived(target) do
      {:ok, archived?} -> {{:archive, archived?}, :ok}
      {:error, _reason} = error -> {{:archive, true}, error}
    end
  catch
    :exit, {:timeout, _call} -> {{:archive, true}, {:error, :unconfirmed}}
    :exit, _reason -> {{:archive, true}, {:error, :stale_target}}
  end

  defp apply_change(target, change) do
    result =
      case change do
        {:rename, title} -> Session.rename_conversation(target, title)
        {:archive, archived?} -> Session.set_archived(target, archived?)
      end

    {change, result}
  catch
    :exit, {:timeout, _call} -> {change, {:error, :unconfirmed}}
    :exit, _reason -> {change, {:error, :stale_target}}
  end

  @spec message(change(), result()) :: String.t()
  defp message({:rename, _}, {:ok, title}), do: "Agent session renamed: #{title}"

  defp message({:archive, true}, :ok),
    do: "Agent session archived. Find it in the Sessions sidebar's Archived tab."

  defp message({:archive, false}, :ok), do: "Agent session restored to recent sessions."

  defp message({:rename, _}, {:error, :stale_target}),
    do: "Session changed. Reopen Rename Agent session."

  defp message({:archive, _}, {:error, :stale_target}),
    do: "Session changed. Reopen the intended session."

  defp message({:rename, _}, {:error, :invalid_session_title}),
    do: "Enter a single-line name of 1 to 256 bytes."

  defp message({:rename, _}, {:error, :no_saved_conversation}),
    do: "Save a conversation before renaming it."

  defp message({:archive, _}, {:error, :no_saved_conversation}),
    do: "Save a conversation before changing its archive status."

  defp message({:rename, _}, {:error, :unconfirmed}),
    do: "Rename could not be confirmed. Reopen Sessions to check."

  defp message({:archive, _}, {:error, :unconfirmed}),
    do: "Archive change could not be confirmed. Reopen Sessions to check."

  defp message(change, {:error, {kind, _write, _sync}})
       when kind in [:session_rename_uncertain, :session_archive_uncertain],
       do: message(change, {:error, :unconfirmed})

  defp message({:rename, _}, {:error, _reason}), do: "Could not save the session name."
  defp message({:archive, _}, {:error, _reason}), do: "Could not save the session archive status."
end
