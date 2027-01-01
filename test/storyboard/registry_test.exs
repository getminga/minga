defmodule Minga.Storyboard.RegistryTest do
  @moduledoc """
  Every designed scenario has a registry entry, every built entry drives the real editor into its scenario, and every built scenario matches its design checks.
  """

  use ExUnit.Case, async: true

  import Minga.Test.Storyboard.Assertions, only: [assert_errors_name_next_step: 1]

  alias Minga.Buffer
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Explorer
  alias Minga.Test.Storyboard.Inventory
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Render
  alias Minga.Test.Storyboard.Session

  @moduletag :storyboard

  @designed Inventory.designed_ids()
  @action_states ["needs_you", "waiting", "failed", "done"]

  describe "registry and inventory agree" do
    test "every designed scenario has a registry entry" do
      ids = MapSet.new(Registry.entries(), & &1.id)
      missing = Enum.reject(Inventory.designed_ids(), &MapSet.member?(ids, &1))

      assert missing == [],
             "designed scenarios without a registry entry (add a builder or Entry.pending/3): #{inspect(missing)}"
    end

    test "every registry entry names a scenario in the inventory, once" do
      ids = Enum.map(Registry.entries(), & &1.id)
      unknown = Enum.reject(ids, &match?({:ok, _}, Inventory.fetch(&1)))

      assert unknown == [],
             "registry entries with no scenario in scenarios.toml: #{inspect(unknown)}"

      assert ids -- Enum.uniq(ids) == [],
             "duplicate registry entries: #{inspect(ids -- Enum.uniq(ids))}"
    end

    test "every pending entry and pending check names an issue" do
      for entry <- Registry.entries(), issue <- Entry.waiting_on(entry) do
        assert is_integer(issue) and issue > 0, "#{entry.id} waits on #{inspect(issue)}"
      end
    end

    test "prints the pending list" do
      designed = MapSet.new(Inventory.designed_ids())
      entries = Enum.filter(Registry.entries(), &MapSet.member?(designed, &1.id))
      {implemented, rest} = Enum.split_with(entries, &Entry.implemented?/1)
      {partial, pending} = Enum.split_with(rest, &Entry.built?/1)

      IO.puts(pending_report(implemented, partial, pending))
      assert length(implemented) + length(partial) + length(pending) == MapSet.size(designed)
    end
  end

  @tag scenario: "edit.working"
  test "the visible edit chip opens the exact task without using the current conversation" do
    Explorer.with_session(fn -> Registry.drive("edit.working") end, fn session ->
      assert %{minga_cursor: %{target: target}} = Session.model(session).window

      opened = Session.click(session, {:gui_action, {:execute_command, target}})
      state = Minga.Test.EditorCase.editor_state(opened.ctx)
      assert MingaEditor.State.Conversations.focused_id(state) == "limits"
    end)
  end

  @tag scenario: "edit.working.parallel"
  test "parallel edit chips show each agent goal and activate their exact conversations" do
    Explorer.with_session(fn -> Registry.drive("edit.working.parallel") end, fn session ->
      cursors = Session.model(session).window.minga_cursors

      assert Enum.sort(Enum.map(cursors, & &1.label)) == [
               "Add retry handling",
               "Update the usage limit"
             ]

      retry = Enum.find(cursors, &(&1.label == "Add retry handling"))
      opened = Session.click(session, {:gui_action, {:execute_command, retry.target}})
      state = Minga.Test.EditorCase.editor_state(opened.ctx)
      assert MingaEditor.State.Conversations.focused_id(state) == "retry"
    end)
  end

  @tag scenario: "errors.config_error"
  test "recovery exits are exercised unless they need the real loader or server" do
    config = Registry.fetch!("errors.config_error")
    lsp = Registry.fetch!("errors.lsp_failed")

    for {entry, keys} <- [{config, "SPC f p"}, {config, "esc"}, {lsp, "esc"}] do
      assert {^keys, _command} =
               probe = Enum.find(Explorer.probes(entry), &match?({^keys, _}, &1))

      assert %{to: "edit.plain"} = Explorer.edge(entry, probe)
    end

    assert {"SPC h r", :reload_config} in Explorer.probes(config)
    assert {"SPC c l r", :lsp_restart} in Explorer.probes(lsp)
    assert %{to: :skipped} = Explorer.edge(config, {"SPC h r", :reload_config})
    assert %{to: :skipped} = Explorer.edge(lsp, {"SPC c l r", :lsp_restart})
  end

  @tag scenario: "errors.lsp_failed"
  test "the Details shortcut focuses the failure reason without clearing the problem" do
    session = Registry.drive("errors.lsp_failed")

    try do
      model = session |> Session.press("SPC c l i") |> Session.model()
      card = Model.popover_card(model, :hover)
      assert %{offer: offer, focused?: true, blocks: blocks} = card
      assert offer > 0

      text = Enum.map_join(blocks, "\n", &Model.popover_block_text/1)

      assert text =~ "LSP Servers"
      assert text =~ "{:server_exited, 1}"

      assert session |> Session.press("esc") |> Session.model() |> Registry.classify() ==
               "errors.lsp_failed"
    after
      Session.stop(session)
    end
  end

  @tag scenario: "code.hover.focused"
  test "scrolling focused hover exposes the final link from both code and diagnostics" do
    for entry <- ["code.hover.focused", "code.diagnostics.hover"] do
      session = Registry.drive(entry)

      try do
        focused =
          if entry == "code.diagnostics.hover", do: Session.press(session, "K"), else: session

        assert focused |> Session.model() |> Registry.classify() == "code.hover.focused"
        model = focused |> Session.press("j j j j j j j j j j j j") |> Session.model()

        card = Model.popover_card(model, :hover)
        assert %{offer: offer, focused?: true, blocks: blocks} = card
        assert offer > 0
        assert Model.popover_action(card, "actions") != nil

        assert Enum.any?(blocks, fn block ->
                 Enum.any?(
                   block.spans,
                   &match?(%{text: "ripgrep JSON output reference", link_id: id} when id > 0, &1)
                 )
               end),
               "the final documentation link was not reachable from #{entry}"
      after
        Session.stop(session)
      end
    end
  end

  @tag scenario: "code.diagnostics.hover"
  test "the wrapped diagnostic leads the compact hover and focus and Actions retain its source" do
    alias Minga.Test.Storyboard.Render

    for {width, height} <- [{80, 24}, {120, 40}], theme <- Render.themes() do
      session =
        Registry.drive("code.diagnostics.hover",
          width: width,
          height: height,
          theme: theme,
          rendering: :enabled,
          capabilities: Render.capabilities(:tui)
        )

      try do
        model = Session.model(session)
        card = Model.popover_card(model, :hover)

        assert %{focused?: false, blocks: blocks} = card
        assert Model.popover_action(card, "actions") != nil
        assert Model.popover_action(card, "open") == nil

        assert [heading, first, continuation | _] = blocks
        assert Model.popover_block_text(heading) == "▌ Warning · Expert"
        assert Model.popover_block_text(first) =~ "Function parse_rg_json_line/1"
        assert Model.popover_block_text(continuation) =~ "Ledger.Search.ProjectSearch"

        view = Map.take(model.window, [:cursor, :top, :left])
        focused = session |> Session.press("K") |> Session.model()
        focused_card = Model.popover_card(focused, :hover)
        assert %{focused?: true} = focused_card
        assert Model.popover_action(focused_card, "actions") != nil
        scrolled = session |> Session.press("j j j j j j j j j j j j") |> Session.model()

        assert Enum.any?(Model.popover_card(scrolled, :hover).blocks, fn block ->
                 Enum.any?(block.spans, &(&1.text == "ripgrep JSON output reference"))
               end)

        closed = session |> Session.press("q") |> Session.model()
        assert Model.popover_card(closed, :hover).offer == 0
        assert Map.take(closed.window, [:cursor, :top, :left]) == view

        action = session |> Session.press("K g.") |> Session.model()
        assert Model.popover_card(action, :hover).offer == 0

        assert [%{label: "Fix", detail: detail, section: "This diagnostic"}] =
                 action.ui.act_menu.lead

        assert detail =~ "parse_rg_json_line/1"

        assert Map.take(action.window, [:cursor, :top, :left]) == view
      after
        Session.stop(session)
      end
    end
  end

  @tag scenario: "code.diagnostics.in_file"
  test "diagnostic navigation moves the inline message and ordinary motion clears it" do
    session = Registry.drive("code.diagnostics.in_file", rendering: :enabled)

    try do
      messages = fn session ->
        session |> Session.screen_text() |> Enum.filter(&String.contains?(&1, "Expert:"))
      end

      assert [error] = messages.(session)
      assert error =~ "col: 0,  Expert: The pattern %{col: 0} can never match"

      session = Session.press(session, "] e")
      assert [warning] = messages.(session)
      assert warning =~ ~s(flags, root\) do  Expert: variable "flags" is unused)
      assert session |> Session.model() |> Registry.classify() == "code.diagnostics.in_file"

      session = Session.press(session, "[ e")
      assert messages.(session) == [error]
      session = Session.press(session, "j j")
      assert messages.(session) == []
      assert session |> Session.model() |> Registry.classify() == "edit.plain"
    after
      Session.stop(session)
    end
  end

  @tag scenario: "minga.conversation.stopped"
  test "the focused queue takes precedence over the underlying stopped conversation" do
    Explorer.with_session(
      fn -> Registry.drive("minga.conversation.stopped") end,
      fn session ->
        queue = session |> Session.press("SPC m q") |> Session.model()
        assert Registry.classify(queue) == "minga.queue"
      end
    )
  end

  @tag scenario: "search.project.no_results"
  test "each wider project search row runs its own query and offers the newly included matches" do
    for {keys, query, count} <- [
          {"↩", "limit_lable -- -u", 1},
          {"⌃J ↩", "limit_lable -- --hidden", 1},
          {"⌃J ⌃J ↩", "limit_lable -- -uu", 2}
        ] do
      Explorer.with_session(fn -> Registry.drive("search.project.no_results") end, fn session ->
        model = session |> Session.press(keys) |> Session.model()
        assert Registry.classify(model) == "search.project"
        assert model.ui.picker.query == query
        assert model.ui.picker.filtered_count == count
      end)
    end
  end

  @tag scenario: "search.project"
  test "the designed project search Control-Q exit exports the captured location" do
    Explorer.with_session(fn -> Registry.drive("search.project") end, fn session ->
      model = session |> Session.press("⌃Q") |> Session.model()
      assert Registry.classify(model) == "search.quickfix"
      drawer = Enum.find(model.ui.structured_lists, &(&1.surface_id == :quickfix))
      assert drawer.focused?
      assert drawer.title == "Quickfix"
      assert drawer.subtitle =~ "1 · from "
      assert [%{title: label}] = Minga.RenderModel.UI.StructuredList.rows(drawer)
      assert label == "lib/ledger/search/project_search.ex:244"
    end)
  end

  @tag scenario: "minga.reject_all.confirm"
  test "a pending Reject all cannot stop a second editor preparing the same review" do
    rejection = Registry.fetch!("minga.reject_all.confirm")
    task = rejection.start[:review_task][:id]
    assert {:ok, halt} = Minga.Buffer.CancellationGate.begin_task_halt(task)

    try do
      Explorer.with_session(fn -> Registry.drive("minga.review.buffer") end, fn session ->
        model = Session.model(session)
        assert model.review_text =~ "Unreviewed · 2 changes / 2 files"
        assert model.review_text =~ "Kept · 2 changes"
      end)
    after
      Minga.Buffer.CancellationGate.end_task_halt(halt)
    end
  end

  @tag scenario: "minga.sessions_sidebar"
  test "clicking a local session previews it, but Open session moves focus to the conversation" do
    start = fn -> Registry.drive("minga.sessions_sidebar", rendering: :enabled) end

    Explorer.with_session(start, fn session ->
      title = "Run the session test suite"
      preview = Session.click(session, {:sessions_row, title})
      model = Session.model(preview)
      assert Registry.classify(model) == "minga.session_resume"

      sidebar = Model.sessions_sidebar(model)
      row = Enum.find(sidebar.rows, &(&1.title == title))
      assert row.id == sidebar.selected_id

      opened =
        preview
        |> Session.click({:sessions_row, title, "act_menu"})
        |> click_action("Open session")
        |> Session.model()

      assert opened.focus.surface == :agent
      assert Registry.classify(opened) == "minga.conversation"
    end)
  end

  @tag scenario: "files.switcher"
  test "opening the same file in a split and closing it restores the original window" do
    for action <- [:keyboard, :pointer] do
      Explorer.with_session(fn -> Registry.drive("files.switcher") end, fn session ->
        original = Minga.Test.EditorCase.active_window_buffer(session.ctx)
        split = session |> open_file_split(action) |> Session.model()
        assert [_] = split.ui.split_separators.verticals
        assert split.focus.surface == :editor
        refute split.focus.window_id == session.home_window
        assert Minga.Test.EditorCase.active_window_buffer(session.ctx) == original

        returned = session |> Session.press("SPC w d") |> Session.model()
        assert returned.ui.split_separators.verticals == []
        assert Explorer.resting_in_home_window?(session, returned)
      end)
    end
  end

  defp open_file_split(session, :keyboard), do: Session.press(session, "⌃V")

  defp open_file_split(session, :pointer) do
    picker = Session.model(session).ui.picker

    row =
      Enum.find(
        picker.items,
        &(&1.group == "Pinned" and String.ends_with?(&1.label, " retry_two.ex"))
      )

    target = {:picker, picker.activation_generation, row.activation_id}

    session
    |> Session.click({:gui_action, {:act_menu_target, target}})
    |> click_action("Open in a split")
  end

  defp click_action(session, label) do
    menu = Session.model(session).ui.act_menu
    matches? = &(&1.label == label)
    choice = Enum.find(menu.lead, matches?) || Enum.find(menu.rows, matches?)
    assert choice, "expected #{label} in the row's context menu"
    Session.click(session, {:gui_action, {:act_menu_action, menu.id, choice.id}})
  end

  @tag scenario: "minga.conversation.provider_overloaded"
  test "the displayed provider Retry returns to the conversation without sending the newer draft" do
    Explorer.with_session(
      fn -> Registry.drive("minga.conversation.provider_overloaded") end,
      fn session ->
        before = Session.model(session)

        assert %{prompt: draft, send_error_recovery: %{offer: offer, message_id: message_id}} =
                 before.ui.agent_chat

        state = EditorCase.editor_state(session.ctx)
        agent = MingaEditor.State.Conversations.session(state)

        user_messages = Enum.filter(MingaAgent.Session.messages(agent), &(elem(&1, 0) == :user))
        assert [{:user, "Explain the layout of this page."}] = user_messages

        session =
          Session.click(
            session,
            {:gui_action, {:surface_action, 198, offer, "retry", message_id}}
          )

        state =
          EditorCase.wait_until(
            session.ctx,
            fn state ->
              is_nil(Session.model(session, state).ui.agent_chat.send_error_recovery) and
                {:assistant, "Recovered answer."} in MingaAgent.Session.messages(agent)
            end,
            observe: [agent],
            message: "expected the displayed Retry to finish the original request"
          )

        model = Session.model(session, state)
        assert Registry.classify(model) == "minga.conversation.whole_window"
        assert model.ui.agent_chat.prompt == draft

        assert Enum.filter(MingaAgent.Session.messages(agent), &(elem(&1, 0) == :user)) ==
                 user_messages
      end
    )
  end

  @tag scenario: "start.onboarding.extras.failed"
  test "Retry failed explains a missing saved setup without dismissing the wizard" do
    Explorer.with_session(
      fn -> Registry.drive("start.onboarding.extras.failed") end,
      fn session ->
        Session.click(session, {:gui_action, {:surface_action, 194, 1, "retry_failed", 0}})

        Minga.Test.EditorCase.wait_until(session.ctx, fn state ->
          not match?(
            {:onboarding, %{finish: %{phase: :running}}},
            state.shell_runtime.state.modal
          )
        end)

        finish = Session.model(session).ui.onboarding.finish
        assert finish.status_text == "Saved file changed before retry"
        assert finish.recovery_text =~ "Could not read saved"
        refute finish.can_retry?
        assert finish.can_continue_to_home?

        session = Session.press(session, "↩")
        assert Explorer.resting_in_home_window?(session, Session.model(session))
      end
    )
  end

  @tag scenario: "files.project_find"
  test "Enter and a row click open the exact project file offered by the finder" do
    entry = Registry.fetch!("files.project_find")

    for action <- [:keyboard, :pointer] do
      Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
        original = Minga.Test.EditorCase.active_window_buffer(session.ctx)
        assert {:ok, original_path} = Minga.Project.Root.canonical_path(session.file)

        assert {:ok, ^original_path} =
                 Minga.Project.Root.canonical_path(Minga.Buffer.file_path(original))

        model = Session.model(session)
        assert Registry.classify(model) == entry.id
        assert model.focus.surface == :picker

        picker = model.ui.picker

        assert %{load_status: :ready, empty: nil, enter_selects?: true, filtered_count: 2} =
                 picker

        assert %{activation_id: id, label: label, description: "lib"} =
                 Enum.at(picker.items, picker.selected_index)

        assert id != 0 and id == picker.selected_item_id
        [_, filename] = String.split(label, " ", parts: 2)
        assert filename in ["retry_one.ex", "retry_two.ex"]
        relative = Path.join("lib", filename)

        assert {:ok, expected} =
                 Minga.Project.Root.canonical_path(Path.join(session.root, relative))

        assert File.read!(expected) == relative <> "\n"
        refute original_path == expected

        opened =
          case action do
            :keyboard ->
              Session.press(session, "↩")

            :pointer ->
              Session.click(
                session,
                {:gui_action, {:picker_item_activate, picker.activation_generation, id}}
              )
          end

        assert Registry.classify(Session.model(opened)) == "edit.plain"
        buffer = Minga.Test.EditorCase.active_window_buffer(opened.ctx)
        assert Minga.Buffer.file_path(buffer) == expected
      end)
    end
  end

  @tag scenario: "minga.conversation.background_job"
  test "the background job retained output picker and View output button open the exact finished run" do
    entry = Registry.fetch!("minga.conversation.background_job")

    for fe <- [:macos, :gtk4] do
      Explorer.with_session(
        fn -> Registry.drive(entry, capabilities: Render.capabilities(fe)) end,
        fn session ->
          model = Session.model(session)
          assert model.mode == :normal
          refute model.ui.agent_chat.input_focused

          choosing = Session.press(session, "go")
          picker = Session.model(choosing)
          assert picker.focus.surface == :picker
          assert picker.picker_title == "View output from completed step"

          assert [
                   %{label: "Checks passed", description: "mix credo --strict · step " <> _},
                   %{
                     label: "Tests failed · exit 1",
                     description:
                       "mix test test/minga_agent/session_job_notice_test.exs · step " <> _
                   }
                 ] = picker.ui.picker.items

          # Clicking View output on the failed job row opens that exact run's retained output directly.
          [{failed_id, failed_offer}] =
            Enum.flat_map(model.ui.agent_chat.resident_messages, fn
              {id, {:tool_call, %{step: "Tests failed · exit 1", retained_output_offer: offer}},
               _}
              when is_binary(offer) ->
                [{id, offer}]

              {id, {:tool_call, %{step: "Tests failed · exit 1", retained_output_offer: offer}}}
              when is_binary(offer) ->
                [{id, offer}]

              {id,
               {:styled_tool_call, %{step: "Tests failed · exit 1", retained_output_offer: offer},
                _}, _}
              when is_binary(offer) ->
                [{id, offer}]

              {id,
               {:styled_tool_call, %{step: "Tests failed · exit 1", retained_output_offer: offer},
                _}}
              when is_binary(offer) ->
                [{id, offer}]

              _other ->
                []
            end)

          target = MingaEditor.Agent.RetainedOutputTarget.new(failed_offer, failed_id)

          detail =
            choosing
            |> Session.press("esc")
            |> Session.click({:gui_action, {:agent_read_retained_output, target}})
            |> Session.settle()

          detail_model = Session.model(detail)
          assert detail_model.focus.surface == :picker
          assert detail_model.picker_title == "Retained tool output"
        end
      )
    end
  end

  @tag scenario: "minga.conversation.source_link"
  test "the source picker and filename open the same completed edit and return to the draft" do
    entry = Registry.fetch!("minga.conversation.source_link")

    for action <- [:keyboard, :pointer] do
      Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
        session =
          session
          |> Session.press("i")
          |> Session.paste("An unsent follow-up")
          |> Session.press("esc")

        model = Session.model(session)
        assert model.mode == :normal
        assert model.ui.agent_chat.input_focused

        [{id, offer}] =
          Enum.flat_map(model.ui.agent_chat.resident_messages, fn
            {id, {:tool_call, %{source_link: {offer, "retry.ex"}}}, _} -> [{id, offer}]
            {id, {:styled_tool_call, %{source_link: {offer, "retry.ex"}}, _}, _} -> [{id, offer}]
            _other -> []
          end)

        opened =
          case action do
            :keyboard ->
              transcript = Session.press(session, "esc")
              transcript_model = Session.model(transcript)
              assert transcript_model.mode == :normal
              assert transcript_model.focus.surface == :agent
              refute transcript_model.ui.agent_chat.input_focused

              choosing = Session.press(transcript, "gf")
              picker = Session.model(choosing)

              assert picker.focus.surface == :picker
              assert picker.picker_title == "Open source from completed step"

              assert [%{label: "lib/retry.ex", description: "Edited · step " <> step}] =
                       picker.ui.picker.items

              assert step == Integer.to_string(id)
              assert picker.ui.picker.enter_selects?
              Session.press(choosing, "↩")

            :pointer ->
              target = MingaEditor.Agent.TranscriptSourceTarget.new(offer, id)
              Session.click(session, {:gui_action, {:agent_open_transcript_source, target}})
          end

        assert Registry.classify(Session.model(opened)) == "edit.plain"
        state = Minga.Test.EditorCase.editor_state(opened.ctx)

        assert %{content: {:buffer, buffer}} =
                 MingaEditor.Session.State.active_window_struct(state.workspace)

        assert {:ok, path} =
                 Minga.Project.Root.canonical_path(Path.join(session.root, "lib/retry.ex"))

        assert Minga.Buffer.file_path(buffer) == path
        assert File.read!(path) =~ "reason != :usage_limit_reached"

        returned = opened |> Session.press("SPC a v") |> Session.model()
        assert returned.ui.agent_chat.prompt == "An unsent follow-up"
      end)
    end
  end

  @tag scenario: "minga.conversation.source_link"
  test "q in transcript Normal closes the completed conversation and restores source focus" do
    Explorer.with_session(
      fn -> Registry.drive("minga.conversation.source_link") end,
      fn session ->
        closed = session |> Session.press("q") |> Session.model()
        refute closed.ui.agent_chat.visible?
        assert closed.focus.window_id == session.home_window
        assert Registry.classify(closed) == "edit.plain"
      end
    )
  end

  @tag scenario: "minga.conversation.source_link"
  test "the verified edit source remains available after either review decision" do
    for {decision, expected} <- [
          {"y", "reason != :usage_limit_reached"},
          {"n", "def retry?(_reason), do: true"}
        ] do
      Explorer.with_session(
        fn ->
          Session.start(
            file_name: "lib/retry.ex",
            content: "defmodule Retry do\n  def retry?(_reason), do: true\nend\n",
            conversation: [
              verified_source?: true,
              prompt: "Do not retry when the plan limit is reached.",
              turn: :completed
            ]
          )
          |> Session.press("SPC a v esc")
        end,
        fn session ->
          reviewed = Session.press(session, "SPC a r")
          decided = Session.press(reviewed, decision)

          assert Session.model(decided).review_text =~
                   ~r/Nothing left to decide\.|Kept ·|Rejected ·/

          returned = Session.press(decided, "q")

          [{id, offer}] =
            Enum.flat_map(Session.model(returned).ui.agent_chat.resident_messages, fn
              {id, {:tool_call, %{source_link: {offer, "retry.ex"}}}, _} ->
                [{id, offer}]

              {id, {:styled_tool_call, %{source_link: {offer, "retry.ex"}}, _}, _} ->
                [{id, offer}]

              _other ->
                []
            end)

          target = MingaEditor.Agent.TranscriptSourceTarget.new(offer, id)
          opened = Session.click(returned, {:gui_action, {:agent_open_transcript_source, target}})
          state = Minga.Test.EditorCase.editor_state(opened.ctx)

          assert %{content: {:buffer, buffer}} =
                   MingaEditor.Session.State.active_window_struct(state.workspace)

          assert {:ok, path} =
                   Minga.Project.Root.canonical_path(Path.join(opened.root, "lib/retry.ex"))

          assert {:ok, ^path} = Minga.Project.Root.canonical_path(Minga.Buffer.file_path(buffer))
          assert Minga.Buffer.content(buffer) =~ expected
        end
      )
    end
  end

  @tag scenario: "minga.question"
  test "the composer keeps focus until you answer from the needs-you task row" do
    entry = Registry.fetch!("minga.question")
    [open_sidebar, choose_question] = entry.click_reach

    for activate <- [:keyboard, :pointer] do
      Explorer.with_session(fn -> Session.start(entry.start) end, fn session ->
        model = Session.model(session)

        assert %{input_focused: true, pending_question: %{focused: false, offer: offer}} =
                 model.ui.agent_chat

        session = Session.click(session, open_sidebar)
        sidebar = Minga.Test.Storyboard.Model.sessions_sidebar(Session.model(session))
        assert sidebar != nil and sidebar.focused?

        session =
          case activate do
            :keyboard -> Session.press(session, "↩")
            :pointer -> Session.click(session, choose_question)
          end

        model = Session.model(session)
        assert Registry.classify(model) == entry.id
        assert %{focused: true, offer: ^offer} = model.ui.agent_chat.pending_question

        model = session |> Session.press("esc") |> Session.model()

        assert %{input_focused: true, pending_question: %{focused: false, offer: ^offer}} =
                 model.ui.agent_chat

        assert Enum.any?(
                 Minga.Test.Storyboard.Model.modeline_segments(model),
                 &match?(%{state: :needs_you}, &1)
               )
      end)
    end
  end

  @tag scenario: "minga.question"
  test "later leaves a way out and an intentional decline resolves the question" do
    entry = Registry.fetch!("minga.question")

    for key <- ["esc", "n"] do
      assert %{to: "minga.conversation", way_out: :ok} = Explorer.edge(entry, {key, nil})
    end
  end

  for id <- ["settings.extension_panels", "settings.extension_panels.refreshed"] do
    @panel_scene id
    @tag scenario: id
    test "#{id} is a resting view only while the file editor is ready for normal editing" do
      replay = fn -> Registry.drive(@panel_scene) end

      Explorer.with_session(replay, fn session ->
        home = session.home_window
        model = Session.model(session)
        assert %{mode: :normal, focus: %{surface: :editor, window_id: ^home}} = model
        assert Registry.classify(model) == @panel_scene
        assert Explorer.way_out(session, replay, model) == :ok

        buffer = EditorCase.active_window_buffer(session.ctx)
        assert is_pid(buffer)
        assert Buffer.file_path(buffer) == session.file
        {before, {row, column}} = Buffer.content_and_cursor(buffer)
        lines = String.split(before, "\n")
        <<prefix::binary-size(^column), suffix::binary>> = Enum.fetch!(lines, row)
        expected = lines |> List.replace_at(row, prefix <> "Z" <> suffix) |> Enum.join("\n")

        inserting = session |> Session.press("i") |> Session.model()
        assert %{mode: :insert, focus: %{surface: :editor, window_id: ^home}} = inserting
        refute Registry.classify(inserting) == @panel_scene

        edited = session |> Session.press("Z esc") |> Session.model()
        assert EditorCase.active_window_buffer(session.ctx) == buffer
        assert Buffer.content(buffer) == expected
        assert %{mode: :normal, focus: %{surface: :editor, window_id: ^home}} = edited
        assert Registry.classify(edited) == @panel_scene
      end)
    end
  end

  describe "built scenarios" do
    for entry <- Registry.built() do
      @id entry.id

      @tag scenario: entry.id
      test "#{entry.id} is reached by its key path and matches its design checks" do
        assert_built_scenario(Registry.fetch!(@id))
      end
    end
  end

  @spec assert_built_scenario(Entry.t()) :: term()
  defp assert_built_scenario(entry) do
    for {opts, variant} <- Enum.with_index(drive_options(entry.id)) do
      replay = fn -> Registry.drive(entry, opts) end

      Explorer.with_session(replay, fn session ->
        model = Session.model(session)
        classified = Registry.classify(model)

        assert classified == entry.id,
               "#{entry.id} via #{inspect(entry.reach)} classified as #{inspect(classified)}: " <>
                 Model.signature(model)

        assert_design_checks(entry, model)
        assert_first_variant(variant, entry, session, replay, model)
      end)
    end
  end

  @spec assert_design_checks(Entry.t(), Model.t()) :: :ok
  defp assert_design_checks(%Entry{checks: []}, _model), do: :ok

  defp assert_design_checks(entry, model) do
    failures =
      for %Check{pending: nil} = check <- entry.checks,
          {:error, message} <- [Check.run(check, model)],
          do: "#{check.name}: #{message}"

    assert failures == [],
           "#{entry.id} differs from its design:\n" <> Enum.join(failures, "\n")

    promoted =
      for %Check{pending: issue} = check <- entry.checks,
          issue != nil,
          Check.run(check, model) == :ok,
          do: "#{check.name} (##{issue})"

    assert promoted == [],
           "#{entry.id}: pending checks now pass; make them active with Check.new/2: #{inspect(promoted)}"

    :ok
  end

  @spec assert_first_variant(
          non_neg_integer(),
          Entry.t(),
          Session.t(),
          (-> Session.t()),
          Model.t()
        ) ::
          term()
  defp assert_first_variant(0, entry, session, replay, model) do
    assert_reached_frame(entry, model)

    if Registry.selection() == :all do
      assert_actionable_frame(entry, model)
      assert_way_out(entry, session, replay, model)
    end
  end

  defp assert_first_variant(_variant, _entry, _session, _replay, _model), do: :ok

  test "desktop-only onboarding scenarios are driven with explicit supported desktop capabilities" do
    assert drive_options("start.onboarding.keys") == [
             [capabilities: Render.capabilities(:macos)],
             [capabilities: Render.capabilities(:gtk4)]
           ]

    assert drive_options("start.onboarding.appearance") == [
             [capabilities: Render.capabilities(:macos)],
             [capabilities: Render.capabilities(:gtk4)]
           ]

    assert drive_options("start.onboarding.ai") == [
             [capabilities: Render.capabilities(:macos)],
             [capabilities: Render.capabilities(:gtk4)]
           ]

    assert drive_options("start.onboarding.integrations") == [
             [capabilities: Render.capabilities(:macos)],
             [capabilities: Render.capabilities(:gtk4)]
           ]

    assert drive_options("start.onboarding.integrations.no_harnesses") == [
             [capabilities: Render.capabilities(:macos)],
             [capabilities: Render.capabilities(:gtk4)]
           ]

    assert drive_options("start.onboarding.integrations.invalid_ssh") == [
             [capabilities: Render.capabilities(:macos)],
             [capabilities: Render.capabilities(:gtk4)]
           ]

    for id <- [
          "start.onboarding.extras",
          "start.onboarding.extras.running",
          "start.onboarding.extras.failed",
          "start.onboarding.extras.saved_for_next_launch",
          "start.onboarding.extras.success"
        ] do
      assert drive_options(id) == [
               [capabilities: Render.capabilities(:macos)],
               [capabilities: Render.capabilities(:gtk4)]
             ]
    end

    assert drive_options("edit.plain") == [[]]
  end

  @spec assert_reached_frame(Entry.t(), Model.t()) :: :ok
  defp assert_reached_frame(entry, model) do
    if entry.id in @designed and Registry.selected?(entry.id) do
      for target <- Render.targets(entry.id), do: Render.fitted_target(target, model)
    end

    :ok
  end

  defp assert_way_out(_entry, _session, _replay, %Model{
         ui: %{onboarding: %{visible?: true, finish: %{phase: :running}}}
       }),
       do: :ok

  defp assert_way_out(entry, session, _replay, %Model{
         ui: %{onboarding: %{visible?: true, finish: finish}}
       })
       when finish.can_open_home? or finish.can_continue_to_home? do
    model =
      session
      |> Session.click({:gui_action, {:surface_action, 194, 1, "open_home", 0}})
      |> Session.model()

    assert Explorer.resting_in_home_window?(session, model),
           "#{entry.id} does not return Home through its finish action"
  end

  defp assert_way_out(entry, session, replay, model) do
    assert Explorer.way_out(session, replay, model) == :ok, "#{entry.id} has no way out"
  end

  @spec assert_actionable_frame(Entry.t(), Model.t()) :: :ok
  defp assert_actionable_frame(entry, model) do
    if Enum.any?(Inventory.fetch!(entry.id)["states"], &(&1 in @action_states)) do
      assert focused_action_surface?(model) or visible_recovery_action?(model),
             "#{entry.id} shows a state that needs action without offering one: #{Model.signature(model)}"
    end

    assert_errors_name_next_step(model)
    :ok
  end

  defp focused_action_surface?(model) do
    model.which_key != nil or Model.open?(model, :picker) or Model.open?(model, :minibuffer) or
      composer_ready?(model) or saved_conversation_action?(model) or
      onboarding_offers_action?(model) or
      sessions_sidebar_offers_action?(model) or structured_list_offers_action?(model) or
      drawer_offers_action?(model) or peek_offers_action?(model)
  end

  defp visible_recovery_action?(model) do
    notification_offers_action?(model) or modeline_offers_action?(model) or
      review_offers_action?(model) or transcript_offers_action?(model)
  end

  defp saved_conversation_action?(%Model{focus: %{surface: :agent}, ui: %{agent_chat: chat}}) do
    match?(
      %{visible?: true, lifecycle: {:disconnected, _, label}, prompt_presentation: offer}
      when is_binary(label) and label != "" and is_integer(offer) and offer > 0,
      chat
    )
  end

  defp saved_conversation_action?(%Model{}), do: false

  defp composer_ready?(%Model{focus: %{surface: :agent}, mode: :insert}), do: true
  defp composer_ready?(%Model{}), do: false

  defp onboarding_offers_action?(%Model{
         ui: %{onboarding: %{visible?: true, nav: nav, finish: finish}}
       }) do
    (nav.can_back? and nav.back_label != "") or (nav.can_next? and nav.next_label != "") or
      nav.skip_label != "" or finish.can_open_home? or finish.can_continue_to_home? or
      finish.can_retry?
  end

  defp onboarding_offers_action?(%Model{}), do: false

  defp sessions_sidebar_offers_action?(model) do
    match?(%{offer: offer, focused?: true} when offer > 0, Model.sessions_sidebar(model))
  end

  defp structured_list_offers_action?(%Model{ui: %{structured_lists: lists}})
       when is_list(lists) do
    Enum.any?(lists, fn
      %{offer: offer, focused?: true, controls: controls, hints: hints, empty: empty}
      when offer > 0 ->
        controls != [] or hints != [] or match?(%{actions: [_ | _]}, empty)

      _ ->
        false
    end)
  end

  defp structured_list_offers_action?(%Model{}), do: false

  defp drawer_offers_action?(%Model{
         ui: %{tasks_drawer: %{visible?: true, focused?: true, rows: rows}}
       }),
       do: Enum.any?(rows, &(&1.actions != []))

  defp drawer_offers_action?(%Model{}), do: false

  defp peek_offers_action?(%Model{
         ui: %{subagent_peek: %{pane: %{focused?: true, sending?: false}}}
       }),
       do: true

  defp peek_offers_action?(%Model{}), do: false

  defp notification_offers_action?(%Model{ui: %{notifications: %{items: items}}}),
    do: Enum.any?(items, &match?(%{actions: [_ | _]}, &1))

  defp notification_offers_action?(%Model{}), do: false

  defp modeline_offers_action?(model) do
    Enum.any?(Model.modeline_segments(model), fn
      %{state: :needs_you, target: target, key: key} -> target != nil and key != ""
      _other -> false
    end)
  end

  defp review_offers_action?(%Model{
         review_text: text,
         focus: %{surface: :editor},
         ui: %{task_review: %{nodes: nodes}}
       })
       when is_binary(text) do
    Enum.any?(nodes, fn node ->
      Enum.any?(node.fields, fn field ->
        field.action in [{:command, :task_review_keep}, {:command, :task_review_close}]
      end)
    end)
  end

  defp review_offers_action?(%Model{}), do: false

  # Source links and retained output buttons in the committed conversation are explicit offers.
  defp transcript_offers_action?(%Model{
         focus: %{surface: :agent},
         mode: :normal,
         ui: %{agent_chat: %{input_focused: false, resident_messages: messages}},
         conversation: %{blocks: blocks}
       }) do
    Enum.any?(blocks, &match?({:source_link, _, _}, &1)) or
      Enum.any?(messages, fn
        {_id, {:tool_call, %{retained_output_offer: offer}}} ->
          is_binary(offer)

        {_id, {:tool_call, %{retained_output_offer: offer}}, _pres} ->
          is_binary(offer)

        {_id, {:styled_tool_call, %{retained_output_offer: offer}, _lines}} ->
          is_binary(offer)

        {_id, {:styled_tool_call, %{retained_output_offer: offer}, _lines}, _pres} ->
          is_binary(offer)

        _other ->
          false
      end)
  end

  defp transcript_offers_action?(%Model{}), do: false

  @spec drive_options(String.t()) :: [keyword()]
  defp drive_options(id) do
    if Render.desktop_only?(id) do
      for frontend <- Render.desktop_frontends(id),
          do: [capabilities: Render.capabilities(frontend)]
    else
      [[]]
    end
  end

  @spec pending_report([Entry.t()], [Entry.t()], [Entry.t()]) :: String.t()
  defp pending_report(implemented, partial, pending) do
    by_issue =
      pending
      |> Enum.group_by(fn %Entry{status: {:pending, issue, _}} -> issue end, & &1.id)
      |> Enum.sort()
      |> Enum.map(fn {issue, ids} -> "  ##{issue}: #{Enum.join(ids, ", ")}" end)

    partial_lines =
      for entry <- partial do
        waits = entry |> Entry.waiting_on() |> Enum.map_join(", ", &"##{&1}")
        "  #{entry.id} (design checks pending #{waits})"
      end

    """

    Storyboard: #{length(implemented)} implemented, #{length(partial)} built with pending design checks, #{length(pending)} pending
    Implemented: #{Enum.map_join(implemented, ", ", & &1.id)}
    Built, checks pending:
    #{Enum.join(partial_lines, "\n")}
    Pending surfaces, by ticket:
    #{Enum.join(by_issue, "\n")}
    """
  end
end
