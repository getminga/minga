defmodule MingaEditor.Input.HoverTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Config.Options
  alias Minga.Keymap.Active
  alias MingaEditor.Editing
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.HoverPopup
  alias MingaEditor.HoverPopup.Presenter
  alias MingaEditor.HoverPopup.Terminal
  alias MingaEditor.Input.Hover
  alias MingaEditor.RenderModel.UI.HoverPopupBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ModelineInspection
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Parser
  alias MingaEditor.StatusBar.Data
  alias MingaEditor.VimState
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.State.Registers

  import MingaEditor.RenderPipeline.TestHelpers

  # Key constants (character literals, matching how the frontend sends them)
  @key_j ?j
  @key_k ?k
  @key_upper_k ?K
  @key_q ?q
  @key_escape 27
  @key_h ?h
  @none 0

  defp state_with_hover(opts \\ []) do
    state = base_state()
    lines = Enum.map_join(1..20, "\n", &"Documentation line #{&1}")
    popup = HoverPopup.new(lines, 10, 20)

    popup =
      if Keyword.get(opts, :focused, false),
        do: HoverPopup.focus(popup),
        else: popup

    MingaEditor.Shell.Traditional.HoverPopupWorkflow.show(state, popup)
  end

  test "an inspected file action cannot adopt a rebound command or a replacement buffer" do
    alias MingaEditor.Shell.Traditional.ModelineInspection
    alias MingaEditor.State.Interaction
    alias MingaEditor.State.Buffers
    alias MingaEditor.Session.State, as: SessionState

    keymap = start_supervised!({Minga.Keymap.Active, name: nil})
    state = %{base_state() | interaction: Interaction.new(keymap_server: keymap)}
    opened = ModelineInspection.open(state)
    popup = Runtime.state(opened.shell_runtime).hover_popup

    id =
      Enum.find(2..(tuple_size(popup.links) + 1), fn id ->
        match?({:modeline, %{segment: %{target: :buffer_list}}}, HoverPopup.link_at(popup, id))
      end)

    assert is_integer(id)

    :ok = Minga.Keymap.bind(keymap, :normal, "SPC ,", :find_file, "Find file", [])
    assert HoverPopupWorkflow.activate_offer(opened, popup.offer_id, {:link, id}) == opened
    :ok = Minga.Keymap.reset(keymap)

    replacement = base_state().workspace.buffers.active
    buffers = Buffers.add(opened.workspace.buffers, replacement)

    workspace =
      SessionState.activate_buffer(opened.workspace, buffers, replace_window_content?: true)

    replaced = %{opened | workspace: workspace}
    assert HoverPopupWorkflow.activate_offer(replaced, popup.offer_id, {:link, id}) == replaced

    Minga.Buffer.move_to(opened.workspace.buffers.active, {0, 1})
    assert HoverPopupWorkflow.activate_offer(opened, popup.offer_id, {:link, id}) == opened
  end

  describe "handle_key/3 with no hover popup" do
    test "passes through when no hover popup" do
      state = base_state()
      assert {:passthrough, ^state} = Hover.handle_key(state, @key_h, @none)
    end
  end

  describe "handle_key/3 with unfocused hover" do
    test "K focuses into the hover" do
      state = state_with_hover()
      assert {:handled, new_state} = Hover.handle_key(state, @key_upper_k, @none)
      assert Runtime.state(new_state.shell_runtime).hover_popup.focused == true
    end

    test "any other key dismisses hover and passes through" do
      state = state_with_hover()
      assert {:passthrough, new_state} = Hover.handle_key(state, @key_h, @none)
      assert Runtime.state(new_state.shell_runtime).hover_popup == nil
    end

    test "Alt+Enter passes through when an unfocused non-code popup offers Open" do
      popup =
        HoverPopup.new("Documentation", 10, 20) |> HoverPopup.with_open_action(:open_messages)

      state = HoverPopupWorkflow.show(base_state(), popup)

      assert {:passthrough, updated} = Hover.handle_key(state, 13, 0x04)
      assert Runtime.state(updated.shell_runtime).hover_popup == nil
    end
  end

  describe "Enter and the footer's Open key" do
    test "Enter runs Open exactly when the popup's Open action shows the Enter key" do
      unfocused =
        HoverPopup.new("Documentation", 10, 20) |> HoverPopup.with_open_action(:open_messages)

      for popup <- [unfocused, HoverPopup.focus(unfocused)] do
        state = HoverPopupWorkflow.show(base_state(), popup)
        runs_open? = HoverPopup.enter_runs_open?(popup)

        assert HoverPopup.open_action_key(popup) == "↩" == runs_open?

        case Hover.handle_key(state, 13, @none) do
          {:handled, updated} ->
            assert runs_open?
            assert updated == HoverPopupWorkflow.activate_open(state)

          {:passthrough, updated} ->
            refute runs_open?
            assert Runtime.state(updated.shell_runtime).hover_popup == nil
        end
      end
    end
  end

  describe "handle_key/3 with focused hover" do
    test "j scrolls down" do
      state = state_with_hover(focused: true)
      assert {:handled, new_state} = Hover.handle_key(state, @key_j, @none)
      assert Runtime.state(new_state.shell_runtime).hover_popup.scroll_offset > 0
    end

    test "k scrolls up" do
      state = state_with_hover(focused: true)
      # Scroll down first so we can scroll up
      state =
        MingaEditor.Shell.Traditional.HoverPopupWorkflow.show(
          state,
          HoverPopup.scroll_down(Runtime.state(state.shell_runtime).hover_popup)
        )

      assert {:handled, new_state} = Hover.handle_key(state, @key_k, @none)
      assert Runtime.state(new_state.shell_runtime).hover_popup.scroll_offset == 0
    end

    test "Ctrl-D and Ctrl-U scroll the focused popup without moving the editor cursor" do
      state = state_with_hover(focused: true)
      buffer = state.workspace.buffers.active
      cursor = Minga.Buffer.cursor(buffer)

      assert {:handled, scrolled} = Hover.handle_key(state, ?d, 0x02)
      assert Runtime.state(scrolled.shell_runtime).hover_popup.scroll_offset > 0
      assert {:handled, returned} = Hover.handle_key(scrolled, ?u, 0x02)
      assert Runtime.state(returned.shell_runtime).hover_popup.scroll_offset == 0
      assert Minga.Buffer.cursor(buffer) == cursor
    end

    test "terminal scrolling reaches the end of one long paragraph and Tab reveals its wrapped link" do
      state = base_state(rows: 24, cols: 28, rendering: :disabled)
      Minga.Buffer.set_option(state.workspace.buffers.active, :clipboard, :none)
      lead = Enum.map_join(1..33, " ", &"part#{&1}") <> " "
      label = "the very long documentation link with 日本語 and several words"
      url = "https://example.com/docs"
      tail = Enum.map_join(34..76, " ", &" part#{&1}") <> " finalword"
      document = [{[{lead, :plain}, {label, {:link, url}}, {tail, :bold}], :text}]

      popup =
        document
        |> HoverPopup.from_parsed_lines(5, 2)
        |> HoverPopup.bind_code(%{
          trigger: :pointer,
          tab: nil,
          window: 1,
          viewport: state.frontend.terminal_viewport,
          buffer: state.workspace.buffers.active,
          version: 0,
          sequence: 0,
          position: {0, 0},
          anchor: {5, 2},
          terminal_caret_row: 20,
          path: nil
        })
        |> HoverPopup.resolve_code(document)

      model = fn state ->
        state |> Context.from_editor_state() |> HoverPopupBuilder.build()
      end

      visible_text = fn state ->
        Enum.map_join(model.(state).content_lines, fn line ->
          Enum.map_join(line.segments, & &1.text)
        end)
      end

      state = HoverPopupWorkflow.show(state, popup)
      assert {:handled, focused} = Hover.handle_key(state, @key_upper_k, @none)
      assert visible_text.(focused) =~ "part1 part2"
      refute visible_text.(focused) =~ "finalword"

      scrolled =
        Enum.reduce(1..12, focused, fn _, state ->
          assert {:handled, next} = Hover.handle_key(state, @key_j, @none)
          next
        end)

      assert visible_text.(scrolled) =~ "finalword"
      assert {:handled, copied} = Hover.handle_key(scrolled, ?y, @none)
      assert Registers.get(Editing.registers(copied), "") == {lead <> label <> tail, :charwise}

      assert {:handled, selected} = Hover.handle_key(scrolled, 9, @none)
      selected_popup = Runtime.state(selected.shell_runtime).hover_popup
      assert HoverPopup.link_at(selected_popup, 2) == {:documentation_url, url}

      link_fragments = fn state ->
        for line <- model.(state).content_lines,
            %{style: {:link, 2, true}, text: text} <- line.segments,
            do: text
      end

      assert [_, _ | _] = link_fragments.(selected)
      assert Enum.join(link_fragments.(selected)) == label
      {row, _col, width, height} = Presenter.terminal_box(selected_popup, {24, 28})
      assert width == 28 and height <= 12
      refute 5 in row..(row + height - 1)
      refute 20 in row..(row + height - 1)

      assert {:noreply, resized} =
               MingaEditor.handle_info({:minga_input, {:resize, 44, 24}}, selected)

      refute model.(resized).visible?

      fresh_text = "New topic: " <> String.duplicate("fresh documentation ", 38)
      fresh = [{[{fresh_text, :plain}], :text}]
      current = Runtime.state(scrolled.shell_runtime).hover_popup
      enriched = HoverPopupWorkflow.show(scrolled, HoverPopup.resolve_code(current, fresh))
      assert String.starts_with?(visible_text.(enriched), "New topic:")
      assert model.(enriched).focused?
      assert model.(enriched).anchor_row == model.(scrolled).anchor_row
    end

    test "two-cell links move to the next row without joining graphemes across styles" do
      for {prefix, glyph} <- [{"a", "⌚"}, {"a", "❤️"}, {"a", "［"}, {"🇺", "🇸"}] do
        lines = [{[{prefix, :plain}, {glyph, {:link, "https://example.com"}}], :text}]
        terminal = Terminal.prepare(nil, lines, 6, 1)

        assert Terminal.page(terminal, {0, 0}, 4) == [
                 {[{prefix, :plain}], :text},
                 {[{glyph, {:hover_link, 2}}], :text}
               ]

        assert Terminal.scroll(terminal, {0, 0}, 3, 1) == {0, byte_size(prefix)}
      end
    end

    test "wraps a word across styles but keeps one run's grapheme together" do
      lines = [
        {[{"a b", :plain}, {"cd", :bold}], :text},
        {[{"🇺🇸", {:link, "https://example.com"}}], :text}
      ]

      terminal = Terminal.prepare(nil, lines, 8, 1)

      assert Terminal.page(terminal, {0, 0}, 5) == [
               {[{"a ", :plain}], :text},
               {[{"b", :plain}, {"cd", :bold}], :text},
               {[{"🇺🇸", {:hover_link, 2}}], :text}
             ]
    end

    test "yank copies styled documentation in full without dismissing a scrolled hover" do
      state = base_state()
      Minga.Buffer.set_option(state.workspace.buffers.active, :clipboard, :none)

      popup =
        "**First** paragraph\nSecond `code`\nThird\nFourth\nFifth\nSixth"
        |> HoverPopup.new(10, 20)
        |> HoverPopup.focus()
        |> HoverPopup.scroll_down()

      state = MingaEditor.Shell.Traditional.HoverPopupWorkflow.show(state, popup)
      assert {:handled, updated} = Hover.handle_key(state, ?y, @none)

      expected = "First paragraph\nSecond code\nThird\nFourth\nFifth\nSixth"
      assert Registers.get(Editing.registers(updated), "") == {expected, :charwise}
      assert Runtime.state(updated.shell_runtime).hover_popup == popup
    end

    test "Enter held with Control, Alt or Command neither opens nor dismisses a popup with an Open action" do
      state = state_with_hover(focused: true)

      popup =
        HoverPopup.with_open_action(
          Runtime.state(state.shell_runtime).hover_popup,
          :open_messages
        )

      state = MingaEditor.Shell.Traditional.HoverPopupWorkflow.show(state, popup)

      # Without enhanced key reporting a terminal sends Esc then Enter as Alt+Enter when both arrive together.
      for mods <- [0x02, 0x04, 0x08] do
        assert {:handled, ^state} = Hover.handle_key(state, 13, mods)
      end
    end

    test "q dismisses" do
      state = state_with_hover(focused: true)
      assert {:handled, new_state} = Hover.handle_key(state, @key_q, @none)
      assert Runtime.state(new_state.shell_runtime).hover_popup == nil
    end

    test "Escape dismisses" do
      state = state_with_hover(focused: true)
      assert {:handled, new_state} = Hover.handle_key(state, @key_escape, @none)
      assert Runtime.state(new_state.shell_runtime).hover_popup == nil
    end

    test "other keys dismiss and pass through" do
      state = state_with_hover(focused: true)
      assert {:passthrough, new_state} = Hover.handle_key(state, @key_h, @none)
      assert Runtime.state(new_state.shell_runtime).hover_popup == nil
    end
  end

  describe "handle_mouse/7 sticky behavior (#2629)" do
    test "motion event reaching the hover handler keeps the popup open" do
      state = state_with_hover()
      # The hover node only receives motion when the pointer is inside the popup
      # rect, so this handler keeps the popup for any motion that reaches it; the
      # coordinate-gated routing is tested in MingaEditor.MouseTest.
      assert {:handled, new_state} = Hover.handle_mouse(state, 0, 0, :none, @none, :motion, 1)
      assert %HoverPopup{} = Runtime.state(new_state.shell_runtime).hover_popup
    end

    test "wheel scrolls the popup even when not focused" do
      state = state_with_hover()

      assert {:handled, new_state} =
               Hover.handle_mouse(state, 0, 0, :wheel_down, @none, :press, 1)

      assert Runtime.state(new_state.shell_runtime).hover_popup.scroll_offset > 0
    end

    test "clicking inside the popup focuses it instead of dismissing" do
      state = state_with_hover()
      assert {:handled, new_state} = Hover.handle_mouse(state, 0, 0, :left, @none, :press, 1)
      assert %HoverPopup{focused: true} = Runtime.state(new_state.shell_runtime).hover_popup
    end
  end

  describe "modeline inspection" do
    @tag :tmp_dir
    test "tiny inspection traverses every wrapped row of a long file qualifier and pending keys",
         %{tmp_dir: root} do
      state = qualified_file_state(root)
      pending = String.duplicate("9", 40)
      editing = state.workspace.editing

      editing =
        VimState.set_mode_state(editing, %{editing.mode_state | count: String.to_integer(pending)})

      state = %{state | workspace: SessionState.set_editing(state.workspace, editing)}
      assert Data.from_state(state).common.status.pending_keys == pending

      state = ModelineInspection.open(state)
      popup = inspection(state)
      assert popup.focused
      complete = HoverPopup.copy_text(popup)

      # The inspection names the whole identity as a path: its folder, then its name.
      assert complete =~
               "distinct_directory_with_a_very_long_identity/project_search_retry_timeout_policy.ex"

      assert complete =~ "SPC ,"
      assert complete =~ "Pending keys: #{pending}"

      for fact <- modeline_segments(HoverPopupWorkflow.dismiss(state)),
          fact.drop == 0 or fact.id == :minga do
        assert complete =~ fact.label
        assert complete =~ fact.key
      end

      assert {_row, _col, width, height} = Presenter.terminal_box(popup, {4, 20})
      assert width <= 20 and height <= 3

      {last, pages} = inspect_rows(state, [], 120)
      assert Enum.join(pages) == String.replace(complete, "\n", "")
      assert Enum.count_until(pages, 11) == 11
      previous = inspection(last)
      back = hover_key(last, ?k)
      refute scroll_position(inspection(back)) == scroll_position(previous)
      refute hover_model(hover_key(back, ?q)).visible?
    end

    @tag :tmp_dir
    test "a wrapped fact has one Tab stop and its captured link still opens the file switcher", %{
      tmp_dir: root
    } do
      state = root |> qualified_file_state(rows: 24, cols: 80) |> ModelineInspection.open()
      offer = inspection(state)
      file_id = link_id(offer, :buffer_list)

      assert {:noreply, resized} =
               MingaEditor.handle_info({:minga_input, {:resize, 20, 4}}, state)

      assert inspection(resized).offer_id == offer.offer_id
      selected = select_target(resized, :buffer_list)
      assert selected_visible?(selected, file_id)
      next = hover_key(selected, 9)
      refute inspection(next).selected_link == file_id
      previous = hover_key(next, 9, 0x01)
      assert selected_visible?(previous, file_id)
      scrolled = hover_key(previous, ?j)

      assert Enum.any?(hover_model(scrolled).content_lines, fn line ->
               Enum.any?(line.segments, &match?(%{style: {:link, ^file_id, false}}, &1))
             end)

      activated = HoverPopupWorkflow.activate_offer(scrolled, offer.offer_id, {:link, file_id})
      assert {:picker, _} = activated.shell_runtime.state.modal
    end

    test "keyless CUA facts offer inline actions and reject stale parser links" do
      state = inspection_state(content: "one\ntwo\n", editing_model: :cua)
      failure = Minga.Config.LoadFailure.new("/config.exs", "bad config", 3)
      state = MingaEditor.Handlers.Notifications.report_config_load(state, failure)
      state = %{state | parser: Parser.report_status(state.parser, :unavailable)}
      buffer = state.workspace.buffers.active
      cursor = Buffer.cursor(buffer)

      assert %{target: :inspect_modeline, key: ""} =
               Enum.find(modeline_segments(state), &(&1.text == "2 notices"))

      assert Data.with_modeline_segments(Data.from_state(state), state.appearance.theme).common.status.modeline_segments.inspection_key ==
               ""

      opened =
        MingaEditor.Handlers.GuiActionHandler.execute_modeline_target(state, :inspect_modeline)

      offer = inspection(opened)
      parser_id = link_id(offer, :parser_restart)
      assert is_integer(parser_id)
      assert is_integer(link_id(offer, :open_config))
      refute link_id(offer, :open_config) == parser_id
      selected = select_target(opened, :parser_restart)
      assert selected_visible?(selected, parser_id)

      restarted = %{selected | parser: Parser.report_status(selected.parser, :available)}
      refute Enum.any?(modeline_segments(restarted), &(&1.text == "Parser failed"))

      assert HoverPopupWorkflow.activate_offer(restarted, offer.offer_id, {:link, parser_id}) ==
               restarted

      assert inspection(restarted).offer_id == offer.offer_id

      closed = hover_key(restarted, ?q)
      assert Buffer.cursor(buffer) == cursor
      newer = ModelineInspection.open(closed)
      assert HoverPopupWorkflow.activate_offer(newer, offer.offer_id, {:link, parser_id}) == newer
      selected = select_target(newer, :buffer_list)
      assert selected_visible?(selected, link_id(inspection(newer), :buffer_list))
      activated = hover_key(selected, 13)
      assert {:picker, _} = activated.shell_runtime.state.modal
      refute hover_model(activated).visible?
    end

    test "review inspection uses the exact captured revision, not a fresh active-buffer motion" do
      state = inspection_state(content: "abc\nseparator\ndef", rows: 24, cols: 80)
      buffer = state.workspace.buffers.active
      review_edit(buffer, {0, 0}, "ABC", "first")
      review_edit(buffer, {2, 0}, "DEF", "second")
      Buffer.move_to(buffer, {0, 0})

      opened = ModelineInspection.open(state)
      offer = inspection(opened)
      id = link_id(offer, review_target(state))
      activated = HoverPopupWorkflow.activate_offer(opened, offer.offer_id, {:link, id})
      assert Buffer.cursor(buffer) == {2, 0}

      Buffer.move_to(buffer, {0, 0})
      stale = ModelineInspection.open(activated)
      popup = inspection(stale)
      id = link_id(popup, review_target(activated))
      assert {:ok, second, _, _} = Buffer.prepare_review(buffer, :latest)
      assert :ok = Buffer.decide_review(buffer, second, :keep)
      assert HoverPopupWorkflow.activate_offer(stale, popup.offer_id, {:link, id}) == stale
      assert Buffer.cursor(buffer) == {0, 0}
    end
  end

  defp inspection_state(opts) do
    registry = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
    start_supervised!({Registry, keys: :duplicate, name: registry})
    keymap = start_supervised!({Active, name: nil})
    options = start_supervised!({Options, name: nil, events_registry: registry})
    editing_model = Keyword.get(opts, :editing_model, :vim)
    if editing_model == :cua, do: Options.set(options, :space_leader, :off)

    state =
      base_state(
        Keyword.merge([rows: 4, cols: 20, rendering: :disabled, events_registry: registry], opts)
      )

    interaction =
      Interaction.new(
        editing_model: editing_model,
        keymap_server: keymap,
        options_server: options
      )

    %{
      state
      | interaction: interaction,
        extension_surfaces:
          ExtensionSurfaces.install_events_registry(state.extension_surfaces, registry)
    }
  end

  defp qualified_file_state(root, opts \\ []) do
    state = inspection_state(Keyword.put(opts, :content, "example"))
    buffer = state.workspace.buffers.active
    filename = "project_search_retry_timeout_policy.ex"
    first = Path.join([root, "distinct_directory_with_a_very_long_identity", filename])
    second = Path.join([root, "other", filename])

    for path <- [first, second] do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "example")
    end

    assert :ok = Buffer.open(buffer, first)

    other =
      start_supervised!(
        {Buffer, file_path: second, events_registry: state.extension_surfaces.events_registry}
      )

    workspace =
      SessionState.set_buffers(
        state.workspace,
        Buffers.add_background(state.workspace.buffers, other)
      )

    MingaEditor.Handlers.BufferRegistry.monitor_buffers(%{state | workspace: workspace}, [
      buffer,
      other
    ])
  end

  defp inspection(state), do: state.shell_runtime.state.hover_popup
  defp hover_model(state), do: state |> Context.from_editor_state() |> HoverPopupBuilder.build()

  defp hover_key(state, key, mods \\ 0) do
    assert {:handled, updated} = Hover.handle_key(state, key, mods)
    updated
  end

  defp modeline_segments(state) do
    %{left: left, right: right} =
      Data.with_modeline_segments(Data.from_state(state), state.appearance.theme).common.status.modeline_segments

    left ++ right
  end

  defp link_id(popup, target) do
    Enum.find(2..(tuple_size(popup.links) + 1), fn id ->
      match?({:modeline, %{segment: %{target: ^target}}}, HoverPopup.link_at(popup, id))
    end)
  end

  defp select_target(state, target) do
    id = link_id(inspection(state), target)
    assert is_integer(id)

    Enum.reduce_while(1..tuple_size(inspection(state).links), state, fn _, acc ->
      next = hover_key(acc, 9)
      if inspection(next).selected_link == id, do: {:halt, next}, else: {:cont, next}
    end)
  end

  defp selected_visible?(state, id) do
    Enum.any?(hover_model(state).content_lines, fn line ->
      Enum.any?(line.segments, &match?(%{style: {:link, ^id, true}}, &1))
    end)
  end

  defp inspect_rows(_state, _rows, 0), do: flunk("inspection never reached its last page")

  defp inspect_rows(state, rows, limit) do
    assert %{focused?: true, content_lines: [line]} = hover_model(state)
    row = Enum.map_join(line.segments, & &1.text)
    next = hover_key(state, ?j)
    rows = [row | rows]

    if scroll_position(inspection(state)) == scroll_position(inspection(next)) do
      {next, Enum.reverse(rows)}
    else
      inspect_rows(next, rows, limit - 1)
    end
  end

  defp scroll_position(popup), do: {popup.scroll_offset, popup.terminal_scroll_byte}

  defp review_target(state), do: Enum.find(modeline_segments(state), &(&1.id == :change)).target

  defp review_edit(buffer, pos, text, step) do
    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               pos,
               3,
               text,
               EditSource.minga("task", step)
             )
  end

  describe "handle_key/3 o (expand) on focused hover" do
    @key_o ?o

    defp state_with_expandable_hover do
      popup =
        "collapsed"
        |> HoverPopup.new(10, 20, expanded: "the full expanded text")
        |> HoverPopup.focus()

      MingaEditor.Shell.Traditional.HoverPopupWorkflow.show(base_state(), popup)
    end

    test "o toggles an expandable popup without dismissing it" do
      state = state_with_expandable_hover()
      assert {:handled, new_state} = Hover.handle_key(state, @key_o, @none)
      popup = Runtime.state(new_state.shell_runtime).hover_popup
      assert popup != nil
      assert popup.expanded?
    end

    test "o dismisses a non-expandable popup (no special behavior)" do
      state = state_with_hover(focused: true)
      assert {:passthrough, new_state} = Hover.handle_key(state, @key_o, @none)
      assert Runtime.state(new_state.shell_runtime).hover_popup == nil
    end
  end
end
