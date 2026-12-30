defmodule MingaEditor.Input.ActMenuTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Editing.Completion
  alias MingaEditor.CompletionHandling
  alias MingaEditor.Input.ActMenu, as: ActMenuInput
  alias MingaEditor.Input.Router
  alias MingaEditor.PromptUI
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Renderer.TextInteractionIndex
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.{ActMenu, ActMenuWorkflow, ModalWorkflow, NoticeWorkflow}
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.Render
  alias MingaEditor.State.Windows
  alias MingaEditor.Viewport
  alias MingaEditor.Window

  test "a counted confirmation in the Act menu cannot accept an unbound or clipped Yes" do
    state =
      TestHelpers.base_state(content: "before")
      |> PromptUI.open(MingaEditor.UI.Prompt.RejectTask,
        kind: :review_confirm,
        label: "Reject exactly one observed change?"
      )

    assert {:handled, open} = ActMenuWorkflow.open_for_typing(state)
    menu = ActMenuWorkflow.current(open)
    assert %Minga.RenderModel.UI.ActMenu{id: offer, bound_keys?: true} = ActMenu.model(menu)
    assert {:handled, ^open} = ActMenuInput.handle_key(open, ?y, 0)
    assert ActMenuInput.presented_key(open, offer, ?y, 0, false) == open
  end

  test "queued Return cannot confirm a counted Review Yes selected since the last draw" do
    state =
      TestHelpers.base_state(content: "before")
      |> PromptUI.open(MingaEditor.UI.Prompt.RejectTask,
        kind: :review_confirm,
        label: "Reject exactly one observed change?"
      )

    assert {:handled, open} = ActMenuWorkflow.open_for_typing(state)
    painted = ActMenuWorkflow.current(open)
    assert {:prompt, "No"} = ActMenu.selected(painted)
    assert %{id: painted_offer} = ActMenu.model(painted)

    # Navigation reached BEAM, but the frontend has not painted the new selection.
    live = ActMenuInput.presented_key(open, painted_offer, 57_353, 0, true)
    current = ActMenuWorkflow.current(live)
    assert {:prompt, "Yes"} = ActMenu.selected(current)
    assert %{id: ^painted_offer} = ActMenu.model(current)

    refused = ActMenuInput.presented_key(live, painted_offer, 13, 0, true)
    assert PromptUI.open?(refused)
    assert ActMenuWorkflow.current(refused) == current

    explicit = ActMenuInput.presented_key(refused, painted_offer, ?y, 0, true)
    refute PromptUI.open?(explicit)
    assert ActMenuWorkflow.current(explicit) == nil
  end

  test "one contiguous twist names all 48 authored lines, not its two internal units" do
    content = String.duplicate("before\n", 52)
    state = TestHelpers.base_state(content: content)
    buffer = state.workspace.buffers.active
    replace(buffer, {0, 0}, 24 * 7, String.duplicate("FIRST!\n", 24), "task")
    replace(buffer, {24, 0}, 24 * 7, String.duplicate("SECOND\n", 24), "task")
    change(buffer, 50, "LATER!", "other")
    :ok = Buffer.move_to(buffer, {25, 1})
    open = ActMenuWorkflow.open_file(state, :caret)

    assert %{title: "○ Minga’s change · 48 lines · unreviewed", lead: [keep, reject]} =
             open |> ActMenuWorkflow.current() |> ActMenu.model()

    assert keep.label == "Keep change"
    assert reject.label == "Reject change"
    assert keep.detail == "Accept replacement on 48 lines"
    assert reject.detail == "Remove Minga text; restore 288 bytes"

    assert {:handled, kept} = ActMenuInput.handle_key(open, ?y, 0)
    assert NoticeWorkflow.message(kept) == "Kept 1 Minga change"
    assert Buffer.prepare_review(buffer, {:task, {:minga, "task"}}) == :empty
    assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "other"}})
  end

  test "a Visual selection of one 48-line twist offers one change with whole-unit authority" do
    ctx = start_editor(String.duplicate("before\n", 52))
    buffer = active_buffer(ctx)
    replace(buffer, {0, 0}, 24 * 7, String.duplicate("FIRST!\n", 24), "task")
    replace(buffer, {24, 0}, 24 * 7, String.duplicate("SECOND\n", 24), "task")
    change(buffer, 50, "LATER!", "other")
    :ok = Buffer.move_to(buffer, {0, 0})
    send_keys_sync(ctx, "V")
    :ok = Buffer.move_to(buffer, {47, 0})

    state = send_keys_sync(ctx, "g.")

    assert %{
             title: "○ Selection · 48 lines · 1 whole Minga change · 0 of your lines",
             lead: [keep, reject]
           } =
             state |> ActMenuWorkflow.current() |> ActMenu.model()

    assert keep.label == "Keep change"
    assert reject.label == "Reject change"
    assert keep.detail == "Accept Minga text on 48 lines; leave removals"
    assert reject.detail == "Remove Minga text; restore 288 bytes; your edits stay"
    send_keys_sync(ctx, "y")
    assert Buffer.prepare_review(buffer, {:task, {:minga, "task"}}) == :empty
    assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "other"}})
  end

  test "a Visual selection across separated regions of one unit offers only one whole change" do
    ctx = start_editor("prefix\nabc\nhuman\na ghi\ntrailing\nlater")
    buffer = active_buffer(ctx)
    step = EditSource.minga("task", "split")
    replace_with_source(buffer, {1, 0}, 3, "ABC", step)
    replace_with_source(buffer, {3, 2}, 3, "GHI", step)
    change(buffer, 5, "LATER", "other")
    :ok = Buffer.move_to(buffer, {2, 0})
    :ok = Buffer.insert_text(buffer, "my ")
    :ok = Buffer.move_to(buffer, {1, 0})

    selection = send_keys_sync(ctx, "Vjjg.")

    assert %{
             title: "○ Selection · 3 lines · 1 whole Minga change · 1 of your lines",
             lead: [keep, reject],
             selected: selected
           } = selection |> ActMenuWorkflow.current() |> ActMenu.model()

    assert selected == keep.id
    assert keep.label == "Keep change"
    assert keep.detail == "Accept Minga text on 2 lines; leave removals"
    assert reject.label == "Reject change"
    assert reject.detail == "Remove Minga text; restore 6 bytes; your edits stay"

    # One decision requires no multi-change confirmation, even across two heads.
    send_keys_sync(ctx, "n")
    assert buffer_content(ctx) == "prefix\nabc\nmy human\na ghi\ntrailing\nLATER"
    assert Buffer.prepare_review(buffer, {:task, {:minga, "task"}}) == :empty
    assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "other"}})
  end

  test "a split unit connects adjacent same-task regions without counting either region twice" do
    ctx = start_editor("aaa\nbbb\ngap\nccc\nddd\n")
    buffer = active_buffer(ctx)
    step = EditSource.minga("task", "split")
    replace_with_source(buffer, {0, 0}, 3, "AAA", step)
    replace_with_source(buffer, {3, 0}, 3, "CCC", step)
    change(buffer, 1, "BBB", "task")
    change(buffer, 4, "DDD", "task")
    :ok = Buffer.move_to(buffer, {0, 0})

    selection = send_keys_sync(ctx, "Vjjjjg.")

    assert %{
             title: "○ Selection · 5 lines · 1 whole Minga change · 0 of your lines",
             lead: [keep, reject]
           } =
             selection |> ActMenuWorkflow.current() |> ActMenu.model()

    assert keep.label == "Keep change"
    assert keep.detail == "Accept Minga text on 4 lines; leave removals"
    assert reject.detail == "Remove Minga text; restore 12 bytes; your edits stay"
    send_keys_sync(ctx, "y")
    assert Buffer.prepare_review(buffer, {:task, {:minga, "task"}}) == :empty
    assert buffer_content(ctx) == "AAA\nBBB\ngap\nCCC\nDDD\n"
  end

  test "a deletion-only offer describes the removed text rather than its surviving anchor row" do
    state = TestHelpers.base_state(content: "gone\nstill here\n")
    buffer = state.workspace.buffers.active
    replace(buffer, {0, 0}, 5, "", "task")

    assert %{title: "○ Minga’s change · 5 bytes removed · unreviewed", lead: [keep, reject]} =
             state
             |> ActMenuWorkflow.open_file(:caret)
             |> ActMenuWorkflow.current()
             |> ActMenu.model()

    assert keep.detail == "Leave 5 bytes removed"
    assert reject.detail == "Restore 5 bytes"
    open = ActMenuWorkflow.open_file(state, :caret)
    assert {:handled, _} = ActMenuInput.handle_key(open, ?n, 0)
    assert Buffer.content(buffer) == "gone\nstill here\n"
  end

  test "an insertion into a human line offers removal of only the added text" do
    state = TestHelpers.base_state(content: "human text\n")
    buffer = state.workspace.buffers.active
    replace(buffer, {0, 6}, 0, "added ", "task")
    :ok = Buffer.move_to(buffer, {0, 6})

    open = ActMenuWorkflow.open_file(state, :caret)

    assert %{
             title: "○ Minga’s change · 1 line · unreviewed",
             lead: [keep, reject],
             selected: selected
           } =
             open |> ActMenuWorkflow.current() |> ActMenu.model()

    assert selected == keep.id
    assert keep.detail == "Accept added text on 1 line"
    assert reject.detail == "Remove Minga text"
    assert {:handled, _} = ActMenuInput.handle_key(open, ?n, 0)
    assert Buffer.content(buffer) == "human text\n"
  end

  test "one step inserting and deleting in different places is not a replacement" do
    state = TestHelpers.base_state(content: "human line\nmiddle\ngone\nlast\n")
    buffer = state.workspace.buffers.active
    step = EditSource.minga("task", "disjoint insertion and deletion")
    replace_with_source(buffer, {0, 0}, 0, "added\n", step)
    replace_with_source(buffer, {3, 0}, 5, "", step)
    :ok = Buffer.move_to(buffer, {1, 0})
    :ok = Buffer.insert_text(buffer, "my ")
    :ok = Buffer.move_to(buffer, {0, 0})

    open = ActMenuWorkflow.open_file(state, :caret)

    assert %{
             title: "○ Minga’s change · 1 line · unreviewed",
             lead: [keep, reject],
             selected: selected
           } =
             open |> ActMenuWorkflow.current() |> ActMenu.model()

    assert selected == keep.id
    assert keep.detail == "Accept Minga text on 1 line; leave removals"
    assert reject.detail == "Remove Minga text; restore 5 bytes"
    assert {:handled, _} = ActMenuInput.handle_key(open, ?n, 0)
    assert Buffer.content(buffer) == "my human line\nmiddle\ngone\nlast\n"
  end

  test "a direct replacement with both origin sides retains the replacement explanation" do
    state = TestHelpers.base_state(content: "one human\n")
    buffer = state.workspace.buffers.active
    replace(buffer, {0, 0}, 3, "TWO", "task")
    :ok = Buffer.move_to(buffer, {0, 0})

    open = ActMenuWorkflow.open_file(state, :caret)
    assert %{lead: [keep, reject]} = open |> ActMenuWorkflow.current() |> ActMenu.model()
    assert keep.detail == "Accept replacement on 1 line"
    assert reject.detail == "Remove Minga text; restore 3 bytes"
    assert {:handled, _} = ActMenuInput.handle_key(open, ?n, 0)
    assert Buffer.content(buffer) == "one human\n"
  end

  test "a partial character selection never offers a whole change, and a stale row cannot act" do
    ctx = start_editor("one\ntwo\nthree\n")
    buffer = active_buffer(ctx)
    replace(buffer, {0, 0}, 8, "ONE\nTWO\n", "task")
    :ok = Buffer.move_to(buffer, {0, 0})

    state = send_keys_sync(ctx, "vlg.")
    menu = ActMenuWorkflow.current(state)

    assert %{
             id: offer,
             title: "Selection · 1 line · 0 whole Minga changes · 0 of your lines",
             lead: [copy],
             rows: rows
           } = ActMenu.model(menu)

    assert copy.label == "Copy selection"
    refute Enum.any?(rows, &(&1.label in ["Keep change", "Reject change"]))
    comment = Enum.find(rows, &(&1.label == "Comment"))
    :ok = Buffer.move_to(buffer, {1, 0})
    refused = ActMenuWorkflow.click(state, offer, comment.id)
    assert NoticeWorkflow.message(refused) == "The target changed. Open the act menu again."
    assert Buffer.content(buffer) == "ONE\nTWO\nthree\n"
  end

  test "an exact review selection teaches the rebound source shortcuts once" do
    keymap = start_supervised!({Minga.Keymap.Active, name: nil})
    :ok = Minga.Keymap.bind(keymap, :normal, "SPC a y", :agent_abort, "Stop", [])
    :ok = Minga.Keymap.bind(keymap, :normal, "SPC a k", :keep_minga_change, "Keep", [])
    :ok = Minga.Keymap.bind(keymap, :normal, "SPC a e", :agent_abort, "Stop", [])
    :ok = Minga.Keymap.bind(keymap, :normal, "SPC a r", :inline_edit, "Rewrite", [])
    :ok = Minga.Keymap.bind(keymap, :normal, "SPC a ?", :agent_abort, "Stop", [])
    ctx = start_editor("one\nmine\n", keymap_server: keymap)
    buffer = active_buffer(ctx)
    change(buffer, 0, "ONE", "task")
    :ok = Buffer.move_to(buffer, {0, 0})

    model = ctx |> send_keys_sync("Vg.") |> ActMenuWorkflow.current() |> ActMenu.model()

    assert [%{hint: "SPC a k"}, %{hint: "SPC a d"}] = model.lead

    assert [%{section: "This selection", hint: "SPC a r"}] =
             Enum.filter(model.rows, &(&1.label == "Rewrite selection"))

    assert [%{section: "This selection", hint: ""}] =
             Enum.filter(model.rows, &(&1.label == "Ask Minga about selection"))
  end

  test "a range containing a whole change and a truncated change offers only the whole unit" do
    ctx = start_editor("one\nmine\ntwo\nthree\n")
    buffer = active_buffer(ctx)
    change(buffer, 0, "ONE", "whole")
    replace(buffer, {2, 0}, 10, "TWO\nTHREE\n", "partial")
    replace_with_source(buffer, {1, 0}, 4, "MINE", EditSource.user())
    :ok = Buffer.move_to(buffer, {0, 0})
    state = send_keys_sync(ctx, "Vjjg.")

    assert %{
             title: "○ Selection · 3 lines · 1 whole Minga change · 1 of your lines",
             lead: [keep, _reject]
           } =
             state |> ActMenuWorkflow.current() |> ActMenu.model()

    assert keep.label == "Keep change"
    assert keep.hint == ""
    send_keys_sync(ctx, "y")
    assert :empty = Buffer.prepare_review(buffer, {:task, {:minga, "whole"}})
    assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "partial"}})
    assert buffer_content(ctx) == "ONE\nMINE\nTWO\nTHREE\n"
  end

  test "a read-only selection has scope and copy but no unsupported review or editing actions" do
    ctx = start_editor("one\nmine\n")
    buffer = active_buffer(ctx)
    change(buffer, 0, "ONE", "task")
    replace_with_source(buffer, {1, 0}, 4, "MINE", EditSource.user())
    :ok = Buffer.set_read_only(buffer, true)
    :ok = Buffer.move_to(buffer, {0, 0})

    state = send_keys_sync(ctx, "Vjg.")
    model = state |> ActMenuWorkflow.current() |> ActMenu.model()
    assert model.title == "Selection · 2 lines · 0 whole Minga changes · 1 of your lines"
    assert [%{label: "Copy selection"}] = model.lead

    refute Enum.any?(
             model.rows,
             &(&1.label in [
                 "Keep change",
                 "Reject change",
                 "Rewrite selection",
                 "Comment",
                 "Format selection",
                 "Cut selection"
               ])
           )

    send_keys_sync(ctx, "C")
    assert buffer_content(ctx) == "ONE\nMINE\n"
  end

  test "clicking a presented ribbon in a read-only buffer leaves the editor unchanged" do
    state = TestHelpers.base_state(content: "one\nmine\n")
    buffer = state.workspace.buffers.active
    window = state.workspace.windows.active
    change(buffer, 0, "ONE", "task")
    :ok = Buffer.set_read_only(buffer, true)
    %{review_lease: lease, change_sequence: sequence} = Buffer.renderer_consume(buffer)
    assert {:ok, [{:text, id, {0, 0}, 0}]} = Buffer.render_review_regions(buffer, lease, [{0, 0}])

    index =
      TextInteractionIndex.publish_gutters(
        TextInteractionIndex.new(),
        %{window => {1, lease, {elem(lease, 1), sequence}}}
      )

    render = Render.connect_renderer(state.render, self(), TextInteractionIndex.reader(index))
    state = %{state | render: render}

    next = ActMenuWorkflow.open_ribbon(state, window, 1, {:text, id, {0, 0}}, {0, 0})

    assert ActMenuWorkflow.current(next) == nil
    assert NoticeWorkflow.message(next) == NoticeWorkflow.message(state)
    assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "task"}})
  end

  test "local selection actions match Visual command semantics by key and exact row identity" do
    for {label, key, source, expected, offset} <- [
          {"Comment", "c", "start\none\ntwo\nlast\n", "start\n# ONE\n# TWO\nlast\n", {0, 0}},
          {"Format selection", "f", "start\n  one\n two\nlast\n", "start\nONE\nTWO\nlast\n",
           {2, 1}}
        ],
        route <- [:key, :pointer] do
      ctx = start_editor(source)
      buffer = active_buffer(ctx)
      :ok = Buffer.set_filetype(buffer, :elixir)
      {first, second} = offset
      replace(buffer, {1, first}, 3, "ONE", "captured")
      replace_with_source(buffer, {2, second}, 3, "TWO", EditSource.user())
      :ok = Buffer.move_to(buffer, {0, 0})
      state = send_keys_sync(ctx, "jVjg.")
      menu = ActMenuWorkflow.current(state)
      model = ActMenu.model(menu)
      assert model.title == "○ Selection · 2 lines · 1 whole Minga change · 1 of your lines"
      row = Enum.find(model.rows, &(&1.label == label))
      assert row.section == "This selection"

      case route do
        :key -> send_keys_sync(ctx, key)
        :pointer -> send_gui_action_sync(ctx, {:act_menu_action, model.id, row.id})
      end

      assert buffer_content(ctx) == expected
      assert editor_mode(ctx) == :normal
    end
  end

  test "copying a mixed selection by key or row preserves every source byte" do
    for route <- [:key, :pointer] do
      ctx = start_editor("one\ngap\ntwo\n")
      buffer = active_buffer(ctx)
      change(buffer, 0, "ONE", "first")
      change(buffer, 2, "TWO", "second")
      replace_with_source(buffer, {1, 0}, 3, "my gap", EditSource.user())
      :ok = Buffer.move_to(buffer, {0, 0})
      state = send_keys_sync(ctx, "Vjjg.")
      model = state |> ActMenuWorkflow.current() |> ActMenu.model()

      assert %{section: "This selection", id: id} =
               Enum.find(model.rows, &(&1.label == "Copy selection"))

      case route do
        :key -> send_keys_sync(ctx, "C")
        :pointer -> send_gui_action_sync(ctx, {:act_menu_action, model.id, id})
      end

      assert buffer_content(ctx) == "ONE\nmy gap\nTWO\n"

      assert MingaEditor.State.Registers.get(MingaEditor.Editing.registers(editor_state(ctx)), "") ==
               {"ONE\nmy gap\nTWO\n", :linewise}

      assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "first"}})
      assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "second"}})
    end
  end

  test "captured conversation never teaches the remembered task's shortcut" do
    state = TestHelpers.base_state(content: "one\n")
    buffer = state.workspace.buffers.active
    change(buffer, 0, "ONE", "captured")
    :ok = Buffer.move_to(buffer, {0, 0})

    for remembered <- ["other", "captured"] do
      state = MingaEditor.State.Conversations.remember(state, remembered)
      menu = state |> ActMenuWorkflow.open_file(:caret) |> ActMenuWorkflow.current()
      model = ActMenu.model(menu)
      row = Enum.find(model.rows, &(&1.label == "Open agent"))
      assert row.hint == ""
      assert ActMenu.action(menu, model.id, row.id) == {:review, {:conversation, "captured"}}
      refute Enum.any?(model.rows, &(&1.label == "Blame this line"))
    end
  end

  test "Enter keeps the exact grouped review at the caret, not the later ribbon" do
    ctx = start_editor("one\ntwo\ngap\nfour\n")
    buffer = active_buffer(ctx)
    change(buffer, 0, "ONE", "task")
    change(buffer, 1, "TWO", "task")
    change(buffer, 3, "FOUR", "other")
    :ok = Buffer.move_to(buffer, {1, 0})

    send_keys_sync(ctx, "g.<CR>")

    assert Buffer.prepare_review(buffer, {:task, {:minga, "task"}}) == :empty
    assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "other"}})
    assert buffer_content(ctx) == "ONE\nTWO\ngap\nFOUR\n"
    assert buffer_cursor(ctx) == {1, 0}
  end

  test "g. in a focused hover opens the review for its exact source and preserves Normal mode" do
    ctx = start_editor("one\ngap\nthree\n")
    buffer = active_buffer(ctx)
    change(buffer, 0, "ONE", "other")
    change(buffer, 2, "THREE", "hovered")
    :ok = Buffer.move_to(buffer, {2, 0})

    hovered = send_keys_sync(ctx, "KK")

    assert %MingaEditor.HoverPopup{
             focused: true,
             code_source: %{anchor: anchor, review_offer: target}
           } = MingaEditor.Shell.Runtime.state(hovered.shell_runtime).hover_popup

    state = send_keys_sync(ctx, "g.")

    menu = ActMenuWorkflow.current(state)

    assert %{
             title: "○ Minga’s change · 1 line · unreviewed",
             anchor: ^anchor,
             lead: [keep, reject]
           } =
             ActMenu.model(menu)

    assert {:review, {_, ^buffer, _, {2, 0}}, ^target, 1, :notice} = ActMenu.source(menu)
    assert keep.detail == "Accept replacement on 1 line"
    assert reject.detail == "Remove Minga text; restore 5 bytes"

    send_keys_sync(ctx, "y")
    assert Buffer.prepare_review(buffer, {:task, {:minga, "hovered"}}) == :empty
    assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "other"}})
    assert buffer_cursor(ctx) == {2, 0}
    assert editor_mode(ctx) == :normal
  end

  test "hover separates the live writer from a same-task deletion offer at its first byte" do
    ctx = start_editor("old rest\n")
    buffer = active_buffer(ctx)
    writer = EditSource.minga("task", "insert")
    deletion = EditSource.minga("task", "delete")
    replace_with_source(buffer, {0, 4}, 0, "NEW", writer)

    assert {{:minga, "task"}, ^writer, at, :unreviewed} =
             Buffer.attribution_at(buffer, {0, 4}, Buffer.version(buffer))

    assert is_integer(at)
    replace_with_source(buffer, {0, 0}, 4, "", deletion)
    version = Buffer.version(buffer)
    assert {:ok, target, {:minga, "task"}, 1} = Buffer.prepare_review(buffer, {:step, deletion})

    assert {{{:minga, "task"}, ^writer, ^at, :unreviewed},
            {^target, {:minga, "task"}, {:removed_bytes, 4}, {[2], 2}, :gap}} =
             Buffer.hover_attribution_at(buffer, {0, 0}, version)

    assert :ok = Buffer.move_to(buffer, {0, 1})
    text = send_keys_sync(ctx, "K")
    popup = MingaEditor.Shell.Runtime.state(text.shell_runtime).hover_popup
    assert popup.open_action == {:open_session, "task", "insert"}

    assert MingaEditor.HoverPopup.copy_text(popup) ==
             "Minga · Agent task\nUnreviewed · just now\nChange 1 of 2 in file · 1 line written\nSPC a y keep · SPC a d reject · ]h next · . repeat"

    boundary = send_keys_sync(ctx, "<Esc>0K")
    popup = MingaEditor.Shell.Runtime.state(boundary.shell_runtime).hover_popup
    assert popup.open_action == {:open_session, "task", "insert"}
    assert popup.code_source.review_offer == target

    assert MingaEditor.HoverPopup.copy_text(popup) ==
             "Minga · Agent task\nUnreviewed · just now\nDeletion offer · Agent task\nUnreviewed · Edit time unknown\nChange 2 of 2 in file · 4 bytes removed\nSPC a y keep · SPC a d reject · ]h next · . repeat"

    state = send_keys_sync(ctx, "g.")
    menu = ActMenuWorkflow.current(state)
    assert {:review, {_, ^buffer, ^version, {0, 0}}, ^target, 1, :notice} = ActMenu.source(menu)
    assert %{lead: [keep, reject]} = ActMenu.model(menu)
    assert keep.detail == "Leave 4 bytes removed"
    assert reject.detail == "Restore 4 bytes"
    send_keys_sync(ctx, "n")
    assert buffer_content(ctx) == "old NEWrest\n"
    assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:step, writer})
    assert :empty = Buffer.prepare_review(buffer, {:step, deletion})
  end

  test "pointer hover teaches caret shortcuts only at the hovered source position" do
    ctx = start_editor("one\ngap\nthree\n")
    buffer = active_buffer(ctx)
    change(buffer, 2, "THREE", "hovered")
    :ok = Buffer.move_to(buffer, {2, 0})
    state = editor_state(ctx)
    {row, col} = MingaEditor.FocusTree.cursor_screen_pos(state, MingaEditor.Layout.get(state))

    workspace =
      SessionState.set_mouse(
        state.workspace,
        MingaEditor.State.Mouse.set_hover(state.workspace.mouse, row, col)
      )

    state = %{state | workspace: workspace}
    observation = CodeHoverWorkflow.pointer_observation(state, row, col, nil)

    for {cursor, key} <- [{{0, 0}, ""}, {{2, 0}, "g."}] do
      :ok = Buffer.move_to(buffer, cursor)
      hovered = CodeHoverWorkflow.open_pointer(state, observation)
      popup = MingaEditor.Shell.Runtime.state(hovered.shell_runtime).hover_popup
      assert %{code_source: %{position: {2, 0}, actions_key: ^key}} = popup

      assert String.contains?(MingaEditor.HoverPopup.copy_text(popup), "SPC a y keep") ==
               (key != "")
    end
  end

  test "g. does not retarget a hover after its source revision changes" do
    ctx = start_editor("one\ngap\nthree\n")
    buffer = active_buffer(ctx)
    change(buffer, 2, "THREE", "hovered")
    :ok = Buffer.move_to(buffer, {2, 0})
    hovered_state = send_keys_sync(ctx, "K")

    assert %MingaEditor.HoverPopup{code_source: %{position: {2, 0}}} =
             MingaEditor.Shell.Runtime.state(hovered_state.shell_runtime).hover_popup

    change(buffer, 0, "ONE", "other")

    assert hovered_state
           |> MingaEditor.Input.Router.dispatch(?g, 0)
           |> MingaEditor.Input.Router.dispatch(?., 0)
           |> ActMenuWorkflow.current() == nil

    assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "hovered"}})
  end

  test "g. cannot turn a displayed pending offer into another action after Keep" do
    ctx = start_editor("one\ngap\nthree\n")
    buffer = active_buffer(ctx)
    change(buffer, 2, "THREE", "hovered")
    :ok = Buffer.move_to(buffer, {2, 0})
    hovered = send_keys_sync(ctx, "K")

    assert %{code_source: %{review_offer: target}} =
             MingaEditor.Shell.Runtime.state(hovered.shell_runtime).hover_popup

    version = Buffer.version(buffer)
    assert :ok = Buffer.decide_review(buffer, target, :keep)
    assert Buffer.version(buffer) == version

    assert hovered
           |> MingaEditor.Input.Router.dispatch(?g, 0)
           |> MingaEditor.Input.Router.dispatch(?., 0)
           |> ActMenuWorkflow.current() == nil
  end

  test "g. refuses a hover that scrolls away between its two keys" do
    ctx = start_editor("one\ngap\nthree\n")
    buffer = active_buffer(ctx)
    change(buffer, 2, "THREE", "hovered")
    :ok = Buffer.move_to(buffer, {2, 0})
    state = send_keys_sync(ctx, "K")
    prefixed = Router.dispatch(state, ?g, 0)
    window = SessionState.active_window_struct(prefixed.workspace)
    viewport = Viewport.put_top(window.viewport, 1)
    next_window = Window.set_viewport(window, viewport)
    windows = Windows.replace_window(prefixed.workspace.windows, window.id, next_window)
    workspace = SessionState.set_windows(prefixed.workspace, windows)
    departed = CodeHoverWorkflow.reconcile_source(%{prefixed | workspace: workspace})

    refused = Router.dispatch(departed, ?., 0)
    assert ActMenuWorkflow.current(refused) == nil
    assert Buffer.cursor(buffer) == {2, 0}
    assert ActMenuWorkflow.current(refused |> Router.dispatch(?g, 0) |> Router.dispatch(?., 0))
  end

  test "a delayed hover footer click cannot act on the replacement popup" do
    ctx = start_editor("one\ngap\nthree\n")
    buffer = active_buffer(ctx)
    change(buffer, 0, "ONE", "first")
    change(buffer, 2, "THREE", "second")
    :ok = Buffer.move_to(buffer, {0, 0})
    first = send_keys_sync(ctx, "K")
    stale_offer = MingaEditor.Shell.Runtime.state(first.shell_runtime).hover_popup.offer_id
    send_keys_sync(ctx, "<Esc>")
    :ok = Buffer.move_to(buffer, {2, 0})
    second = send_keys_sync(ctx, "K")
    offer = MingaEditor.Shell.Runtime.state(second.shell_runtime).hover_popup.offer_id

    stale =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        second,
        {:surface_action, 128, stale_offer, "actions", 0}
      )

    assert ActMenuWorkflow.current(stale) == nil

    current =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        stale,
        {:surface_action, 128, offer, "actions", 0}
      )

    assert %{title: "○ Minga’s change · 1 line · unreviewed"} =
             current |> ActMenuWorkflow.current() |> ActMenu.model()
  end

  test "a cursor hover does not act after the caret moves within the same viewport" do
    ctx = start_editor("one\ngap\nthree\n")
    buffer = active_buffer(ctx)
    change(buffer, 0, "ONE", "first")
    :ok = Buffer.move_to(buffer, {0, 0})
    state = send_keys_sync(ctx, "K")
    %{offer_id: offer} = MingaEditor.Shell.Runtime.state(state.shell_runtime).hover_popup

    :ok = Buffer.move_to(buffer, {2, 0})

    stale =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        state,
        {:surface_action, 128, offer, "actions", 0}
      )

    assert ActMenuWorkflow.current(stale) == nil
    assert MingaEditor.Shell.Runtime.state(stale.shell_runtime).hover_popup == nil
    assert Buffer.cursor(buffer) == {2, 0}
  end

  test "filtering down to Reject cannot make Enter reject a visual selection" do
    ctx = start_editor("one\ngap\ntwo\n")
    buffer = active_buffer(ctx)
    change(buffer, 0, "ONE", "first")
    change(buffer, 2, "TWO", "second")
    :ok = Buffer.move_to(buffer, {1, 0})
    Buffer.insert_text(buffer, "my ")
    :ok = Buffer.move_to(buffer, {0, 0})

    selection = send_keys_sync(ctx, "Vjjg.")

    assert %{
             title: "○ Selection · 3 lines · 2 whole Minga changes · 1 of your lines",
             lead: [keep, reject],
             selected: selected
           } =
             selection |> ActMenuWorkflow.current() |> ActMenu.model()

    assert selected == keep.id
    assert keep.detail == "Accept Minga text on 2 lines; leave removals"
    assert reject.detail == "Remove Minga text; restore 6 bytes; your edits stay"

    filtered = send_keys_sync(ctx, "/Reject")

    assert %{lead: [^reject], rows: [], selected: nil} =
             filtered |> ActMenuWorkflow.current() |> ActMenu.model()

    send_keys_sync(ctx, "<CR><Esc>")
    assert buffer_content(ctx) == "ONE\nmy gap\nTWO\n"
    assert editor_mode(ctx) == :visual
    assert buffer_cursor(ctx) == {2, 0}

    send_keys_sync(ctx, "g.nn")
    assert buffer_content(ctx) == "ONE\nmy gap\nTWO\n"
    assert editor_mode(ctx) == :visual

    send_keys_sync(ctx, "g.ny")
    assert buffer_content(ctx) == "one\nmy gap\ntwo\n"
  end

  test "closing the menu from Insert restores typing at the original point" do
    ctx = start_editor("hi")
    send_keys_sync(ctx, "i")
    send_key_sync(ctx, ?., 0x02)
    send_keys_sync(ctx, "/copy<Esc>X")

    assert editor_mode(ctx) == :insert
    assert buffer_content(ctx) == "Xhi"
  end

  @tag :tmp_dir
  test "g. opens the selected tree entry and leaves gg available for navigation", %{tmp_dir: root} do
    first = Path.join(root, "a.txt")
    last = Path.join(root, "z.txt")
    File.write!(first, "first")
    File.write!(last, "last")
    ctx = start_editor("first", file_path: first, project_root: root)
    send_keys_sync(ctx, "<Space>op")

    wait_until(ctx, fn state -> FileTreeState.status(state.workspace.file_tree) == :ready end)
    send_keys_sync(ctx, "ggj")
    state = send_keys_sync(ctx, "g.")
    assert %{title: "z.txt"} = state |> ActMenuWorkflow.current() |> ActMenu.model()

    first_state = send_keys_sync(ctx, "<Esc>ggg.")
    assert %{title: "a.txt"} = first_state |> ActMenuWorkflow.current() |> ActMenu.model()
  end

  test "a late completion dismissal does not return menu typing to the buffer" do
    state = TestHelpers.base_state(content: "one")
    state = %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}
    completion = CompletionPayload.new(1, completion: Completion.new([], {0, 0}))
    state = ModalWorkflow.open(state, {:completion, completion})
    {:handled, open} = ActMenuWorkflow.open_for_typing(state)

    after_completion = CompletionHandling.dismiss(open)
    assert {:handled, filtered} = ActMenuInput.handle_key(after_completion, ?x, 0)
    assert %{query: "x"} = filtered |> ActMenuWorkflow.current() |> ActMenu.model()
    assert Buffer.content(state.workspace.buffers.active) == "one"
  end

  test "explicitly closing the editing modal also clears its act menu" do
    state = TestHelpers.base_state(content: "one")
    state = %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}
    completion = CompletionPayload.new(1, completion: Completion.new([], {0, 0}))
    state = ModalWorkflow.open(state, {:completion, completion})
    {:handled, open} = ActMenuWorkflow.open_for_typing(state)

    assert open |> ModalWorkflow.close() |> ActMenuWorkflow.current() == nil
  end

  test "twist handle act menu stays quiet for one agent and names the owning agent goal when multiple agents have edits" do
    state = TestHelpers.base_state(content: "alpha\nbeta\ngamma\n")
    buffer = state.workspace.buffers.active

    s1 = spawn(fn -> Process.sleep(:infinity) end)

    tasks =
      MingaEditor.Agent.Tasks.new()
      |> MingaEditor.Agent.Tasks.follow(s1, 1, session_id: "t1", title: "Fix auth lookup")

    state = %{state | agent_connection: %{state.agent_connection | tasks: tasks}}

    change(buffer, 0, "ALPHA", "t1")
    :ok = Buffer.move_to(buffer, {0, 0})

    single_model =
      state |> ActMenuWorkflow.open_file(:caret) |> ActMenuWorkflow.current() |> ActMenu.model()

    assert single_model.title == "○ Minga’s change · 1 line · unreviewed"

    s2 = spawn(fn -> Process.sleep(:infinity) end)

    tasks =
      tasks
      |> MingaEditor.Agent.Tasks.follow(s2, 2, session_id: "t2", title: "Add retry")
      |> MingaEditor.Agent.Tasks.observe(s2, {:status_changed, :thinking}, 3)

    state = %{state | agent_connection: %{state.agent_connection | tasks: tasks}}
    change(buffer, 2, "GAMMA", "t2")
    :ok = Buffer.move_to(buffer, {0, 0})

    multi_model =
      state |> ActMenuWorkflow.open_file(:caret) |> ActMenuWorkflow.current() |> ActMenu.model()

    assert multi_model.title == "○ Minga · Fix auth lookup · 1 line · unreviewed"
    labels = Enum.map(multi_model.lead ++ multi_model.rows, & &1.label)
    assert "Keep change" in labels
    assert "Reject change" in labels
    assert "Show diff" in labels
    assert "Open agent" in labels
  end

  test "open_ribbon and confirm_review_reject reject an edit+undo that aliases Buffer.version" do
    state = TestHelpers.base_state(content: "one\nmine\n")
    buffer = state.workspace.buffers.active
    window = state.workspace.windows.active
    change(buffer, 0, "ONE", "task")
    %{review_lease: lease, change_sequence: seq0} = Buffer.renderer_consume(buffer)
    version = elem(lease, 1)
    assert {:ok, [{:text, id, {0, 0}, 0}]} = Buffer.render_review_regions(buffer, lease, [{0, 0}])

    index =
      TextInteractionIndex.publish_gutters(
        TextInteractionIndex.new(),
        %{window => {1, lease, {version, seq0}}}
      )

    render = Render.connect_renderer(state.render, self(), TextInteractionIndex.reader(index))
    state = %{state | render: render}

    # Edit and undo aliases version back to the lease version while advancing sequence.
    assert :ok = Buffer.move_to(buffer, {1, 0})
    assert :ok = Buffer.insert_text(buffer, "!")
    assert :ok = Buffer.undo(buffer)
    {^version, seq_after} = Buffer.sync_revision(buffer)
    assert seq_after > seq0

    ribbon_rejected = ActMenuWorkflow.open_ribbon(state, window, 1, {:text, id, {0, 0}}, {0, 0})
    assert ActMenuWorkflow.current(ribbon_rejected) == nil

    assert NoticeWorkflow.message(ribbon_rejected) ==
             "The target changed. Open the act menu again."

    # confirm_review_reject also refuses nil snapshot or an aliased snapshot sequence.
    assert {:ok, target, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "task"}})
    file = {window, buffer, version, {0, 0}}
    review_source = {:review, file, target, 1, {:visual, nil, {0, 0}}}
    {path, ^version, current_seq} = Buffer.file_sync_revision(buffer)
    stale_snapshot = {path, version, current_seq - 1}

    assert NoticeWorkflow.message(
             ActMenuWorkflow.confirm_review_reject(state, review_source, nil)
           ) ==
             "The target changed. Open the act menu again."

    assert NoticeWorkflow.message(
             ActMenuWorkflow.confirm_review_reject(state, review_source, stale_snapshot)
           ) == "The target changed. Open the act menu again."

    assert Buffer.content(buffer) == "ONE\nmine\n"
  end

  test "Vim Search preserves Ctrl-. Act menu for Submit and Cancel while normal search typing bypasses passive overlays" do
    ctx = start_editor("alpha\nbeta\nalpha\n")

    searching = send_keys_sync(ctx, "/be")
    assert editor_mode(ctx) == :search
    assert searching.workspace.editing.mode_state.input == "be"
    assert ActMenuWorkflow.current(searching) == nil

    # Ctrl-. opens the Search Act menu instead of typing '.' or losing the prompt
    opened = send_key_sync(ctx, ?., 0x02)

    assert %{title: "Search", lead: [submit], rows: [cancel]} =
             opened |> ActMenuWorkflow.current() |> ActMenu.model()

    assert submit.label == "Submit"
    assert cancel.label == "Cancel"
    assert opened.workspace.editing.mode_state.input == "be"

    # Cancelling via 'c' exits Search without advancing to the match
    cancelled = send_keys_sync(ctx, "c")
    assert ActMenuWorkflow.current(cancelled) == nil
    assert editor_mode(ctx) == :normal
    assert buffer_cursor(ctx) == {0, 0}

    # Re-open search, open Act menu, and Submit via Enter to jump to "beta"
    send_keys_sync(ctx, "/beta")
    send_key_sync(ctx, ?., 0x02)
    submitted = send_key_sync(ctx, 13, 0)
    assert ActMenuWorkflow.current(submitted) == nil
    assert editor_mode(ctx) == :normal
    assert buffer_cursor(ctx) == {1, 0}
  end

  test "ActMenu owns Escape ahead of an open :scope WhichKey and Ctrl-. dismisses :scope WhichKey" do
    state =
      TestHelpers.base_state(content: "before")
      |> PromptUI.open(MingaEditor.UI.Prompt.AgentSessionRename,
        kind: :text,
        label: "Rename session:"
      )

    scope_wk = MingaEditor.Input.WhichKey.open(state)
    assert scope_wk.shell_runtime.state.whichkey.owner == :scope
    assert scope_wk.shell_runtime.state.whichkey.node != nil

    # Even if :scope WhichKey and ActMenu coexist in state, Escape goes to ActMenu first
    both =
      ActMenuWorkflow.replace(
        scope_wk,
        ActMenu.new(
          "Prompt act",
          :neutral,
          nil,
          {:prompt, 1},
          [{"This prompt", "y", "Yes", "y", "", false, {:prompt, :yes}}],
          []
        )
      )

    assert both.shell_runtime.state.whichkey.owner == :scope
    assert ActMenuWorkflow.current(both) != nil

    after_esc = Router.route_key(both, 27, 0)
    assert ActMenuWorkflow.current(after_esc) == nil
    assert PromptUI.open?(after_esc)
    assert after_esc.shell_runtime.state.whichkey.owner == :scope

    # Opening ActMenu for typing via Ctrl-. dismisses :scope WhichKey and Escape closes ActMenu
    after_ctrl_dot = Router.route_key(scope_wk, ?., 0x02)
    assert after_ctrl_dot.shell_runtime.state.whichkey.node == nil
    assert ActMenuWorkflow.current(after_ctrl_dot) != nil

    closed = Router.route_key(after_ctrl_dot, 27, 0)
    assert ActMenuWorkflow.current(closed) == nil
    assert PromptUI.open?(closed)
  end

  test "foreground move_to_project Act menu binds keys, preserves full destination title, and rejects clipped approvals" do
    root = Minga.Test.TempDir.create!()

    dest =
      Path.join([
        root,
        "deeply-nested-workspace-path",
        "organization-with-a-very-long-name",
        "new-target-project"
      ])

    {:ok, canon_root} = Minga.Project.Root.canonical_path(root)

    canon_dest =
      Path.join([
        canon_root,
        "deeply-nested-workspace-path",
        "organization-with-a-very-long-name",
        "new-target-project"
      ])

    target = MingaAgent.ToolApproval.Target.new("fg-move-session", "req-fg-1", "move-fg-1")

    approval =
      MingaAgent.ToolApproval.new(
        tool_call_id: "move-fg-1",
        name: "move_to_project",
        args: %{"path" => dest}
      )
      |> MingaAgent.ToolApproval.public(target)

    parent = self()

    responder =
      spawn(fn ->
        receive do
          {:"$gen_call", from, {:respond_to_approval, ^target, decision}} ->
            GenServer.reply(from, :ok)
            send(parent, {:approval_answered, decision})
        end
      end)

    pending = MingaEditor.Agent.PendingApproval.new(responder, approval)

    base =
      TestHelpers.base_state(content: "before")
      |> put_in([Access.key(:workspace), Access.key(:keymap_scope)], :agent)

    agent =
      base.shell_runtime.state
      |> MingaEditor.Shell.Traditional.State.agent()
      |> MingaEditor.State.Agent.set_pending_approval(pending)

    shell = MingaEditor.Shell.Traditional.State.replace_agent(base.shell_runtime.state, agent)
    state = %{base | shell_runtime: %{base.shell_runtime | state: shell}}

    opened = ActMenuWorkflow.open(state)
    menu = ActMenuWorkflow.current(opened)
    model = ActMenu.model(menu)

    assert model.bound_keys? == true
    assert model.title =~ canon_dest
    assert model.title =~ "Will create and initialize with git init"
    assert Enum.map(model.lead ++ model.rows, & &1.label) == ["Allow once", "Deny"]

    # Untagged keys and clipped/invisible presentations cannot approve.
    assert {:handled, ^opened} = ActMenuInput.handle_key(opened, ?y, 0)
    assert ActMenuInput.presented_key(opened, model.id, ?y, 0, false) == opened
    refute_received {:approval_answered, _}

    # Visible presentation answers Allow once cleanly.
    answered = ActMenuInput.presented_key(opened, model.id, ?y, 0, true)
    assert ActMenuWorkflow.current(answered) == nil
    assert_receive {:approval_answered, :approve}
  end

  test "Ctrl-. opens the Act menu in CUA mode inside a code buffer and Escape restores CUA typing" do
    options =
      start_supervised!(Supervisor.child_spec({Minga.Config.Options, name: nil}, id: make_ref()))

    ctx = start_editor("hello world", editing_model: :cua, options_server: options)
    assert editor_state(ctx).interaction.editing_model == :cua

    opened = send_key_sync(ctx, ?., 0x02)

    assert %Minga.RenderModel.UI.ActMenu{} =
             opened |> ActMenuWorkflow.current() |> ActMenu.model()

    closed = send_keys_sync(ctx, "<Esc>")
    assert ActMenuWorkflow.current(closed) == nil
    assert closed.interaction.editing_model == :cua
    assert buffer_content(ctx) == "hello world"
  end

  @tag :tmp_dir
  test "Ctrl-. opens the File Tree Act menu in CUA mode for the selected entry", %{tmp_dir: root} do
    first = Path.join(root, "alpha.ex")
    File.write!(first, "defmodule Alpha, do: nil\n")

    options =
      start_supervised!(Supervisor.child_spec({Minga.Config.Options, name: nil}, id: make_ref()))

    ctx =
      start_editor("defmodule Alpha, do: nil\n",
        file_path: first,
        project_root: root,
        editing_model: :cua,
        options_server: options
      )

    Minga.Test.Call.replace_state(
      ctx.editor,
      &MingaEditor.Commands.execute(&1, :toggle_file_tree)
    )

    wait_until(ctx, fn state -> FileTreeState.status(state.workspace.file_tree) == :ready end)

    opened = send_key_sync(ctx, ?., 0x02)
    assert %{title: "alpha.ex"} = opened |> ActMenuWorkflow.current() |> ActMenu.model()
  end

  @tag :tmp_dir
  test "Ctrl-. in CUA mode does not steal input from Onboarding", %{tmp_dir: root} do
    options =
      start_supervised!(Supervisor.child_spec({Minga.Config.Options, name: nil}, id: make_ref()))

    ctx = start_editor("hello world", editing_model: :cua, options_server: options)

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      onboarding = %MingaEditor.State.Onboarding{
        config_path: Path.join(root, "config.exs"),
        gui_settings_path: Path.join(root, "gui.json"),
        rollback_snapshot: %{}
      }

      ModalWorkflow.open(state, {:onboarding, onboarding})
    end)

    after_key = send_key_sync(ctx, ?., 0x02)
    assert ActMenuWorkflow.current(after_key) == nil
    assert match?({:onboarding, _}, after_key.shell_runtime.state.modal)
  end

  @tag :tmp_dir
  test "Ctrl-. in CUA mode does not steal input from File Tree filtering or inline editing", %{
    tmp_dir: root
  } do
    first = Path.join(root, "alpha.ex")
    File.write!(first, "defmodule Alpha, do: nil\n")

    options =
      start_supervised!(Supervisor.child_spec({Minga.Config.Options, name: nil}, id: make_ref()))

    ctx =
      start_editor("defmodule Alpha, do: nil\n",
        file_path: first,
        project_root: root,
        editing_model: :cua,
        options_server: options
      )

    Minga.Test.Call.replace_state(
      ctx.editor,
      &MingaEditor.Commands.execute(&1, :toggle_file_tree)
    )

    wait_until(ctx, fn state -> FileTreeState.status(state.workspace.file_tree) == :ready end)

    # Filtering sub-state: Ctrl-. must not open the Act Menu.
    Minga.Test.Call.replace_state(
      ctx.editor,
      &MingaEditor.Commands.execute(&1, :tree_filter)
    )

    filtering_state = send_key_sync(ctx, ?., 0x02)
    assert ActMenuWorkflow.current(filtering_state) == nil
    assert filtering_state.workspace.file_tree.interaction == :filtering

    # Cancel filter and enter inline editing (:tree_rename): Ctrl-. must not open the Act Menu.
    send_keys_sync(ctx, "<Esc>")
    wait_until(ctx, fn state -> FileTreeState.status(state.workspace.file_tree) == :ready end)

    Minga.Test.Call.replace_state(
      ctx.editor,
      &MingaEditor.Commands.execute(&1, :tree_rename)
    )

    editing_state = send_key_sync(ctx, ?., 0x02)
    assert ActMenuWorkflow.current(editing_state) == nil
    assert FileTreeState.editing?(editing_state.workspace.file_tree)
  end

  @tag :tmp_dir
  test "File Tree Act menu shows platform-specific Reveal labels and direct shortcut hints", %{
    tmp_dir: root
  } do
    dir = Path.join(root, "lib")
    file = Path.join(root, "README.md")
    File.mkdir_p!(dir)
    File.write!(file, "# hi\n")

    ctx = start_editor("# hi\n", file_path: file, project_root: root)
    send_keys_sync(ctx, "<Space>op")
    wait_until(ctx, fn state -> FileTreeState.status(state.workspace.file_tree) == :ready end)

    state = :sys.get_state(ctx.editor)
    tree = FileTreeState.resident_tree(state.workspace.file_tree)
    gen = FileTreeState.presentation_generation(state.workspace.file_tree)
    dir_entry = Enum.find(tree.entries, &(&1.name == "lib"))
    file_entry = Enum.find(tree.entries, &(&1.name == "README.md"))
    assert dir_entry != nil and file_entry != nil

    macos_state =
      put_in(
        state.frontend.capabilities,
        MingaEditor.Frontend.Capabilities.for_backend(:gui)
      )

    linux_state =
      put_in(
        state.frontend.capabilities,
        MingaEditor.Frontend.Capabilities.for_backend(:gtk)
      )

    tui_state =
      put_in(
        state.frontend.capabilities,
        MingaEditor.Frontend.Capabilities.default()
      )

    macos_dir_menu =
      macos_state
      |> ActMenuWorkflow.open_target(
        {:file_tree, gen, MingaEditor.FileTree.Row.id_for(dir_entry)}
      )
      |> ActMenuWorkflow.current()
      |> ActMenu.model()

    macos_dir_hints = Map.new(macos_dir_menu.rows, &{&1.label, &1.hint})
    assert macos_dir_hints["New file…"] == "a"
    assert macos_dir_hints["New folder…"] == "A"
    assert macos_dir_hints["Rename"] == "R"
    assert macos_dir_hints["Copy path"] == "y"
    assert macos_dir_hints["Move to Trash"] == "d"
    assert Map.has_key?(macos_dir_hints, "Reveal in Finder")
    assert Map.has_key?(macos_dir_hints, "Open in Terminal")
    refute Map.has_key?(macos_dir_hints, "Reveal in File Manager")

    linux_file_menu =
      linux_state
      |> ActMenuWorkflow.open_target(
        {:file_tree, gen, MingaEditor.FileTree.Row.id_for(file_entry)}
      )
      |> ActMenuWorkflow.current()
      |> ActMenu.model()

    linux_file_hints = Map.new(linux_file_menu.rows, &{&1.label, &1.hint})
    assert linux_file_hints["Rename"] == "R"
    assert linux_file_hints["Copy path"] == "y"
    assert linux_file_hints["Move to Trash"] == "d"
    refute Map.has_key?(linux_file_hints, "Reveal in File Manager")
    refute Map.has_key?(linux_file_hints, "Reveal in Finder")
    refute Map.has_key?(linux_file_hints, "Open in Terminal")

    tui_file_menu =
      tui_state
      |> ActMenuWorkflow.open_target(
        {:file_tree, gen, MingaEditor.FileTree.Row.id_for(file_entry)}
      )
      |> ActMenuWorkflow.current()
      |> ActMenu.model()

    tui_labels = Enum.map(tui_file_menu.rows, & &1.label)
    refute "Reveal in Finder" in tui_labels
    refute "Reveal in File Manager" in tui_labels
    refute "Open in Terminal" in tui_labels

    cua_dir_menu =
      macos_state
      |> put_in([Access.key(:interaction), Access.key(:editing_model)], :cua)
      |> ActMenuWorkflow.open_target(
        {:file_tree, gen, MingaEditor.FileTree.Row.id_for(dir_entry)}
      )
      |> ActMenuWorkflow.current()
      |> ActMenu.model()

    assert [%{hint: "↩"}] = cua_dir_menu.lead
    cua_dir_hints = Map.new(cua_dir_menu.rows, &{&1.label, &1.hint})
    assert cua_dir_hints["New file…"] == ""
    assert cua_dir_hints["New folder…"] == ""
    assert cua_dir_hints["Rename"] == ""
    assert cua_dir_hints["Copy path"] == ""
    assert cua_dir_hints["Move to Trash"] == ""

    keymap = start_supervised!({Minga.Keymap.Active, name: nil})
    :ok = Minga.Keymap.bind(keymap, {:file_tree, :normal}, "a", :tree_refresh, "Refresh", [])
    :ok = Minga.Keymap.bind(keymap, {:file_tree, :normal}, "C-n", :tree_new_file, "New file", [])
    :ok = Minga.Keymap.bind(keymap, {:file_tree, :normal}, "A", :tree_refresh, "Refresh", [])

    rebound_dir_menu =
      macos_state
      |> put_in([Access.key(:interaction), Access.key(:keymap_server)], keymap)
      |> ActMenuWorkflow.open_target(
        {:file_tree, gen, MingaEditor.FileTree.Row.id_for(dir_entry)}
      )
      |> ActMenuWorkflow.current()
      |> ActMenu.model()

    rebound_hints = Map.new(rebound_dir_menu.rows, &{&1.label, &1.hint})
    assert rebound_hints["New file…"] == "⌃N"
    assert rebound_hints["New folder…"] == ""
    assert rebound_hints["Rename"] == "R"
  end

  test "surface_action act_menu on StructuredList surfaces that do not handle it is ignored cleanly" do
    state = TestHelpers.base_state(content: "hello")

    for surface_id <- [0, 1, 2, 3, 4, 5] do
      after_action =
        MingaEditor.Handlers.GuiActionHandler.dispatch(
          state,
          {:surface_action, surface_id, 1, "act_menu", 1}
        )

      assert ActMenuWorkflow.current(after_action) == nil
      assert after_action.workspace.keymap_scope == state.workspace.keymap_scope
    end

    table = Module.concat(__MODULE__, "DisplayOnlySidebar#{System.unique_integer([:positive])}")
    owner = start_supervised!({MingaEditor.Extension.Sidebar, name: table})
    {:ok, host} = Minga.Extension.Publication.host(owner)

    assert :ok =
             MingaEditor.Extension.Sidebar.register(host, :config, %{
               id: "display_only",
               display_name: "Display Only",
               visible?: true,
               snapshot:
                 MingaEditor.Extension.Sidebar.Snapshot.new(
                   rows: [%{id: "item_1", text: "Row 1"}]
                 )
             })

    ext_state = %{
      state
      | extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(panel_publication: host)
    }

    alias MingaEditor.Extension.PanelOffers
    alias MingaEditor.Extension.Sidebar.View

    ext_state = View.capture(ext_state)
    {entry, target} = View.frame(ext_state)
    ext_state = PanelOffers.frame_applied(ext_state, PanelOffers.frame_binding(ext_state, target))

    after_ext =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        ext_state,
        {:surface_action, 7, entry.offer, "act_menu", 1}
      )

    assert after_ext == ext_state
    assert NoticeWorkflow.message(after_ext) == nil
    assert ActMenuWorkflow.current(after_ext) == nil
  end

  defp change(buffer, row, text, task),
    do: replace(buffer, {row, 0}, byte_size(text), text, task)

  defp replace(buffer, position, removed, text, task),
    do: replace_with_source(buffer, position, removed, text, EditSource.minga(task, text))

  defp replace_with_source(buffer, position, removed, text, source) do
    assert {:ok, _receipt} =
             BufferProcess.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               position,
               removed,
               text,
               source
             )
  end
end
