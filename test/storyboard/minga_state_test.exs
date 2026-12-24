defmodule Minga.Storyboard.MingaStateTest do
  @moduledoc """
  The modeline speaks Minga's state in the real editor: a session that starts with Minga working shows it in words, in the state's colour role, and keeps it there while which-key is open.
  """

  use ExUnit.Case, async: true

  import Minga.Test.Storyboard.Assertions

  alias Minga.Buffer.EditSource
  alias Minga.Test.Call
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.State.Windows
  alias MingaEditor.Shell.Traditional.NoticeWorkflow

  @moduletag :storyboard

  test "Minga working reads as working in the minga role, at rest and under which-key" do
    session = Session.start(minga: :thinking) |> Session.open_file()

    session |> Session.model() |> assert_state(:modeline, :working)

    session
    |> Session.press("SPC a (pause)")
    |> Session.model()
    |> assert_which_key("SPC a")
    |> assert_state(:modeline, :working)
  end

  test "a status that needs you shows one counted needs-you chip without duplicating Minga" do
    model = Session.start(minga: :approval_waiting) |> Session.open_file() |> Session.model()

    model
    |> assert_state(:modeline, :needs_you)
    |> assert_spoken_once(:modeline, :needs_you)
    |> assert_modeline_order([:mode, :file, :needs_you, :filetype, :position])

    needs_you = model |> Model.modeline_segments() |> Enum.find(&(&1.id == :needs_you))
    assert {needs_you.text, needs_you.state} == {"1 needs you", :needs_you}
    refute model |> Model.modeline_segments() |> Enum.any?(&(&1.id == :minga))
  end

  test "@ in the composer opens the likely files and the conversation keeps its layout" do
    entry = Registry.fetch!("minga.conversation.mention")
    session = Registry.drive(entry)
    model = Session.model(session)
    assert Registry.classify(model) == entry.id

    for check <- entry.checks do
      assert Check.run(check, model) == :ok, check.name
    end

    closed = session |> Session.press("esc") |> Session.model()
    assert closed.ui.agent_chat.prompt_completion == nil

    # Escape closes only the popup: the draft, mode and every other conversation fact stay.
    # The prompt presentation is a fresh identity for the next frame, not layout.
    # The composer's border goes back from the popup's keys to its own.
    unchanged =
      &Map.drop(Map.from_struct(&1.ui.agent_chat), [
        :prompt_completion,
        :prompt_presentation,
        :composer_hints
      ])

    assert unchanged.(closed) == unchanged.(model)
    assert {"⇥", "select"} in model.ui.agent_chat.composer_hints
    refute {"⇥", "select"} in closed.ui.agent_chat.composer_hints

    Session.stop(session)
  end

  test "/ in the composer lists the commands and the conversation keeps its layout" do
    entry = Registry.fetch!("minga.conversation.slash")
    session = Registry.drive(entry)
    model = Session.model(session)
    assert Registry.classify(model) == entry.id

    for check <- entry.checks do
      assert Check.run(check, model) == :ok, check.name
    end

    closed = session |> Session.press("esc") |> Session.model()
    assert closed.ui.agent_chat.prompt_completion == nil

    Session.stop(session)
  end

  test "/model in the composer groups models by provider and drills into thinking levels" do
    entry = Registry.fetch!("minga.conversation.model_completion")
    session = Registry.drive(entry)
    model = Session.model(session)
    assert Registry.classify(model) == entry.id

    for check <- entry.checks do
      result = Check.run(check, model)
      assert result == :ok, "#{check.name}: #{inspect(result)}"
    end

    levels_model = session |> Session.press("→") |> Session.model()
    assert Registry.classify(levels_model) == "minga.conversation.model_levels"

    for check <- Registry.fetch!("minga.conversation.model_levels").checks do
      result = Check.run(check, levels_model)
      assert result == :ok, "#{check.name}: #{inspect(result)}"
    end

    back_model = session |> Session.press("←") |> Session.model()
    assert Registry.classify(back_model) == entry.id

    closed = session |> Session.press("esc") |> Session.model()
    assert closed.ui.agent_chat.prompt_completion == nil

    Session.stop(session)

    alias Minga.Test.Storyboard.Explorer

    levels_entry = Registry.fetch!("minga.conversation.model_levels")

    assert %{to: "minga.conversation.model_levels", way_out: :ok} =
             Explorer.edge(entry, {"→", nil})

    assert %{to: "minga.conversation", way_out: :ok} = Explorer.edge(entry, {"↩", nil})
    assert %{to: "minga.conversation", way_out: :ok} = Explorer.edge(entry, {"esc", nil})

    assert %{to: "minga.conversation.model_completion", way_out: :ok} =
             Explorer.edge(levels_entry, {"←", nil})

    assert %{to: "minga.conversation", way_out: :ok} = Explorer.edge(levels_entry, {"↩", nil})
    assert %{to: "minga.conversation", way_out: :ok} = Explorer.edge(levels_entry, {"esc", nil})
  end

  test "Reject all names the task and choices through both reach paths" do
    entry = Registry.fetch!("minga.reject_all.confirm")
    keyboard = Registry.drive(entry)
    model = Session.model(keyboard)

    for check <- entry.checks do
      assert Check.run(check, model) == :ok, check.name
    end

    refute :minibuffer in (keyboard |> Session.press("esc") |> Session.model()).surfaces
    Session.stop(keyboard)

    click = Session.start(entry.start)
    buffer = EditorCase.active_buffer(click.ctx)
    before = Minga.Buffer.content(buffer)
    click = Enum.reduce(entry.click_reach, click, &Session.click(&2, &1))
    model = Session.model(click)
    assert Registry.classify(model) == entry.id

    for check <- entry.checks do
      assert Check.run(check, model) == :ok, check.name
    end

    assert Minga.Buffer.content(buffer) == before
    refute :minibuffer in (click |> Session.press("esc") |> Session.model()).surfaces
    assert Minga.Buffer.content(buffer) == before
    Session.stop(click)
  end

  test "Reject all removes the two task edits and its created file but preserves the exact human bytes" do
    entry = Registry.fetch!("minga.reject_all.confirm")

    local_only =
      Session.fixture_project()
      |> Path.join(Session.default_file())
      |> File.read!()
      |> String.replace(
        ~S'text: String.trim_trailing(text, "\n")',
        ~S'text: String.trim_trailing(text, "\n") |> String.trim_trailing("\r")',
        global: false
      )

    for action <- [:keyboard, :pointer] do
      session = Registry.drive(entry)
      created = Path.join(session.root, "lib/ledger/workspace/usage_limit.ex")

      try do
        assert File.read!(created) == "# Plan limit\n"
        assert File.read!(session.file) != local_only
        model = Session.model(session)

        session =
          case action do
            :keyboard ->
              Session.press(session, "y")

            :pointer ->
              Session.click(
                session,
                {:gui_action,
                 %MingaEditor.Target{
                   surface: :command_completion,
                   intent: :accept,
                   generation: model.ui.minibuffer.generation,
                   item_id: "Yes"
                 }}
              )
          end

        refute :minibuffer in Session.model(session).surfaces

        # Reject all writes the files after the prompt closes, and says so when every write has returned.
        state =
          EditorCase.wait_until(
            session.ctx,
            fn state ->
              message = NoticeWorkflow.message(state)
              is_binary(message) and message =~ ~r/rejected/i
            end,
            message: "expected Reject all to report its result"
          )

        assert NoticeWorkflow.message(state) =~ ~r/^Rejected /
        assert File.read!(session.file) == local_only
        refute File.exists?(created)
      after
        Session.stop(session)
      end
    end
  end

  test "counted Keep all and Save then reject reach their distinct confirmation scenarios" do
    for {from, key, expected, prompt} <- [
          {"minga.review.buffer", "Y", "minga.review.keep_all.confirm",
           "Keep all 2 changes in 2 files? Kept changes stay marked until your next commit."},
          {"minga.whichkey", "u", "minga.reject_all.confirm",
           "Save 1 file, then reject 3 changes in 2 files from “Clarify the plan limit message”? Your edits stay."}
        ] do
      session = Registry.drive(from)

      try do
        model = session |> Session.press(key) |> Session.model()
        assert model.minibuffer_prompt == prompt
        assert model.ui.minibuffer.mode == :review_confirm
        assert Registry.classify(model) == expected
      after
        Session.stop(session)
      end
    end
  end

  test "the blocked tool shortcut selects a step and Escape closes the folder question" do
    session = Registry.drive("minga.conversation.folder_recovery")
    picker = Session.press(session, "SPC : agent_folder_recovery RET")
    assert :picker in Session.model(picker).surfaces

    question = Session.press(picker, "↩")
    assert :minibuffer in Session.model(question).surfaces

    after_cancel = question |> Session.press("esc") |> Session.model()
    refute :minibuffer in after_cancel.surfaces
    assert Registry.fetch!("minga.conversation.folder_recovery").recognize.(after_cancel)
  end

  test "blocked undo offers exact review keys in the shared modeline" do
    blocked =
      Session.start(
        content: "base\n",
        review_edits: [
          {{0, 0}, 4, "local", EditSource.user()},
          {{0, 0}, 5, "proof", EditSource.minga("fixture-task", "blocking-step")}
        ]
      )
      |> Session.press("u")

    model = Session.model(blocked)
    assert model.echo == "Undo blocked: Minga …task/…step"
    actions = model.ui.status_bar.data.message_actions
    assert Enum.map(actions, &{&1.key, &1.label}) == [{"SPC a d", "Reject"}, {"SPC a y", "Keep"}]

    kept = Session.press(blocked, "SPC a y")
    message = "Kept the blocking Minga change"
    EditorCase.wait_until(kept.ctx, &(NoticeWorkflow.message(&1) == message))
    assert Session.model(kept).echo == message
  end

  test "the task review reaches its tree, confirmation, diff, empty, and completed views" do
    for id <-
          ~w(minga.review.buffer minga.review.keep_all.confirm minga.review.all_decided minga.review.empty minga.review.diff_inline) do
      entry = Registry.fetch!(id)
      session = Registry.drive(entry)

      try do
        model = Session.model(session)
        assert Registry.classify(model) == id

        for check <- entry.checks do
          result = Check.run(check, model)
          assert result == :ok, "#{id}: #{check.name}: #{inspect(result)}\n#{model.review_text}"
        end
      after
        Session.stop(session)
      end
    end
  end

  test "empty Review's recovery rows and global leaders run the offered commands" do
    for {keys, surface} <- [
          {"↩", :tasks_drawer},
          {"j ↩", :minibuffer},
          {"SPC a l", :tasks_drawer},
          {"SPC a t", :minibuffer}
        ] do
      session = Registry.drive("minga.review.empty")

      try do
        model = session |> Session.press(keys) |> Session.model()
        assert surface in model.surfaces

        case surface do
          :tasks_drawer -> assert model.ui.tasks_drawer.focused?
          :minibuffer -> assert model.minibuffer_prompt =~ "New background agent ›"
        end
      after
        Session.stop(session)
      end
    end
  end

  test "Review modeline names the focused review and then its actual source file" do
    session = Registry.drive("minga.review.buffer")

    try do
      review = Session.model(session)
      segments = Model.modeline_segments(review)
      assert %{text: "*minga-review*"} = Enum.find(segments, &(&1.id == :filename))
      assert %{text: "2 to review"} = Enum.find(segments, &(&1.id == :minga))
      refute Enum.any?(segments, &(&1.id in [:filetype, :needs_you]))

      source = session |> Session.press("↩") |> Session.model()
      segments = Model.modeline_segments(source)
      assert %{text: name} = Enum.find(segments, &(&1.id == :filename))
      assert name =~ Path.basename(Session.default_file())
      assert %{text: "Elixir"} = Enum.find(segments, &(&1.id == :filetype))
      assert %{text: "2 to review"} = Enum.find(segments, &(&1.id == :minga))
      assert Enum.any?(segments, &(&1.id == :change))
      refute Enum.any?(segments, &(&1.id == :needs_you))
    after
      Session.stop(session)
    end
  end

  test "a sole working task opens directly from the modeline and refuses stale inspector actions" do
    session = Registry.drive("minga.review.buffer") |> Session.press("↩")

    try do
      alias MingaAgent.Session.ConnectionSnapshot
      alias MingaAgent.Session.ConnectionTarget
      alias MingaEditor.Agent.UIState
      alias MingaEditor.Agent.TaskWorkflow
      alias MingaEditor.Agent.FileEventWorkflow
      alias MingaEditor.Shell.Traditional.Workflow
      alias MingaEditor.State.{Conversation, Conversations}

      ctx = session.ctx
      first = Enum.find(Model.modeline_segments(Session.model(session)), &(&1.id == :minga))
      assert first.text == "2 to review"
      assert first.target == :task_review

      reviewed_id = MingaEditor.Agent.WorkspaceStatus.modeline_id(EditorCase.editor_state(ctx))

      assert {:ok, %{session: reviewed_session}} =
               Conversations.fetch(EditorCase.editor_state(ctx), reviewed_id)

      reviewed_conversation = make_ref()
      old_file = "/tmp/modeline-old-file.ex"
      new_file = "/tmp/modeline-background-file.ex"
      other_file = "/tmp/modeline-other-file.ex"

      other_id = "other-modeline-goal"
      other = start_supervised!({Minga.Test.StubServer, []}, id: :other_modeline_goal)

      Call.replace_state(ctx.editor, fn state ->
        {:ok, reviewed_entry} = Conversations.fetch(state, reviewed_id)
        reviewed_target = ConnectionTarget.new(reviewed_session, reviewed_id, nil, make_ref())

        connection =
          %{state.workspace.agent_ui.connection | target: reviewed_target}
          |> ConnectionSnapshot.project_conversation(reviewed_conversation)

        reviewed_ui =
          reviewed_entry.ui
          |> UIState.project_connection(connection)
          |> FileEventWorkflow.project_file_activity(reviewed_id, old_file)

        target = ConnectionTarget.new(other, other_id, nil, make_ref())

        other_connection =
          %{connection | target: target} |> ConnectionSnapshot.project_conversation(make_ref())

        ui =
          UIState.project_connection(UIState.new(), other_connection)
          |> FileEventWorkflow.project_file_activity(other_id, other_file)

        state
        |> Conversations.put_ui(reviewed_id, reviewed_ui)
        |> Conversations.open(Conversation.new(other_id, ui) |> Conversation.attach(other))
        |> TaskWorkflow.follow(other, session_id: other_id, title: "A different goal")
        |> Conversations.remember(other_id)
        |> Workflow.install_agent_ui(ui)
      end)

      minga = Enum.find(Model.modeline_segments(Session.model(session)), &(&1.id == :minga))
      assert minga.target == first.target
      assert minga.state == :done
      assert minga.text == first.text
      refute minga.label =~ "A different goal"

      # The other conversation remains selected while the reviewed task edits another file.
      send(ctx.editor, {:agent_event, reviewed_session, {:status_changed, :thinking}})

      send(
        ctx.editor,
        {:agent_event, reviewed_session,
         {:file_changed, reviewed_conversation, new_file, "before", "after", "edit-2", "edit"}}
      )

      send(
        ctx.editor,
        {:agent_event, reviewed_session,
         {:file_changed, make_ref(), "/tmp/stale-file.ex", "before", "after", "stale", "edit"}}
      )

      send(ctx.editor, {:agent_event, reviewed_session, {:display_status_changed, :thinking}})
      state = EditorCase.editor_state(ctx)
      assert state.last_conversation == other_id
      assert {:ok, reviewed_entry} = Conversations.fetch(state, reviewed_id)

      assert MingaEditor.Agent.Activity.current_file(
               reviewed_entry.ui.activity,
               MingaEditor.Agent.Activity.task_author(reviewed_id)
             ) == {Minga.Buffer.file_identity(new_file), new_file}

      assert MingaEditor.Agent.Activity.current_file(
               state.workspace.agent_ui.activity,
               MingaEditor.Agent.Activity.task_author(other_id)
             ) == {Minga.Buffer.file_identity(other_file), other_file}

      working = Enum.find(Model.modeline_segments(Session.model(session)), &(&1.id == :minga))
      assert working.target == {:open_agent_conversation, reviewed_id}
      assert working.state == :working
      assert working.text == "1 working"
      assert working.label =~ Path.basename(new_file)

      session =
        Session.click(
          session,
          {:gui_action, {:execute_command, "open_agent_conversation:" <> other_id}}
        )

      refute Conversations.focused_id(EditorCase.editor_state(ctx))

      # More must retain the exact task action, not reduce it to the generic split command.
      alias MingaEditor.HoverPopup

      session = Session.click(session, {:gui_action, {:execute_command, "inspect_modeline"}})
      popup = EditorCase.editor_state(ctx).shell_runtime.state.hover_popup
      assert popup.focused

      task_link =
        Enum.find(2..(tuple_size(popup.links) + 1), fn id ->
          match?(
            {:modeline, %{segment: %{target: {:open_agent_conversation, ^reviewed_id}}}},
            HoverPopup.link_at(popup, id)
          )
        end)

      assert is_integer(task_link)

      # The captured occurrence becomes stale when this background task changes its working path.
      latest_file = "/tmp/modeline-latest-background-file.ex"

      send(
        ctx.editor,
        {:agent_event, reviewed_session,
         {:file_changed, reviewed_conversation, latest_file, "before", "after", "edit-3", "edit"}}
      )

      _ = EditorCase.editor_state(ctx)

      session =
        Session.click(
          session,
          {:gui_action, {:hover_open_action, popup.offer_id, {:link, task_link}}}
        )

      assert EditorCase.editor_state(ctx).shell_runtime.state.hover_popup.offer_id ==
               popup.offer_id

      refute Conversations.focused_id(EditorCase.editor_state(ctx))

      session = Session.press(session, "q")

      # Combined More carries the same exact task and an independent notice recovery.
      alias MingaEditor.RenderModel.UI.EmptyStateBuilder
      alias MingaEditor.Shell.Traditional.NoticeWorkflow

      Call.replace_state(ctx.editor, fn state ->
        NoticeWorkflow.publish(
          state,
          "Independent recovery",
          EmptyStateBuilder.next_steps([{:inline_ask, "ask Minga"}])
        )
      end)

      [action] = Session.model(session).ui.status_bar.data.message_actions

      session =
        Session.click(
          session,
          {:gui_action, {:execute_command, "inspect_modeline_notice:" <> action.id}}
        )

      fresh = EditorCase.editor_state(ctx).shell_runtime.state.hover_popup

      fresh_link =
        Enum.find(2..(tuple_size(fresh.links) + 1), fn id ->
          match?(
            {:modeline, %{segment: %{target: {:open_agent_conversation, ^reviewed_id}}}},
            HoverPopup.link_at(fresh, id)
          )
        end)

      assert is_integer(fresh_link)
      assert HoverPopup.copy_text(fresh) =~ Path.basename(latest_file)
      assert HoverPopup.copy_text(fresh) =~ "Notice and next steps: Independent recovery"
      assert {:modeline, {:notice, _}} = HoverPopup.link_at(fresh, 2)

      Call.replace_state(ctx.editor, &NoticeWorkflow.publish(&1, "Replacement recovery"))

      session =
        Session.click(session, {:gui_action, {:hover_open_action, fresh.offer_id, {:link, 2}}})

      refute Session.model(session).ui.picker.visible?

      assert EditorCase.editor_state(ctx).shell_runtime.state.hover_popup.offer_id ==
               fresh.offer_id

      refute Conversations.focused_id(EditorCase.editor_state(ctx))

      session =
        Session.click(
          session,
          {:gui_action, {:hover_open_action, fresh.offer_id, {:link, fresh_link}}}
        )

      assert Conversations.focused_id(EditorCase.editor_state(ctx)) == reviewed_id

      # Once inside the conversation, the modeline chip switches to the Agents drawer and never closes the conversation.
      inside = Enum.find(Model.modeline_segments(Session.model(session)), &(&1.id == :minga))
      assert inside.text == "1 working"
      assert inside.target == :agent_tasks

      _session =
        Session.click(
          session,
          {:gui_action, {:execute_command, "open_agent_conversation:" <> reviewed_id}}
        )

      assert Conversations.focused_id(EditorCase.editor_state(ctx)) == reviewed_id
    after
      Session.stop(session)
    end
  end

  test "attribution and both act-menu paths open the exact conversation beside their source" do
    for {scenario, key} <- [
          {"minga.hover.attribution", "↩"},
          {"minga.act_menu", "o"},
          {"minga.act_menu.filtered", "↩"}
        ] do
      session = Registry.drive(scenario)

      try do
        ctx = session.ctx
        source = EditorCase.active_window_id(ctx)
        buffer = EditorCase.active_window_buffer(ctx)
        cursor = Minga.Buffer.cursor(buffer)

        opened = Session.press(session, key)
        windows = EditorCase.editor_state(opened.ctx).workspace.windows

        assert %{content: {:agent_chat, "plan-limit"}, launched_from: ^source} =
                 Windows.active_struct(windows)

        assert {:ok, %{content: {:buffer, ^buffer}, cursor: ^cursor}} =
                 Windows.fetch(windows, source)

        Session.press(opened, "q")
        assert EditorCase.active_window_id(ctx) == source
        assert Minga.Buffer.cursor(buffer) == cursor
      after
        Session.stop(session)
      end
    end
  end
end
