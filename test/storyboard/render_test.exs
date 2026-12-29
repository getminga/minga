defmodule Minga.Storyboard.RenderTest do
  @moduledoc """
  The storyboard renders (#4036): every built scenario through the real render pipeline.

  The text-grid tests drive each scenario at every terminal size in every theme. A theme changes colours, never the grid, so every theme must draw the same grid. What the grid shows is judged by the render comparison against main (`docs/design/storyboard.md`, "Renders and baselines"), not by a committed snapshot, so an intended change never needs a baseline commit.

  The export tests write the packet transcripts the Go TUI and the macOS frontend replay. When `renders.py render --check` runs the suite, the text-grid tests export the TUI transcripts from the sessions they already drove.

  A filtered run (`scripts/check_storyboard --only PATTERN`, see `Registry.selection/0`) skips the tests of the scenarios it did not select and draws no journey strips.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Test.Call
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Inventory
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.QuestionProvider
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Render
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.Shell.Traditional.SignatureHelpWorkflow
  alias MingaEditor.SignatureHelp

  @moduletag :storyboard

  @designed Inventory.designed_ids()
  @built for entry <- Registry.built(), entry.id in @designed, do: entry.id

  for id <- @built, {cols, rows} <- Render.tui_sizes(id) do
    @id id
    @size "#{cols}x#{rows}"
    @tag scenario: id
    @tag skip: Registry.skip_unselected(id)
    test "#{id} draws the same text grid in every theme at #{cols}x#{rows}" do
      assert_theme_grids_match(@id, @size)
    end
  end

  @spec assert_theme_grids_match(String.t(), String.t()) :: term()
  defp assert_theme_grids_match(id, size) do
    [first | _] = themes = Render.themes()
    target = Enum.find(Render.targets(), &(&1.frontend == :tui and &1.size == size))
    transcripts = grid_transcripts_dir()

    grids =
      for theme <- themes do
        target = %{target | theme: theme}

        session =
          if transcripts do
            Render.drive(id, target)
          else
            Render.drive_grid(id, target, &press_grid_reach/2)
          end

        try do
          grid = Session.screen_text(session)

          assert Session.highlighted?(session) or
                   not Session.highlight_expected?(session),
                 "#{id} renders without syntax highlighting for a supported file type"

          if transcripts, do: Render.export_capture!(transcripts, id, session, target)
          {theme, grid}
        after
          Session.stop(session)
        end
      end

    {^first, reference} = hd(grids)

    for {theme, grid} <- tl(grids) do
      assert grid == reference,
             "#{id} at #{size} draws a different grid in #{theme} than in #{first}:\n" <>
               grid_difference(reference, grid)
    end
  end

  @tag skip: Registry.skip_unselected("minga.review.buffer")
  test "the same review render target shows the new file on every replay" do
    target = Enum.find(Render.targets(), &(&1.frontend == :tui and &1.size == "120x40"))

    [first, replayed] =
      for _ <- 1..2 do
        session = Render.drive("minga.review.buffer", target)

        try do
          assert Session.model(session).review_text =~ "usage_limit.ex  new · 1"
          Session.screen_text(session)
        after
          Session.stop(session)
        end
      end

    assert replayed == first
  end

  @tag skip: Registry.skip_unselected("minga.conversation")
  test "closing a conversation restores the full terminal grid" do
    target = Enum.find(Render.targets(), &(&1.frontend == :tui and &1.size == "80x24"))
    target = Map.put(target, :theme, :astrodark)

    session =
      Render.drive("minga.conversation", target, ["esc esc SPC a v"], "conversation-close")

    refute Minga.Test.Storyboard.Model.open?(Session.model(session), :agent_chat)

    assert Enum.count(Session.screen_text(session)) == 24
    Session.stop(session)
  end

  @tag scenario: "code.signature_help"
  @tag :storyboard_export
  @tag skip: Registry.skip_unselected("code.signature_help")
  test "captures short docs, late-argument overflow, and focused signature details on both frontends" do
    for target <- Render.strip_targets() do
      session =
        Session.start(
          content: "defmodule Fixture do\n  probe\nend\n",
          root: Render.project_root("code.signature_help", target),
          capabilities: Render.capabilities(target.frontend),
          height: target.grid_rows,
          width: target.cols,
          theme: target.theme,
          rendering: :enabled,
          record_packets: true
        )
        |> Session.open_file()

      buffer = EditorCase.active_window_buffer(session.ctx)

      Session.press(session, [{:key, ?2, 0}, {:key, ?G, 0}, {:key, ?A, 0}, {:key, ?(, 0}])
      present_signature(session, buffer, 0)
      capture_signature_state(session, target, "code.signature_help.short")

      Session.press(session, Enum.map(~c"0,0,0,0,", &{:key, &1, 0}))
      present_signature(session, buffer, 4)
      capture_signature_state(session, target, "code.signature_help.overflow")

      Session.press(session, [{:key, ?k, MingaEditor.Input.mod_ctrl()}])
      caret = Minga.Buffer.cursor(buffer)
      Session.press(session, [{:key, 57_363, 0}])
      model = Session.model(session)
      assert %{offer: 0} = Model.popover_card(model, :signature_help)
      hover = Model.popover_card(model, :hover)
      assert %{offer: offer, focused?: true, blocks: [first | _]} = hover
      assert offer > 0
      assert Model.popover_block_text(first) =~ "strings argument detail line 1"
      capture_signature_state(session, target, "code.signature_help.details")

      Session.press(session, "q")
      assert %{offer: 0} = Model.popover_card(Session.model(session), :hover)
      assert Minga.Buffer.cursor(buffer) == caret
      Session.stop(session)
    end
  end

  @tag scenario: "minga.question"
  @tag :storyboard_export
  @tag skip: Registry.skip_unselected("minga.question")
  test "captures the full four-step question and its long typed answer" do
    entry =
      "minga.question"
      |> Registry.fetch!()
      |> Minga.Test.Storyboard.Entry.with_start_options(
        conversation: QuestionProvider.conversation(:long)
      )

    [reset, where | _] = QuestionProvider.questions(:long)
    answer = QuestionProvider.long_answer()

    for target <- Render.strip_targets() do
      session = Render.drive(entry, target, ["j j"], "minga.question.long")

      try do
        model = Session.model(session)
        assert Registry.classify(model) == "minga.question"
        card = model.ui.agent_chat.pending_question
        offer = card.offer
        assert card.focused and card.highlight == 2 and card.step == 0
        assert card.prompt == reset["prompt"]

        assert Enum.map(card.options, &{&1.label, &1.description}) ==
                 Enum.map(reset["options"], &{&1["label"], &1["description"]})

        assert card.steps == [
                 {"Reset time", false},
                 {"Where", true},
                 {"Retry", false},
                 {"Tests", false}
               ]

        assert card.submit_label == "Submit · 1 of 4 answered"
        capture_question_state(session, target, "minga.question.long")

        session =
          session |> Session.press("TAB i") |> Session.paste(answer) |> Session.await_frame()

        card = Session.model(session).ui.agent_chat.pending_question
        assert card.focused and card.editing and card.multi_select
        assert card.offer == offer
        assert card.step == 1 and card.highlight == 3
        assert card.prompt == where["prompt"]

        assert Enum.map(card.options, &{&1.label, &1.description}) ==
                 Enum.map(where["options"], &{&1["label"], &1["description"]})

        assert Enum.map(card.options, &{&1.recommended, &1.checked}) ==
                 [{true, true}, {false, false}, {false, false}]

        assert card.typed == answer and card.cursor == String.length(answer)
        capture_question_state(session, target, "minga.question.typed")
      after
        Session.stop(session)
      end
    end
  end

  @spec capture_question_state(Session.t(), Render.target(), String.t()) :: :ok
  defp capture_question_state(session, target, name) do
    if dir = System.get_env("MINGA_STORYBOARD_OUT") do
      Render.export_capture!(Path.join(dir, "transcripts"), name, session, target)
    end

    :ok
  end

  defp present_signature(session, buffer, index) do
    editor = session.ctx.editor
    {row, col} = Minga.Buffer.cursor(buffer)
    help = SignatureHelp.from_response(signature_response(index), row + 1, col + 4)
    Call.replace_state(editor, &SignatureHelpWorkflow.show(&1, help))
    MingaEditor.render(editor)
  end

  defp signature_response(index) do
    labels = ["FIRST", "SECOND", "THIRD", "FOURTH", "LATE_TARGET"]

    signatures =
      for overload <- ["numbers", "strings"] do
        details = Enum.map_join(1..30, "\n", &"#{overload} argument detail line #{&1}")
        docs = %{0 => "First argument.", 4 => details}

        parameters =
          for {label, position} <- Enum.with_index(labels) do
            %{"label" => label, "documentation" => Map.get(docs, position, "")}
          end

        %{
          "label" => "probe(#{Enum.join(labels, ", ")}) #{overload}",
          "parameters" => parameters
        }
      end

    %{"signatures" => signatures, "activeSignature" => 0, "activeParameter" => index}
  end

  defp capture_signature_state(session, target, name) do
    if out = System.get_env("MINGA_STORYBOARD_OUT") do
      session = Session.await_frame(session)
      dir = Path.join([out, "transcripts", name])
      File.mkdir_p!(dir)
      transcript = Render.transcript(name, target, Session.packets(session))
      File.write!(Path.join(dir, Render.file_name(target)), JSON.encode!(transcript))
    end
  end

  # One export test per scenario keeps each test short and lets them run side by side.
  for %{id: id} <- Render.exported_scenarios() do
    @id id
    @tag :storyboard_export
    @tag scenario: id
    @tag skip: Registry.skip_unselected(id)
    test "exports the transcripts of #{id} when MINGA_STORYBOARD_OUT is set" do
      assert_scenario_exports(@id)
    end
  end

  @spec assert_scenario_exports(String.t()) :: term()
  defp assert_scenario_exports(id) do
    with dir when is_binary(dir) <- System.get_env("MINGA_STORYBOARD_OUT") do
      shared_grid_capture? = id in @built and not is_nil(grid_transcripts_dir())
      scenario_targets = Render.targets(id)

      # The grid tests record only the standard terminal sizes, so an extra terminal target is exported here.
      targets =
        if shared_grid_capture? do
          Enum.reject(scenario_targets, &(&1.frontend == :tui and &1 in Render.targets()))
        else
          scenario_targets
        end

      :ok = Render.export_scenario!(dir, Registry.fetch!(id), targets)

      # Shared captures are checked after both producers finish, not in ExUnit's execution order.
      unless shared_grid_capture? do
        assert length(File.ls!(Path.join([dir, "transcripts", id]))) == length(targets)
      end
    end
  end

  # One test per journey strip, so each stays short and they run side by side. A filtered run draws no journey strips:
  # they are not scenarios, and their frames cross many of them.
  for name <- Render.journey_names() do
    @journey name
    @tag :storyboard_export
    @tag skip: Registry.selection() != :all && "a filtered Storyboard run draws no journey strips"
    test "exports the strip of the #{name} journey when MINGA_STORYBOARD_OUT is set" do
      assert_journey_exports(@journey)
    end
  end

  @spec assert_journey_exports(String.t()) :: term()
  defp assert_journey_exports(name) do
    with dir when is_binary(dir) <- System.get_env("MINGA_STORYBOARD_OUT") do
      journey = Render.export_journey!(dir, name)

      for frame <- journey["frames"] do
        files = File.ls!(Path.join([dir, "transcripts", frame["name"]]))
        assert length(files) == length(Render.strip_targets())
      end

      if name == "review and keep a change", do: assert_review_confirm_rows(dir, journey)
    end
  end

  # The manifest lists every journey's frames without drawing them again; the strip tests above write their transcripts.
  @tag :storyboard_export
  test "exports the manifest when MINGA_STORYBOARD_OUT is set" do
    with dir when is_binary(dir) <- System.get_env("MINGA_STORYBOARD_OUT") do
      :ok = Render.export_manifest!(dir)
      manifest = dir |> Path.join("manifest.json") |> File.read!() |> JSON.decode!()
      assert length(manifest["scenarios"]) == length(@designed)
      assert "edit.whichkey.leader" in manifest["platform_dependent_scenarios"]
      assert "start.empty.cua" in manifest["platform_dependent_scenarios"]
      assert "start.open_dir.home.cua" in manifest["platform_dependent_scenarios"]
      assert "start.onboarding.keys" in manifest["platform_dependent_scenarios"]
      assert "start.onboarding.appearance" in manifest["platform_dependent_scenarios"]
      assert "start.onboarding.ai" in manifest["platform_dependent_scenarios"]
      assert "start.onboarding.ai.oauth_waiting" in manifest["platform_dependent_scenarios"]
      assert "start.onboarding.ai.oauth_failed" in manifest["platform_dependent_scenarios"]
      assert "start.onboarding.ai.gateway_verifying" in manifest["platform_dependent_scenarios"]
      assert "start.onboarding.ai.gateway_failed" in manifest["platform_dependent_scenarios"]
      assert "start.onboarding.integrations" in manifest["platform_dependent_scenarios"]

      assert "start.onboarding.integrations.no_harnesses" in manifest[
               "platform_dependent_scenarios"
             ]

      assert "start.onboarding.integrations.invalid_ssh" in manifest[
               "platform_dependent_scenarios"
             ]

      assert "start.onboarding.extras" in manifest["platform_dependent_scenarios"]
      assert "start.onboarding.extras.running" in manifest["platform_dependent_scenarios"]
      assert "start.onboarding.extras.failed" in manifest["platform_dependent_scenarios"]

      assert "start.onboarding.extras.saved_for_next_launch" in manifest[
               "platform_dependent_scenarios"
             ]

      assert "start.onboarding.extras.success" in manifest["platform_dependent_scenarios"]

      assert_manifest_journeys(manifest, Registry.selection())
    end
  end

  for scenario <- ["start.empty.cua", "start.open_dir.home.cua"] do
    @tag scenario: scenario
    @tag skip: Registry.skip_unselected(scenario)
    test "#{scenario} emits ⌃ shortcuts and zero ⌘ glyphs on :gtk4" do
      scenario = unquote(scenario)
      assert scenario in Render.platform_dependent_scenarios()

      gtk4_target = Enum.find(Render.targets(scenario), &(&1.frontend == :gtk4))
      gtk4_session = Render.drive(scenario, gtk4_target)

      try do
        gtk4_packets = Session.packets(gtk4_session)
        assert Enum.any?(gtk4_packets, &(:binary.match(&1, "⌃") != :nomatch))
        assert Enum.all?(gtk4_packets, &(:binary.match(&1, "⌘") == :nomatch))
      after
        Session.stop(gtk4_session)
      end
    end
  end

  test "desktop-only target selection excludes terminal targets for onboarding and preserves them elsewhere" do
    for scenario <- [
          "start.onboarding.keys",
          "start.onboarding.appearance",
          "start.onboarding.ai",
          "start.onboarding.ai.oauth_waiting",
          "start.onboarding.ai.oauth_failed",
          "start.onboarding.ai.gateway_verifying",
          "start.onboarding.ai.gateway_failed",
          "start.onboarding.integrations",
          "start.onboarding.integrations.no_harnesses",
          "start.onboarding.integrations.invalid_ssh",
          "start.onboarding.extras",
          "start.onboarding.extras.running",
          "start.onboarding.extras.failed",
          "start.onboarding.extras.saved_for_next_launch",
          "start.onboarding.extras.success"
        ] do
      assert Render.desktop_only?(scenario)
      assert Render.tui_sizes(scenario) == []
      assert Render.desktop_frontends(scenario) == [:macos, :gtk4]

      scenario_targets = Render.targets(scenario)
      assert Enum.all?(scenario_targets, &(&1.frontend in [:macos, :gtk4]))

      macos_keys =
        for %{frontend: :macos, theme: theme, size: size} <- scenario_targets,
            into: MapSet.new(),
            do: {theme, size}

      gtk4_keys =
        for %{frontend: :gtk4, theme: theme, size: size} <- scenario_targets,
            into: MapSet.new(),
            do: {theme, size}

      assert macos_keys == gtk4_keys
      assert MapSet.member?(macos_keys, {:catppuccin_frappe, "480"})
      assert MapSet.member?(gtk4_keys, {:catppuccin_frappe, "480"})
    end

    for scenario <- ["edit.whichkey.leader", "edit.plain"] do
      refute Render.desktop_only?(scenario)
      assert Render.tui_sizes(scenario) == Render.tui_sizes()
      assert Enum.any?(Render.targets(scenario), &(&1.frontend == :tui))
    end
  end

  for scenario <- ["start.onboarding.keys", "start.onboarding.appearance"] do
    @tag scenario: scenario
    @tag skip: Registry.skip_unselected(scenario)
    test "#{scenario} emits ⌃ shortcuts, zero ⌘ glyphs, and empty font_zoom_hint on :gtk4" do
      scenario = unquote(scenario)
      assert scenario in Render.platform_dependent_scenarios()

      gtk4_target = Enum.find(Render.targets(scenario), &(&1.frontend == :gtk4))
      gtk4_session = Render.drive(scenario, gtk4_target)

      try do
        gtk4_model = Session.model(gtk4_session)
        gtk4_packets = Session.packets(gtk4_session)
        assert gtk4_model.ui.onboarding.visible?
        assert gtk4_model.ui.onboarding.appearance.font_zoom_hint == ""
        assert Enum.any?(gtk4_packets, &(:binary.match(&1, "⌃") != :nomatch))
        assert Enum.all?(gtk4_packets, &(:binary.match(&1, "⌘") == :nomatch))

        for check <- Registry.fetch!(scenario).checks do
          assert :ok == Check.run(check, gtk4_model),
                 "#{scenario} check #{check.name} failed on :gtk4"
        end
      after
        Session.stop(gtk4_session)
      end
    end
  end

  @tag scenario: "start.onboarding.keys"
  @tag skip: Registry.skip_unselected("start.onboarding.keys")
  test "start.onboarding.keys omits displaced CUA and unbound Vim shortcuts in :gtk4 packets" do
    keymap = start_supervised!({Minga.Keymap.Active, name: nil})
    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC p n")
    :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")

    session =
      Registry.drive("start.onboarding.keys",
        keymap_server: keymap,
        capabilities: Render.capabilities(:gtk4),
        record_packets: true
      )

    try do
      vim_model = Session.model(session)
      assert vim_model.ui.onboarding.visible?
      assert vim_model.ui.onboarding.keys.editing_model == :vim

      assert Enum.find(
               vim_model.ui.onboarding.keys.preview_rows,
               &(&1.description =~ "new project")
             ).key == ""

      assert Enum.find(vim_model.ui.onboarding.keys.palette_items, &(&1.label == "New project")).key ==
               ""

      cua_session = Session.press(session, "j")
      cua_model = Session.model(cua_session)
      assert cua_model.ui.onboarding.keys.editing_model == :cua

      assert Enum.find(
               cua_model.ui.onboarding.keys.preview_rows,
               &(&1.description =~ "new project")
             ).key == ""

      assert Enum.find(cua_model.ui.onboarding.keys.palette_items, &(&1.label == "New project")).key ==
               ""

      assert Enum.all?(Session.packets(cua_session), &(:binary.match(&1, "⌘") == :nomatch))
    after
      Session.stop(session)
    end
  end

  @tag scenario: "edit.whichkey.leader"
  @tag skip: Registry.skip_unselected("edit.whichkey.leader")
  test "edit.whichkey.leader emits ⌘1 on :macos and zero ⌘ glyphs on :gtk4" do
    assert "edit.whichkey.leader" in Render.platform_dependent_scenarios()

    macos_target = Enum.find(Render.targets("edit.whichkey.leader"), &(&1.frontend == :macos))
    gtk4_target = Enum.find(Render.targets("edit.whichkey.leader"), &(&1.frontend == :gtk4))

    macos_session = Render.drive("edit.whichkey.leader", macos_target)

    try do
      macos_model = Session.model(macos_session)
      macos_packets = Session.packets(macos_session)
      assert macos_model.ui.which_key.visible
      assert %{platform_key: "⌘1"} = Enum.find(macos_model.ui.which_key.entries, &(&1.key == "1"))
      assert Enum.any?(macos_packets, &(:binary.match(&1, "⌘1") != :nomatch))
    after
      Session.stop(macos_session)
    end

    gtk4_session = Render.drive("edit.whichkey.leader", gtk4_target)

    try do
      gtk4_model = Session.model(gtk4_session)
      gtk4_packets = Session.packets(gtk4_session)
      assert gtk4_model.ui.which_key.visible
      assert %{platform_key: ""} = Enum.find(gtk4_model.ui.which_key.entries, &(&1.key == "1"))
      assert Enum.all?(gtk4_model.ui.which_key.entries, &(&1.platform_key == ""))
      assert Enum.all?(gtk4_packets, &(:binary.match(&1, "⌘") == :nomatch))
    after
      Session.stop(gtk4_session)
    end
  end

  @spec assert_manifest_journeys(map(), :all | MapSet.t(String.t())) :: term()
  defp assert_manifest_journeys(manifest, %MapSet{}), do: assert(manifest["journeys"] == [])

  defp assert_manifest_journeys(manifest, :all) do
    assert Enum.map(manifest["journeys"], & &1["name"]) == Render.journey_names()
    assert Enum.all?(manifest["journeys"], &(&1["frames"] != [] or &1["outcome"] == "pending"))
  end

  # The confirm prompt is shorter than the review frame just before it, as the macOS grid reports.
  @spec assert_review_confirm_rows(Path.t(), map()) :: term()
  defp assert_review_confirm_rows(dir, review) do
    frames =
      review["frames"]
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.find(fn [_review, next] -> next["scenario"] == "minga.review.keep_all.confirm" end)

    [review_rows, prompt_rows] =
      for frame <- frames do
        Path.join([dir, "transcripts", frame["name"], "macos-catppuccin_frappe-1440.json"])
        |> File.read!()
        |> JSON.decode!()
        |> Map.fetch!("grid_rows")
      end

    target = Enum.find(Render.strip_targets(), &(&1.frontend == :macos))
    assert prompt_rows == get_in(target.chrome_grid, ["review_confirm+task_review", "rows"])
    assert prompt_rows < review_rows
  end

  # These grids only observe the settled prompt result. Paste the complete command or query
  # rather than rendering every partial input. Registry checks and exports of these scenes still type it.
  @spec press_grid_reach(Session.t(), String.t()) :: Session.t()
  defp press_grid_reach(session, "1 : checkhealth SPC terminal ↩"),
    do: paste_grid_prompt(session, "1 :", "checkhealth terminal")

  defp press_grid_reach(session, "1 /limit_lable ↩"),
    do: paste_grid_prompt(session, "1 /", "limit_lable")

  defp press_grid_reach(session, "1 SPC s p limit_lable") do
    session
    |> Session.press("1 SPC s p")
    |> Session.paste("limit_lable")
    |> Session.press([])
  end

  defp press_grid_reach(
         session,
         "SPC SPC retry_one ↩ SPC SPC retry_two ↩ SPC , retry_two ⌃t" <> clear
       ) do
    session
    |> paste_grid_input("SPC SPC", "retry_one", "↩")
    |> paste_grid_input("SPC SPC", "retry_two", "↩")
    |> paste_grid_input("SPC ,", "retry_two", "⌃t" <> clear)
  end

  defp press_grid_reach(session, path), do: Session.press(session, path)

  @spec paste_grid_prompt(Session.t(), String.t(), String.t()) :: Session.t()
  defp paste_grid_prompt(session, opener, text), do: paste_grid_input(session, opener, text, "↩")

  @spec paste_grid_input(Session.t(), String.t(), String.t(), String.t()) :: Session.t()
  defp paste_grid_input(session, opener, text, suffix) do
    session
    |> Session.press(opener)
    |> Session.paste(text)
    |> Session.press(suffix)
  end

  # The rows that differ, so a failure on CI says what changed rather than only that something did.
  @spec grid_difference([String.t()], [String.t()]) :: String.t()
  defp grid_difference(reference, grid) do
    rows = max(length(reference), length(grid))

    0..(rows - 1)//1
    |> Enum.reject(&(Enum.at(reference, &1) == Enum.at(grid, &1)))
    |> Enum.map_join("\n", fn row ->
      "  row #{row}\n    first: #{inspect(Enum.at(reference, row))}\n    this:  #{inspect(Enum.at(grid, row))}"
    end)
  end

  @spec grid_transcripts_dir() :: Path.t() | nil
  defp grid_transcripts_dir do
    if System.get_env("MINGA_STORYBOARD_REUSE_TUI") == "1",
      do: Path.join(System.fetch_env!("MINGA_STORYBOARD_OUT"), "transcripts")
  end
end
