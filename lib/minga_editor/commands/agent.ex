defmodule MingaEditor.Commands.Agent do
  @moduledoc """
  Editor commands for AI agent interaction.

  Handles toggling the agent panel, submitting prompts, scrolling
  the chat, and managing agent sessions. All functions are pure
  `state → state` transformations.
  """

  @behaviour Minga.Command.Provider

  alias MingaEditor.State.Windows
  alias MingaEditor.Agent.{ConversationRestore, ConversationWorkflow}
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.FileMention
  alias MingaAgent.Markdown
  alias MingaAgent.Message
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.SessionStore
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.ProvenanceJump
  alias MingaEditor.Agent.RetainedOutputTarget
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.StatusEventWorkflow
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.TurnRequest
  alias MingaEditor.Agent.Transcript
  alias MingaEditor.Agent.TranscriptNav
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias Minga.Buffer
  alias Minga.Clipboard
  alias MingaEditor.Commands
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Commands.AgentSubStates

  alias MingaEditor.PickerUI
  alias MingaEditor.UI.Picker.AgentRetainedOutputListSource
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Agent.DraftSave
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.Agent.QuestionResponse
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.Input.AgentPanel

  @typedoc "Internal editor state."
  @type state :: EditorState.t()

  @type prompt_readiness ::
          :no_model
          | :credentials_checking
          | :credentials_missing
          | :starting
          | :unavailable
          | {:startup_failed, String.t()}
          | {:start_failed, MingaEditor.Agent.StartFailure.t()}
          | :ready
  @type prompt_submit_status :: :ready | {:blocked, String.t()}

  @doc """
  Toggles the last conversation beside the ordinary editor.
  """
  @spec toggle_agent_split(state()) :: state()
  def toggle_agent_split(state) do
    state = ShellWorkflow.ensure_available(state)

    case Windows.active_struct(state.workspace.windows) do
      %{content: {:empty, :semantic}} -> new_full_agent_session(state)
      _file_or_conversation -> toggle_remembered_conversation(state)
    end
  end

  @spec toggle_remembered_conversation(state()) :: state()
  defp toggle_remembered_conversation(state) do
    case MingaEditor.Agent.WorkspaceStatus.modeline_id(state) do
      id when is_binary(id) -> toggle_presented_conversation(state, id)
      nil -> state |> AgentSession.start_conversation([]) |> scope_focus_input()
    end
  end

  @doc "Toggles only the conversation named by the presented modeline, refusing stale activations."
  @spec toggle_presented_conversation(state(), String.t()) :: state()
  def toggle_presented_conversation(state, id) when is_binary(id) do
    cond do
      MingaEditor.Agent.WorkspaceStatus.modeline_id(state) != id ->
        state

      Conversations.focused_id(state) == id ->
        ConversationWorkflow.close_visible(state)

      true ->
        opened = open_session(state, id)
        if Conversations.focused_id(opened) == id, do: scope_focus_input(opened), else: opened
    end
  end

  @doc "Opens or focuses the conversation named by the presented modeline without ever closing an open conversation."
  @spec open_presented_conversation(state(), String.t()) :: state()
  def open_presented_conversation(state, id) when is_binary(id) do
    cond do
      not MingaEditor.Agent.WorkspaceStatus.presented_conversation?(state, id) ->
        state

      Conversations.focused_id(state) == id ->
        state

      true ->
        opened = open_session(state, id)
        if Conversations.focused_id(opened) == id, do: scope_focus_input(opened), else: opened
    end
  end

  @doc """
  Opens the split for the exact conversation, attaching to its saved session if necessary.

  With a `tool_call_id`, arms a provenance jump so the chat lands on the turn
  that produced that edit (the turn's opening user message) instead of the
  bottom of the conversation, and remembers the source file+line for the
  return trip. Without one, behaves like a plain resume (lands at the bottom).

  Unlike `toggle_agent_split/1` this never closes an open panel; it is the
  entry point for "jump from code into the agent session that wrote it".
  """
  @spec open_session(state(), String.t(), String.t() | nil) :: state()
  def open_session(state, session_id, tool_call_id \\ nil) when is_binary(session_id) do
    state = ShellWorkflow.ensure_available(state)
    origin = capture_origin(state)

    case Conversations.fetch(state, session_id) do
      {:ok, %{remote_session: %{server_name: server, connection_status: status}}}
      when status != :connected ->
        ConversationRestore.schedule(state, {session_id, server}, tool_call_id, origin)

      {:ok, %{session: nil, ui: %{chat_lifecycle: :unavailable}}} ->
        ConversationRestore.schedule(state, {session_id, nil}, tool_call_id, origin)

      {:ok, _entry} ->
        opened = Conversations.open_in_split(state, session_id)

        if Conversations.focused_id(opened) == session_id,
          do: arm_provenance_jump(opened, tool_call_id, origin),
          else: opened

      :error ->
        ConversationRestore.schedule(state, {session_id, nil}, tool_call_id, origin)
    end
  end

  # Source file + cursor line the user jumped from, for the return trip.
  @spec capture_origin(state()) :: ProvenanceJump.origin() | nil
  defp capture_origin(%{workspace: %{buffers: %{active: buf}}}) when is_pid(buf) do
    with path when is_binary(path) <- safe_file_path(buf),
         {line, _col} <- safe_cursor(buf) do
      {path, line}
    else
      _ -> nil
    end
  end

  defp capture_origin(_state), do: nil

  @spec arm_provenance_jump(state(), String.t() | nil, ProvenanceJump.origin() | nil) :: state()
  @doc "Links the exact opened transcript to the source that requested it."
  def arm_provenance_jump(state, nil, _origin), do: state

  def arm_provenance_jump(state, tool_call_id, origin) do
    jump = ProvenanceJump.request({:tool_call_id, tool_call_id}, origin)
    panel = Panel.set_provenance_jump(state.workspace.agent_ui.panel, jump)
    TraditionalWorkflow.install_agent_panel(state, panel)
  end

  @spec safe_file_path(pid()) :: String.t() | nil
  defp safe_file_path(buf) do
    Buffer.file_path(buf)
  catch
    :exit, _ -> nil
  end

  @spec safe_cursor(pid()) :: {non_neg_integer(), non_neg_integer()} | nil
  defp safe_cursor(buf) do
    Buffer.cursor(buf)
  catch
    :exit, _ -> nil
  end

  @doc "Closes the conversation split and restores its launching pane without stopping the session."
  @spec return_to_editor(state()) :: state()
  def return_to_editor(state), do: ConversationWorkflow.close_visible(state)

  @doc "Opens the explicit local/remote session picker."
  @spec start_session_picker(state()) :: state()
  def start_session_picker(state) do
    Minga.Telemetry.span([:minga, :agent, :start_session_picker], %{}, fn ->
      PickerUI.open(state, MingaEditor.UI.Picker.RemoteServerSource)
    end)
  end

  @doc "Connects to an existing remote session from the session picker."
  @spec connect_remote_session(state(), String.t(), String.t(), pid(), String.t()) :: state()
  def connect_remote_session(state, server_name, session_id, remote_pid, token) do
    AgentSession.connect_remote_session(state, server_name, session_id, remote_pid, token)
  end

  @doc """
  Submits the current input or continues the displayed stopped turn without sending the draft.

  While the active tab's start has failed, a prompt cannot be sent, so submit runs the failure's remedy instead and leaves the draft as it is. A known slash command such as `/login` or `/new` still runs, because it does not need the session. The draft is not sent after a retry; the user submits again once the session is ready.
  """
  @spec submit_prompt(state()) :: state()
  def submit_prompt(state), do: guard_read_only_peek(state, &do_submit_prompt/1)

  @spec do_submit_prompt(state()) :: state()
  defp do_submit_prompt(state) do
    case foreground_continue_target(state) do
      {session, target} ->
        TurnRequest.continue(state, session, target)

      nil ->
        if runs_start_remedy?(state.workspace.agent_ui),
          do: AgentSession.run_start_remedy(state),
          else: submit_draft(state)
    end
  end

  @doc "Continues the exact stopped turn shown by the frontend, never a replacement."
  @spec continue_displayed_turn(state(), {String.t(), String.t()}) :: state()
  def continue_displayed_turn(state, target) do
    guard_read_only_peek(state, fn state ->
      case foreground_continue_target(state) do
        {session, ^target} ->
          TurnRequest.continue(state, session, target)

        _stale ->
          NoticeWorkflow.publish(state, "That stopped turn is no longer available.")
      end
    end)
  end

  @doc "Handles a surface 198 send-error recovery action only while the displayed offer still matches."
  @spec run_send_error_recovery(state(), pos_integer(), binary(), pos_integer()) :: state()
  def run_send_error_recovery(state, offer, action_id, message_id) do
    alias Minga.RenderModel.UI.AgentChat.SendErrorRecovery
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
    session = MingaEditor.State.Conversations.session(state)

    case agent.send_error_recovery do
      {^session,
       %SendErrorRecovery{
         offer: ^offer,
         message_id: ^message_id,
         kind: kind,
         pending?: false
       } = recovery}
      when is_pid(session) ->
        if SendErrorRecovery.action_id(kind) == action_id do
          dispatch_send_error_recovery(state, session, recovery)
        else
          state
        end

      _stale_or_pending ->
        state
    end
  end

  @spec dispatch_send_error_recovery(
          state(),
          pid(),
          Minga.RenderModel.UI.AgentChat.SendErrorRecovery.t()
        ) :: state()
  defp dispatch_send_error_recovery(state, session, %{kind: :retry} = recovery) do
    alias Minga.RenderModel.UI.AgentChat.SendErrorRecovery

    guard_read_only_peek(state, fn state ->
      agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
      pending = SendErrorRecovery.mark_pending(recovery)

      state
      |> TraditionalWorkflow.install_agent_state(
        AgentState.project_send_error_recovery(agent, session, pending)
      )
      |> TurnRequest.retry_send_error(session, recovery.offer, recovery.message_id)
      |> MingaEditor.schedule_render(16)
    end)
  end

  defp dispatch_send_error_recovery(state, _session, %{kind: :sign_in}) do
    case UIState.model_selection(state.workspace.agent_ui) do
      %ModelSelection{route: %{request_provider: :openai_codex}} ->
        execute_slash_command(state, "/login")

      _other ->
        MingaEditor.UI.Picker.AgentModelSource.open(state)
    end
  end

  defp dispatch_send_error_recovery(state, _session, %{kind: :choose_model}) do
    MingaEditor.UI.Picker.AgentModelSource.open(state)
  end

  defp dispatch_send_error_recovery(state, _session, %{kind: :open_messages}) do
    MingaEditor.Commands.execute(state, :view_messages)
  end

  @spec guard_read_only_peek(state(), (state() -> state())) :: state()
  defp guard_read_only_peek(state, fun),
    do: MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.guard_read_only_peek(state, fun)

  @spec foreground_continue_target(state()) :: {pid(), {String.t(), String.t()}} | nil
  defp foreground_continue_target(state) do
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
    session = MingaEditor.State.Conversations.session(state)

    case agent.continue_target do
      {^session, _target} = bound when is_pid(session) -> bound
      _other -> nil
    end
  end

  @spec runs_start_remedy?(UIState.t()) :: boolean()
  defp runs_start_remedy?(%UIState{panel: panel} = ui) do
    UIState.start_remedy(ui) != nil and
      not SlashCommand.known_command?(PromptBuffer.prompt_text(panel))
  end

  @spec submit_draft(state()) :: state()
  defp submit_draft(state) do
    panel = state.workspace.agent_ui.panel

    submit_prompt(
      state,
      panel,
      pressed_text(state) |> String.trim() |> Kernel.==(""),
      MingaEditor.State.Conversations.session(state)
    )
  end

  @doc """
  The text a send, queue or steer key takes: what no earlier press has already taken while its queue is answered (`DraftWorkflow.pressed/1`).

  A caller that must judge what a send would run, such as the MCP command gate, reads this rather than the whole composer.
  """
  @spec pressed_text(state()) :: String.t()
  def pressed_text(%{
        workspace: %{agent_ui: %UIState{panel: %Panel{history_preview: preview}} = ui}
      })
      when is_pid(preview),
      do: PromptBuffer.input_text(ui)

  def pressed_text(%{workspace: %{agent_ui: %UIState{panel: %Panel{prompt_buffer: pid}} = ui}})
      when is_pid(pid),
      do: ui |> DraftWorkflow.pressed() |> elem(0)

  def pressed_text(state), do: PromptBuffer.prompt_text(state.workspace.agent_ui.panel)

  @spec submit_prompt(state(), Panel.t(), boolean(), pid() | nil) :: state()
  defp submit_prompt(state, _panel, true, _session), do: state

  defp submit_prompt(state, _panel, false, nil),
    do: NoticeWorkflow.publish(state, unbound_prompt_status(state.workspace.agent_ui))

  defp submit_prompt(state, _panel, false, _session) do
    text = pressed_text(state)

    if SlashCommand.indented_credential_command?(text) do
      reject_indented_credential_command(state)
    else
      submit_prompt_text(state, text, SlashCommand.slash_command?(text))
    end
  end

  @spec submit_prompt_text(state(), String.t(), boolean()) :: state()
  defp submit_prompt_text(state, text, true), do: submit_slash_command(state, text)

  defp submit_prompt_text(state, text, false) do
    send_prompt_to_llm(state, text)
  end

  @doc "Executes explicitly selected slash input without dispatching the composer's Continue action."
  @spec submit_slash_command(state(), String.t()) :: state()
  def submit_slash_command(state, text) do
    cond do
      SlashCommand.bare_model_command?(text) ->
        AgentSubStates.open_model_completion(state)

      SlashCommand.known_command?(text) ->
        execute_selected_slash_command(
          state,
          text,
          state.workspace.agent_ui.panel.history_preview
        )

      true ->
        report_unknown_slash_command(state, text)
    end
  end

  @spec execute_selected_slash_command(state(), String.t(), pid() | nil) :: state()
  defp execute_selected_slash_command(state, text, preview) when is_pid(preview) do
    case SlashCommand.execute(state, text) do
      {:ok, updated} -> close_executed_preview(updated, preview)
      {:error, msg} -> NoticeWorkflow.publish(state, msg)
    end
  end

  defp execute_selected_slash_command(state, text, nil) do
    state
    |> clear_submitted_slash_input(text)
    |> execute_slash_command(text)
  end

  @spec close_executed_preview(state(), pid()) :: state()
  defp close_executed_preview(
         %{workspace: %{agent_ui: %UIState{panel: %Panel{history_preview: preview}}}} = state,
         preview
       ),
       do: update_agent_ui(state, &PromptBuffer.return_to_draft/1)

  defp close_executed_preview(state, _preview), do: state

  @spec reject_indented_credential_command(state()) :: state()
  defp reject_indented_credential_command(state) do
    state =
      if is_pid(state.workspace.agent_ui.panel.history_preview),
        do: state,
        else: clear_submitted_slash_input_for_sensitivity(state, true)

    NoticeWorkflow.publish(
      state,
      "Credential commands must start at the beginning of the prompt."
    )
  end

  @spec clear_submitted_slash_input(state(), String.t()) :: state()
  defp clear_submitted_slash_input(state, text) do
    clear_submitted_slash_input_for_sensitivity(state, SlashCommand.sensitive_command?(text))
  end

  @spec clear_submitted_slash_input_for_sensitivity(state(), boolean()) :: state()
  defp clear_submitted_slash_input_for_sensitivity(state, true) do
    update_agent_ui(
      state,
      &PromptBuffer.clear_input_without_history_and_scroll/1
    )
  end

  defp clear_submitted_slash_input_for_sensitivity(state, false) do
    update_agent_ui(state, &PromptBuffer.clear_input_and_scroll/1)
  end

  @spec execute_slash_command(state(), String.t()) :: state()
  defp execute_slash_command(state, text) do
    case SlashCommand.execute(state, text) do
      {:ok, state} -> state
      {:error, msg} -> NoticeWorkflow.publish(state, msg)
    end
  end

  @spec report_unknown_slash_command(state(), String.t()) :: state()
  defp report_unknown_slash_command(state, text) do
    message = SlashCommand.unknown_command_message(text)

    if MingaEditor.State.Conversations.session(state) do
      Session.add_system_message(
        MingaEditor.State.Conversations.session(state),
        message,
        :error
      )
    end

    NoticeWorkflow.publish(state, message)
  end

  @spec send_prompt_to_llm(state(), String.t()) :: state()
  defp send_prompt_to_llm(state, text) do
    if remote_session_disconnected?(state) do
      NoticeWorkflow.publish(
        state,
        "Session disconnected. Your prompt will be preserved."
      )
    else
      submit_connected_prompt(state, text, state.workspace.agent_ui.panel)
    end
  catch
    :exit, _ ->
      NoticeWorkflow.publish(
        state,
        "Agent session unavailable. Your prompt was preserved."
      )
  end

  @spec submit_connected_prompt(state(), String.t(), Panel.t()) :: state()
  defp submit_connected_prompt(state, text, panel) do
    case prompt_submit_status(state) do
      :ready ->
        state
        |> then(fn state ->
          TraditionalWorkflow.install_agent_panel(
            state,
            (&Panel.clear_provenance_jump/1).(state.workspace.agent_ui.panel)
          )
        end)
        |> resolve_and_deliver_prompt(text, panel.model_name)

      {:blocked, msg} ->
        NoticeWorkflow.publish(state, msg)
    end
  end

  @spec resolve_and_deliver_prompt(state(), String.t(), String.t()) :: state()
  defp resolve_and_deliver_prompt(state, text, model) do
    case resolve_prompt_for_session(state, text, model) do
      {:ok, resolved} ->
        deliver_composer(state, resolved, :steering)

      :read_files ->
        resolve_off_editor(state, :steering, text, :current)

      {:refused, message} ->
        refuse_images(state, message)
    end
  end

  # Text that names files is read by a worker; the press waits in line meanwhile.
  # Without a saved draft to hold it on, a worker still reads the files and the
  # message goes only if its composer is unchanged (`deliver_read_mentions/3`).
  @spec resolve_off_editor(
          state(),
          :steering | :follow_up,
          String.t(),
          Session.queue_target() | :current
        ) ::
          state()
  defp resolve_off_editor(state, kind, text, expected) do
    selection = state.workspace.agent_ui.panel.history_selection

    cond do
      is_reference(selection) ->
        resolve_history_mentions(state, kind, text, expected, selection)

      expected != :current and not DraftWorkflow.queue_offer?(state, expected) ->
        stale_queue_notice(state)

      true ->
        resolve_draft_mentions(state, kind, text, expected)
    end
  end

  @spec resolve_draft_mentions(
          state(),
          :steering | :follow_up,
          String.t(),
          Session.queue_target() | :current
        ) ::
          state()
  defp resolve_draft_mentions(state, kind, text, expected) do
    delivery = if expected == :current, do: delivery_kind(state, kind), else: kind

    case DraftWorkflow.resolve_then_deliver(state, delivery, text, expected) do
      {:held, held} ->
        held

      :not_held when expected != :current ->
        stale_queue_notice(state)

      :not_held ->
        # A composer without a saved draft has no line to wait in; a worker still
        # reads the files, and the message goes when it answers.
        pressed = %{
          kind: kind,
          owner: DraftWorkflow.front_owner(state),
          session: MingaEditor.State.Conversations.session(state),
          raw: PromptBuffer.input_text(state.workspace.agent_ui)
        }

        :ok =
          DraftWorkflow.read_mentions_off_editor(
            state,
            text,
            state.workspace.agent_ui,
            &{:composer_mentions_read, pressed, &1},
            pressed.raw
          )

        state
    end
  end

  @spec resolve_history_mentions(
          state(),
          :steering | :follow_up,
          String.t(),
          Session.queue_target() | :current,
          reference()
        ) :: state()
  defp resolve_history_mentions(state, kind, text, expected, selection) do
    case recall_delivery(state, kind, expected) do
      {:ok, delivery} ->
        pressed = %{
          owner: DraftWorkflow.front_owner(state),
          session: Conversations.session(state),
          selection: selection,
          delivery: delivery
        }

        :ok =
          DraftWorkflow.read_mentions_off_editor(
            state,
            text,
            state.workspace.agent_ui,
            &{:composer_mentions_read, pressed, &1}
          )

        state

      :stale ->
        stale_queue_notice(state)
    end
  end

  @typedoc "A press whose file read needs to confirm it still has its original input."
  @type read_press ::
          %{
            kind: :steering | :follow_up,
            owner: Conversation.id() | nil,
            session: pid() | nil,
            raw: String.t()
          }
          | %{
              owner: Conversation.id() | nil,
              session: pid() | nil,
              selection: reference(),
              delivery: TurnRequest.recall_delivery()
            }

  @doc """
  Delivers a message once a worker has read the files it names. The conversation and original input must still be in front.
  """
  @spec deliver_read_mentions(
          state(),
          read_press(),
          {:ok, String.t() | [ReqLLM.Message.ContentPart.t()]} | {:error, String.t()}
        ) :: state()
  def deliver_read_mentions(state, _pressed, {:error, message}),
    do:
      NoticeWorkflow.publish(
        state,
        MingaEditor.Agent.DraftWorkflow.not_sent(message)
      )

  def deliver_read_mentions(
        state,
        %{owner: owner, session: session, selection: selection, delivery: delivery},
        {:ok, resolved}
      ) do
    if DraftWorkflow.front_owner(state) == owner and Conversations.session(state) == session and
         state.workspace.agent_ui.panel.history_selection == selection do
      case prompt_submit_status(state) do
        :ready -> deliver_history(state, delivery, resolved)
        {:blocked, message} -> NoticeWorkflow.publish(state, message)
      end
    else
      changed_mention_notice(state)
    end
  end

  def deliver_read_mentions(
        state,
        %{kind: kind, owner: owner, session: session, raw: raw},
        {:ok, resolved}
      ) do
    if DraftWorkflow.front_owner(state) == owner and
         MingaEditor.State.Conversations.session(state) == session and
         DraftWorkflow.only_pressed_text?(state, raw),
       do: deliver_draft_mentions(state, owner, kind, resolved),
       else: changed_mention_notice(state)
  end

  @spec deliver_draft_mentions(
          state(),
          Conversation.id(),
          :steering | :follow_up,
          MingaAgent.Session.TurnExecution.content()
        ) :: state()
  defp deliver_draft_mentions(state, owner, kind, resolved) do
    ui = state.workspace.agent_ui

    if is_pid(ui.panel.history_preview) do
      press = DraftWorkflow.pressed(ui)
      deliver_held_send(state, owner, {delivery_kind(state, kind), resolved, press})
    else
      deliver_composer(state, resolved, kind)
    end
  end

  @spec changed_mention_notice(state()) :: state()
  defp changed_mention_notice(state) do
    NoticeWorkflow.publish(
      state,
      "Not sent: the message or its conversation changed while its files were read. Press send again."
    )
  end

  # Sends the resolved content to the LLM. The Session's answer arrives later
  # (`settle_turn_request/3`); the Editor never waits for it.
  @spec deliver_prompt(
          state(),
          String.t() | [ReqLLM.Message.ContentPart.t()],
          String.t() | :all
        ) :: state()
  defp deliver_prompt(state, resolved, raw),
    do:
      TurnRequest.deliver(
        state,
        MingaEditor.State.Conversations.session(state),
        :prompt,
        resolved,
        raw
      )

  @doc """
  Applies what a Session answered to a composer send, Stop, or Continue without blocking the Editor (`MingaEditor.Agent.TurnRequest`).

  A send that went removes its text from the composer it was pressed in, in front or not. A send that was refused, or whose Session exited before it answered, keeps the text and says why in one line.

  A stop that went says nothing when the modeline shows it. When it stopped a conversation the modeline does not speak for, one line names the task that was stopped.

  Continue keeps the draft. It says why if the stopped request is gone or cannot continue.
  """
  @spec settle_turn_request(state(), TurnRequest.t(), TurnRequest.answer()) :: state()
  def settle_turn_request(state, %TurnRequest{work: {:stop, _target}, session: session}, :ok),
    do: answer_unseen_stop(state, session)

  def settle_turn_request(state, %TurnRequest{work: {:stop, _target}}, {:error, :stale_turn}),
    do: NoticeWorkflow.publish(state, "That Agent turn is no longer active.")

  def settle_turn_request(
        state,
        %TurnRequest{work: {:stop, _target}},
        {:error, :effect_reconciliation_failed}
      ),
      do:
        NoticeWorkflow.publish(
          state,
          MingaEditor.Agent.ErrorWords.describe(:effect_reconciliation_failed)
        )

  def settle_turn_request(state, %TurnRequest{work: {:stop, _target}}, _unanswered),
    do: NoticeWorkflow.publish(state, "Could not confirm the Agent stop request.")

  def settle_turn_request(state, %TurnRequest{work: {:stop_child, child_id}}, :ok),
    do: NoticeWorkflow.publish(state, "Stopping #{child_id}...")

  def settle_turn_request(state, %TurnRequest{work: {:stop_child, _child_id}}, _reason),
    do: NoticeWorkflow.publish(state, "That agent is no longer running")

  def settle_turn_request(state, %TurnRequest{work: {:continue, _target}}, :ok), do: state

  def settle_turn_request(state, %TurnRequest{work: {:continue, _target}}, {:error, :stale_turn}),
    do: NoticeWorkflow.publish(state, "That stopped turn is no longer available.")

  def settle_turn_request(state, %TurnRequest{work: {:continue, _target}}, {:error, :not_driver}),
    do: NoticeWorkflow.publish(state, "Only the attached session driver can continue this turn.")

  def settle_turn_request(state, %TurnRequest{work: {:continue, _target}}, {:error, reason}),
    do:
      NoticeWorkflow.publish(
        state,
        "Could not continue: #{MingaEditor.Agent.ErrorWords.describe(reason)}"
      )

  def settle_turn_request(state, %TurnRequest{work: {:continue, _target}}, :session_down),
    do: NoticeWorkflow.publish(state, "Agent session unavailable. Your prompt was preserved.")

  def settle_turn_request(state, %TurnRequest{work: {:retry_send_error, _, _}}, :ok), do: state

  def settle_turn_request(
        state,
        %TurnRequest{work: {:retry_send_error, offer, message_id}, session: session},
        {:error, :retry_pending}
      ) do
    _ = {offer, message_id, session}
    state
  end

  def settle_turn_request(
        state,
        %TurnRequest{work: {:retry_send_error, offer, message_id}, session: session},
        {:error, reason}
      ) do
    state = maybe_clear_stale_pending_recovery(state, session, offer, message_id)

    NoticeWorkflow.publish(
      state,
      "Could not retry: #{MingaEditor.Agent.ErrorWords.describe(reason)}"
    )
  end

  def settle_turn_request(
        state,
        %TurnRequest{work: {:retry_send_error, offer, message_id}, session: session},
        :session_down
      ) do
    state
    |> maybe_clear_stale_pending_recovery(session, offer, message_id)
    |> NoticeWorkflow.publish("Agent session unavailable. Your draft was kept.")
  end

  def settle_turn_request(
        state,
        %TurnRequest{work: {:recall, _delivery, _content, text, selection}} = request,
        {:sent, _target} = answer
      ) do
    state
    |> show_started_turn(request.session, answer)
    |> DraftWorkflow.recall_answered(request.conversation, request.session, selection, text)
  end

  def settle_turn_request(
        state,
        %TurnRequest{work: {:recall, _delivery, _content, text, selection}} = request,
        {:queued, _kind}
      ),
      do:
        DraftWorkflow.recall_answered(
          state,
          request.conversation,
          request.session,
          selection,
          text
        )

  def settle_turn_request(state, %TurnRequest{work: {:recall, _, _, _, _}}, {:error, reason})
      when reason in [:queue_submission_stale, :stale_request, :turn_not_active, :stale_target],
      do: stale_queue_notice(state)

  def settle_turn_request(state, %TurnRequest{work: {:recall, _, _, _, _}}, {:error, reason}),
    do: NoticeWorkflow.publish(state, prompt_refusal(reason))

  def settle_turn_request(
        state,
        %TurnRequest{work: {:recall, _, _, _, _}, transport: :unsent},
        :session_down
      ),
      do: NoticeWorkflow.publish(state, "Agent session unavailable. Your draft was kept.")

  def settle_turn_request(state, %TurnRequest{work: {:recall, _, _, _, _}}, _unconfirmed),
    do:
      NoticeWorkflow.publish(state, "Could not confirm the recalled prompt. Your draft was kept.")

  def settle_turn_request(
        state,
        %TurnRequest{work: {:send, send, _content, raw}} = request,
        answer
      ) do
    {state, answer} = MingaEditor.Agent.SessionFollowUp.composer_answered(state, request, answer)
    {outcome, notice} = composer_send_outcome(send, answer)
    notice = maybe_remote_credentials_recovery_notice(state, request, answer, notice)
    outcome = question_queue_outcome(state, request, outcome, answer)

    state
    |> show_started_turn(request.session, answer)
    |> maybe_clear_restored_home_draft_error(request.conversation, request.session, outcome)
    |> DraftWorkflow.send_answered(
      request.conversation,
      request.token,
      raw,
      outcome,
      request.draft_adoption
    )
    |> publish_send_notice(notice)
    |> MingaEditor.Commands.BufferManagement.continue_quit_draft_save(request.conversation)
  end

  @spec maybe_clear_stale_pending_recovery(state(), pid(), pos_integer(), pos_integer()) ::
          state()
  defp maybe_clear_stale_pending_recovery(state, session, offer, message_id) do
    alias Minga.RenderModel.UI.AgentChat.SendErrorRecovery
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

    case agent.send_error_recovery do
      {^session, %SendErrorRecovery{offer: ^offer, message_id: ^message_id, pending?: true}} ->
        TraditionalWorkflow.install_agent_state(
          state,
          AgentState.project_send_error_recovery(agent, session, nil)
        )

      _other ->
        state
    end
  end

  @spec maybe_remote_credentials_recovery_notice(
          state(),
          TurnRequest.t(),
          TurnRequest.answer(),
          String.t() | nil
        ) :: String.t() | nil
  defp maybe_remote_credentials_recovery_notice(
         state,
         %TurnRequest{conversation: conversation_id, session: session},
         {:error, :credentials_not_configured},
         notice
       ) do
    case remote_server_for_request(state, conversation_id, session) do
      server_name when is_binary(server_name) ->
        "No provider credentials are configured on #{server_name}. Your prompt was preserved. Open /model for Send provider credentials… or run /login --manual on #{server_name}."

      nil ->
        notice
    end
  end

  defp maybe_remote_credentials_recovery_notice(_state, _request, _answer, notice), do: notice

  @spec remote_server_for_request(state(), String.t() | nil, pid()) :: String.t() | nil
  defp remote_server_for_request(state, conversation_id, session) do
    with id when is_binary(id) <- conversation_id,
         {:ok, %{remote_session: %{server_name: server_name}}} when is_binary(server_name) <-
           Conversations.fetch(state, id) do
      server_name
    else
      _other -> remote_server_for_pid(session)
    end
  end

  @spec remote_server_for_pid(pid()) :: String.t() | nil
  defp remote_server_for_pid(session) when node(session) != node() do
    case Minga.Distribution.ConnectionManager.server_name_for_node(node(session)) do
      {:ok, server_name} -> server_name
      {:error, :not_found} -> Atom.to_string(node(session))
    end
  end

  defp remote_server_for_pid(_session), do: nil

  @spec maybe_clear_restored_home_draft_error(
          state(),
          String.t() | nil,
          pid(),
          MingaEditor.Agent.DraftWorkflow.send_answer()
        ) :: state()
  defp maybe_clear_restored_home_draft_error(state, id, session, {:sent, _toast}),
    do: AgentSession.clear_restored_home_draft_error_for_id(state, id, session)

  defp maybe_clear_restored_home_draft_error(state, id, session, {:sent_attached, _revision}),
    do: AgentSession.clear_restored_home_draft_error_for_id(state, id, session)

  defp maybe_clear_restored_home_draft_error(state, _id, _session, _outcome), do: state

  # A send that started a turn names that turn's queue target in its answer. It is installed before
  # the press waiting behind the send runs, so that press queues into the new turn. The Session's
  # own event for the target can arrive after the answer; a press that ran in between would be sent
  # as a first message and refused.
  @spec show_started_turn(state(), pid(), TurnRequest.answer()) :: state()
  defp show_started_turn(state, session, {:sent, {_record, _request, _next} = target}),
    do: StatusEventWorkflow.queue_target_changed(state, session, target)

  defp show_started_turn(state, _session, _answer), do: state

  # The modeline says "Minga stopped" for the conversation it speaks for: the one in front, or,
  # with a file in front, the one shown last. A stop of any other conversation changes nothing
  # in view, so the echo area names the task that was stopped.
  @spec answer_unseen_stop(state(), pid()) :: state()
  defp answer_unseen_stop(state, session) do
    if MingaEditor.State.Conversations.session(state) == session,
      do: state,
      else: NoticeWorkflow.publish(state, stopped_status(state, session))
  end

  @spec stopped_status(state(), pid()) :: String.t()
  defp stopped_status(state, session) do
    case stopped_name(state, session) do
      nil -> "Stopped"
      name -> "Stopped: #{name}"
    end
  end

  # The task's name, when known, is the same one shown in its conversation.
  @spec stopped_name(state(), pid()) :: String.t() | nil
  defp stopped_name(state, session) do
    case Tasks.fetch(state.agent_connection.tasks, session) do
      {:ok, %Tasks.Entry{title: title}} when is_binary(title) -> title
      _unnamed -> nil
    end
  end

  @spec publish_send_notice(state(), String.t() | nil) :: state()
  defp publish_send_notice(state, nil), do: state
  defp publish_send_notice(state, notice), do: NoticeWorkflow.publish(state, notice)

  @spec composer_send_outcome(Session.composer_send(), TurnRequest.answer()) ::
          {DraftWorkflow.send_answer(), String.t() | nil}
  defp composer_send_outcome(_send, :session_down),
    do: {:kept, "Agent session unavailable. Your prompt was preserved."}

  defp composer_send_outcome({:first_task, record, _revision, shown}, answer),
    do: composer_send_outcome({:attached, record, shown}, answer)

  defp composer_send_outcome({:attached, _record, _shown}, {:ok, revision}),
    do: {{:sent_attached, revision}, nil}

  defp composer_send_outcome({:attached, _record, _shown}, {:accepted, revision, _reason}),
    do:
      {{:sent_attached, revision},
       "Prompt saved in the conversation, but the provider could not start it."}

  defp composer_send_outcome({:attached, _record, _shown}, {:error, reason}),
    do: {:kept, attached_submit_error(reason)}

  # A Session on this node names the turn it started; a Session on another node answers `:ok`.
  defp composer_send_outcome(_send, {:sent, _queue_target}), do: {{:sent, nil}, nil}
  defp composer_send_outcome(_send, :ok), do: {{:sent, nil}, nil}

  defp composer_send_outcome(_send, {:queued, :steering}),
    do: {{:sent, "⏳ Sent now: Minga reads it after this step. Ctrl-C to cancel."}, nil}

  defp composer_send_outcome(_send, {:queued, :follow_up}),
    do: {{:sent, "⏳ Queued (follow-up). Ctrl-C to cancel."}, nil}

  defp composer_send_outcome(_send, {:error, reason}), do: {:kept, prompt_refusal(reason)}

  defp composer_send_outcome(_send, other),
    do: {:kept, "Agent error: #{inspect(other)}"}

  @spec question_queue_outcome(
          state(),
          TurnRequest.t(),
          DraftWorkflow.send_answer(),
          TurnRequest.answer()
        ) ::
          DraftWorkflow.send_answer()
  defp question_queue_outcome(state, request, outcome, {:queued, :steering}) do
    if request.session == Conversations.session(state) and QuestionResponse.waiting?(state),
      do: {:sent, "Queued until you answer Minga's question"},
      else: outcome
  end

  defp question_queue_outcome(_state, _request, outcome, _answer), do: outcome

  @spec prompt_refusal(term()) :: String.t()
  defp prompt_refusal(:provider_not_ready), do: provider_starting_status()
  defp prompt_refusal(:credentials_pending), do: credentials_pending_status()
  defp prompt_refusal(:credentials_not_configured), do: credentials_missing_status()

  defp prompt_refusal(:queue_target_unavailable),
    do: "The Agent turn changed. Review the active turn and send again. The draft was kept."

  defp prompt_refusal(message) when is_binary(message), do: message
  defp prompt_refusal(reason), do: "Agent error: #{inspect(reason)}"

  @spec send_follow_up_to_llm(state(), String.t()) :: state()
  defp send_follow_up_to_llm(state, text) do
    if remote_session_disconnected?(state) do
      NoticeWorkflow.publish(
        state,
        "Session disconnected. Your prompt will be preserved."
      )
    else
      panel = state.workspace.agent_ui.panel

      case prompt_submit_status(state) do
        :ready -> resolve_and_deliver_follow_up(state, text, panel.model_name)
        {:blocked, msg} -> NoticeWorkflow.publish(state, msg)
      end
    end
  catch
    :exit, _ ->
      NoticeWorkflow.publish(
        state,
        "Agent session unavailable. Your prompt was preserved."
      )
  end

  @doc "Queues a displayed composer into exactly the rendered saved-session turn."
  @spec queue_displayed_prompt(state(), :steering | :follow_up, Session.queue_target()) :: state()
  def queue_displayed_prompt(state, kind, target),
    do: guard_read_only_peek(state, &do_queue_displayed_prompt(&1, kind, target))

  @spec do_queue_displayed_prompt(state(), :steering | :follow_up, Session.queue_target()) ::
          state()
  defp do_queue_displayed_prompt(state, kind, target) do
    panel = state.workspace.agent_ui.panel
    text = pressed_text(state)

    with false <- String.trim(text) == "",
         false <-
           SlashCommand.slash_command?(text) or SlashCommand.indented_credential_command?(text),
         :ready <- prompt_submit_status(state),
         {:ok, resolved} <- resolve_prompt_for_session(state, text, panel.model_name) do
      deliver_displayed_queue(state, kind, resolved, target)
    else
      true ->
        NoticeWorkflow.publish(state, "Type a message to queue. Use Send for slash commands.")

      :read_files ->
        resolve_off_editor(state, kind, text, target)

      {:refused, message} ->
        refuse_images(state, message)

      {:blocked, message} ->
        NoticeWorkflow.publish(state, message)
    end
  catch
    :exit, _ -> NoticeWorkflow.publish(state, "Agent session unavailable. Your draft was kept.")
  end

  @spec deliver_displayed_queue(
          state(),
          :steering | :follow_up,
          MingaAgent.Session.TurnExecution.content(),
          Session.queue_target()
        ) :: state()
  defp deliver_displayed_queue(
         %{workspace: %{agent_ui: %{panel: %{history_selection: selection}}}} = state,
         kind,
         resolved,
         target
       )
       when is_reference(selection),
       do: deliver_history(state, {:queue, target, kind}, resolved)

  defp deliver_displayed_queue(state, kind, resolved, target) do
    case DraftWorkflow.queue(state, kind, resolved, target) do
      {:saved, updated} -> updated
      :ordinary -> stale_queue_notice(state)
    end
  end

  @spec stale_queue_notice(state()) :: state()
  defp stale_queue_notice(state),
    do: NoticeWorkflow.publish(state, "That Agent turn is no longer active. Your draft was kept.")

  @spec resolve_and_deliver_follow_up(state(), String.t(), String.t()) :: state()
  defp resolve_and_deliver_follow_up(state, text, model) do
    case resolve_prompt_for_session(state, text, model) do
      {:ok, resolved} ->
        deliver_composer(state, resolved, :follow_up)

      :read_files ->
        resolve_off_editor(state, :follow_up, text, :current)

      {:refused, message} ->
        refuse_images(state, message)
    end
  end

  @spec deliver_composer(
          state(),
          String.t() | [ReqLLM.Message.ContentPart.t()],
          :steering | :follow_up
        ) ::
          state()
  defp deliver_composer(
         %{workspace: %{agent_ui: %{panel: %{history_selection: selection}}}} = state,
         resolved,
         kind
       )
       when is_reference(selection) do
    case recall_delivery(state, kind, :current) do
      {:ok, delivery} -> deliver_history(state, delivery, resolved)
      :stale -> stale_queue_notice(state)
    end
  end

  defp deliver_composer(state, resolved, kind) do
    case DraftWorkflow.submission(state) do
      {:error, message} ->
        hold_or_refuse(state, delivery_kind(state, kind), resolved, message)

      submission ->
        # A press never overtakes one already waiting its turn.
        if DraftWorkflow.holding?(state),
          do:
            hold_or_refuse(
              state,
              delivery_kind(state, kind),
              resolved,
              "Wait for the earlier message to be queued."
            ),
          else: deliver_composer_input(state, kind, resolved, submission)
    end
  end

  @spec recall_delivery(state(), :steering | :follow_up, Session.queue_target() | :current) ::
          {:ok, TurnRequest.recall_delivery()} | :stale
  defp recall_delivery(state, kind, :current) do
    if delivery_kind(state, kind) != :send_now and working?(state) do
      case MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state).queue_target do
        {_session, {_, _, _} = target} -> recall_delivery(state, kind, target)
        _other -> :stale
      end
    else
      {:ok, {:send, DraftWorkflow.front_owner(state)}}
    end
  end

  defp recall_delivery(state, kind, {_, _, _} = target) do
    if DraftWorkflow.queue_offer?(state, target),
      do: {:ok, {:queue, target, kind}},
      else: :stale
  end

  @spec deliver_history(
          state(),
          TurnRequest.recall_delivery(),
          MingaAgent.Session.TurnExecution.content()
        ) ::
          state()
  defp deliver_history(state, {:queue, target, _kind} = delivery, content) do
    if DraftWorkflow.queue_offer?(state, target),
      do: TurnRequest.recall(state, Conversations.session(state), delivery, content),
      else: stale_queue_notice(state)
  end

  defp deliver_history(state, {:send, _record} = delivery, content),
    do: TurnRequest.recall(state, Conversations.session(state), delivery, content)

  # A press made while the draft's own bookkeeping is busy (loading, or answering
  # an earlier queue) waits for it (#4260); every other refusal is reported.
  @spec hold_or_refuse(
          state(),
          :send_now | :steering | :follow_up,
          String.t() | [ReqLLM.Message.ContentPart.t()],
          String.t()
        ) :: state()
  defp hold_or_refuse(state, kind, resolved, message) do
    case DraftWorkflow.hold_while_busy(state, kind, resolved) do
      {:held, held} -> held
      :not_busy -> NoticeWorkflow.publish(state, message)
    end
  end

  @spec delivery_kind(state(), :steering | :follow_up) :: :send_now | :steering | :follow_up
  defp delivery_kind(%{frontend: %{composer_send_now?: true}} = state, kind) do
    if QuestionResponse.waiting?(state), do: kind, else: :send_now
  end

  defp delivery_kind(_state, kind), do: kind

  @doc """
  Delivers a send that waited in line, with the content from its key press.

  It goes only while the composer still starts with the pressed text and no send or queue in flight has taken that text. Sending removes only that text, so typing after it and the text of a press waiting behind it stay. Otherwise nothing is sent, the composer keeps everything, the presses behind it stop waiting and one line says why. A send whose conversation is no longer in front is not sent either.
  """
  @spec deliver_held_send(
          state(),
          String.t(),
          {:send_now | :steering | :follow_up, String.t() | [ReqLLM.Message.ContentPart.t()],
           DraftSave.press()}
        ) :: state()
  def deliver_held_send(state, owner, {_kind, _content, {_source, raw, _marker}} = press) do
    cond do
      not DraftWorkflow.active_owner?(state, owner) ->
        state
        |> DraftWorkflow.drop_held(owner)
        |> NoticeWorkflow.publish(
          "A message was not sent because its conversation is no longer in front. Its text is still in that composer."
        )

      DraftWorkflow.pressed_text_in_front?(state, raw) ->
        deliver_held_in_front(state, owner, press, DraftWorkflow.submission(state))

      true ->
        state
        |> DraftWorkflow.drop_held(owner)
        |> NoticeWorkflow.publish(
          "Not sent: the message changed after you pressed send. Press send again."
        )
    end
  end

  @spec deliver_held_in_front(
          state(),
          String.t(),
          {:send_now | :steering | :follow_up, String.t() | [ReqLLM.Message.ContentPart.t()],
           DraftSave.press()},
          term()
        ) :: state()
  defp deliver_held_in_front(state, owner, _press, {:error, message}),
    do: state |> DraftWorkflow.drop_held(owner) |> NoticeWorkflow.publish(message)

  defp deliver_held_in_front(state, owner, {kind, content, press}, submission) do
    state
    |> deliver_held_input(kind, content, submission, press)
    |> DraftWorkflow.release_next(owner)
  end

  @spec deliver_held_input(
          state(),
          :send_now | :steering | :follow_up,
          String.t() | [ReqLLM.Message.ContentPart.t()],
          :ordinary
          | {:remote, DraftSave.target()}
          | {:attached, DraftSave.target(), [MingaAgent.DraftAttachment.identity()]},
          DraftSave.press()
        ) :: state()
  defp deliver_held_input(state, :send_now, content, submission, {_source, raw, _marker} = press) do
    if QuestionResponse.waiting?(state),
      do: deliver_held_input(state, :steering, content, submission, press),
      else: deliver_unqueued_composer(state, :send_now, content, submission, raw)
  end

  defp deliver_held_input(state, kind, content, submission, press) do
    if MingaEditor.Agent.SessionFollowUp.first_task_open?(state, state.last_conversation) do
      deliver_first_task_composer(state, kind, content, submission, elem(press, 1))
    else
      case DraftWorkflow.queue(state, kind, content, :current, press) do
        {:saved, updated} -> updated
        :ordinary -> deliver_unqueued_composer(state, kind, content, submission, elem(press, 1))
      end
    end
  end

  @spec deliver_composer_input(
          state(),
          :steering | :follow_up,
          String.t() | [ReqLLM.Message.ContentPart.t()],
          :ordinary
          | {:remote, DraftSave.target()}
          | {:attached, DraftSave.target(), [MingaAgent.DraftAttachment.identity()]}
        ) :: state()

  defp deliver_composer_input(state, kind, content, submission) do
    cond do
      delivery_kind(state, kind) == :send_now ->
        deliver_unqueued_composer(state, :send_now, content, submission, :all)

      MingaEditor.Agent.SessionFollowUp.first_task_open?(state, state.last_conversation) ->
        deliver_first_task_composer(state, kind, content, submission, :all)

      true ->
        case DraftWorkflow.queue(state, kind, content) do
          {:saved, updated} -> updated
          :ordinary -> deliver_unqueued_composer(state, kind, content, submission, :all)
        end
    end
  end

  @spec deliver_first_task_composer(
          state(),
          :steering | :follow_up,
          MingaAgent.Session.TurnExecution.content(),
          term(),
          String.t() | :all
        ) :: state()
  defp deliver_first_task_composer(state, :follow_up, _content, _submission, _raw),
    do: NoticeWorkflow.publish(state, "Send the first task before queueing a follow-up.")

  defp deliver_first_task_composer(state, :steering, content, submission, raw),
    do: deliver_unqueued_composer(state, :steering, content, submission, raw)

  @spec deliver_unqueued_composer(
          state(),
          :send_now | :steering | :follow_up,
          String.t() | [ReqLLM.Message.ContentPart.t()],
          :ordinary
          | {:remote, DraftSave.target()}
          | {:attached, DraftSave.target(), [MingaAgent.DraftAttachment.identity()]},
          String.t() | :all
        ) :: state()
  defp deliver_unqueued_composer(
         %{
           workspace: %{
             agent_ui: %UIState{connection: %{target: %{session: session, session_id: record}}}
           }
         } = state,
         :send_now,
         content,
         :ordinary,
         raw
       )
       when node(session) == node(),
       do: TurnRequest.deliver(state, session, {:idle, record}, content, raw)

  defp deliver_unqueued_composer(state, :send_now, _content, :ordinary, _raw),
    do:
      NoticeWorkflow.publish(
        state,
        "This Agent daemon does not support exact Send. Use Enter or reconnect to an updated daemon."
      )

  defp deliver_unqueued_composer(
         %{
           workspace: %{
             agent_ui: %UIState{
               connection: %{persistent_drafts?: true, target: %{session: session}}
             }
           }
         } = state,
         :follow_up,
         _content,
         _submission,
         _raw
       )
       when node(session) == node() do
    NoticeWorkflow.publish(state, "That Agent turn is no longer active. Your draft was kept.")
  end

  defp deliver_unqueued_composer(
         %{
           workspace: %{
             agent_ui: %UIState{
               connection: %{
                 persistent_drafts?: true,
                 target: %{session: session, session_id: record}
               }
             }
           }
         } = state,
         _kind,
         content,
         :ordinary,
         raw
       )
       when node(session) == node() do
    if MingaEditor.State.Conversations.session(state) == session do
      TurnRequest.deliver(state, session, {:idle, record}, content, raw)
    else
      NoticeWorkflow.publish(state, "The Agent conversation changed. The draft was not sent.")
    end
  end

  defp deliver_unqueued_composer(state, _, content, {:remote, target}, _raw) do
    DraftWorkflow.submit_remote(state, target, [], content)
  end

  defp deliver_unqueued_composer(state, :steering, content, :ordinary, raw),
    do: deliver_prompt(state, content, raw)

  defp deliver_unqueued_composer(state, :follow_up, content, :ordinary, raw),
    do: deliver_follow_up(state, content, raw)

  defp deliver_unqueued_composer(state, _, content, {:attached, target, shown}, raw),
    do: deliver_attached_composer(state, target, shown, content, raw)

  @spec deliver_attached_composer(
          state(),
          DraftSave.target(),
          [MingaAgent.DraftAttachment.identity()],
          String.t() | [ReqLLM.Message.ContentPart.t()],
          String.t() | :all
        ) :: state()
  defp deliver_attached_composer(state, {session, _record} = target, shown, content, _raw)
       when node(session) != node(),
       do: DraftWorkflow.submit_remote(state, target, shown, content)

  defp deliver_attached_composer(state, {session, record}, shown, content, raw) do
    if MingaEditor.State.Conversations.session(state) == session do
      TurnRequest.deliver(state, session, {:attached, record, shown}, content, raw)
    else
      NoticeWorkflow.publish(state, "The Agent conversation changed. The draft was not sent.")
    end
  end

  @spec attached_submit_error(term()) :: String.t()
  defp attached_submit_error(:attachment_send_busy),
    do: "Wait for the active turn before sending attachments. The draft was kept."

  defp attached_submit_error(:draft_attachments_changed),
    do: "The saved attachments changed. Reopen the draft and review them before sending."

  defp attached_submit_error(:draft_attachments_too_large),
    do: "The attachments exceed this route's prompt limit. Remove context before sending."

  defp attached_submit_error(:attachment_route_unsupported),
    do: "The selected route cannot send these text attachments. Choose a text model."

  defp attached_submit_error(:provider_not_ready), do: provider_starting_status()
  defp attached_submit_error(:credentials_pending), do: credentials_pending_status()
  defp attached_submit_error(:credentials_not_configured), do: credentials_missing_status()

  defp attached_submit_error(_reason),
    do: "The attached prompt was not submitted. The draft was kept."

  @spec prompt_submit_status(state()) :: prompt_submit_status()
  defp prompt_submit_status(state) do
    case MingaEditor.State.Conversations.session(state) do
      session when is_pid(session) and node(session) != node() ->
        :ready

      session ->
        agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

        state.workspace.agent_ui
        |> prompt_readiness(session, agent.error)
        |> prompt_readiness_submit_status()
    end
  end

  @spec prompt_readiness(UIState.t(), pid() | nil, String.t() | nil) :: prompt_readiness()
  defp prompt_readiness(%UIState{panel: panel} = ui, session, error) do
    cond do
      model_configured?(panel.model_name) -> projected_prompt_readiness(ui, session, error)
      awaiting_session_model?(ui, session) -> :starting
      true -> :no_model
    end
  end

  # With no configured model the panel learns the model from the starting
  # session's first connection report (#3641); until then it is starting, not
  # unconfigured.
  @spec awaiting_session_model?(UIState.t(), pid() | nil) :: boolean()
  defp awaiting_session_model?(
         %UIState{connection: %ConnectionSnapshot{target: %{session: session}}},
         session
       ),
       do: false

  defp awaiting_session_model?(%UIState{chat_lifecycle: lifecycle}, _session),
    do: lifecycle == :starting

  @spec projected_prompt_readiness(UIState.t(), pid() | nil, String.t() | nil) ::
          prompt_readiness()
  defp projected_prompt_readiness(%UIState{chat_lifecycle: :unavailable}, _session, _error),
    do: :unavailable

  defp projected_prompt_readiness(
         %UIState{
           connection: %ConnectionSnapshot{target: %{session: session}} = connection,
           chat_lifecycle: lifecycle
         },
         session,
         error
       ),
       do: connection_prompt_readiness(connection, lifecycle, error)

  defp projected_prompt_readiness(%UIState{}, _session, _error), do: :starting

  @spec connection_prompt_readiness(
          ConnectionSnapshot.t(),
          UIState.chat_lifecycle(),
          String.t() | nil
        ) :: prompt_readiness()
  defp connection_prompt_readiness(%ConnectionSnapshot{provider_phase: :running}, _, _),
    do: :ready

  defp connection_prompt_readiness(%ConnectionSnapshot{credential_readiness: :checking}, _, _),
    do: :credentials_checking

  defp connection_prompt_readiness(
         %ConnectionSnapshot{credential_readiness: :unconfigured},
         _,
         _
       ),
       do: :credentials_missing

  defp connection_prompt_readiness(%ConnectionSnapshot{}, {:failed, failure}, _),
    do: {:start_failed, failure}

  defp connection_prompt_readiness(%ConnectionSnapshot{}, _, error)
       when is_binary(error) and error != "", do: {:startup_failed, error}

  defp connection_prompt_readiness(%ConnectionSnapshot{}, _, _), do: :starting

  # Why a draft with no Session behind it stays in the composer. A starting tab is told to wait, even
  # without a configured model, because the Session reports its model once it starts (#3641), as
  # `awaiting_session_model?/2` says. A failed start names its cause, and a tab with no start says the
  # session is unavailable or, without a model, how to configure one.
  @spec unbound_prompt_status(UIState.t()) :: String.t()
  defp unbound_prompt_status(%UIState{chat_lifecycle: :starting}), do: agent_starting_status()

  defp unbound_prompt_status(%UIState{panel: panel, chat_lifecycle: lifecycle}) do
    if model_configured?(panel.model_name),
      do: unbound_lifecycle_status(lifecycle),
      else: no_model_status()
  end

  @spec unbound_lifecycle_status(UIState.chat_lifecycle()) :: String.t()
  defp unbound_lifecycle_status({:failed, failure}), do: start_failed_status(failure)
  defp unbound_lifecycle_status(_lifecycle), do: session_unavailable_status()

  @spec model_configured?(String.t()) :: boolean()
  defp model_configured?(model) when model in ["", "unknown"], do: false
  defp model_configured?(model), do: model != AgentConfig.unconfigured_model()

  @spec prompt_readiness_submit_status(prompt_readiness()) :: prompt_submit_status()
  defp prompt_readiness_submit_status(:ready), do: :ready
  defp prompt_readiness_submit_status(:no_model), do: {:blocked, no_model_status()}

  defp prompt_readiness_submit_status(:credentials_missing),
    do: {:blocked, credentials_missing_status()}

  defp prompt_readiness_submit_status(:credentials_checking),
    do: {:blocked, credentials_pending_status()}

  defp prompt_readiness_submit_status(:starting), do: {:blocked, provider_starting_status()}

  defp prompt_readiness_submit_status(:unavailable), do: {:blocked, session_unavailable_status()}

  defp prompt_readiness_submit_status({:startup_failed, error}) do
    {:blocked, provider_startup_failed_status(error)}
  end

  defp prompt_readiness_submit_status({:start_failed, failure}),
    do: {:blocked, start_failed_status(failure)}

  @spec no_model_status() :: String.t()
  defp no_model_status do
    "No model configured. Your prompt was preserved. Run /auth, /login, or pick a configured model."
  end

  @spec credentials_missing_status() :: String.t()
  defp credentials_missing_status do
    "No provider credentials are configured for this model. Your prompt was preserved. Run /auth or /login to set one up."
  end

  @spec credentials_pending_status() :: String.t()
  defp credentials_pending_status,
    do: "Checking hosted provider credentials. Your prompt was preserved."

  @spec session_unavailable_status() :: String.t()
  defp session_unavailable_status, do: "Agent session unavailable. Your prompt was preserved."

  @spec start_failed_status(MingaEditor.Agent.StartFailure.t()) :: String.t()
  defp start_failed_status(failure), do: "#{failure.message} Your prompt was preserved."

  @spec agent_starting_status() :: String.t()
  defp agent_starting_status,
    do: "The Agent is still starting. Your prompt was preserved; send it again once it is ready."

  @spec provider_starting_status() :: String.t()
  defp provider_starting_status do
    "Agent provider still starting. Your prompt was preserved."
  end

  @spec provider_startup_failed_status(String.t()) :: String.t()
  defp provider_startup_failed_status(error) do
    message = provider_startup_failed_message(error)
    "#{message}. Your prompt was preserved."
  end

  @spec provider_startup_failed_message(String.t()) :: String.t()
  defp provider_startup_failed_message("Failed to start agent: " <> _rest = message),
    do: String.trim_trailing(message, ".")

  defp provider_startup_failed_message(error),
    do: "Failed to start agent: #{String.trim_trailing(error, ".")}"

  # Plain text needs nothing resolved. Text that names files must be read, which
  # can block, so a worker does it (`:read_files`) instead of the Editor (#4260).
  @spec resolve_prompt_for_session(state(), String.t(), String.t()) ::
          {:refused, String.t()}
          | {:ok, String.t()}
          | :read_files
  defp resolve_prompt_for_session(state, text, _model) do
    case image_refusal(state.workspace.agent_ui, text) do
      nil -> resolve_mentions_for_session(state, text)
      message -> {:refused, message}
    end
  end

  @spec resolve_mentions_for_session(state(), String.t()) :: {:ok, String.t()} | :read_files
  defp resolve_mentions_for_session(state, text) do
    cond do
      remote_session?(state) -> {:ok, text}
      has_sendable_mentions?(state.workspace.agent_ui, text) -> :read_files
      true -> {:ok, text}
    end
  end

  @spec has_sendable_mentions?(UIState.t(), String.t()) :: boolean()
  defp has_sendable_mentions?(%UIState{panel: %Panel{history_preview: preview}}, text)
       when is_pid(preview),
       do: FileMention.extract_mentions(text) != []

  defp has_sendable_mentions?(%UIState{panel: panel}, text) do
    if is_pid(panel.prompt_buffer) do
      raw = PromptBuffer.input_text(panel)
      {_expanded, mentions} = PromptBuffer.expand_with_mentions(panel, raw)
      mentions != []
    else
      FileMention.extract_mentions(text) != []
    end
  end

  # The model check runs at send, not at attach, so images can be attached first
  # and a model that takes them chosen afterwards. The draft stays as it is.
  @spec image_refusal(UIState.t(), String.t()) :: String.t() | nil
  defp image_refusal(%UIState{panel: panel} = ui, text) do
    case length(MingaAgent.DraftImages.live_ids(panel.draft_images, text)) do
      0 ->
        nil

      count ->
        if images_accepted?(ui),
          do: nil,
          else:
            "Not sent: this model doesn't accept images (#{count} attached) · SPC a m to change model"
    end
  end

  @spec images_accepted?(UIState.t()) :: boolean()
  defp images_accepted?(%UIState{connection: %ConnectionSnapshot{} = connection}),
    do: ConnectionSnapshot.images?(connection)

  defp images_accepted?(%UIState{}), do: false

  @spec refuse_images(state(), String.t()) :: state()
  defp refuse_images(state, message) do
    Minga.Log.message(:warning, :agent, message)
    NoticeWorkflow.publish(state, message)
  end

  @spec remote_session?(state()) :: boolean()
  defp remote_session?(state) do
    case MingaEditor.State.Conversations.session(state) do
      pid when is_pid(pid) -> node(pid) != node()
      _ -> false
    end
  end

  @spec remote_session_disconnected?(state()) :: boolean()
  defp remote_session_disconnected?(state) do
    case MingaEditor.State.Conversations.session(state) do
      pid when is_pid(pid) and node(pid) != node() -> remote_node_disconnected?(node(pid))
      _ -> false
    end
  end

  @spec remote_node_disconnected?(node()) :: boolean()
  defp remote_node_disconnected?(remote_node) do
    case Minga.Distribution.ConnectionManager.server_name_for_node(remote_node) do
      {:ok, server_name} -> not Minga.Distribution.ConnectionManager.connected?(server_name)
      {:error, :not_found} -> true
    end
  end

  @spec deliver_follow_up(
          state(),
          String.t() | [ReqLLM.Message.ContentPart.t()],
          String.t() | :all
        ) :: state()
  defp deliver_follow_up(state, resolved, raw),
    do:
      TurnRequest.deliver(
        state,
        MingaEditor.State.Conversations.session(state),
        :follow_up,
        resolved,
        raw
      )

  @spec project_root() :: String.t() | nil
  defp project_root, do: Minga.Project.resolve_root()

  @doc "Clears the chat display without affecting conversation history."
  @spec clear_chat_display(state()) :: state()
  def clear_chat_display(state) do
    msg_count = TranscriptProjection.source_count(state.workspace.agent_ui.panel.transcript)

    state = update_agent_ui(state, &UIState.clear_display(&1, msg_count))

    if MingaEditor.State.Conversations.session(state) do
      Session.add_system_message(
        MingaEditor.State.Conversations.session(state),
        "Display cleared"
      )
    end

    state
  end

  @doc """
  Stops the turn Minga is working on (`SPC a s`, `⌘.`).

  The queue is kept: queued messages stay in `*minga-queue*` and are sent after the next turn. The composer keeps its draft, and the Session reports the status `:stopped`, which the modeline speaks as "Minga stopped".
  """
  @spec abort_agent(state()) :: state()
  def abort_agent(state), do: guard_read_only_peek(state, &do_abort_agent/1)

  @spec do_abort_agent(state()) :: state()
  defp do_abort_agent(state) do
    case turn_to_stop(state) do
      {session, target} ->
        if TurnRequest.stopping?(state, session, target),
          do: state,
          else: TurnRequest.stop(state, session, target)

      :several ->
        NoticeWorkflow.publish(state, several_working_status())

      nil ->
        state
    end
  end

  # Stop works from any buffer, so it does not need a conversation in front. It stops one
  # turn: the turn of the conversation in front; with none in front, the turn of the
  # conversation shown last, or the only turn there is. Every followed session reports its
  # own turn (`Tasks.stoppable/1`), so a turn in a background workspace is known too.
  @spec turn_to_stop(state()) :: {pid(), {String.t(), String.t()}} | :several | nil
  defp turn_to_stop(state) do
    stoppable = Tasks.stoppable(state.agent_connection.tasks)
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

    case Conversations.focused_id(state) do
      nil ->
        background_turn_to_stop(stoppable, AgentState.session(agent))

      id ->
        case Conversations.fetch(state, id) do
          {:ok, %Conversation{session: session}} when is_pid(session) ->
            List.keyfind(stoppable, session, 0) || displayed_stop_target(agent, session)

          _unattached ->
            nil
        end
    end
  end

  @spec displayed_stop_target(AgentState.t(), pid()) :: {pid(), Session.stop_target()} | nil
  defp displayed_stop_target(%AgentState{stop_target: {session, _request} = target}, session),
    do: target

  defp displayed_stop_target(%AgentState{}, _session), do: nil

  # `shown_last` is the conversation the modeline of a file speaks for (`MingaEditor.Agent.WorkspaceStatus`).
  @spec background_turn_to_stop([{pid(), {String.t(), String.t()}}], pid() | nil) ::
          {pid(), {String.t(), String.t()}} | :several | nil
  defp background_turn_to_stop([], _shown_last), do: nil
  defp background_turn_to_stop([only], _shown_last), do: only
  defp background_turn_to_stop(_stoppable, nil), do: :several

  defp background_turn_to_stop(stoppable, shown_last),
    do: List.keyfind(stoppable, shown_last, 0) || :several

  @spec several_working_status() :: String.t()
  defp several_working_status,
    do: "Several conversations are working. Bring the one to stop to the front, then stop it."

  @doc "Stops the turn shown on an attached Agent surface, never its replacement."
  @spec stop_displayed_turn(state(), {String.t(), String.t()}) :: state()
  def stop_displayed_turn(state, target),
    do: guard_read_only_peek(state, &do_stop_displayed_turn(&1, target))

  @spec do_stop_displayed_turn(state(), {String.t(), String.t()}) :: state()
  defp do_stop_displayed_turn(state, target) do
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

    with {session, ^target} <- agent.stop_target,
         ^session <- MingaEditor.State.Conversations.session(state) do
      if TurnRequest.stopping?(state, session, target),
        do: state,
        else: TurnRequest.stop(state, session, target)
    else
      _ -> NoticeWorkflow.publish(state, "That Agent turn is no longer active.")
    end
  end

  @doc "Retries the current agent provider after a startup or crash error."
  @spec restart_agent_provider(state()) :: state()
  def restart_agent_provider(state),
    do: guard_read_only_peek(state, &maybe_restart_agent_provider/1)

  @spec maybe_restart_agent_provider(state()) :: state()
  defp maybe_restart_agent_provider(state) do
    case MingaEditor.State.Conversations.session(state) do
      nil ->
        NoticeWorkflow.publish(state, "No agent session to restart")

      session ->
        if ProjectMove.moving_session?(state, session) do
          NoticeWorkflow.publish(
            state,
            "Wait for the project move to finish before restarting the agent provider."
          )
        else
          do_restart_agent_provider(state, session)
        end
    end
  end

  @spec do_restart_agent_provider(state(), pid()) :: state()
  defp do_restart_agent_provider(state, session) when node(session) != node() do
    MingaEditor.Remote.Operation.session(
      state,
      session,
      __MODULE__,
      session,
      fn ->
        Session.restart_provider(session)
      end,
      key: {:restart, session}
    )
  end

  defp do_restart_agent_provider(state, session) do
    restart_result(state, Session.restart_provider(session))
  catch
    :exit, _ -> NoticeWorkflow.publish(state, "Agent restart failed")
  end

  @spec remote_result(state(), pid(), term()) :: state()
  def remote_result(state, session, result) do
    if MingaEditor.State.Conversations.session(state) == session,
      do: restart_result(state, result),
      else: state
  end

  defp restart_result(state, result) do
    case result do
      :ok ->
        NoticeWorkflow.publish(
          state,
          "Agent provider restarted"
        )

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Agent restart failed: #{inspect(reason)}"
        )
    end
  end

  @doc """
  Pulls all queued messages back into the prompt input without aborting the agent.

  Useful when you want to re-read or edit your queued messages. Does not stop streaming.
  """
  @spec dequeue_to_editor(state()) :: state()
  def dequeue_to_editor(state), do: guard_read_only_peek(state, &do_dequeue_to_editor/1)

  @spec do_dequeue_to_editor(state()) :: state()
  defp do_dequeue_to_editor(state) do
    case MingaEditor.State.Conversations.session(state) do
      nil ->
        state

      session ->
        case DraftWorkflow.recall(state, session) do
          {:saved, updated} -> updated
          :volatile -> DraftWorkflow.recall_volatile(state, session, announce?: true)
        end
    end
  end

  @doc """
  The composer's Enter, as in Claude Code: while Minga works the draft queues for after the current turn, and on an empty composer Enter sends the first queued message now; otherwise it is sent the way `submit_prompt/1` sends it, which also continues a stopped turn and runs a failed start's remedy.
  """
  @spec scope_send_or_queue(state()) :: state()
  def scope_send_or_queue(state) do
    guard_read_only_peek(state, fn state ->
      if working?(state),
        do: queue_or_send_queued(state),
        else: submit_prompt(state)
    end)
  end

  # While Minga works, ↩ queues the draft; a second ↩, on the emptied composer, sends the first queued message now.
  @spec queue_or_send_queued(state()) :: state()
  defp queue_or_send_queued(state) do
    with "" <- String.trim(pressed_text(state)),
         {:ok, state} <- MingaEditor.Agent.QueueWorkflow.send_first_now(state) do
      state
    else
      _draft_or_nothing_waiting -> scope_queue_follow_up(state)
    end
  end

  @doc "Queues the current input as a follow-up; submits normally when agent is idle."
  @spec scope_queue_follow_up(state()) :: state()
  def scope_queue_follow_up(state), do: guard_read_only_peek(state, &do_scope_queue_follow_up/1)

  @spec do_scope_queue_follow_up(state()) :: state()
  defp do_scope_queue_follow_up(state) do
    text = pressed_text(state)

    cond do
      String.trim(text) == "" ->
        state

      MingaEditor.State.Conversations.session(state) == nil ->
        NoticeWorkflow.publish(state, unbound_prompt_status(state.workspace.agent_ui))

      working?(state) ->
        case {SlashCommand.indented_credential_command?(text), SlashCommand.slash_command?(text)} do
          {true, _} ->
            reject_indented_credential_command(state)

          {false, true} ->
            submit_slash_command(state, text)

          {false, false} ->
            send_follow_up_to_llm(state, text)
        end

      true ->
        # Agent is idle: queueing sends the message now.
        submit_prompt(state)
    end
  end

  # A turn that is thinking or running a tool takes queued input after it; any other status sends.
  # An offer to continue a stopped turn outranks a working status (`AgentState.composer_working?/1`).
  @spec working?(state()) :: boolean()
  defp working?(state),
    do:
      AgentState.composer_working?(
        MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
      )

  @doc "Dequeues all pending messages back into the prompt input without aborting."
  @spec scope_dequeue(state()) :: state()
  def scope_dequeue(state), do: dequeue_to_editor(state)

  @doc """
  Context-sensitive Ctrl-C handler.

  Always leaves Insert mode, as Escape does (vim convention). While this conversation has a turn to stop it also stops the turn, as `SPC a s` does, and keeps the queue: that includes a turn that waits for an approval, a turn in plan mode and a turn that reported an error and is still running. With no turn to stop, after a provider error it restarts the provider.
  """
  @spec scope_ctrl_c(state()) :: state()
  def scope_ctrl_c(state) do
    state
    |> interrupt_for_ctrl_c(MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state))
    |> input_to_normal()
  end

  # Stop acts on the stop target, so the composer's `⌃C stop` hint and this
  # command agree on when there is something to stop.
  @spec interrupt_for_ctrl_c(state(), MingaEditor.State.Agent.t()) :: state()
  defp interrupt_for_ctrl_c(state, %{stop_target: {_session, _target}}), do: abort_agent(state)

  defp interrupt_for_ctrl_c(state, %{runtime: %{status: :error}}),
    do: restart_agent_provider(state)

  defp interrupt_for_ctrl_c(state, _agent), do: state

  @doc "Opens a conversation for an editor launched with the Agent layout."
  @spec ensure_agent_session(state()) :: state()
  def ensure_agent_session(%EditorState{last_conversation: nil} = state),
    do: AgentSession.start_conversation(state, [])

  def ensure_agent_session(state), do: state

  @doc "Starts a new empty conversation without submitting a prompt, with its composer focused for typing."
  @spec new_agent_session(state()) :: state()
  def new_agent_session(state) do
    if MingaEditor.Input.EmptyState.showing_home?(state) do
      case MingaEditor.Commands.Launchpad.new_chat_start_opts(state) do
        {:ok, start_opts} -> do_new_agent_session(state, start_opts)
        {:error, reason} -> NoticeWorkflow.publish(state, reason)
      end
    else
      do_new_agent_session(state, [])
    end
  end

  @spec do_new_agent_session(state(), keyword()) :: state()
  defp do_new_agent_session(state, start_opts) do
    started =
      state
      |> AgentSession.start_conversation(start_opts)
      |> MingaEditor.Handlers.Notifications.dismiss_conversation_read_only()

    if is_binary(Conversations.focused_id(started)), do: scope_focus_input(started), else: started
  end

  @doc "Starts a new empty conversation that fills the editor area, hiding any splits until focus leaves it."
  @spec new_full_agent_session(state()) :: state()
  def new_full_agent_session(state) do
    started = new_agent_session(state)

    case Conversations.focused_id(started) do
      nil -> started
      id -> ConversationWorkflow.fill_editor(started, id)
    end
  end

  @doc "Shows the next conversation in the order they were opened."
  @spec next_conversation(state()) :: state()
  def next_conversation(state), do: cycle_conversation(state, 1)

  @doc "Shows the previous conversation in the order they were opened."
  @spec previous_conversation(state()) :: state()
  def previous_conversation(state), do: cycle_conversation(state, -1)

  # With no conversation on screen, either direction brings back the one last used.
  @spec cycle_conversation(state(), 1 | -1) :: state()
  defp cycle_conversation(%{last_conversation: nil} = state, _step),
    do: NoticeWorkflow.publish(state, "No agents yet")

  defp cycle_conversation(%{last_conversation: last} = state, step) do
    target =
      case Windows.find_conversation(state.workspace.windows, last) do
        nil -> last
        _shown -> Conversations.neighbor(state, last, step)
      end

    opened = open_session(state, target)
    if Conversations.focused_id(opened) == target, do: scope_focus_input(opened), else: opened
  end

  @doc "Stops the current agent session process."
  @spec stop_current_session(state()) :: state()
  def stop_current_session(state),
    do: guard_read_only_peek(state, &AgentSession.stop_current_session/1)

  @doc "Clears all saved agent sessions from disk."
  @spec clear_session_history(state()) :: state()
  def clear_session_history(state) do
    count = Enum.count(SessionStore.list())
    SessionStore.clear_all()

    msg =
      case count do
        0 -> "No saved agent sessions"
        1 -> "Cleared 1 agent session"
        n -> "Cleared #{n} agent sessions"
      end

    NoticeWorkflow.publish(state, msg)
  end

  @doc "Scrolls the chat panel up by half the panel height."
  @spec scroll_chat_up(state()) :: state()
  def scroll_chat_up(state) do
    amount = div(panel_height(state), 2)
    state = update_agent_ui(state, &UIState.scroll_up(&1, amount))
    scroll_agent_chat_window(state, -amount)
  end

  @doc "Scrolls the chat panel down by half the panel height."
  @spec scroll_chat_down(state()) :: state()
  def scroll_chat_down(state) do
    amount = div(panel_height(state), 2)
    state = update_agent_ui(state, &UIState.scroll_down(&1, amount))
    scroll_agent_chat_window(state, amount)
  end

  @doc "Handles a character input in the agent prompt."
  @spec input_char(state(), String.t()) :: state()
  def input_char(state, char) do
    update_agent_ui(state, &PromptBuffer.insert_char(&1, char))
  end

  @doc "Inserts pasted text into the agent prompt. A paste of image file paths attaches the images as markers; a multi-line paste collapses into a compact indicator."
  @spec input_paste(state(), String.t()) :: state()
  def input_paste(state, text) do
    case MingaEditor.Agent.ImageAttach.paste(state, text) do
      {:ok, state} ->
        AgentSubStates.refresh_mention_statuses(state)

      :not_images ->
        state
        |> update_agent_ui(&PromptBuffer.insert_paste(&1, text))
        |> AgentSubStates.refresh_mention_statuses()
    end
  end

  @doc "Toggles expand/collapse on the paste block at the cursor."
  @spec toggle_paste_expand(state()) :: state()
  def toggle_paste_expand(state) do
    update_agent_ui(state, &PromptBuffer.toggle_paste_expand/1)
  end

  @doc "Deletes the last character from the agent prompt."
  @spec input_backspace(state()) :: state()
  def input_backspace(state) do
    was_completing? = state.workspace.agent_ui.panel.mention_completion != nil
    state = update_agent_ui(state, &PromptBuffer.delete_char/1)

    if was_completing? do
      state
    else
      AgentSubStates.refresh_composer_completion(state, nil)
    end
  end

  @doc "Cycles the thinking level (off → low → medium → high)."
  @spec cycle_thinking_level(state()) :: state()
  def cycle_thinking_level(state),
    do: guard_read_only_peek(state, &do_cycle_thinking_level/1)

  @spec do_cycle_thinking_level(state()) :: state()
  defp do_cycle_thinking_level(state) do
    case MingaEditor.State.Conversations.session(state) do
      nil ->
        NoticeWorkflow.publish(state, "No agent session")

      session ->
        Session.request_cycle_thinking_level(session, self())
        state
    end
  end

  @doc "Sets the thinking level to off."
  @spec set_thinking_off(state()) :: state()
  def set_thinking_off(state), do: set_thinking_level(state, "off")

  @doc "Sets the thinking level to low."
  @spec set_thinking_low(state()) :: state()
  def set_thinking_low(state), do: set_thinking_level(state, "low")

  @doc "Sets the thinking level to medium."
  @spec set_thinking_medium(state()) :: state()
  def set_thinking_medium(state), do: set_thinking_level(state, "medium")

  @doc "Sets the thinking level to high."
  @spec set_thinking_high(state()) :: state()
  def set_thinking_high(state), do: set_thinking_level(state, "high")

  @doc "Sets the thinking level to the model's default."
  @spec set_thinking_default(state()) :: state()
  def set_thinking_default(state), do: set_thinking_level(state, "default")

  @doc "Sets the thinking level to none."
  @spec set_thinking_none(state()) :: state()
  def set_thinking_none(state), do: set_thinking_level(state, "none")

  @doc "Sets the thinking level to minimal."
  @spec set_thinking_minimal(state()) :: state()
  def set_thinking_minimal(state), do: set_thinking_level(state, "minimal")

  @doc "Sets the thinking level to extra high."
  @spec set_thinking_xhigh(state()) :: state()
  def set_thinking_xhigh(state), do: set_thinking_level(state, "xhigh")

  @doc "Sets the thinking level to max."
  @spec set_thinking_max(state()) :: state()
  def set_thinking_max(state), do: set_thinking_level(state, "max")

  @doc "Sets the thinking level to the given provider-supported value."
  @spec set_thinking_level(state(), String.t()) :: state()
  def set_thinking_level(state, level) when is_binary(level),
    do: guard_read_only_peek(state, &do_set_thinking_level(&1, level))

  @spec do_set_thinking_level(state(), String.t()) :: state()
  defp do_set_thinking_level(state, level) do
    case MingaEditor.State.Conversations.session(state) do
      nil ->
        NoticeWorkflow.publish(state, "No agent session")

      session ->
        Session.request_set_thinking_level(session, level, self())
        state
    end
  end

  @doc "Applies an asynchronous thinking-level result returned by the active Session."
  @spec apply_thinking_level_result(state(), pid(), term()) :: state()
  def apply_thinking_level_result(state, session, {:set, level, :ok}),
    do: apply_thinking_level(state, session, level)

  def apply_thinking_level_result(state, _session, {:set, level, :queued}),
    do: queued_thinking_level(state, level)

  def apply_thinking_level_result(state, _session, {:set, _level, {:error, reason}}),
    do: NoticeWorkflow.publish(state, "Error: #{inspect(reason)}")

  def apply_thinking_level_result(state, session, {:cycle, {:ok, %{"level" => level}}})
      when is_binary(level),
      do: apply_thinking_level(state, session, level)

  def apply_thinking_level_result(state, _session, {:cycle, {:queued, %{"level" => level}}})
      when is_binary(level),
      do: queued_thinking_level(state, level)

  def apply_thinking_level_result(state, _session, {:cycle, {:ok, nil}}),
    do: NoticeWorkflow.publish(state, "Model does not support thinking levels")

  def apply_thinking_level_result(state, _session, {:cycle, {:error, reason}}),
    do: NoticeWorkflow.publish(state, "Error: #{inspect(reason)}")

  def apply_thinking_level_result(state, _session, _other), do: state

  @doc "Opens a picker for selecting the agent thinking level."
  @spec pick_thinking_level(state()) :: state()
  def pick_thinking_level(state) do
    if MingaEditor.State.Conversations.session(state) == nil do
      NoticeWorkflow.publish(state, "No agent session")
    else
      current_level = state.workspace.agent_ui.panel.thinking_level

      PickerUI.open(state, MingaEditor.UI.Picker.ThinkingLevelSource, %{
        current_level: current_level
      })
    end
  end

  @spec apply_thinking_level(state(), pid(), String.t()) :: state()
  defp apply_thinking_level(state, session, level) do
    state = update_agent_ui(state, &UIState.set_thinking_level(&1, level))
    MingaEditor.Agent.SlashCommand.deliver_system_message(state, session, "Thinking: #{level}")
    NoticeWorkflow.publish(state, "Thinking: #{level}")
  end

  @doc """
  Tells the user a level picked during a turn waits for the next model request. The header keeps the level in use, and the session's transcript note and connection say what comes next.
  """
  @spec queued_thinking_level(state(), String.t()) :: state()
  def queued_thinking_level(state, level),
    do: NoticeWorkflow.publish(state, "Thinking: #{level} at the next model request")

  @doc "Sets an exact agent model route without resetting conversation context."
  @spec set_model(state(), String.t() | ModelSelection.t()) :: state()
  def set_model(state, model_or_selection) do
    MingaEditor.Agent.ConnectionAction.schedule_current(state, {:model, model_or_selection})
  end

  # ── Scope commands (keymap scope dispatch) ──────────────────────────────────
  #
  # These commands are bound in Keymap.Scope.Agent and dispatched through the
  # scope resolution system. Focus-aware commands check state.workspace.agent_ui.focus to
  # route to the correct panel (chat vs file viewer).

  # ── Fold / Collapse ────────────────────────────────────────────────────────

  @doc "Toggles all collapsible agent blocks."
  @spec scope_toggle_all_collapse(state()) :: state()
  def scope_toggle_all_collapse(state) do
    if session = MingaEditor.State.Conversations.session(state) do
      Session.request_toggle_all_tool_collapses(session)
    end

    state
  end

  # ── Copy ───────────────────────────────────────────────────────────────────

  @doc "Copies the focused code block (or the code block at scroll when no item is focused) to the clipboard."
  @spec scope_copy_code_block(state()) :: state()
  def scope_copy_code_block(state) do
    case state.workspace.agent_ui.panel.focused_transcript_item do
      nil ->
        copy_code_block_at_scroll(state)

      {entry_id, block_index} ->
        case focused_code_block(state.workspace.agent_ui.panel, entry_id, block_index) do
          {:ok, _msg, _text, block, _idx} -> copy_to_clipboard(state, block.content, "code block")
          :none -> state
        end
    end
  end

  @doc "Copies the exact code block identified by transcript `epoch`, `entry_id`, and 0-based `block_index`."
  @spec copy_code_block_at(state(), non_neg_integer(), pos_integer(), non_neg_integer()) ::
          state()
  def copy_code_block_at(state, epoch, entry_id, block_index)
      when is_integer(epoch) and epoch >= 0 and is_integer(entry_id) and entry_id > 0 and
             is_integer(block_index) and block_index >= 0 do
    with {:ok, panel} <- displayed_or_active_panel(state),
         ^epoch <- TranscriptProjection.presentation_epoch(panel.transcript),
         {:ok, _msg, _text, block, _idx} <- focused_code_block(panel, entry_id, block_index) do
      copy_to_clipboard(state, block.content, "code block")
    else
      _stale -> state
    end
  end

  @spec copy_code_block_at_scroll(state()) :: state()
  defp copy_code_block_at_scroll(state) do
    case scroll_context(state) do
      nil ->
        state

      {_id, msg, offset, line_type} ->
        text = Message.text(msg)

        if line_type == :code do
          blocks = Markdown.extract_rendered_code_blocks(text)
          content = code_block_for_scroll(msg, offset, blocks)
          copy_to_clipboard(state, content, "code block")
        else
          copy_to_clipboard(state, text, "message")
        end
    end
  end

  @doc "Copies the focused message (or the message at scroll when no item is focused) to the clipboard."
  @spec scope_copy_message(state()) :: state()
  def scope_copy_message(state) do
    case state.workspace.agent_ui.panel.focused_transcript_item do
      nil ->
        case scroll_context(state) do
          nil -> state
          {_id, msg, _offset, _type} -> copy_to_clipboard(state, Message.text(msg), "message")
        end

      {entry_id, _block_index} ->
        case TranscriptNav.resolve_entry(state.workspace.agent_ui.panel.transcript, entry_id) do
          {^entry_id, msg} -> copy_to_clipboard(state, Message.text(msg), "message")
          nil -> state
        end
    end
  end

  @doc "Copies the exact transcript message identified by transcript `epoch` and `entry_id`."
  @spec copy_message_at(state(), non_neg_integer(), pos_integer()) :: state()
  def copy_message_at(state, epoch, entry_id)
      when is_integer(epoch) and epoch >= 0 and is_integer(entry_id) and entry_id > 0 do
    with {:ok, panel} <- displayed_or_active_panel(state),
         ^epoch <- TranscriptProjection.presentation_epoch(panel.transcript),
         {^entry_id, msg} <- TranscriptNav.resolve_entry(panel.transcript, entry_id) do
      copy_to_clipboard(state, Message.text(msg), "message")
    else
      _stale -> state
    end
  end

  # ── Open code block ────────────────────────────────────────────────────────

  @doc "Opens the focused code block (or the code block at scroll when no item is focused) in an editor buffer."
  @spec scope_open_code_block(state()) :: state()
  def scope_open_code_block(state) do
    case state.workspace.agent_ui.panel.focused_transcript_item do
      nil ->
        open_code_block_at_scroll(state)

      {entry_id, block_index} ->
        case focused_code_block(state.workspace.agent_ui.panel, entry_id, block_index) do
          {:ok, _msg, _text, block, _idx} ->
            AgentSession.open_code_block(state, block.language, block.content)

          :none ->
            state
        end
    end
  end

  @spec open_code_block_at_scroll(state()) :: state()
  defp open_code_block_at_scroll(state) do
    case scroll_context(state) do
      nil ->
        state

      {_id, msg, offset, :code} ->
        text = Message.text(msg)
        blocks = Markdown.extract_rendered_code_blocks(text)
        block = Enum.at(blocks, code_block_index_for_scroll(msg, offset, blocks))

        if block,
          do: AgentSession.open_code_block(state, block.language, block.content),
          else: state

      {_id, _msg, _offset, _other_type} ->
        state
    end
  end

  @doc "Chooses one verified source link in the conversation transcript."
  @spec scope_open_transcript_source(state()) :: state()
  def scope_open_transcript_source(state),
    do: MingaEditor.UI.Picker.AgentTranscriptSource.open(state)

  @doc "Opens retained output for the focused step or activity rail, or picks from retained outputs in the focused rail or transcript."
  @spec scope_open_retained_output(state()) :: state()
  def scope_open_retained_output(state) do
    case focused_transcript_target(state) do
      {entry_id, _block_index} = target when is_integer(entry_id) and entry_id > 0 ->
        if AgentRetainedOutputListSource.rail_target?(state, target) do
          AgentRetainedOutputListSource.open_for_focus(state, entry_id)
        else
          open_step_or_focus_retained_output(state, entry_id)
        end

      nil ->
        AgentRetainedOutputListSource.open(state)
    end
  end

  @spec open_step_or_focus_retained_output(state(), pos_integer()) :: state()
  defp open_step_or_focus_retained_output(state, entry_id) do
    case AgentRetainedOutputListSource.target_for_message(state, entry_id) do
      %RetainedOutputTarget{} = target ->
        RetainedOutputTarget.open(state, target)

      nil ->
        AgentRetainedOutputListSource.open_for_focus(state, entry_id)
    end
  end

  @spec focused_transcript_target(state()) :: {pos_integer(), integer()} | nil
  defp focused_transcript_target(state) do
    case state.workspace.agent_ui.panel.focused_transcript_item do
      {entry_id, block_index}
      when is_integer(entry_id) and entry_id > 0 and is_integer(block_index) ->
        {entry_id, block_index}

      _other ->
        nil
    end
  end

  # ── Apply code block ───────────────────────────────────────────────────────

  @doc "Compares the focused code block (or the code block at scroll) with an existing file or creates an absent target."
  @spec scope_apply_code_block(state()) :: state()
  def scope_apply_code_block(state) do
    with id when is_binary(id) <- Conversations.focused_id(state),
         {:ok, %Conversation{ui: %{panel: panel}} = conversation} <-
           Conversations.fetch(state, id) do
      apply_code_block_for_panel(state, panel, conversation)
    else
      _unavailable -> state
    end
  end

  @doc "Compares the exact code block identified by transcript `epoch`, `entry_id`, and 0-based `block_index` with its target file, or creates an absent target."
  @spec apply_code_block_at(state(), non_neg_integer(), pos_integer(), non_neg_integer()) ::
          state()
  def apply_code_block_at(state, epoch, entry_id, block_index)
      when is_integer(epoch) and epoch >= 0 and is_integer(entry_id) and entry_id > 0 and
             is_integer(block_index) and block_index >= 0 do
    with id when is_binary(id) <- displayed_conversation_id(state),
         {:ok, %Conversation{ui: %{panel: panel}} = conversation} <-
           Conversations.fetch(state, id),
         ^epoch <- TranscriptProjection.presentation_epoch(panel.transcript),
         {:ok, _msg, text, block, idx} <- focused_code_block(panel, entry_id, block_index) do
      apply_code_block(state, text, block, idx, conversation)
    else
      _stale -> state
    end
  end

  @spec displayed_conversation_id(state()) :: Conversation.id() | nil
  defp displayed_conversation_id(state) do
    Conversations.focused_id(state) ||
      Enum.find_value(state.workspace.windows.map, fn
        {_id, %MingaEditor.Window{content: {:agent_chat, id}}} when is_binary(id) -> id
        _other -> nil
      end)
  end

  @spec displayed_or_active_panel(state()) :: {:ok, Panel.t()} | :error
  defp displayed_or_active_panel(state) do
    case displayed_conversation_id(state) do
      id when is_binary(id) ->
        case Conversations.fetch(state, id) do
          {:ok, %{ui: %{panel: panel}}} -> {:ok, panel}
          :error -> :error
        end

      nil ->
        {:ok, state.workspace.agent_ui.panel}
    end
  end

  @spec apply_code_block_for_panel(state(), Panel.t(), Conversation.t()) :: state()
  defp apply_code_block_for_panel(
         state,
         %Panel{focused_transcript_item: nil} = panel,
         conversation
       ),
       do: apply_selected_code_block(state, scroll_context(panel), conversation)

  defp apply_code_block_for_panel(
         state,
         %Panel{focused_transcript_item: {entry_id, block_index}} = panel,
         conversation
       ) do
    case focused_code_block(panel, entry_id, block_index) do
      {:ok, _msg, text, block, idx} -> apply_code_block(state, text, block, idx, conversation)
      :none -> state
    end
  end

  @spec focused_code_block(Panel.t(), pos_integer(), integer()) ::
          {:ok, term(), String.t(), Markdown.code_block(), non_neg_integer()} | :none
  defp focused_code_block(panel, entry_id, block_index) do
    case TranscriptNav.resolve_entry(panel.transcript, entry_id) do
      {^entry_id, {:assistant, text} = msg} when is_binary(text) ->
        blocks = Markdown.extract_rendered_code_blocks(text)
        idx = if block_index >= 0, do: block_index, else: 0

        case Enum.at(blocks, idx) do
          nil -> :none
          block -> {:ok, msg, text, block, idx}
        end

      _other ->
        :none
    end
  end

  @spec apply_selected_code_block(
          state(),
          TranscriptProjection.Index.position() | nil,
          Conversation.t()
        ) :: state()
  defp apply_selected_code_block(state, position, conversation) do
    case position do
      nil ->
        state

      {_id, msg, offset, :code} ->
        text = Message.text(msg)
        blocks = Markdown.extract_rendered_code_blocks(text)
        block_index = code_block_index_for_scroll(msg, offset, blocks)
        block = Enum.at(blocks, block_index)

        if block do
          apply_code_block(state, text, block, block_index, conversation)
        else
          state
        end

      {_id, _msg, _offset, _other_type} ->
        state
    end
  end

  @spec apply_code_block(
          state(),
          String.t(),
          Markdown.code_block(),
          non_neg_integer(),
          Conversation.t()
        ) :: state()
  defp apply_code_block(state, message_text, block, block_index, conversation) do
    case apply_read_only_notice(state, conversation) do
      {:read_only, message} ->
        NoticeWorkflow.publish(state, message)

      :writable ->
        do_apply_code_block(state, message_text, block, block_index, conversation)
    end
  end

  @spec apply_read_only_notice(state(), Conversation.t()) ::
          {:read_only, String.t()} | :writable
  defp apply_read_only_notice(_state, %Conversation{read_only_peek: project})
       when is_binary(project),
       do: {:read_only, "Cannot apply code blocks in a read-only preview."}

  defp apply_read_only_notice(state, %Conversation{id: id}),
    do: MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.read_only_peek_notice_for(state, id)

  @spec do_apply_code_block(
          state(),
          String.t(),
          Markdown.code_block(),
          non_neg_integer(),
          Conversation.t()
        ) :: state()
  defp do_apply_code_block(state, message_text, block, block_index, conversation) do
    case Markdown.infer_target_path(message_text, block_index) do
      nil ->
        NoticeWorkflow.publish(
          state,
          "No file path found near code block. Copy with `yy` instead."
        )

      path ->
        case resolve_apply_path(path, conversation) do
          {:ok, full_path} ->
            apply_code_block_to_path(state, full_path, block.content, path)

          {:error, message} ->
            NoticeWorkflow.publish(state, message)
        end
    end
  end

  @spec resolve_apply_path(String.t(), Conversation.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp resolve_apply_path(path, conversation) do
    if Path.type(path) == :absolute do
      {:ok, path}
    else
      case apply_base_folder(conversation) do
        {:ok, root} -> {:ok, Path.join(root, path)}
        {:error, message} -> {:error, message}
      end
    end
  end

  @spec apply_base_folder(Conversation.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp apply_base_folder(%Conversation{remote_session: %_{}}),
    do: {:error, "Cannot apply a relative file path in a remote conversation."}

  defp apply_base_folder(%Conversation{working_folder: {kind, root}})
       when kind in [:project, :folder, :scratch] and is_binary(root) and root != "",
       do: {:ok, root}

  defp apply_base_folder(%Conversation{working_folder: {:unavailable, _reason}}),
    do: {:error, "No local working folder is available to apply this code block."}

  defp apply_base_folder(%Conversation{project_root: root}) when is_binary(root) and root != "",
    do: {:ok, root}

  defp apply_base_folder(_conversation) do
    case project_root() do
      root when is_binary(root) and root != "" -> {:ok, root}
      _missing -> {:error, "No local working folder is available to apply this code block."}
    end
  end

  @spec apply_code_block_to_path(state(), String.t(), String.t(), String.t()) :: state()
  defp apply_code_block_to_path(state, full_path, content, display_path) do
    case File.read(full_path) do
      {:ok, before_content} ->
        apply_code_block_diff(state, before_content, content, display_path)

      {:error, :enoent} ->
        create_file_from_code_block(state, full_path, content, display_path)

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Cannot read #{display_path}: #{inspect(reason)}"
        )
    end
  end

  @spec apply_code_block_diff(state(), String.t(), String.t(), String.t()) :: state()
  defp apply_code_block_diff(state, before_content, content, display_path) do
    MingaEditor.Commands.Help.show_comparison(
      state,
      "Proposed code for #{display_path}",
      before_content,
      content
    )
  end

  @spec create_file_from_code_block(state(), String.t(), String.t(), String.t()) :: state()
  defp create_file_from_code_block(state, full_path, content, display_path) do
    with :ok <- File.mkdir_p(Path.dirname(full_path)),
         :ok <- File.write(full_path, content) do
      log_system_message(state, "Created #{display_path}")
      NoticeWorkflow.publish(state, "Created #{display_path}")
    else
      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Failed to create #{display_path}: #{inspect(reason)}"
        )
    end
  end

  @spec log_system_message(state(), String.t()) :: :ok
  defp log_system_message(state, text) do
    case MingaEditor.State.Conversations.session(state) do
      pid when is_pid(pid) -> Session.add_system_message(pid, text)
      _ -> :ok
    end
  end

  # ── Pin message ────────────────────────────────────────────────────────────

  @doc "Toggles the pinned state of the focused message (or the message at scroll when no item is focused)."
  @spec scope_pin_message(state()) :: state()
  def scope_pin_message(state) do
    with session when is_pid(session) <- MingaEditor.State.Conversations.session(state),
         {id, msg} <- pinnable_message(state),
         false <- synthetic_display_message?(msg) do
      Session.request_toggle_pin(session, id)
    end

    state
  end

  @spec pinnable_message(state()) :: {pos_integer(), term()} | nil
  defp pinnable_message(state) do
    panel = state.workspace.agent_ui.panel

    case panel.focused_transcript_item do
      nil ->
        case scroll_context(state) do
          {id, msg, _offset, _line_type} -> {id, msg}
          nil -> nil
        end

      {entry_id, _block_index} ->
        TranscriptNav.resolve_entry(panel.transcript, entry_id)
    end
  end

  @spec synthetic_display_message?(term()) :: boolean()
  defp synthetic_display_message?({:system, "── pinned ──", :info}), do: true
  defp synthetic_display_message?({:system, "── " <> _rest, :info}), do: true
  defp synthetic_display_message?(_msg), do: false

  # ── Input focus ────────────────────────────────────────────────────────────

  @doc "Focuses the input field and transitions to insert mode."
  @spec scope_focus_input(state()) :: state()
  def scope_focus_input(state) do
    if Commands.RemoteHosts.disconnected(state) do
      state
    else
      state =
        state
        |> Commands.FileTree.leave_focus()
        |> update_agent_ui(&PromptBuffer.set_input_focused(&1, true))

      %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :insert)}
    end
  end

  @doc "Unfocuses the input field and transitions to normal mode."
  @spec scope_unfocus_input(state()) :: state()
  def scope_unfocus_input(state) do
    state = blur_input(state)
    %{state | workspace: MingaEditor.Session.State.leave_conversation_mode(state.workspace)}
  end

  @doc "Blurs the composer and transcript while preserving the draft and current editing mode."
  @spec blur_input(state()) :: state()
  def blur_input(state) do
    update_agent_ui(state, fn ui ->
      ui |> PromptBuffer.set_input_focused(false) |> UIState.blur_transcript()
    end)
  end

  @doc "Leaves the composer into transcript navigation, focusing the latest item when pinned or the item currently in view when scrolled up."
  @spec scope_enter_transcript_nav(state()) :: state()
  def scope_enter_transcript_nav(state) do
    state =
      update_agent_ui(state, fn ui ->
        items = TranscriptNav.items(ui.panel.transcript)

        target =
          cond do
            ui.panel.scroll.pinned ->
              TranscriptNav.last(items)

            ui.panel.viewport_anchor != nil ->
              TranscriptNav.resolve_anchor(items, ui.panel.transcript, ui.panel.viewport_anchor)

            true ->
              TranscriptNav.item_at_scroll(ui.panel.transcript, items, ui.panel.scroll)
          end

        ui
        |> PromptBuffer.set_input_focused(false)
        |> UIState.clear_prefix()
        |> UIState.focus_transcript_item(target)
      end)

    %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)}
  end

  @doc "Focuses the first navigable transcript item and syncs scroll to it."
  @spec scope_focus_first_item(state()) :: state()
  def scope_focus_first_item(state) do
    update_agent_ui(state, fn ui ->
      first = ui.panel.transcript |> TranscriptNav.items() |> TranscriptNav.first()

      ui
      |> UIState.focus_transcript_item(first)
      |> scroll_to_first_item(first)
      |> UIState.trigger_scroll_command(:top)
    end)
  end

  @spec scroll_to_first_item(UIState.t(), TranscriptNav.target() | nil) :: UIState.t()
  defp scroll_to_first_item(ui, nil), do: UIState.scroll_to_top(ui)

  defp scroll_to_first_item(ui, {entry_id, _block_index}) do
    case TranscriptProjection.start_line(ui.panel.transcript, entry_id) do
      line when is_integer(line) and line > 0 -> UIState.set_scroll(ui, line)
      _top -> UIState.scroll_to_top(ui)
    end
  end

  @doc "Focuses the next fenced code block in the transcript, wrapping cleanly."
  @spec scope_next_code_block(state()) :: state()
  def scope_next_code_block(state), do: step_code_block(state, :next)

  @doc "Focuses the previous fenced code block in the transcript, wrapping cleanly."
  @spec scope_prev_code_block(state()) :: state()
  def scope_prev_code_block(state), do: step_code_block(state, :prev)

  @spec step_code_block(state(), :next | :prev) :: state()
  defp step_code_block(state, direction) do
    ui = state.workspace.agent_ui
    items = TranscriptNav.items(ui.panel.transcript)

    seed =
      cond do
        ui.panel.focused_transcript_item != nil ->
          ui.panel.focused_transcript_item

        ui.panel.scroll.pinned ->
          nil

        ui.panel.viewport_anchor != nil ->
          TranscriptNav.resolve_anchor(items, ui.panel.transcript, ui.panel.viewport_anchor)

        true ->
          TranscriptNav.item_at_scroll(ui.panel.transcript, items, ui.panel.scroll)
      end

    case TranscriptNav.step_code_block(items, seed, direction) do
      {nil, _wrapped?} ->
        NoticeWorkflow.publish(state, "No code blocks in conversation")

      {{entry_id, _block_idx} = target, wrapped?} ->
        state
        |> update_agent_ui(fn agent_ui ->
          agent_ui
          |> UIState.focus_transcript_item(target)
          |> sync_scroll_to_transcript_entry(entry_id)
        end)
        |> unpin_agent_chat_window()
        |> maybe_publish_code_block_wrap(direction, wrapped?)
    end
  end

  @spec maybe_publish_code_block_wrap(state(), :next | :prev, boolean()) :: state()
  defp maybe_publish_code_block_wrap(state, _direction, false), do: state

  defp maybe_publish_code_block_wrap(state, :next, true),
    do: NoticeWorkflow.publish(state, "Wrapped to first code block")

  defp maybe_publish_code_block_wrap(state, :prev, true),
    do: NoticeWorkflow.publish(state, "Wrapped to last code block")

  @spec sync_scroll_to_transcript_entry(UIState.t(), pos_integer()) :: UIState.t()
  defp sync_scroll_to_transcript_entry(ui, entry_id) do
    case TranscriptProjection.start_line(ui.panel.transcript, entry_id) do
      line when is_integer(line) -> UIState.set_scroll(ui, line)
      nil -> ui
    end
  end

  @spec unpin_agent_chat_window(state()) :: state()
  defp unpin_agent_chat_window(state) do
    case MingaEditor.State.Windows.active_struct(state.workspace.windows) do
      %{id: win_id, content: {:agent_chat, _id}} ->
        %{
          state
          | workspace:
              MingaEditor.Session.State.set_windows(
                state.workspace,
                MingaEditor.State.Windows.set_pinned(state.workspace.windows, win_id, false)
              )
        }

      _other ->
        state
    end
  end

  @doc "Toggles the focused activity rail via the one-shot rail toggle signal; no-op on non-rail items."
  @spec scope_toggle_focused_rail(state()) :: state()
  def scope_toggle_focused_rail(state) do
    update_agent_ui(state, fn ui ->
      items = TranscriptNav.items(ui.panel.transcript)
      UIState.toggle_focused_rail(ui, items)
    end)
  end

  @doc "Toggles the focused activity rail, or focuses the composer for all other items."
  @spec scope_activate_focused(state()) :: state()
  def scope_activate_focused(state) do
    ui = state.workspace.agent_ui
    items = TranscriptNav.items(ui.panel.transcript)

    case ui.panel.focused_transcript_item do
      {entry_id, -1} = target ->
        if TranscriptNav.kind_for(items, target) == :rail do
          update_agent_ui(state, &UIState.trigger_rail_toggle(&1, entry_id))
        else
          scope_focus_input(state)
        end

      _other ->
        scope_focus_input(state)
    end
  end

  @doc "Unfocuses the input field and closes the agent split pane."
  @spec scope_unfocus_and_quit(state()) :: state()
  def scope_unfocus_and_quit(state) do
    state = update_agent_ui(state, &PromptBuffer.set_input_focused(&1, false))
    toggle_agent_split(state)
  end

  # ── Input vim mode commands ──────────────────────────────────────────────
  #
  # Vim editing (motions, operators, visual mode, counts, text objects) is
  # handled by the standard Mode FSM via dispatch_prompt_via_mode_fsm.
  # Only mode transitions that originate from scope trie bindings live here.

  @doc "Switches the input from insert to normal mode. Delegates to Mode FSM via Escape."
  @spec input_to_normal(state()) :: state()
  def input_to_normal(state) do
    # Route Escape through the prompt's Mode FSM which handles the
    # insert → normal transition, cursor clamping, etc.
    AgentPanel.dispatch_prompt_via_mode_fsm(state, 27, 0)
  end

  # ── Panel management ───────────────────────────────────────────────────────

  @doc "Resumes the retained chat draft without changing its text, selection or editing mode."
  @spec return_to_chat(state()) :: state()
  def return_to_chat(state) do
    ui =
      state.workspace.agent_ui
      |> UIState.set_input_focused(true)
      |> UIState.clear_prefix()

    state
    |> Commands.FileTree.leave_focus()
    |> TraditionalWorkflow.install_agent_ui(ui)
  end

  @doc "Focuses grouped Review for the conversation currently at the keyboard."
  @spec scope_switch_focus(state()) :: state()
  def scope_switch_focus(state),
    do: MingaEditor.Shell.Traditional.TaskReviewWorkflow.focus_from_conversation(state)

  # ── Search ─────────────────────────────────────────────────────────────────

  @spec scope_start_search(state()) :: state()
  def scope_start_search(state), do: AgentSubStates.start_search(state)

  @spec scope_next_search_match(state()) :: state()
  def scope_next_search_match(state), do: AgentSubStates.next_match(state)

  @spec scope_prev_search_match(state()) :: state()
  def scope_prev_search_match(state), do: AgentSubStates.prev_match(state)

  # ── Session ────────────────────────────────────────────────────────────────

  @doc "Opens the Sessions sidebar."
  @spec scope_session_switcher(state()) :: state()
  def scope_session_switcher(state) do
    MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.open(state)
  end

  # ── Help ───────────────────────────────────────────────────────────────────

  @doc "Toggles the help overlay."
  @spec scope_toggle_help(state()) :: state()
  def scope_toggle_help(state), do: update_agent_ui(state, &UIState.toggle_help/1)

  @doc "Closes Agent Help without changing the covered draft or Review."
  @spec scope_dismiss_help(state()) :: state()
  def scope_dismiss_help(state), do: update_agent_ui(state, &UIState.dismiss_help/1)

  @doc "Requests a fresh usage and context budget summary to open the on-demand Session Details card."
  @spec open_session_details(state()) :: state()
  def open_session_details(state) do
    case MingaEditor.State.Conversations.session(state) do
      session when is_pid(session) ->
        draft = MingaEditor.Agent.SessionDetails.draft_input(state)
        :ok = MingaAgent.Session.request_usage_summary(session, self(), draft: draft)
        state

      _other ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
          state,
          "No active agent session."
        )
    end
  end

  @doc "Applies an asynchronous usage summary from `session` and opens Session Details."
  @spec apply_usage_summary(state(), pid(), MingaAgent.Session.usage_summary()) :: state()
  def apply_usage_summary(state, session, summary) when is_pid(session) and is_map(summary) do
    state
    |> update_agent_ui(&UIState.dismiss_help/1)
    |> update_agent_ui(&UIState.open_session_details(&1, summary))
  end

  @doc "Closes the on-demand Session Details card without disturbing the workspace or composer."
  @spec close_session_details(state()) :: state()
  def close_session_details(state),
    do: update_agent_ui(state, &UIState.dismiss_session_details/1)

  # ── Close / dismiss ────────────────────────────────────────────────────────

  @doc "Returns from the agent view to the recorded editor context."
  @spec scope_close(state()) :: state()
  def scope_close(%EditorState{last_conversation: id} = state) when is_binary(id),
    do: ConversationWorkflow.close_visible(state)

  def scope_close(state), do: return_to_editor(state)

  @doc """
  Returns to the source line a provenance jump came from.

  Closes the loop for "jump from code into the agent": leaves the agent view,
  reopens the origin file, and places the cursor on the line the user pressed
  `SPC a W` on. No-op with a status message when there is no active jump.
  """
  @spec scope_provenance_return(state()) :: state()
  def scope_provenance_return(state) do
    case state.workspace.agent_ui.panel.transcript.provenance_jump do
      %ProvenanceJump{origin: {path, line}} ->
        case MingaEditor.Handlers.BufferRegistry.open_conversation_source(state, path) do
          {:ok, source} ->
            safe_move_to(source.workspace.buffers.active, {line, 0})

            update_agent_ui(
              source,
              &UIState.replace_panel(&1, Panel.clear_provenance_jump(&1.panel))
            )

          {:error, preserved, _reason} ->
            NoticeWorkflow.publish(preserved, "Could not reopen #{Path.basename(path)}")
        end

      _ ->
        NoticeWorkflow.publish(state, "No source line to return to")
    end
  end

  @spec safe_move_to(pid(), {non_neg_integer(), non_neg_integer()}) :: :ok
  defp safe_move_to(buf, pos) do
    Buffer.move_to(buf, pos)
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc "Dismisses active overlays or returns to the editor (ESC behavior)."
  @spec scope_dismiss_or_noop(state()) :: state()
  def scope_dismiss_or_noop(state), do: dismiss_agent_transient_or_return(state)

  @spec dismiss_agent_transient_or_return(state()) :: state()
  defp dismiss_agent_transient_or_return(state) do
    ui = state.workspace.agent_ui

    cond do
      ui.panel.help_visible -> update_agent_ui(state, &UIState.dismiss_help/1)
      UIState.searching?(ui) -> update_agent_ui(state, &UIState.cancel_search/1)
      UIState.pending_prefix(ui) != nil -> update_agent_ui(state, &UIState.clear_prefix/1)
      true -> dismiss_agent_panel_or_modal(state, ui.panel)
    end
  end

  @spec dismiss_agent_panel_or_modal(state(), Panel.t()) :: state()
  defp dismiss_agent_panel_or_modal(state, %{mention_completion: nil}) do
    dismiss_agent_modal_or_hover(state, state.shell_runtime.state.modal)
  end

  defp dismiss_agent_panel_or_modal(state, _panel) do
    update_agent_ui(state, &UIState.clear_mention_completion/1)
  end

  @spec dismiss_agent_modal_or_hover(state(), ModalOverlay.t()) :: state()
  defp dismiss_agent_modal_or_hover(state, :none) do
    dismiss_agent_hover_or_input(state, state.shell_runtime.state.hover_popup)
  end

  defp dismiss_agent_modal_or_hover(state, {:conflict, _payload}), do: state

  defp dismiss_agent_modal_or_hover(state, _modal),
    do: MingaEditor.Shell.Traditional.ModalWorkflow.dismiss(state)

  @spec dismiss_agent_hover_or_input(state(), term()) :: state()
  defp dismiss_agent_hover_or_input(state, nil), do: dismiss_agent_input_or_return(state)

  defp dismiss_agent_hover_or_input(state, _hover),
    do: MingaEditor.Shell.Traditional.HoverPopupWorkflow.dismiss(state)

  @spec dismiss_agent_input_or_return(state()) :: state()
  defp dismiss_agent_input_or_return(state) do
    if state.workspace.agent_ui.panel.input_focused do
      scope_enter_transcript_nav(state)
    else
      return_to_editor(state)
    end
  end

  # ── Clear ──────────────────────────────────────────────────────────────────

  @doc "Clears the chat display without losing conversation history."
  @spec scope_clear_chat(state()) :: state()
  def scope_clear_chat(state) do
    clear_chat_display(state)
  end

  # ── Insert mode commands ───────────────────────────────────────────────────

  @doc "Submits the prompt or inserts a newline (context-dependent)."
  @spec scope_submit_or_newline(state()) :: state()
  def scope_submit_or_newline(state), do: submit_prompt(state)

  @doc """
  CUA Enter behavior: focus input if not focused, submit if focused.

  CUA mode has a single trie for all agent states (no normal/insert
  distinction). This command provides the natural Enter behavior:
  first Enter focuses the input field, subsequent Enter sends, or queues
  while Minga works, as `scope_send_or_queue/1` does.
  """
  @spec scope_focus_or_submit(state()) :: state()
  def scope_focus_or_submit(state) do
    panel = state.workspace.agent_ui.panel

    if panel.input_focused do
      scope_send_or_queue(state)
    else
      scope_focus_input(state)
    end
  end

  @doc "Inserts a newline in the input field."
  @spec scope_insert_newline(state()) :: state()
  def scope_insert_newline(state) do
    update_agent_ui(state, &PromptBuffer.insert_newline/1)
  end

  @doc "Submits if input has text, aborts if agent is active."
  @spec scope_submit_or_abort(state()) :: state()
  def scope_submit_or_abort(state) do
    if PromptBuffer.prompt_text(state.workspace.agent_ui.panel) != "" do
      submit_prompt(state)
    else
      abort_if_active(state)
    end
  end

  @doc "Moves cursor up in input or recalls history."
  @spec scope_input_up(state()) :: state()
  def scope_input_up(state) do
    panel = state.workspace.agent_ui.panel
    {line, _col} = PromptBuffer.input_cursor(panel)

    if line == 0 do
      update_agent_ui(state, &PromptBuffer.history_prev/1)
    else
      update_agent_ui(state, &PromptBuffer.move_cursor_up/1)
    end
  end

  @doc "Moves cursor down in input or advances history."
  @spec scope_input_down(state()) :: state()
  def scope_input_down(state) do
    panel = state.workspace.agent_ui.panel
    {line, _col} = PromptBuffer.input_cursor(panel)
    max_line = PromptBuffer.input_line_count(panel) - 1

    if line >= max_line do
      update_agent_ui(state, &PromptBuffer.history_next/1)
    else
      update_agent_ui(state, &PromptBuffer.move_cursor_down/1)
    end
  end

  @doc "Self-insert: adds a character to the input field."
  @spec scope_self_insert(state(), String.t()) :: state()
  def scope_self_insert(state, char) do
    input_char(state, char)
  end

  @doc "Saves the active buffer (Ctrl+S from agent insert mode)."
  @spec scope_save_buffer(state()) :: state()
  def scope_save_buffer(state) do
    # Delegate to the standard save command
    Commands.execute(state, :save)
  end

  @doc "Aborts agent operation if one is active."
  @spec scope_abort_if_active(state()) :: state()
  def scope_abort_if_active(state) do
    if MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state).runtime.status in [
         :thinking,
         :tool_executing
       ] do
      abort_agent(state)
    else
      state
    end
  end

  # Mention completion handling delegated to AgentSubStates.

  @spec handle_mention_key(state(), non_neg_integer(), non_neg_integer()) :: state()
  def handle_mention_key(state, cp, mods), do: AgentSubStates.handle_mention_key(state, cp, mods)

  # ── Tool approval commands ─────────────────────────────────────────────────

  @spec scope_approve_tool(state()) :: state()
  def scope_approve_tool(state), do: AgentSubStates.approve_tool(state)

  @spec scope_trust_tool_session(state()) :: state()
  def scope_trust_tool_session(state), do: AgentSubStates.trust_tool_session(state)

  @spec scope_trust_tool_turn(state()) :: state()
  def scope_trust_tool_turn(state), do: AgentSubStates.trust_tool_turn(state)

  @spec scope_trust_rule_session(state()) :: state()
  def scope_trust_rule_session(state), do: AgentSubStates.trust_rule_session(state)

  @spec scope_trust_rule_project(state()) :: state()
  def scope_trust_rule_project(state), do: AgentSubStates.trust_rule_project(state)

  @spec scope_deny_tool(state()) :: state()
  def scope_deny_tool(state), do: AgentSubStates.deny_tool(state)

  # ── @-mention trigger ─────────────────────────────────────────────────────

  @spec scope_trigger_mention(state()) :: state()
  def scope_trigger_mention(state), do: AgentSubStates.trigger_mention(state)

  @spec scope_trigger_slash_completion(state()) :: state()
  def scope_trigger_slash_completion(state), do: AgentSubStates.trigger_slash_completion(state)

  @spec open_code_block(state(), String.t(), String.t()) :: state()
  def open_code_block(state, language, content),
    do: AgentSession.open_code_block(state, language, content)

  # ── Private helpers ─────────────────────────────────────────────────────────

  @spec update_agent_ui(state(), (UIState.t() -> UIState.t())) :: state()
  defp update_agent_ui(state, fun),
    do:
      TraditionalWorkflow.install_agent_ui(
        state,
        fun.(state.workspace.agent_ui)
      )

  @spec panel_height(state()) :: non_neg_integer()
  defp panel_height(state) do
    div(state.frontend.terminal_viewport.rows * 35, 100)
  end

  @spec abort_if_active(state()) :: state()
  defp abort_if_active(state) do
    if MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state).runtime.status in [
         :thinking,
         :tool_executing
       ] do
      abort_agent(state)
    else
      state
    end
  end

  @spec scroll_context(state() | Panel.t()) :: TranscriptProjection.Index.position() | nil
  defp scroll_context(%EditorState{workspace: %{agent_ui: %{panel: panel}}}),
    do: scroll_context(panel)

  defp scroll_context(%Panel{} = panel) do
    total = TranscriptProjection.line_count(panel.transcript)
    target = Minga.Editing.resolve_scroll(panel.scroll, total, 1)
    TranscriptProjection.line_at(panel.transcript, target)
  end

  @spec copy_to_clipboard(state(), String.t(), String.t()) :: state()
  defp copy_to_clipboard(state, text, label) do
    session = Conversations.session(state)

    case write_clipboard(state, text) do
      :ok ->
        if session, do: Session.add_system_message(session, "Copied #{label} to clipboard")

        update_agent_ui(state, &UIState.push_toast(&1, "Copied #{label}", :info))

      _error ->
        if session, do: Session.add_system_message(session, "Clipboard write failed", :error)

        update_agent_ui(state, &UIState.push_toast(&1, "Clipboard write failed", :error))
    end

    state
  end

  @spec write_clipboard(state(), String.t()) :: Clipboard.write_result()
  defp write_clipboard(
         %{frontend: %{backend: backend, capabilities: caps, port_manager: port}} = state,
         text
       )
       when port != nil do
    if backend in [:gui, :gtk, :native_gui] or MingaEditor.Frontend.gui?(caps) do
      case MingaEditor.Frontend.clipboard_write(port, text, :general) do
        :accepted -> :ok
        :unwritable -> {:error, :unwritable}
      end
    else
      Clipboard.write(text, state.interaction.clipboard_server)
    end
  end

  defp write_clipboard(state, text),
    do: Clipboard.write(text, state.interaction.clipboard_server)

  @spec code_block_for_scroll(Message.t(), non_neg_integer(), [Markdown.code_block()]) ::
          String.t()
  defp code_block_for_scroll(_message, _offset, []), do: ""

  defp code_block_for_scroll(message, offset, blocks) do
    index = code_block_index_for_scroll(message, offset, blocks)
    Enum.at(blocks, index, hd(blocks)).content
  end

  @spec code_block_index_for_scroll(Message.t(), non_neg_integer(), [Markdown.code_block()]) ::
          non_neg_integer()
  defp code_block_index_for_scroll(_message, _offset, []), do: 0

  defp code_block_index_for_scroll({:assistant, text} = message, offset, blocks)
       when is_binary(text) do
    case Markdown.code_block_index_at_line(text, offset) do
      idx when idx >= 0 -> min(idx, length(blocks) - 1)
      -1 -> code_block_index_from_profile(message, offset, blocks)
    end
  end

  defp code_block_index_for_scroll(message, offset, blocks),
    do: code_block_index_from_profile(message, offset, blocks)

  @spec code_block_index_from_profile(Message.t(), non_neg_integer(), [Markdown.code_block()]) ::
          non_neg_integer()
  defp code_block_index_from_profile(message, offset, blocks) do
    profile = Transcript.line_profile(message)

    {block, _in_code?} =
      Enum.reduce(0..offset, {0, false}, fn local_line, {block, in_code?} ->
        case Transcript.line_type_at(profile, local_line) do
          :code -> {block, true}
          _other when in_code? -> {block + 1, false}
          _other -> {block, false}
        end
      end)

    min(block, length(blocks) - 1)
  end

  # Delegates to EditorState shared helper.
  defp scroll_agent_chat_window(state, delta),
    do: %{
      state
      | workspace: MingaEditor.Session.State.scroll_agent_chat_window(state.workspace, delta)
    }

  # Commands callable from any keymap scope. This includes:
  # - Toggle/lifecycle/session management (invoked from editor scope leader keys)
  # - Input commands used in the side panel (AgentPanel resolves from the
  #   :agent trie but keymap_scope stays :editor, so these can't require :agent)
  @global_agent_commands [
    {:toggle_agent_split, "Toggle agent split", :toggle_agent_split},
    {:agent_abort, "Abort current AI agent turn", :abort_agent},
    {:agent_stop_session, "Stop AI agent", :stop_current_session},
    {:agent_new_session, "New agent", :new_full_agent_session},
    {:agent_next_conversation, "Next agent", :next_conversation},
    {:agent_prev_conversation, "Previous agent", :previous_conversation},
    {:agent_start_session_picker, "Pick where agent runs", :start_session_picker},
    {:agent_cycle_thinking, "Cycle AI thinking level", :cycle_thinking_level},
    {:agent_thinking_off, "Set AI thinking level to off", :set_thinking_off},
    {:agent_thinking_low, "Set AI thinking level to low", :set_thinking_low},
    {:agent_thinking_medium, "Set AI thinking level to medium", :set_thinking_medium},
    {:agent_thinking_high, "Set AI thinking level to high", :set_thinking_high},
    # The chat header's thinking menu sends `agent_thinking_<level>` for every level a model offers.
    {:agent_thinking_default, "Set AI thinking level to the model default",
     :set_thinking_default},
    {:agent_thinking_none, "Set AI thinking level to none", :set_thinking_none},
    {:agent_thinking_minimal, "Set AI thinking level to minimal", :set_thinking_minimal},
    {:agent_thinking_xhigh, "Set AI thinking level to extra high", :set_thinking_xhigh},
    {:agent_thinking_max, "Set AI thinking level to max", :set_thinking_max},
    {:agent_clear_history, "Clear all saved agents", :clear_session_history},
    # Input commands shared between editor scope (side panel) and agent scope
    {:agent_scroll_half_down, "Scroll agent chat down", :scroll_chat_down},
    {:agent_scroll_half_up, "Scroll agent chat up", :scroll_chat_up},
    {:agent_submit_or_newline, "Submit or newline", :scope_submit_or_newline},
    {:agent_insert_newline, "Insert newline in agent input", :scope_insert_newline},
    {:agent_submit_or_abort, "Submit or abort agent", :scope_submit_or_abort},
    {:agent_ctrl_c, "Normal mode (also aborts while streaming)", :scope_ctrl_c},
    {:agent_queue_follow_up, "Queue as follow-up or submit if idle", :scope_queue_follow_up},
    {:agent_send_or_queue, "Send, or queue while Minga works", :scope_send_or_queue},
    {:agent_dequeue, "Dequeue messages back to editor", :scope_dequeue},
    {:agent_toggle_help, "Toggle agent help", :scope_toggle_help},
    {:agent_dismiss_help, "Close agent help", :scope_dismiss_help},
    {:agent_input_backspace, "Agent input backspace", :input_backspace},
    {:agent_input_up, "Agent input up", :scope_input_up},
    {:agent_input_down, "Agent input down", :scope_input_down},
    {:agent_save_buffer, "Save buffer from agent", :scope_save_buffer},
    {:agent_input_to_normal, "Agent input to normal mode", :input_to_normal},
    {:agent_unfocus_and_quit, "Unfocus input and quit", :scope_unfocus_and_quit},
    {:agent_clear_chat, "Clear agent chat", :scope_clear_chat},
    {:agent_trigger_mention, "Trigger agent mention", :scope_trigger_mention}
  ]

  # Commands that require `keymap_scope == :agent`. These only make sense
  # in the full agent view (navigation, fold, copy, diff review, panel
  # management). The dispatch layer (Commands.execute/2) enforces this
  # via the `scope` field, so individual command functions no
  # longer need internal guards.
  @scoped_agent_commands [
    {:agent_nav_top, "Focus first transcript item", :scope_focus_first_item},
    {:agent_next_code_block, "Focus next code block", :scope_next_code_block},
    {:agent_prev_code_block, "Focus previous code block", :scope_prev_code_block},
    {:agent_toggle_focused_rail, "Toggle focused activity rail", :scope_toggle_focused_rail},
    {:agent_activate_focused, "Activate focused item or focus input", :scope_activate_focused},
    {:agent_toggle_all_collapse, "Toggle all collapsible agent blocks",
     :scope_toggle_all_collapse},
    {:agent_copy_code_block, "Copy code block", :scope_copy_code_block},
    {:agent_copy_message, "Copy message", :scope_copy_message},
    {:agent_open_code_block, "Open code block", :scope_open_code_block},
    {:agent_open_transcript_source, "Open source from completed step",
     :scope_open_transcript_source},
    {:agent_open_retained_output, "View output from completed step", :scope_open_retained_output},
    {:agent_apply_code_block, "Apply code block to file", :scope_apply_code_block},
    {:agent_pin_message, "Pin/unpin message at cursor", :scope_pin_message},
    {:agent_focus_input, "Focus agent input", :scope_focus_input},
    {:agent_focus_or_submit, "Focus input or submit", :scope_focus_or_submit},
    {:agent_unfocus_input, "Unfocus agent input", :scope_unfocus_input},
    {:agent_switch_focus, "Switch agent focus", :scope_switch_focus},
    {:agent_start_search, "Start agent search", :scope_start_search},
    {:agent_next_search_match, "Next agent search match", :scope_next_search_match},
    {:agent_prev_search_match, "Previous agent search match", :scope_prev_search_match},
    {:agent_session_switcher, "Sessions", :scope_session_switcher},
    {:agent_close, "Return to editor", :scope_close},
    {:agent_provenance_return, "Return to provenance source line", :scope_provenance_return},
    {:agent_dismiss_or_noop, "Dismiss agent or no-op", :scope_dismiss_or_noop},
    {:agent_approve_tool, "Approve agent tool", :scope_approve_tool},
    {:agent_trust_tool_session, "Trust agent tool for session", :scope_trust_tool_session},
    {:agent_trust_tool_turn, "Trust agent tool for turn", :scope_trust_tool_turn},
    {:agent_trust_rule_session, "Trust this kind of agent command for session",
     :scope_trust_rule_session},
    {:agent_trust_rule_project, "Always trust this kind of agent command in this project",
     :scope_trust_rule_project},
    {:agent_deny_tool, "Deny agent tool", :scope_deny_tool}
  ]

  @impl Minga.Command.Provider
  def __commands__ do
    global =
      Enum.map(@global_agent_commands, fn {cmd_name, desc, fun_name} ->
        %Minga.Command{
          name: cmd_name,
          description: desc,
          execute: fn state -> apply(__MODULE__, fun_name, [state]) end
        }
      end)

    scoped =
      Enum.map(@scoped_agent_commands, fn {cmd_name, desc, fun_name} ->
        %Minga.Command{
          name: cmd_name,
          description: desc,
          scope: :agent,
          execute: fn state -> apply(__MODULE__, fun_name, [state]) end
        }
      end)

    dispatched = global ++ scoped

    pickers = [
      %Minga.Command{
        name: :agent_pick_model,
        description: "Pick AI agent model",
        requires_buffer: false,
        execute: &MingaEditor.UI.Picker.AgentModelSource.open/1
      },
      %Minga.Command{
        name: :agent_retained_history,
        description: "Read retained Agent messages",
        requires_buffer: false,
        execute: &MingaEditor.UI.Picker.AgentHistorySource.open/1
      },
      %Minga.Command{
        name: :agent_checklist,
        description: "Inspect Agent checklist",
        requires_buffer: false,
        execute: &MingaEditor.UI.Picker.AgentChecklistSource.open/1
      },
      %Minga.Command{
        name: :agent_attach_selection,
        description: "Attach selected text to an Agent draft",
        execute: &MingaEditor.UI.Picker.SelectionAttachmentTargetSource.open/1
      },
      %Minga.Command{
        name: :agent_attach_buffer,
        description: "Attach current buffer to an Agent draft",
        execute: &MingaEditor.UI.Picker.SelectionAttachmentTargetSource.open_buffer/1
      },
      %Minga.Command{
        name: :agent_attach_files,
        description: "Attach files to an Agent draft",
        requires_buffer: false,
        execute: &MingaEditor.Agent.ImageAttach.choose_files/1
      },
      %Minga.Command{
        name: :agent_attach_file,
        description: "Attach a project file to an Agent draft",
        requires_buffer: false,
        execute: &MingaEditor.UI.Picker.FileAttachmentSource.open/1
      },
      %Minga.Command{
        name: :agent_attach_diagnostics,
        description: "Attach current file diagnostics to an Agent draft",
        execute: &MingaEditor.UI.Picker.DiagnosticAttachmentSource.open/1
      },
      %Minga.Command{
        name: :agent_draft_attachments,
        description: "Inspect Agent draft attachments",
        requires_buffer: false,
        execute: &MingaEditor.UI.Picker.AgentDraftAttachmentSource.open/1
      },
      %Minga.Command{
        name: :agent_inspect_subagent,
        description: "Inspect a subagent beside its parent",
        requires_buffer: false,
        execute: &MingaEditor.Agent.SubagentPeekWorkflow.open_from_current/1
      },
      %Minga.Command{
        name: :agent_queued_inputs,
        description: "Open the agent queue",
        requires_buffer: false,
        execute: &MingaEditor.Agent.QueueWorkflow.open/1
      },
      %Minga.Command{
        name: :agent_answer_question,
        description: "Answer Agent question",
        requires_buffer: false,
        execute: &MingaEditor.Agent.QuestionResponse.focus/1
      },
      %Minga.Command{
        name: :agent_retry_start,
        description: "Retry the failed Agent start",
        requires_buffer: false,
        execute: &AgentSession.retry_start/1
      },
      %Minga.Command{
        name: :agent_start_remedy,
        description: "Run the failed Agent start's remedy",
        requires_buffer: false,
        execute: &AgentSession.run_start_remedy/1
      },
      %Minga.Command{
        name: :agent_pick_thinking,
        description: "Pick AI thinking level",
        requires_buffer: false,
        execute: &pick_thinking_level/1
      },
      %Minga.Command{
        name: :agent_session_rename,
        description: "Rename agent",
        requires_buffer: false,
        execute: &MingaEditor.UI.Prompt.AgentSessionRename.open/1
      },
      %Minga.Command{
        name: :agent_session_archive,
        description: "Archive or unarchive agent",
        requires_buffer: false,
        execute: &MingaEditor.Agent.SessionOrganization.toggle_archive/1
      },
      %Minga.Command{
        name: :agent_move_to_project,
        description: "Move chat to project",
        requires_buffer: false,
        execute: &MingaEditor.Agent.ProjectMove.open/1
      },
      %Minga.Command{
        name: :agent_session_history,
        description: "Sessions",
        requires_buffer: false,
        execute: &MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.open/1
      },
      %Minga.Command{
        name: :agent_session_details,
        description: "Inspect session usage, cost, and context budget",
        requires_buffer: false,
        execute: &open_session_details/1
      }
    ]

    dispatched ++ pickers
  end
end
