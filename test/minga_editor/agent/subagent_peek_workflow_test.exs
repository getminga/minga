defmodule MingaEditor.Agent.SubagentPeekWorkflowTest do
  use ExUnit.Case, async: true

  import MingaEditor.RenderPipeline.TestHelpers

  alias Minga.Protocol.Opcodes
  alias MingaAgent.Event.ToolStart
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.ConnectionTarget
  alias MingaAgent.Subagent.Handle
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.StatusEventWorkflow
  alias MingaEditor.Agent.SubagentPeekComposer, as: Composer
  alias MingaEditor.Agent.SubagentPeekWorkflow, as: Peek
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Subagent
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.Agent
  alias MingaEditor.Input.Router
  alias MingaEditor.Input.SubagentPeek, as: PeekInput
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Agent.RetainedOutputTarget
  alias MingaEditor.Frontend.Protocol.GUI
  alias MingaEditor.Layout
  alias MingaEditor.RenderModel.UI.AgentChatBuilder
  alias MingaEditor.RenderModel.UI.SubagentPeekBuilder
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State
  alias MingaEditor.State.{Buffers, Conversation, Conversations}
  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.WindowFocus
  alias MingaEditor.WindowTree

  test "stepping keeps the right split and close returns to the originating parent" do
    first = "new-batch:first"
    second = "new-batch:second"
    older = "old:first"
    state = with_conversation([older, first, second])

    opened = Peek.open_latest(state, 2)

    assert %Window{id: peek, content: {:subagent_peek, {2, {"parent", ^first}}}} =
             Windows.active_struct(opened.workspace.windows)

    assert opened.workspace.windows.tree ==
             {:split, :vertical, {:leaf, 1}, {:split, :vertical, {:leaf, 2}, {:leaf, peek}, 0}, 0}

    assert opened.workspace.keymap_scope == :subagent_peek
    assert Peek.step(opened, :previous).workspace.windows == opened.workspace.windows

    unfolded = opened |> press(?z) |> press(?a)
    assert unfolded.agent_connection.peek_session.brief_open?

    drafting = unfolded |> press(?i) |> press(?q) |> press(27)
    stepped = drafting |> press(?]) |> press(?])

    assert %Window{id: ^peek, content: {:subagent_peek, {2, {"parent", ^second}}}} =
             Windows.active_struct(stepped.workspace.windows)

    assert {"", {0, 0}, false, nil} =
             Composer.presentation(stepped.agent_connection.peek_composer, {"parent", second})

    back = stepped |> press(?[) |> press(?[)

    assert {"q", {0, 1}, false, nil} =
             Composer.presentation(back.agent_connection.peek_composer, {"parent", first})

    assert Peek.step(stepped, :next).workspace.windows == stepped.workspace.windows
    assert Peek.step(stepped, :previous).workspace.windows.active == peek

    closed = press(stepped, ?q)
    assert closed.workspace.windows.active == 2
    assert closed.workspace.keymap_scope == :agent
    assert WindowTree.leaves(closed.workspace.windows.tree) == [1, 2]
  end

  test "window and layout close do not strand a peek without its parent" do
    key = "batch:selected"
    opened = [key] |> with_conversation() |> Peek.open_latest(2)

    closed_peek = MingaEditor.Commands.Movement.execute(opened, :window_close)
    assert closed_peek.workspace.windows.active == 2
    assert WindowTree.leaves(closed_peek.workspace.windows.tree) == [1, 2]
    assert closed_peek.agent_connection.peek_session == nil

    closed_parent =
      opened |> WindowFocus.focus(2) |> MingaEditor.Commands.Movement.execute(:window_close)

    assert closed_parent.workspace.windows.active == 1
    assert WindowTree.leaves(closed_parent.workspace.windows.tree) == [1]
    assert closed_parent.agent_connection.peek_session == nil

    restored_layout = MingaEditor.Agent.ConversationWorkflow.close_visible(opened)
    assert restored_layout.workspace.windows.active == 1
    assert WindowTree.leaves(restored_layout.workspace.windows.tree) == [1]
    assert restored_layout.agent_connection.peek_session == nil
  end

  test "opening from the parent composer gives the peek keyboard ownership without modifying the draft" do
    prompt = start_supervised!({Minga.Buffer, content: "parent draft"})
    state = with_conversation(["batch:first", "batch:second"])

    ui =
      state.workspace.agent_ui
      |> UIState.attach_prompt_buffer(prompt)
      |> UIState.set_input_focused(true)

    state = %{state | workspace: SessionState.set_agent_ui(state.workspace, ui)}

    opened =
      MingaEditor.Input.AgentPanel.with_prompt_buffer(state, &Peek.open_from_current/1)

    assert %Window{content: {:subagent_peek, {2, {"parent", "batch:first"}}}} =
             Windows.active_struct(opened.workspace.windows)

    stepped = opened |> press(?]) |> press(?])

    assert %Window{content: {:subagent_peek, {2, {"parent", "batch:second"}}}} =
             Windows.active_struct(stepped.workspace.windows)

    assert press(stepped, ?q).workspace.windows.active == 2
    assert Minga.Buffer.content(prompt) == "parent draft"
  end

  test "named conversations keep independent drafts and context when an exact child takes focus" do
    key = "batch:selected"
    alpha_session = start_supervised!({Minga.Test.StubServer, [session_id: "parent"]})
    state = with_conversation([key], alpha_session, rendering: :disabled)
    {parent, _} = Windows.find_conversation(state.workspace.windows, "parent")
    alpha_draft = start_supervised!({Minga.Buffer, content: "alpha draft"}, id: :alpha_draft)
    beta_draft = start_supervised!({Minga.Buffer, content: "beta draft"}, id: :beta_draft)

    alpha_ui = UIState.attach_prompt_buffer(state.workspace.agent_ui, alpha_draft)
    alpha = Conversation.new("parent", alpha_ui) |> Conversation.attach(alpha_session)
    beta_ui = UIState.new() |> UIState.toggle() |> UIState.attach_prompt_buffer(beta_draft)
    beta = Conversation.new("beta", beta_ui)

    state =
      state
      |> Conversations.open(alpha)
      |> Conversations.open(beta)
      |> Conversations.remember("parent")
      |> Workflow.install_agent_ui(alpha_ui)
      |> StatusEventWorkflow.context_usage(32, nil)
      |> Router.route_key(?g, 0)

    assert UIState.pending_prefix(state.workspace.agent_ui)
    token = Subagent.action_token({"parent", key})
    child = Peek.click(state, :started, parent, "", token, {0, 0})

    assert %Window{content: {:subagent_peek, {^parent, {"parent", ^key}}}} =
             Windows.active_struct(child.workspace.windows)

    child =
      child
      |> press(?i)
      |> then(&Enum.reduce(~c"child draft", &1, fn key, acc -> press(acc, key) end))

    returned = child |> press(27) |> press(?q)

    assert Conversations.focused_id(returned) == "parent"
    assert UIState.pending_prefix(returned.workspace.agent_ui) == nil
    assert PromptBuffer.prompt_text(returned.workspace.agent_ui) == "alpha draft"

    beta_open =
      returned
      |> Conversations.open_in_split("beta")
      |> StatusEventWorkflow.context_usage(64, nil)

    assert Conversations.focused_id(beta_open) == "beta"
    assert PromptBuffer.prompt_text(beta_open.workspace.agent_ui) == "beta draft"
    assert beta_open.workspace.agent_ui.panel.context_estimate == 64

    alpha_open = Agent.open_session(beta_open, "parent")
    assert Conversations.focused_id(alpha_open) == "parent"
    assert Conversations.session(alpha_open) == alpha_session
    assert alpha_open.workspace.agent_ui.panel.context_estimate == 32
    assert PromptBuffer.prompt_text(alpha_open.workspace.agent_ui) == "alpha draft"

    child =
      Peek.click(alpha_open, :started, alpha_open.workspace.windows.active, "", token, {0, 0})

    assert {"child draft", _, false, _} =
             Composer.presentation(child.agent_connection.peek_composer, {"parent", key})
  end

  test "a stale Started Return goes to the parent composer that took focus" do
    key = "batch:first"
    token = Subagent.action_token({"parent", key})
    parent = with_conversation([key])

    ui =
      parent.workspace.agent_ui
      |> MingaEditor.Agent.PromptBuffer.set_input_focused(true)
      |> MingaEditor.Agent.PromptBuffer.set_prompt_text("/help")

    focused = %{parent | workspace: SessionState.set_agent_ui(parent.workspace, ui)}

    returned = Peek.click(focused, :started_key, 2, "", token, {0, 0})
    assert returned.workspace.windows.active == 2
    assert MingaEditor.Agent.PromptBuffer.input_text(returned.workspace.agent_ui) == ""
    assert Peek.click(focused, :started, 2, "", token, {0, 0}).workspace.windows.active != 2
    assert Peek.click(parent, :started_key, 2, "", token, {0, 0}).workspace.windows.active != 2
  end

  test "committed Unicode reaches only the exact child that still owns the composer" do
    first = {"parent", "batch:first"}
    second = {"parent", "batch:second"}
    token = Subagent.action_token(first)
    other_token = Subagent.action_token(second)
    state = with_conversation([elem(first, 1), elem(second, 1)])
    opened = Peek.click(state, :started, 2, "", token, {0, 0})
    window = opened.workspace.windows.active
    editing = Peek.click(opened, :compose, window, token, "", {0, 0})
    text = "日本🙂"

    payload =
      <<8, window::16, byte_size(token)::16, token::binary, byte_size(text)::16, text::binary,
        0::64>>

    opcode = Opcodes.gui_action_subagent_peek_action()

    assert {:ok, {:subagent_peek_action, :insert_text, ^window, ^token, ^text, {0, 0}}} =
             GUI.decode_gui_action(opcode, payload)

    invalid = <<8, window::16, byte_size(token)::16, token::binary, 1::16, 255, 0::64>>
    assert :error = GUI.decode_gui_action(opcode, invalid)

    assert Peek.click(opened, :insert_text, window, token, text, {0, 0}) == opened
    written = Peek.click(editing, :insert_text, window, token, text, {0, 0})

    assert {^text, _, false, nil} =
             Composer.presentation(written.agent_connection.peek_composer, first)

    switched = Peek.click(written, :sibling, window, token, other_token, {0, 0})
    editing_sibling = Peek.click(switched, :compose, window, other_token, "", {0, 0})

    assert Peek.click(editing_sibling, :insert_text, window, token, "stale", {0, 0}) ==
             editing_sibling

    assert {"", _, false, nil} =
             Composer.presentation(editing_sibling.agent_connection.peek_composer, second)
  end

  test "terminal CUA sends Space to a child draft or uses it as a chord without editing the parent" do
    key = "batch:first"
    parent = with_conversation([key])
    prompt = start_supervised!({Minga.Buffer, content: "saved parent draft"})

    ui =
      parent.workspace.agent_ui
      |> UIState.toggle()
      |> UIState.attach_prompt_buffer(prompt)
      |> UIState.set_input_focused(true)

    state = %{
      parent
      | workspace: SessionState.set_agent_ui(parent.workspace, ui),
        frontend: %State.Frontend{backend: :tui},
        interaction: State.Interaction.new(editing_model: :cua)
    }

    opened = Peek.open_from_current(state)
    pane = opened.workspace.windows.active
    identity = {"parent", key}
    editing = Composer.focus(opened, {pane, identity})
    typed = MingaEditor.Input.Router.route_key(editing, ?\s, 0)

    assert {" ", _, false, nil} =
             Composer.presentation(typed.agent_connection.peek_composer, identity)

    returned =
      typed
      |> Composer.blur()
      |> MingaEditor.Input.Router.route_key(?\s, 0)
      |> MingaEditor.Input.Router.route_key(?w, 0)
      |> MingaEditor.Input.Router.route_key(?h, 0)

    assert returned.workspace.windows.active == 2
    assert Minga.Buffer.content(prompt) == "saved parent draft"

    assert {" ", _, false, nil} =
             Composer.presentation(returned.agent_connection.peek_composer, identity)
  end

  defp press(state, codepoint) do
    assert {:handled, next} = PeekInput.handle_key(state, codepoint, 0)
    next
  end

  test "an activation must name the parent conversation, its window, and a child it started" do
    key = "batch:selected"
    state = with_conversation([key])

    assert Peek.open(state, 2, {"other-parent", key}) == state
    assert Peek.open(state, 1, {"parent", key}) == state
    assert Peek.open(state, 2, {"parent", "other:selected"}) == state

    assert %Window{content: {:subagent_peek, {2, {"parent", ^key}}}} =
             state
             |> Peek.open(2, {"parent", key})
             |> then(&Windows.active_struct(&1.workspace.windows))
  end

  test "a new record on the same Session pid retires the old split and rejects its child" do
    key = "batch:selected"
    opened = Peek.open_latest(with_conversation([key]), 2)
    peek = opened.workspace.windows.active
    new_target = ConnectionTarget.new(self(), "new-record", nil, make_ref())
    snapshot = %{opened.workspace.agent_ui.connection | target: new_target}
    ui = UIState.project_connection(opened.workspace.agent_ui, snapshot)
    workspace = SessionState.set_agent_ui(opened.workspace, ui)

    replaced =
      State.observe_agent_task_event(
        %{opened | workspace: workspace},
        self(),
        {:connection_changed, snapshot},
        2
      )
      |> Peek.resume_in_workspace()

    assert WindowTree.leaves(replaced.workspace.windows.tree) == [1, 2]
    assert Windows.active_struct(replaced.workspace.windows).id == 2
    assert Composer.focused(replaced) == nil

    assert Peek.open_latest(replaced, 2) == replaced
    assert Peek.open(replaced, 2, {"new-record", key}) == replaced

    next_key = "new-batch:next"

    window = Window.new_agent_chat(2, "new-record", replaced.frontend.terminal_viewport, 1)
    workspace = SessionState.replace_window(replaced.workspace, 2, window)
    entry = "new-record" |> Conversation.new(ui) |> Conversation.attach(self())

    next =
      %{replaced | workspace: workspace}
      |> Conversations.ended("parent", :idle)
      |> Conversations.open(entry)
      |> Conversations.remember("new-record")
      |> start_children(self(), [next_key])
      |> Peek.open_latest(2)

    refute peek in WindowTree.leaves(next.workspace.windows.tree)

    assert %Window{content: {:subagent_peek, {2, {"new-record", ^next_key}}}} =
             Windows.active_struct(next.workspace.windows)
  end

  test "returning to a workspace restores its reader only while the exact parent survives" do
    key = "batch:selected"
    parent = with_conversation([key])
    opened = Peek.open_latest(parent, 2)
    peek = opened.workspace.windows.active

    away = Peek.resume_in_workspace(%{opened | workspace: parent.workspace})
    assert away.agent_connection.peek_session == nil
    restored = Peek.resume_in_workspace(%{away | workspace: opened.workspace})
    assert restored.agent_connection.peek_session.identity == {"parent", key}
    assert restored.workspace.windows.active == peek

    ui = UIState.restore_chat(restored.workspace.agent_ui, :unavailable)
    absent = %{restored | workspace: SessionState.set_agent_ui(restored.workspace, ui)}
    retired = Peek.resume_in_workspace(absent)
    assert retired.agent_connection.peek_session == nil
    assert retired.workspace.windows.active == 2
    assert WindowTree.leaves(retired.workspace.windows.tree) == [1, 2]
  end

  test "the semantic frame places the child to the right without hiding the parent conversation" do
    key = "batch:selected"
    state = with_conversation([key])

    %Subagent{pid: child} = Tasks.subagent(state.agent_connection.tasks, {"parent", key})

    state =
      [{:status_changed, :thinking}, {:status_changed, :idle}]
      |> Enum.reduce(state, &State.observe_agent_task_event(&2, child, &1, 2))
      |> State.observe_agent_task_event(
        self(),
        {:child_activity, "parent",
         %{key => child_request(key, {:ended, :completed}, "the original report")}},
        2
      )

    opened = Peek.open(state, 2, {"parent", key})
    ctx = opened |> Input.from_editor_state() |> Layout.put() |> Context.from_input()
    model = SubagentPeekBuilder.build(ctx)

    assert [{1, token, "identical brief", "Done"}] = model.steps
    assert model.pane.token == token
    assert model.pane.result == "the original report"
    refute model.pane.brief_open?

    assert {%{pane: %{brief_open?: true, brief: brief}}, _} =
             opened |> press(?z) |> press(?a) |> SubagentPeekBuilder.capture()

    assert brief =~ "Shared context for the original assignment"

    # Beside the file, the conversation sits under its one-row label; the peek has its own header and no label.
    {row, parent_col, parent_width, _} = model.parent_rect
    {peek_row, child_col, _, _} = model.peek_rect
    assert peek_row == row - 1
    assert child_col >= parent_col + parent_width
    assert AgentChatBuilder.build(ctx).visible?
    refute AgentChatBuilder.build(ctx).input_focused
  end

  test "the parent outcome wins over an idle reviewer, and a batch includes children without sessions" do
    state = with_conversation(["failed:one", "stopped:one", "batch:working"])

    %Subagent{pid: reviewer} =
      Tasks.subagent(state.agent_connection.tasks, {"parent", "failed:one"})

    activity = %{
      "failed:one" => child_request("failed:one", {:ended, :failed}, "Invalid review result"),
      "stopped:one" => child_request("stopped:one", {:ended, :cancelled}, "Stopped"),
      "batch:failed" => child_request("batch:failed", {:ended, :failed}, "Could not attach"),
      "batch:cancelled" =>
        child_request("batch:cancelled", {:ended, :cancelled}, "Never started"),
      "batch:working" => child_request("batch:working", :running),
      "unattached:one" => child_request("unattached:one", {:ended, :failed}, "Could not attach")
    }

    event = %ToolStart{
      tool_call_id: "task-unattached",
      invocation_key: call("unattached"),
      entry_id: 4,
      name: "task",
      args: %{}
    }

    state =
      state
      |> State.observe_agent_task_event(reviewer, {:status_changed, :thinking}, 1)
      |> State.observe_agent_task_event(reviewer, {:status_changed, :idle}, 2)
      |> State.observe_agent_task_event(self(), {:tool_started, event}, 2)
      |> State.observe_agent_task_event(self(), {:child_activity, "parent", activity}, 3)

    assert {%{
              steps: [
                {1, _, "identical brief", "Failed"},
                {2, _, "identical brief", "Stopped"},
                {3, batch, "3 subagents", "Working · 0 of 3 reports in · 1 failed · 1 stopped"},
                {4, "", "identical brief", "Failed"}
              ]
            }, nil} = SubagentPeekBuilder.capture(state)

    assert batch == Subagent.action_token({"parent", "batch:working"})

    assert {%{pane: %{state: :failed, result: "Invalid review result"}}, _} =
             state |> Peek.open(2, {"parent", "failed:one"}) |> SubagentPeekBuilder.capture()

    completed = %{
      "batch:working" => child_request("batch:working", {:ended, :completed}, "Report")
    }

    next =
      State.observe_agent_task_event(state, self(), {:child_activity, "parent", completed}, 4)

    assert {%{steps: steps}, nil} = SubagentPeekBuilder.capture(next)
    assert {3, batch, "3 subagents", "Failed · 1 of 3 reports in · 1 failed · 1 stopped"} in steps
  end

  test "a delayed sibling click cannot retarget a peek that no longer shows its source" do
    first = "batch:first"
    second = "batch:second"
    first_token = Subagent.action_token({"parent", first})
    second_token = Subagent.action_token({"parent", second})
    state = with_conversation([first, second])
    opcode = Opcodes.gui_action_subagent_peek_action()
    payload = <<0, 2::16, 0::16, byte_size(first_token)::16, first_token::binary, 0::64>>

    assert {:ok, {:subagent_peek_action, :started, 2, "", ^first_token, {0, 0}}} =
             GUI.decode_gui_action(opcode, payload)

    opened = Peek.click(state, :started, 2, "", first_token, {0, 0})
    peek = opened.workspace.windows.active
    stepped = Peek.click(opened, :sibling, peek, first_token, second_token, {0, 0})

    assert %Window{content: {:subagent_peek, {2, {"parent", ^second}}}} =
             Windows.active_struct(stepped.workspace.windows)

    assert Peek.click(stepped, :brief, peek, first_token, "", {0, 0}) == stepped
    assert :error = GUI.decode_gui_action(opcode, payload <> <<0>>)
  end

  test "a retained output click on the adjacent parent admits only its exact offer" do
    alias MingaAgent.Tool.Output
    alias MingaAgent.Tool.Output.{Range, Reference}
    alias MingaAgent.ToolCall
    alias MingaEditor.Agent.UIState.Panel

    key = "batch:selected"
    state = with_conversation([key])
    {:ok, token} = Reference.token("parent", String.duplicate("a", 32))

    {:ok, reference} =
      Reference.new(
        token: token,
        media_type: "text/plain",
        bytes: 3,
        sha256: Reference.digest("old")
      )

    {:ok, range} = Range.new(:full, :bytes, 0, 3, 3)
    {:ok, output} = Output.new("", :complete, range, reference: reference)
    call = ToolCall.new("call", "read_file", %{}) |> ToolCall.complete("", output)
    projection = Minga.Test.TranscriptFixture.projection([{:tool_call, call}])
    panel = Panel.install_transcript(state.workspace.agent_ui.panel, projection, :keep)
    state = Workflow.install_agent_panel(state, panel)
    epoch = state.workspace.agent_ui.connection.target.epoch
    offer = RetainedOutputTarget.offer({"parent", epoch, projection.generation}, 1, call)

    peek = Peek.open_latest(state, 2)
    child = peek.workspace.windows.active
    rejected = RetainedOutputTarget.open(peek, RetainedOutputTarget.new(<<0::128>>, 1))
    assert rejected.workspace.windows.active == child
    assert rejected.shell_runtime.state.modal == :none

    # A temporary buffer override can make the active peek's cursor source
    # disagree with its window. An otherwise valid offer must not open a picker.
    {:ok, %Window{content: {:buffer, source}}} = Windows.fetch(peek.workspace.windows, 1)
    buffers = Buffers.set_active_override(peek.workspace.buffers, source)
    mismatched = %{peek | workspace: SessionState.set_buffers(peek.workspace, buffers)}
    assert {:error, :cursor_source_mismatch} = WindowFocus.focus_result(mismatched, 2)
    refused = RetainedOutputTarget.open(mismatched, RetainedOutputTarget.new(offer, 1))
    assert refused.workspace.windows.active == child
    assert refused.shell_runtime.state.modal == :none

    assert refused.shell_runtime.state.notice.message ==
             "The displayed tool result changed or is no longer retained."

    opened = RetainedOutputTarget.open(peek, RetainedOutputTarget.new(offer, 1))
    assert opened.workspace.windows.active == 2
    assert child in WindowTree.leaves(opened.workspace.windows.tree)

    assert {:picker, %{picker_ui: %{context: %{message_id: 1, reference: ^reference}}}} =
             opened.shell_runtime.state.modal
  end

  test "a stale sibling submit cannot address the selected child or parent" do
    first = {"parent", "batch:first"}
    second = {"parent", "batch:second"}
    first_token = Subagent.action_token(first)
    second_token = Subagent.action_token(second)
    prompt = start_supervised!({Minga.Buffer, content: "parent draft"})
    state = with_conversation([elem(first, 1), elem(second, 1)])

    state =
      Workflow.install_agent_ui(
        state,
        UIState.attach_prompt_buffer(state.workspace.agent_ui, prompt)
      )

    peek = Peek.open_latest(state, 2)
    window = peek.workspace.windows.active

    editing =
      peek
      |> press(?i)
      |> then(&Composer.edit(&1, {window, first}, {:insert, "first draft"}))
      |> press(27)
      |> press(?])
      |> press(?])
      |> Peek.click(:compose, window, second_token, "", {0, 0})
      |> then(&Composer.edit(&1, {window, second}, {:insert, "second message"}))

    assert Peek.click(editing, :submit, window, first_token, "", {0, 0}) == editing
    submitted = press(editing, 13)
    assert_receive {:"$gen_call", parent, {:message_child, "batch:second", "second message"}}
    GenServer.reply(parent, :ok)
    assert_receive {:subagent_peek_sent, ^second, receipt, :ok}
    sent = Composer.sent(submitted, second, receipt, :ok)

    assert {"", _, false, nil} =
             Composer.presentation(sent.agent_connection.peek_composer, second)

    assert {"first draft", _, false, nil} =
             Composer.presentation(sent.agent_connection.peek_composer, first)

    assert Minga.Buffer.content(prompt) == "parent draft"
    refute_received {:"$gen_call", _, {:message_child, "batch:first", _}}
  end

  test "SubagentPeekBuilder shows host attribution in elapsed only for remote and mixed-host subagents" do
    parent = spawn_link(fn -> receive do: (:stop -> :ok) end)
    state = with_conversation(["batch:remote", "batch:local"], parent)
    state = Peek.open_latest(state, 2)

    # Mark batch:remote as hosted on "basement"
    remote_entry_pid =
      state.agent_connection.tasks.entries
      |> Enum.find_value(fn {pid, entry} ->
        if entry.spawn && entry.spawn.child_id == "batch:remote", do: pid
      end)

    state =
      %{
        state
        | agent_connection: %{
            state.agent_connection
            | tasks:
                MingaEditor.Agent.Tasks.follow(
                  state.agent_connection.tasks,
                  remote_entry_pid,
                  0,
                  host: "basement"
                )
          }
      }

    ctx = state |> Input.from_editor_state() |> Layout.put() |> Context.from_input()
    model = SubagentPeekBuilder.build(ctx)

    # Local sibling (batch:local opened latest) shows "· local" because tree is mixed
    assert model.pane.elapsed =~ "· local"

    state_remote = Peek.open(state, 2, {"parent", "batch:remote"})

    ctx_remote =
      state_remote |> Input.from_editor_state() |> Layout.put() |> Context.from_input()

    model_remote = SubagentPeekBuilder.build(ctx_remote)

    assert model_remote.pane.elapsed =~ "· basement"
  end

  test "SubagentPeekBuilder keeps all headings of a multi-section task in details.assignment" do
    parent = spawn_link(fn -> receive do: (:stop -> :ok) end)
    state = with_conversation(["batch:multi"], parent)

    task = """
    ## Objective

    Audit the remote-host indicator in narrow splits.

    ## Details

    Check macOS and GTK.
    """

    kickoff =
      MingaAgent.Subagent.AgentType.prompt(:scout, "Shared context across siblings.", task)

    child_pid =
      state.agent_connection.tasks.entries
      |> Enum.find_value(fn {pid, entry} ->
        if entry.spawn && entry.spawn.child_id == "batch:multi", do: pid
      end)

    entry = Map.fetch!(state.agent_connection.tasks.entries, child_pid)
    updated_entry = %{entry | spawn: %{entry.spawn | brief: task, kickoff: kickoff}}

    state = %{
      state
      | agent_connection: %{
          state.agent_connection
          | tasks: %{
              state.agent_connection.tasks
              | entries: Map.put(state.agent_connection.tasks.entries, child_pid, updated_entry)
            }
        }
    }

    state = Peek.open(state, 2, {"parent", "batch:multi"})
    {model, _source} = SubagentPeekBuilder.capture(state)

    assert model.pane.title == "Audit the remote-host indicator in narrow splits."
    assert model.details.assignment =~ "## Objective"
    assert model.details.assignment =~ "Audit the remote-host indicator in narrow splits."
    assert model.details.assignment =~ "## Details"
    assert model.details.assignment =~ "Check macOS and GTK."
  end

  defp with_conversation(keys, parent \\ self(), opts \\ []) do
    state = base_state([{:content, "another window"} | opts])

    snapshot = %ConnectionSnapshot{
      target: ConnectionTarget.new(parent, "parent", nil, make_ref()),
      credential_readiness: :checking,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    ui =
      state.workspace.agent_ui
      |> UIState.transition_chat({:conversation, parent})
      |> UIState.project_connection(snapshot)

    windows = state.workspace.windows
    {agent_id, windows} = Windows.allocate_id(windows)
    {:ok, tree} = WindowTree.split(windows.tree, 1, :vertical, agent_id)

    windows =
      windows
      |> Windows.set_tree(tree)
      |> Windows.add_window(
        Window.new_agent_chat(agent_id, "parent", state.frontend.terminal_viewport, 1)
      )

    workspace =
      state.workspace |> SessionState.set_windows(windows) |> SessionState.set_agent_ui(ui)

    entry = "parent" |> Conversation.new(ui) |> Conversation.attach(parent)

    state =
      %{state | workspace: workspace}
      |> Conversations.open(entry)
      |> Conversations.remember("parent")
      |> WindowFocus.focus(agent_id)

    state = State.follow_agent_task(state, parent, 0, title: "Parent")
    state = State.observe_agent_task_event(state, parent, {:connection_changed, snapshot}, 0)
    start_children(state, parent, keys)
  end

  # Each child is named "batch:call"; one `task` call per batch starts its children, in order.
  defp start_children(state, parent, children) do
    batches = children |> Enum.map(&batch/1) |> Enum.uniq()

    state =
      batches
      |> Enum.with_index(1)
      |> Enum.reduce(state, fn {batch, entry_id}, acc ->
        event = %ToolStart{
          tool_call_id: "task-" <> batch,
          invocation_key: call(batch),
          entry_id: entry_id,
          name: "task",
          args: %{}
        }

        State.observe_agent_task_event(acc, parent, {:tool_started, event}, 1)
      end)

    Enum.reduce(children, state, fn child, acc ->
      pid = spawn_link(fn -> receive do: (:stop -> :ok) end)

      handle =
        Handle.new(
          session_id: "session-" <> child,
          pid: pid,
          parent_pid: parent,
          task: "identical brief",
          kickoff: "Shared context for the original assignment\n\n## Task\n\nidentical brief",
          call: call(batch(child)),
          child_id: child
        )

      TaskWorkflow.follow_subagent(acc, handle)
    end)
  end

  defp child_request(key, status, result \\ nil),
    do: %{call: call(batch(key)), task: "identical brief", status: status, result: result}

  defp batch(child), do: child |> String.split(":") |> hd()
  defp call(batch), do: {"request", batch, "task-" <> batch}
end
