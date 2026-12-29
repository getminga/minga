defmodule MingaEditor.CommandFindingsWorkflow do
  @moduledoc "Runs input commands off the editor loop and owns publication of their findings."

  alias Minga.Buffer
  alias Minga.Buffer.TextSnapshot
  alias Minga.Command.Registry
  alias Minga.Config.{CommandFindings, CommandInput}
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.Ordered
  alias MingaEditor.QuickfixWorkflow
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.{Interaction, Windows}
  alias MingaEditor.Window

  @typep request :: Interaction.command_findings_request()

  @doc "Captures the invoking pane and schedules its registered input callback."
  @spec start(State.t(), atom(), Registry.registration_id(), (CommandInput.t() -> term())) ::
          State.t()
  def start(state, command, registration, callback) do
    state = retire(state)

    state =
      if state.interaction.ordered_input.focus == nil, do: Ordered.track_focus(state), else: state

    {pane, buffer, snapshot} = capture(state.workspace)
    input = CommandInput.new(self(), pane, buffer, snapshot)
    {:ok, id} = CommandInput.fetch_id(input)

    request = %{
      id: id,
      editor: self(),
      command: command,
      registration: registration,
      pane: pane,
      buffer: buffer,
      revision: revision(snapshot),
      display_name: display_name(buffer, snapshot),
      prior_list: state.interaction.quickfix.id,
      focus: Ordered.focus_stamp(state)
    }

    case start_worker(request.id, input, callback) do
      {:ok, task} ->
        State.put_command_findings(state, Map.put(request, :task, task))

      {:error, reason} ->
        announce(state, "Command #{command} failed: #{describe_failure({:worker_down, reason})}")
    end
  end

  @spec start_worker(reference(), CommandInput.t(), (CommandInput.t() -> term())) ::
          {:ok, Task.t()} | {:error, term()}
  defp start_worker(id, input, callback) do
    task =
      Task.Supervisor.async_nolink(Minga.Eval.TaskSupervisor, fn ->
        {:command_findings, id, run(input, callback)}
      end)

    {:ok, task}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec capture(SessionState.t()) ::
          {Window.id() | nil, pid() | nil, TextSnapshot.t() | :no_buffer}
  defp capture(workspace) do
    case SessionState.active_window_struct(workspace) do
      %Window{id: pane, content: {:buffer, buffer}} -> {pane, buffer, snapshot(buffer)}
      %Window{id: pane} -> {pane, nil, :no_buffer}
      nil -> {nil, nil, :no_buffer}
    end
  end

  @spec snapshot(pid()) :: TextSnapshot.t() | :no_buffer
  defp snapshot(buffer) do
    Buffer.text_snapshot(buffer)
  catch
    :exit, _reason -> :no_buffer
  end

  @spec revision(TextSnapshot.t() | :no_buffer) :: TextSnapshot.identity() | :no_buffer
  defp revision(:no_buffer), do: :no_buffer
  defp revision(%TextSnapshot{} = snapshot), do: TextSnapshot.identity(snapshot)

  @spec display_name(pid() | nil, TextSnapshot.t() | :no_buffer) :: String.t()
  defp display_name(_buffer, %TextSnapshot{file_path: path}) when is_binary(path),
    do: Path.basename(path)

  defp display_name(buffer, %TextSnapshot{file_path: nil}) do
    Buffer.buffer_name(buffer) || "[no file]"
  catch
    :exit, _reason -> "[no file]"
  end

  defp display_name(_buffer, :no_buffer), do: "[no file]"

  @spec run(CommandInput.t(), (CommandInput.t() -> term())) :: CommandFindings.outcome()
  defp run(input, callback) do
    CommandFindings.validate(input, callback.(input))
  rescue
    exception -> {:error, {:raised, Exception.message(exception)}}
  end

  @doc "Consumes the matching worker result once."
  @spec complete(State.t(), term(), reference(), CommandFindings.outcome()) :: State.t()
  def complete(
        %{interaction: %{command_findings: %{task: %Task{ref: ref}, id: id} = request}} = state,
        ref,
        id,
        result
      ) do
    state |> retire() |> settle(request, result)
  end

  def complete(state, _ref, _id, _result), do: state

  @doc "Handles a worker that stopped before delivering its result."
  @spec worker_down(State.t(), term(), term()) :: State.t()
  def worker_down(
        %{interaction: %{command_findings: %{task: %Task{ref: ref}} = request}} = state,
        ref,
        reason
      ) do
    state |> retire() |> settle(request, {:error, {:worker_down, reason}})
  end

  @doc "Cancels the pending publication when the user interrupts ordinary editor input."
  @spec interrupt(State.t()) :: State.t()
  def interrupt(%{interaction: %{command_findings: nil}} = state), do: state

  def interrupt(%{interaction: %{command_findings: %{command: command}}} = state),
    do: state |> retire() |> announce("Command #{command} was interrupted")

  @spec retire(State.t()) :: State.t()
  defp retire(%{interaction: %{command_findings: nil}} = state), do: state

  defp retire(%{interaction: %{command_findings: %{task: task}}} = state) do
    Task.ignore(task)
    State.put_command_findings(state, nil)
  end

  @spec settle(State.t(), request(), CommandFindings.outcome()) :: State.t()
  defp settle(state, _request, :no_result), do: state

  defp settle(state, request, result) do
    case current(state, request) do
      :superseded -> state
      {:obsolete, reason} -> announce(state, "Command #{request.command} is obsolete: #{reason}")
      :current -> publish(state, request, result)
    end
  end

  @spec current(State.t(), request()) :: :current | :superseded | {:obsolete, String.t()}
  defp current(state, %{editor: editor, prior_list: prior} = request) do
    if editor == self() and state.interaction.quickfix.id == prior do
      if Registry.current_registration?(
           state.interaction.command_registry,
           request.command,
           request.registration
         ) do
        current_buffer(state, request)
      else
        {:obsolete, "the command was replaced or removed"}
      end
    else
      :superseded
    end
  end

  @spec current_buffer(State.t(), request()) :: :current | {:obsolete, String.t()}
  defp current_buffer(_state, %{revision: :no_buffer}), do: :current

  defp current_buffer(state, %{pane: pane, buffer: buffer, revision: revision}) do
    with {:ok, %Window{content: {:buffer, ^buffer}}} <-
           Windows.fetch(state.workspace.windows, pane),
         ^revision <- Buffer.file_sync_revision(buffer) do
      :current
    else
      {:ok, %Window{}} -> {:obsolete, "the original pane no longer shows the checked buffer"}
      :error -> {:obsolete, "the original pane is unavailable"}
      _changed -> {:obsolete, "the checked buffer changed"}
    end
  catch
    :exit, _reason -> {:obsolete, "the checked buffer is unavailable"}
  end

  @spec publish(State.t(), request(), CommandFindings.outcome()) :: State.t()
  defp publish(state, request, {:error, reason}),
    do: announce(state, "Command #{request.command} failed: #{describe_failure(reason)}")

  defp publish(state, %{revision: {path, _version, sequence}} = request, {:ok, title, rows}) do
    name = request.display_name
    destination = {:live_buffer, request.pane, request.buffer, request.revision}
    origin = "#{title} · #{name} · revision #{sequence}"
    locations = Enum.map(rows, &{{path || name, {&1.line, &1.column}, destination}, &1.message})

    installed =
      QuickfixWorkflow.install(state, {:command_findings, request.command}, origin, locations)

    case rows do
      [] ->
        presented =
          if Ordered.waiting?(state) and QuickfixDrawerWorkflow.focused?(state) do
            installed
          else
            QuickfixDrawerWorkflow.close_empty(installed)
          end

        announce(presented, "#{title}: 0 findings in #{name} (revision #{sequence})")

      _ ->
        if foreground?(state, request) do
          QuickfixDrawerWorkflow.reveal(installed)
        else
          announce(
            installed,
            "#{title}: #{length(rows)} findings in #{name} (revision #{sequence})"
          )
        end
    end
  end

  @spec foreground?(State.t(), request()) :: boolean()
  defp foreground?(state, request) do
    not Ordered.waiting?(state) and Ordered.focus_stamp(state) == request.focus and
      FocusOwner.derive(state).surface in [:editor, :quickfix] and
      Minga.Editing.mode(state) == :normal
  end

  @spec announce(State.t(), String.t()) :: State.t()
  defp announce(state, message), do: NoticeWorkflow.publish(state, message)

  @spec describe_failure(term()) :: String.t()
  defp describe_failure(:no_buffer), do: "no active buffer was available"
  defp describe_failure(:wrong_input), do: "the findings use a different command input"
  defp describe_failure(:invalid_title), do: "the title must be nonblank single-line text"
  defp describe_failure(:invalid_rows), do: "findings must be a list of rows"
  defp describe_failure({:invalid_row, index, :shape}), do: "row #{index} has invalid fields"

  defp describe_failure({:invalid_row, index, :position}),
    do: "row #{index} has an invalid position"

  defp describe_failure({:invalid_row, index, :message}),
    do: "row #{index} has an invalid message"

  defp describe_failure({:raised, message}), do: message
  defp describe_failure({:worker_down, reason}), do: "the worker stopped (#{inspect(reason)})"
  defp describe_failure(reason) when is_binary(reason), do: reason
  defp describe_failure(reason), do: inspect(reason, limit: 10, printable_limit: 200)
end
