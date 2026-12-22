defmodule MingaEditor.Input.ParserQuery do
  @moduledoc "Suspends an Editor command at an exact parser query without suspending the mailbox."

  alias Minga.Buffer
  alias Minga.Buffer.TextSnapshot
  alias Minga.Parser.Manager
  alias Minga.Parser.RequestHandler
  alias Minga.Parser.Worker
  alias MingaEditor.ChangeTracking
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.Router
  alias MingaEditor.MacroReplay
  alias MingaEditor.State
  alias MingaEditor.State.Interaction

  @type origin(snapshot) :: %{
          buffer: pid(),
          marker: Buffer.Process.overwrite_marker(),
          snapshot: snapshot,
          focus: Ordered.focus_stamp(),
          mode: {Minga.Mode.mode(), Minga.Mode.state()}
        }
  @type origin :: origin(nil | TextSnapshot.identity())
  @type file_origin :: origin(TextSnapshot.identity())
  @type result :: RequestHandler.result()
  @type continuation :: (State.t(), result() -> {Ordered.outcome(), State.t()})
  @opaque t :: %__MODULE__{
            ref: reference(),
            request: :gen_server.request_id() | nil,
            apply: continuation()
          }
  @enforce_keys [:ref, :request, :apply]
  defstruct [:ref, :request, :apply]

  @doc "Captures the exact source for all rounds of one command."
  @spec origin(State.t(), pid()) :: origin()
  def origin(state, buffer), do: capture(state, buffer, Buffer.edit_marker(buffer), nil)

  @doc "Captures an exact file snapshot and caret together for a selection query."
  @spec file_origin(State.t(), pid()) :: file_origin()
  def file_origin(state, buffer),
    do: file_origin(state, buffer, Buffer.file_cursor_marker(buffer))

  @doc "Captures the editor origin for an already sampled file revision and caret."
  @spec file_origin(State.t(), pid(), {TextSnapshot.identity(), Buffer.position()}) ::
          file_origin()
  def file_origin(state, buffer, {{_, version, sequence} = snapshot, cursor}) do
    capture(state, buffer, {version, sequence, cursor}, snapshot)
  end

  @spec capture(State.t(), pid(), Buffer.Process.overwrite_marker(), snapshot) :: origin(snapshot)
        when snapshot: nil | TextSnapshot.identity()
  defp capture(state, buffer, marker, snapshot) do
    %{
      buffer: buffer,
      marker: marker,
      snapshot: snapshot,
      focus: Ordered.focus_stamp(state),
      mode: mode(state)
    }
  end

  @doc "Checks the live pane, focus lineage, mode, caret, and monotonic edit sequence."
  @spec current?(State.t(), origin()) :: boolean()
  def current?(state, %{buffer: buffer, focus: focus, mode: mode} = origin) do
    state.workspace.buffers.active == buffer and Ordered.focus_stamp(state) == focus and
      mode(state) == mode and current_revision?(origin)
  catch
    :exit, _ -> false
  end

  @spec current_revision?(origin()) :: boolean()
  defp current_revision?(%{buffer: buffer, marker: marker, snapshot: nil}),
    do: Buffer.edit_marker(buffer) == marker

  defp current_revision?(%{buffer: buffer, marker: {_, _, cursor}, snapshot: snapshot}),
    do: Buffer.file_cursor_marker(buffer) == {snapshot, cursor}

  @doc "Asks for a result at the origin, handing ordered input to a successor round if requested."
  @spec ask(State.t(), origin(), Worker.query(), continuation()) :: State.t()
  def ask(state, origin, query, apply), do: ask(state, origin, query, 2_000, apply)

  @spec ask(State.t(), origin(), Worker.query(), pos_integer(), continuation()) :: State.t()
  def ask(state, origin, query, timeout, apply) do
    {_outcome, state} = step(state, origin, query, timeout, apply)
    state
  end

  @doc "Continues a query chain, preserving immediate failures as well as successor waits."
  @spec step(State.t(), origin(), Worker.query(), continuation()) ::
          {Ordered.outcome(), State.t()}
  def step(state, origin, query, apply), do: step(state, origin, query, 2_000, apply)

  @spec step(State.t(), origin(), Worker.query(), pos_integer(), continuation()) ::
          {Ordered.outcome(), State.t()}
  def step(state, %{buffer: buffer, marker: {_, sequence, _}} = origin, query, timeout, apply) do
    server = state.parser.parser_manager
    worker = server && GenServer.whereis(Manager.worker_for(buffer, server))
    timeout = state.parser.query_timeout || timeout

    apply = &apply_at_origin(&1, origin, query, &2, apply)

    cond do
      worker && Ordered.dispatching?(state) ->
        request = Manager.query(buffer, sequence, query, timeout, worker)
        {:resume, suspend(state, make_ref(), request, timeout, query, apply)}

      Ordered.dispatching?(state) and not match?({:indent, _}, query) ->
        ref = make_ref()
        send(self(), {:parser_query_unavailable, ref})
        {:resume, suspend(state, ref, nil, timeout, query, apply)}

      true ->
        {outcome, state} = apply.(state, {:error, :unavailable})
        {outcome, Ordered.report_command(state, outcome)}
    end
  end

  @spec apply_at_origin(State.t(), origin(), Worker.query(), result(), continuation()) ::
          {Ordered.outcome(), State.t()}
  defp apply_at_origin(state, origin, query, result, apply) do
    if current?(state, origin),
      do: apply.(state, result),
      else: {:abort, retire_origin(state, origin, query)}
  catch
    :exit, reason ->
      if Process.alive?(origin.buffer),
        do: exit(reason),
        else: {:abort, Ordered.target_failed(state)}
  end

  @spec retire_origin(State.t(), origin(), Worker.query()) :: State.t()
  defp retire_origin(state, origin, query) do
    if Process.alive?(origin.buffer), do: retire(state, query), else: Ordered.target_failed(state)
  end

  @spec suspend(
          State.t(),
          reference(),
          :gen_server.request_id() | nil,
          pos_integer(),
          Worker.query(),
          continuation()
        ) :: State.t()
  defp suspend(state, ref, request, timeout, query, apply) do
    state = Ordered.report_command(state, :pending)

    state
    |> put(%__MODULE__{ref: ref, request: request, apply: apply})
    |> Ordered.await({:parser, ref}, timeout, fn state, _reason ->
      discard(request)
      state |> put(nil) |> retire(query)
    end)
  end

  @doc "Resolves only the worker response for the current request."
  @spec response(State.t(), term()) :: {:handled, State.t()} | :unrelated
  def response(
        %{interaction: %{parser_query: %__MODULE__{ref: ref, request: nil} = query}} = state,
        {:parser_query_unavailable, ref}
      ),
      do: resolve(state, query, {:error, :unavailable})

  def response(
        %{interaction: %{parser_query: %__MODULE__{request: request} = query}} = state,
        msg
      )
      when request != nil do
    case :gen_server.check_response(msg, request) do
      {:reply, result} -> resolve(state, query, result)
      {:error, _reason} -> resolve(state, query, {:error, :unavailable})
      :no_reply -> :unrelated
    end
  end

  def response(_state, _msg), do: :unrelated

  @doc "Settles an unanswered query, allowing only the still-current consumer to recover."
  @spec timeout(State.t(), reference()) :: {:handled, State.t()} | :unrelated
  def timeout(%{interaction: %{parser_query: %__MODULE__{ref: ref} = query}} = state, ref) do
    discard(query.request)
    resolve(state, query, {:error, :timeout})
  end

  def timeout(_state, _ref), do: :unrelated

  @spec resolve(State.t(), t(), result()) :: {:handled, State.t()} | :unrelated
  defp resolve(state, %__MODULE__{ref: ref, apply: apply}, result) do
    snapshot = Router.capture_snapshot(state)

    case Ordered.complete(state, {:parser, ref}, &apply.(put(&1, nil), result)) do
      {:handled, state} -> {:handled, housekeep_live_target(state, snapshot)}
      :unrelated -> :unrelated
    end
  end

  @spec housekeep_live_target(State.t(), Router.snapshot()) :: State.t()
  defp housekeep_live_target(%{workspace: %{buffers: %{active: buffer}}} = state, snapshot) do
    # The buffer monitor's normal retirement path will render if a reply won
    # the race with its DOWN message.
    if buffer == nil or Process.alive?(buffer),
      do: Router.post_action_housekeeping(state, snapshot),
      else: state
  end

  @spec discard(:gen_server.request_id() | nil) :: :ok
  defp discard(nil), do: :ok

  defp discard(request) do
    _ = :gen_server.receive_response(request, 0)
    :ok
  end

  @spec mode(State.t()) :: {Minga.Mode.mode(), Minga.Mode.state()}
  defp mode(%{workspace: %{editing: %{mode: mode, mode_state: mode_state}}}),
    do: {mode, mode_state}

  @spec retire(State.t(), Worker.query()) :: State.t()
  defp retire(state, :document_symbols), do: Ordered.picker_failed(state)
  defp retire(state, _query), do: state |> ChangeTracking.abort_replay() |> MacroReplay.abort()

  @spec put(State.t(), t() | nil) :: State.t()
  defp put(state, query),
    do: %{state | interaction: Interaction.put_parser_query(state.interaction, query)}
end
