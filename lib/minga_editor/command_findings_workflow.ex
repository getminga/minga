defmodule MingaEditor.CommandFindingsWorkflow do
  @moduledoc "Runs input commands off the editor loop and owns publication of their findings."

  alias Minga.Buffer
  alias Minga.Buffer.TextSnapshot
  alias Minga.Command.Registry
  alias Minga.Config.{CommandFindings, CommandInput}
  alias Minga.LiveDefinition.Admission
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Input.Ordered
  alias MingaEditor.LiveDefinitionWorkflow
  alias MingaEditor.MCP.Operations, as: MCPOperations
  alias MingaEditor.PresentationTarget
  alias MingaEditor.QuickfixWorkflow
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.{Interaction, RenderCorrelation, Windows}
  alias MingaEditor.Window

  @typep request :: Interaction.command_findings_request()

  @doc "Captures the invoking pane and schedules its registered input callback."
  @spec start(
          State.t(),
          atom(),
          Registry.registration_id(),
          (CommandInput.t() -> term()),
          keyword()
        ) :: State.t()
  def start(state, command, registration, callback, opts \\ []) do
    schedule(state, command, registration, opts, fn _id, _snapshot, _buffer ->
      {:ok, callback, nil}
    end)
  end

  @doc "Captures the normal command input and acquires a local trial invocation for that exact input."
  @spec start_live(State.t(), Admission.offer()) :: State.t()
  def start_live(state, offer) do
    workspace = SessionState.project_root(state.workspace)

    schedule(state, offer.name, offer.epoch, [trial_workspace: workspace], fn id,
                                                                              snapshot,
                                                                              buffer ->
      with :ok <- permitted_snapshot(snapshot, buffer, workspace),
           {:ok, ticket} <- Admission.reserve(offer, workspace, id) do
        {:ok, &live_result(&1, ticket), ticket}
      end
    end)
  end

  defp permitted_snapshot(%TextSnapshot{file_path: path}, buffer, workspace),
    do: LiveDefinitionWorkflow.input_scope(buffer, path, workspace)

  defp permitted_snapshot(_snapshot, _buffer, _workspace), do: {:error, :no_buffer}

  defp live_result(input, ticket) do
    with {:ok, text} <- CommandInput.content(input),
         {:ok, title, rows} <- Admission.run(ticket, text) do
      CommandFindings.new(input, title, rows)
    end
  end

  defp schedule(state, command, registration, opts, admit) do
    state = retire(state, {:stale, :superseded, "superseded by a newer command"})

    state =
      if state.interaction.ordered_input.focus == nil, do: Ordered.track_focus(state), else: state

    {pane, buffer, snapshot} = capture(state.workspace)
    input = CommandInput.new(self(), pane, buffer, snapshot)
    {:ok, id} = CommandInput.fetch_id(input)
    waiter = Keyword.get(opts, :waiter)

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
      focus: Ordered.focus_stamp(state),
      waiter: waiter,
      trial_workspace: Keyword.get(opts, :trial_workspace)
    }

    with {:ok, callback, ticket} <- admit.(id, snapshot, buffer),
         {:ok, task} <- start_worker(request.id, input, callback) do
      State.put_command_findings(state, Map.merge(request, %{task: task, trial_ticket: ticket}))
    else
      {:error, reason} ->
        notify_waiter(waiter, {:failed, :worker_down, "command worker could not start"})
        announce(state, "Command #{command} failed: #{describe_failure(reason)}")
    end
  end

  @doc "Cancels a pending completion waiter without cancelling the user-visible command."
  @spec cancel_waiter(State.t(), reference()) :: State.t()
  def cancel_waiter(
        %{interaction: %{command_findings: %{waiter: waiter} = request}} = state,
        ref
      )
      when is_tuple(waiter) and tuple_size(waiter) >= 2 and elem(waiter, 0) == ref do
    State.put_command_findings(state, %{request | waiter: nil})
  end

  def cancel_waiter(state, _ref), do: state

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
    do:
      state
      |> retire({:stale, :interrupted, "command was interrupted"})
      |> announce("Command #{command} was interrupted")

  @spec retire(State.t(), term() | nil) :: State.t()
  defp retire(state, outcome \\ nil)
  defp retire(%{interaction: %{command_findings: nil}} = state, _outcome), do: state

  defp retire(%{interaction: %{command_findings: %{task: task} = request}} = state, outcome) do
    Task.ignore(task)

    if outcome != nil do
      notify_waiter(Map.get(request, :waiter), outcome)
    end

    State.put_command_findings(state, nil)
  end

  @spec settle(State.t(), request(), CommandFindings.outcome()) :: State.t()
  defp settle(state, request, :no_result) do
    summary = %{
      findings_published: false,
      focus_surface: Atom.to_string(FocusOwner.derive(state).surface),
      intent_revision: RenderCorrelation.latest_intent_revision(state.render.render_correlation)
    }

    settle_applied_waiter(state, Map.get(request, :waiter), summary)
  end

  defp settle(state, request, result) do
    case current(state, request) do
      :superseded ->
        notify_waiter(
          Map.get(request, :waiter),
          {:stale, :superseded, "superseded by a newer list"}
        )

        state

      {:obsolete, reason} ->
        notify_waiter(Map.get(request, :waiter), {:stale, :target_changed, reason})
        announce(state, "Command #{request.command} is obsolete: #{reason}")

      :current ->
        publish(state, request, result)
    end
  end

  @spec current(State.t(), request()) :: :current | :superseded | {:obsolete, String.t()}
  defp current(state, %{editor: editor, prior_list: prior} = request) do
    if editor == self() and state.interaction.quickfix.id == prior do
      if registration_current?(state, request) do
        current_buffer(state, request)
      else
        {:obsolete, "the command was replaced or removed"}
      end
    else
      :superseded
    end
  end

  defp registration_current?(_state, %{trial_ticket: ticket}) when is_reference(ticket), do: true

  defp registration_current?(state, request) do
    Registry.current_registration?(
      state.interaction.command_registry,
      request.command,
      request.registration
    )
  end

  @spec current_buffer(State.t(), request()) :: :current | {:obsolete, String.t()}
  defp current_buffer(_state, %{revision: :no_buffer}), do: :current

  defp current_buffer(state, %{trial_workspace: workspace} = request) when is_binary(workspace) do
    if SessionState.project_root(state.workspace) == workspace,
      do: current_buffer(state, Map.delete(request, :trial_workspace)),
      else: {:obsolete, "the original review workspace changed"}
  end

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
  defp publish(state, request, {:error, reason}) do
    notify_waiter(
      Map.get(request, :waiter),
      {:failed, :operation_failed, safe_failure_reason(reason)}
    )

    announce(state, "Command #{request.command} failed: #{describe_failure(reason)}")
  end

  defp publish(state, %{revision: {path, _version, sequence}} = request, {:ok, title, rows}) do
    name = request.display_name
    destination = {:live_buffer, request.pane, request.buffer, request.revision}
    origin = "#{title} · #{name} · revision #{sequence}"
    locations = Enum.map(rows, &{{path || name, {&1.line, &1.column}, destination}, &1.message})

    source =
      if Map.get(request, :trial_ticket),
        do: :review_check,
        else: {:command_findings, request.command}

    installed = QuickfixWorkflow.install(state, source, origin, locations)

    case admit_publication(state, installed, request) do
      :ok -> present(state, installed, request, title, rows, sequence)
      {:error, _reason} -> announce(state, "The review check or its captured input has changed")
    end
  end

  defp admit_publication(state, installed, %{trial_ticket: ticket, id: invocation} = request)
       when is_reference(ticket) do
    with :current <- current_buffer(state, request),
         :ok <-
           Admission.commit_findings(
             ticket,
             invocation,
             installed.interaction.quickfix.id,
             {request.buffer, request.revision},
             Admission
           ) do
      :ok
    else
      _other -> {:error, :obsolete_trial}
    end
  end

  defp admit_publication(_state, _installed, _request), do: :ok

  defp present(state, installed, request, title, rows, sequence) do
    name = request.display_name
    notice_title = if Map.get(request, :trial_ticket), do: "Review check", else: title

    final_state =
      case rows do
        [] ->
          presented =
            if Ordered.waiting?(state) and QuickfixDrawerWorkflow.focused?(state) do
              installed
            else
              QuickfixDrawerWorkflow.close_empty(installed)
            end

          announce(presented, "#{notice_title}: 0 findings in #{name} (revision #{sequence})")

        _ ->
          if foreground?(state, request) do
            QuickfixDrawerWorkflow.reveal(installed)
          else
            announce(
              installed,
              "#{notice_title}: #{length(rows)} findings in #{name} (revision #{sequence})"
            )
          end
      end

    summary = %{
      findings_published: true,
      quickfix_id: final_state.interaction.quickfix.id,
      finding_count: length(rows),
      revision: sequence,
      focus_surface: Atom.to_string(FocusOwner.derive(final_state).surface),
      intent_revision:
        RenderCorrelation.latest_intent_revision(final_state.render.render_correlation) + 1
    }

    settle_applied_waiter(final_state, Map.get(request, :waiter), summary)
  end

  @spec settle_applied_waiter(
          State.t(),
          {reference(), pid()} | {reference(), pid(), boolean()} | nil,
          map()
        ) :: State.t()
  defp settle_applied_waiter(state, {wait_ref, caller_pid, true}, summary)
       when is_reference(wait_ref) and is_pid(caller_pid) do
    if Capabilities.supports_presented_wait?(state.frontend.capabilities) do
      {target_token, window_id} = presentation_wait_target(state)

      {pres_ref, expected_revision, rendered_state} =
        MCPOperations.submit_and_register_presentation_wait(
          state,
          caller_pid,
          target_token,
          window_id
        )

      send(
        caller_pid,
        {:mcp_operation_settled, wait_ref,
         {:await_presented, pres_ref,
          Map.merge(summary, %{
            intent_revision: expected_revision,
            latest_intent_revision:
              RenderCorrelation.latest_intent_revision(rendered_state.render.render_correlation),
            target_token:
              if(is_integer(target_token), do: Integer.to_string(target_token), else: nil),
            window_id: window_id
          })}}
      )

      rendered_state
    else
      send(caller_pid, {:mcp_operation_settled, wait_ref, {:applied, summary}})
      state
    end
  end

  defp settle_applied_waiter(state, waiter, summary) do
    notify_waiter(waiter, {:applied, summary})
    state
  end

  @spec presentation_wait_target(State.t()) :: {non_neg_integer() | :any, non_neg_integer()}
  defp presentation_wait_target(state) do
    case PresentationTarget.from_editor_state(state) do
      %PresentationTarget{token: token, window_id: window_id} -> {token, window_id}
      nil -> {:any, state.workspace.windows.active}
    end
  end

  @spec notify_waiter({reference(), pid()} | {reference(), pid(), boolean()} | nil, term()) :: :ok
  defp notify_waiter({ref, pid}, outcome) when is_reference(ref) and is_pid(pid) do
    send(pid, {:mcp_operation_settled, ref, outcome})
    :ok
  end

  defp notify_waiter({ref, pid, _wait_presented?}, outcome)
       when is_reference(ref) and is_pid(pid) do
    send(pid, {:mcp_operation_settled, ref, outcome})
    :ok
  end

  defp notify_waiter(_waiter, _outcome), do: :ok

  @spec safe_failure_reason(term()) :: String.t()
  defp safe_failure_reason(:no_buffer), do: "no active buffer was available"
  defp safe_failure_reason(:wrong_input), do: "the findings use a different command input"
  defp safe_failure_reason(:invalid_title), do: "the title must be nonblank single-line text"
  defp safe_failure_reason(:invalid_rows), do: "findings must be a list of rows"
  defp safe_failure_reason({:invalid_row, _index, _kind}), do: "findings contain an invalid row"
  defp safe_failure_reason({:raised, _message}), do: "command callback raised an exception"
  defp safe_failure_reason({:worker_down, _reason}), do: "command worker exited unexpectedly"
  defp safe_failure_reason(_reason), do: "command failed"

  @spec foreground?(State.t(), request()) :: boolean()
  defp foreground?(state, request) do
    not Ordered.waiting?(state) and Ordered.focus_stamp(state) == request.focus and
      FocusOwner.derive(state).surface in [:editor, :quickfix] and
      Minga.Editing.mode(state) == :normal
  end

  @spec announce(State.t(), String.t()) :: State.t()
  defp announce(state, message), do: NoticeWorkflow.publish(state, message)

  @spec describe_failure(term()) :: String.t()
  defp describe_failure(:outside_trial_workspace),
    do: "the buffer is outside the review check workspace"

  defp describe_failure(:obsolete_trial), do: "the review check is no longer active here"
  defp describe_failure(:callback_terminated), do: "the review check reached its execution limit"
  defp describe_failure(:obsolete_or_busy_trial), do: "the review check is obsolete or busy"

  defp describe_failure(:input_too_large),
    do: "the captured text exceeds the review check input limit"

  defp describe_failure(:result_too_large), do: "the check returned too many findings"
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
