defmodule MingaEditor.Input.PasteEventTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Test.Call
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.CommandStateHelpers
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.PickerUI
  alias MingaEditor.PromptUI
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State.{ExtensionSurfaces, Interaction}
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.UI.Picker.Item

  defmodule PromptHandler do
    @behaviour MingaEditor.UI.Prompt.Handler

    @impl true
    def label, do: "Input: "

    @impl true
    def on_submit(_text, state), do: state
  end

  defmodule PickerSource do
    @behaviour MingaEditor.UI.Picker.Source

    @impl true
    def title, do: "Test"

    @impl true
    def candidates(_context),
      do: [%Item{id: "alpha", label: "alpha"}, %Item{id: "beta", label: "beta"}]

    @impl true
    def on_select(_item, state), do: state
  end

  defmodule SidebarWithoutPaste do
    @behaviour MingaEditor.Input.Handler

    @impl true
    def handle_key(state, _codepoint, _modifiers), do: {:handled, state}
  end

  @events __MODULE__.Events

  setup_all do
    start_supervised!({Minga.Events, name: @events})
    %{paste_options: start_supervised!({Options, name: nil})}
  end

  describe "document insertion" do
    test "inserts at line start, middle, and EOF without deleting adjacent text", %{
      paste_options: options
    } do
      for {position, expected} <- [{{0, 0}, "Zabc"}, {{0, 1}, "aZbc"}, {{0, 3}, "abcZ"}] do
        ctx = paste_state(options, "abc")
        Buffer.move_to(active(ctx), position)

        ctx = paste(ctx, "Z")

        assert Buffer.content(active(ctx)) == expected
      end
    end

    test "inserts into an empty buffer and preserves a trailing newline", %{
      paste_options: options
    } do
      empty = paste_state(options, "")
      empty = paste(empty, "Z")
      assert Buffer.content(active(empty)) == "Z"

      trailing = paste_state(options, "abc\n")
      Buffer.move_to(active(trailing), {1, 0})
      trailing = paste(trailing, "Z\n")
      assert Buffer.content(active(trailing)) == "abc\nZ\n"
    end

    test "uses byte-positioned Unicode grapheme boundaries", %{paste_options: options} do
      ctx = paste_state(options, "a😀b")
      Buffer.move_to(active(ctx), {0, 1})

      ctx = paste(ctx, "é")

      assert Buffer.content(active(ctx)) == "aé😀b"
      assert Buffer.cursor(active(ctx)) == {0, 3}
    end

    test "empty input is an exact no-op", %{paste_options: options} do
      ctx = paste_state(options, "abc")
      Buffer.move_to(active(ctx), {0, 1})
      version = Buffer.version(active(ctx))

      ctx = paste(ctx, "")

      assert Buffer.content(active(ctx)) == "abc"
      assert Buffer.cursor(active(ctx)) == {0, 1}
      assert Buffer.version(active(ctx)) == version
    end

    test "keeps Normal and Insert model transitions consistent", %{paste_options: options} do
      normal = paste_state(options, "abc")
      Buffer.move_to(active(normal), {0, 1})
      normal = paste(normal, "Z")
      assert normal.workspace.editing.mode == :normal

      insert = paste_state(options, "abc")
      Buffer.move_to(active(insert), {0, 1})
      insert = press(insert, ?i)
      insert = paste(insert, "Z")
      assert insert.workspace.editing.mode == :insert
      insert = press(insert, ?Q)
      assert Buffer.content(active(insert)) == "aZQbc"
      insert = press(insert, 27)
      assert insert.workspace.editing.mode == :normal
      assert Buffer.cursor(active(insert)) == {0, 2}

      paste_only = paste_state(options, "abc")
      :ok = Buffer.move_to(active(paste_only), {0, 1})
      escaped = paste_only |> press(?i) |> paste("Z") |> press(27)
      assert escaped.workspace.editing.mode == :normal
      assert Buffer.content(active(escaped)) == "aZbc"
      assert Buffer.cursor(active(escaped)) == {0, 1}
    end

    test "uses the shared decoded route for the terminal frontend" do
      ctx = start_editor("abc", backend: :tui)
      Buffer.move_to(ctx.buffer, {0, 1})

      paste(ctx, "Z")

      assert Buffer.content(ctx.buffer) == "aZbc"
    end
  end

  describe "selection replacement" do
    test "replaces a partial character selection and exits Visual mode", %{paste_options: options} do
      ctx = paste_state(options, "abcd")
      ctx = select(ctx, {0, 1}, {0, 2}, :char)

      ctx = paste(ctx, "Z")

      assert Buffer.content(active(ctx)) == "aZd"
      assert ctx.workspace.editing.mode == :normal
      assert Buffer.cursor(active(ctx)) == {0, 2}
    end

    test "replaces a multiline character selection exactly", %{paste_options: options} do
      ctx = paste_state(options, "one\ntwo\nthree")
      ctx = select(ctx, {0, 1}, {1, 1}, :char)

      ctx = paste(ctx, "Z")

      assert Buffer.content(active(ctx)) == "oZo\nthree"
      assert ctx.workspace.editing.mode == :normal
    end

    test "replaces a reversed selection with multiline Unicode text", %{paste_options: options} do
      ctx = paste_state(options, "abcd")
      ctx = select(ctx, {0, 3}, {0, 1}, :char)

      ctx = paste(ctx, "😀\nβ")

      assert Buffer.content(active(ctx)) == "a😀\nβ"
      assert ctx.workspace.editing.mode == :normal
      assert Buffer.cursor(active(ctx)) == {1, 2}
    end

    test "replaces a linewise selection without deleting surrounding lines", %{
      paste_options: options
    } do
      ctx = paste_state(options, "zero\none\ntwo\nthree")
      ctx = select(ctx, {1, 0}, {2, 0}, :line)

      ctx = paste(ctx, "Z")

      assert Buffer.content(active(ctx)) == "zero\nZ\nthree"
      assert ctx.workspace.editing.mode == :normal
      assert Buffer.cursor(active(ctx)) == {1, 1}

      ctx = press(ctx, ?i)
      ctx = press(ctx, ?Q)

      assert Buffer.content(active(ctx)) == "zero\nZQ\nthree"
    end

    @tag :tmp_dir
    test "Visual line paste preserves the selected CRLF boundary on save and undo", %{
      tmp_dir: root
    } do
      source = "head\r\nold\r\nnext\r\n"
      path = Path.join(root, "lines.txt")
      File.write!(path, source)
      ctx = start_editor(source, file_path: path, project_root: root)
      send_keys_sync(ctx, "jV")
      paste(ctx, "new")
      assert Buffer.cursor(ctx.buffer) == {1, 3}
      send_keys_sync(ctx, ":w<CR>")
      assert File.read!(path) == "head\r\nnew\r\nnext\r\n"
      send_keys_sync(ctx, "u")
      assert Buffer.content(ctx.buffer) == source
    end

    test "does not duplicate the separator after a linewise replacement ending in newline", %{
      paste_options: options
    } do
      ctx = paste_state(options, "zero\none\nthree")
      ctx = select(ctx, {1, 0}, {1, 0}, :line)

      ctx = paste(ctx, "Z\n")

      assert Buffer.content(active(ctx)) == "zero\nZ\nthree"
      assert ctx.workspace.editing.mode == :normal
    end

    test "replaces a selected empty middle line without joining the following line", %{
      paste_options: options
    } do
      ctx = paste_state(options, "zero\n\nthree")
      ctx = select(ctx, {1, 0}, {1, 0}, :line)

      ctx = paste(ctx, "Z")

      assert Buffer.content(active(ctx)) == "zero\nZ\nthree"
      assert ctx.workspace.editing.mode == :normal
    end

    test "preserves the following line when the last selected line is empty", %{
      paste_options: options
    } do
      ctx = paste_state(options, "zero\none\n\nthree")
      ctx = select(ctx, {1, 0}, {2, 0}, :line)

      ctx = paste(ctx, "Z")

      assert Buffer.content(active(ctx)) == "zero\nZ\nthree"
      assert ctx.workspace.editing.mode == :normal
    end

    test "replaces reversed linewise selections with multiline Unicode text", %{
      paste_options: options
    } do
      ctx = paste_state(options, "zero\none\ntwo\nthree")
      ctx = select(ctx, {2, 0}, {1, 0}, :line)

      ctx = paste(ctx, "λ\nβ")

      assert Buffer.content(active(ctx)) == "zero\nλ\nβ\nthree"
      assert ctx.workspace.editing.mode == :normal
    end

    test "replaces a linewise selection at EOF without adding a separator", %{
      paste_options: options
    } do
      without_newline = paste_state(options, "zero\none")
      without_newline = select(without_newline, {1, 0}, {1, 0}, :line)
      without_newline = paste(without_newline, "Z")
      assert Buffer.content(active(without_newline)) == "zero\nZ"

      with_newline = paste_state(options, "zero\none")
      with_newline = select(with_newline, {1, 0}, {1, 0}, :line)
      with_newline = paste(with_newline, "Z\n")
      assert Buffer.content(active(with_newline)) == "zero\nZ\n"
    end

    test "replaces an empty final line without changing the preceding separator", %{
      paste_options: options
    } do
      ctx = paste_state(options, "zero\n")
      ctx = select(ctx, {1, 0}, {1, 0}, :line)

      ctx = paste(ctx, "é")

      assert Buffer.content(active(ctx)) == "zero\né"
      assert ctx.workspace.editing.mode == :normal
    end

    test "select all replaces the whole document, including a trailing newline and Unicode", %{
      paste_options: options
    } do
      ctx = paste_state(options, "a😀b\n")
      ctx = MingaEditor.Commands.execute(ctx, :select_all)
      assert ctx.workspace.editing.mode == :visual

      ctx = paste(ctx, "Z")

      assert Buffer.content(active(ctx)) == "Z"
      assert ctx.workspace.editing.mode == :normal
    end

    test "linewise selection in an empty buffer accepts replacement text", %{
      paste_options: options
    } do
      ctx = paste_state(options, "")
      ctx = select(ctx, {0, 0}, {0, 0}, :line)

      ctx = paste(ctx, "Z")

      assert Buffer.content(active(ctx)) == "Z"
      assert ctx.workspace.editing.mode == :normal
    end

    test "empty paste preserves the active selection", %{paste_options: options} do
      ctx = paste_state(options, "abc")
      ctx = select(ctx, {0, 0}, {0, 2}, :char)

      ctx = paste(ctx, "")

      assert Buffer.content(active(ctx)) == "abc"
      assert Buffer.cursor(active(ctx)) == {0, 2}
      assert ctx.workspace.editing.mode == :visual
    end

    test "CUA select all uses the active selection and leaves a typing caret", %{
      paste_options: options
    } do
      ctx = paste_state(options, "abc", editing_model: :cua)
      ctx = press(ctx, ?a, 0x08)
      assert ctx.workspace.editing.mode == :visual

      ctx = paste(ctx, "Z")
      ctx = press(ctx, ?Q)

      assert Buffer.content(active(ctx)) == "ZQ"
      assert ctx.workspace.editing.mode == :normal
    end

    test "read-only failure preserves content, cursor, and selection with no undo entry", %{
      paste_options: options
    } do
      ctx = paste_state(options, "abc")
      ctx = select(ctx, {0, 0}, {0, 2}, :char)
      Buffer.set_read_only(active(ctx), true)
      version = Buffer.version(active(ctx))

      ctx = paste(ctx, "Z")

      assert Buffer.content(active(ctx)) == "abc"
      assert Buffer.cursor(active(ctx)) == {0, 2}
      assert ctx.workspace.editing.mode == :visual
      assert Buffer.version(active(ctx)) == version
      assert BufferProcess.last_undo_source(active(ctx)) == nil
    end

    test "a replacement the buffer rejects keeps content and selection and shows why", %{
      paste_options: options
    } do
      ctx = paste_state(options, "abc")
      ctx = select(ctx, {0, 0}, {0, 1}, :char)
      version = Buffer.version(active(ctx))

      # Not valid UTF-8, so the buffer rejects the replacement.
      state = MingaEditor.Input.Paste.handle(ctx, <<0xFF>>)

      assert Buffer.content(active(ctx)) == "abc"
      assert Buffer.version(active(ctx)) == version
      assert state.workspace.editing.mode == :visual
      assert BufferProcess.last_undo_source(active(ctx)) == nil

      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
               "Paste failed: :invalid_utf8"
    end

    test "read-only failure preserves a linewise selection with no undo entry", %{
      paste_options: options
    } do
      ctx = paste_state(options, "zero\none\nthree")
      ctx = select(ctx, {1, 0}, {1, 0}, :line)
      Buffer.set_read_only(active(ctx), true)
      version = Buffer.version(active(ctx))

      ctx = paste(ctx, "Z\n")

      assert Buffer.content(active(ctx)) == "zero\none\nthree"
      assert Buffer.cursor(active(ctx)) == {1, 0}
      assert ctx.workspace.editing.mode == :visual
      assert Buffer.version(active(ctx)) == version
      assert BufferProcess.last_undo_source(active(ctx)) == nil
    end

    test "paste is one isolated Undo and Redo step", %{paste_options: options} do
      ctx = paste_state(options, "abcd")
      ctx = select(ctx, {0, 1}, {0, 2}, :char)

      ctx = paste(ctx, "XYZ")
      assert Buffer.content(active(ctx)) == "aXYZd"

      assert Buffer.undo(active(ctx)) == :ok
      assert Buffer.content(active(ctx)) == "abcd"
      assert Buffer.cursor(active(ctx)) == {0, 2}

      assert Buffer.redo(active(ctx)) == :ok
      assert Buffer.content(active(ctx)) == "aXYZd"
      assert Buffer.cursor(active(ctx)) == {0, 4}
    end

    test "linewise paste is one isolated Undo and Redo step", %{paste_options: options} do
      ctx = paste_state(options, "zero\none\nthree")
      ctx = select(ctx, {1, 0}, {1, 0}, :line)

      ctx = paste(ctx, "Z\n")
      assert Buffer.content(active(ctx)) == "zero\nZ\nthree"

      assert Buffer.undo(active(ctx)) == :ok
      assert Buffer.content(active(ctx)) == "zero\none\nthree"
      assert Buffer.cursor(active(ctx)) == {1, 0}

      assert Buffer.redo(active(ctx)) == :ok
      assert Buffer.content(active(ctx)) == "zero\nZ\nthree"
      assert Buffer.cursor(active(ctx)) == {2, 0}
    end
  end

  describe "focused input ownership" do
    test "pasted answers neither edit the file nor advance the substitute confirmation" do
      ctx = start_editor("one foo foo")
      send_keys_sync(ctx, ":%s/foo/bar/gc<CR>")
      assert editor_mode(ctx) == :substitute_confirm
      cursor = Buffer.cursor(ctx.buffer)

      paste(ctx, "a")

      assert editor_mode(ctx) == :substitute_confirm
      assert buffer_content(ctx) == "one foo foo"
      assert Buffer.cursor(ctx.buffer) == cursor
      refute Buffer.dirty?(ctx.buffer)

      send_keys_sync(ctx, "ny")
      assert editor_mode(ctx) == :normal
      assert buffer_content(ctx) == "one foo bar"
    end

    test "tool, extension and file deletion questions reject pasted answers" do
      alias Minga.Mode.{DeleteConfirmState, ExtensionConfirmState, ToolConfirmState}
      alias MingaEditor.Input.Paste
      alias MingaEditor.Session.State, as: SessionState

      ctx = start_editor("unchanged")
      state = editor_state(ctx)
      deletion = DeleteConfirmState.new("/notes", "notes", false, {1, 0, 42, :regular})

      for {mode, question} <- [
            {:tool_confirm, %ToolConfirmState{pending: [:pyright]}},
            {:extension_confirm, %ExtensionConfirmState{updates: []}},
            {:delete_confirm, deletion},
            {:delete_confirm, DeleteConfirmState.to_permanent(deletion)}
          ] do
        asking = %{
          state
          | workspace: SessionState.transition_mode(state.workspace, mode, question)
        }

        assert Paste.handle(asking, "y") == asking
        assert buffer_content(ctx) == "unchanged"
        refute Buffer.dirty?(ctx.buffer)
      end
    end

    test "command and search minibuffers receive paste without mutating the document" do
      command = start_editor("abc")
      send_key_sync(command, ?:)
      command_state = paste(command, "write")
      assert command_state.workspace.editing.mode_state.input == "write"
      assert Buffer.content(command.buffer) == "abc"

      search = start_editor("abc abc")
      send_key_sync(search, ?/)
      search_state = paste(search, "bc")
      assert search_state.workspace.editing.mode_state.input == "bc"
      assert Buffer.cursor(search.buffer) == {0, 1}
      assert Buffer.content(search.buffer) == "abc abc"
    end

    test "arrow editing executes the corrected substitute expression" do
      ctx = start_editor("foo foo\n")
      send_keys_sync(ctx, ":%s/foo/baz/g")
      send_key_sync(ctx, 57_350)
      send_key_sync(ctx, 57_350)
      send_keys_sync(ctx, "<BS>r")
      send_key_sync(ctx, 57_351)
      send_key_sync(ctx, 57_351)
      send_key_sync(ctx, 13)
      assert Buffer.content(ctx.buffer) == "bar bar\n"
      assert editor_state(ctx).workspace.editing.mode == :normal
    end

    test "command paste inserts at the interior cursor before execution" do
      ctx = start_editor("foo foo\n")
      send_keys_sync(ctx, ":%s/foo/baz/g")
      send_key_sync(ctx, 57_350)
      send_key_sync(ctx, 57_350)
      send_key_sync(ctx, 127)
      state = paste(ctx, "r")
      assert state.workspace.editing.mode_state.input == "%s/foo/bar/g"
      assert state.workspace.editing.mode_state.cursor == 10
      assert Buffer.content(ctx.buffer) == "foo foo\n"

      send_key_sync(ctx, 13)
      assert Buffer.content(ctx.buffer) == "bar bar\n"
    end

    test "tab and GUI completion acceptance reposition the cursor at the candidate end" do
      {[candidate | _], _total} = MingaEditor.MinibufferData.complete_ex_command("wri")

      for selection <- [:tab, :gui] do
        ctx = start_editor("document")
        send_keys_sync(ctx, ":wri")
        send_key_sync(ctx, 57_350)

        state =
          case selection do
            :tab ->
              send_key_sync(ctx, 9)

            :gui ->
              data = MingaEditor.MinibufferData.from_state(editor_state(ctx))

              send(
                ctx.editor,
                {:minga_input,
                 {:gui_action,
                  %MingaEditor.Target{
                    surface: :command_completion,
                    intent: :accept,
                    generation: data.generation,
                    item_id: candidate.label
                  }}}
              )

              editor_state(ctx)
          end

        mode_state = state.workspace.editing.mode_state
        assert mode_state.input == candidate.label
        assert mode_state.cursor == String.length(candidate.label)
        assert mode_state.candidate_index == 0
      end
    end

    test "prompt and picker overlays receive paste without mutating the document" do
      prompt = start_editor("document")

      Call.replace_state(prompt.editor, fn state ->
        PromptUI.open(state, PromptHandler, default: "ab")
      end)

      prompt_state = paste(prompt, "😀")
      {:prompt, %{prompt_ui: prompt_ui}} = prompt_state.shell_runtime.state.modal
      assert prompt_ui.text == "ab😀"
      assert prompt_ui.cursor == 3
      assert Buffer.content(prompt.buffer) == "document"

      picker = start_editor("document")
      Call.replace_state(picker.editor, &PickerUI.open(&1, PickerSource))

      picker_state = paste(picker, "alp")
      {:picker, %{picker_ui: %{picker: picker_ui}}} = picker_state.shell_runtime.state.modal
      assert picker_ui.query == "alp"
      assert Buffer.content(picker.buffer) == "document"
    end

    test "agent prompt receives paste without mutating the document" do
      ctx = start_editor("document")

      Call.replace_state(ctx.editor, fn state ->
        agent_ui =
          state.workspace.agent_ui |> PromptBuffer.set_input_focused(true) |> UIState.toggle()

        Workflow.install_agent_ui(state, agent_ui)
      end)

      state = paste(ctx, "hello")

      assert PromptBuffer.input_text(state.workspace.agent_ui) == "hello"
      assert Buffer.content(ctx.buffer) == "document"
    end

    test "focused Sessions sidebar does not paste into the document underneath" do
      ctx = start_editor("document", backend: :tui)
      send_keys_sync(ctx, " al")
      assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :sessions_sidebar

      paste(ctx, "α\nβ")

      assert buffer_content(ctx) == "document"
      refute Buffer.dirty?(ctx.buffer)
      assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :sessions_sidebar

      send_key_sync(ctx, ?:)
      state = paste(ctx, "echo hello")
      assert state.workspace.editing.mode_state.input == "echo hello"
      assert buffer_content(ctx) == "document"
      send_key_sync(ctx, 27)

      send_key_sync(ctx, 7)
      assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :editor
      paste(ctx, "Z")
      assert buffer_content(ctx) == "Zdocument"
    end

    test "focused output drawer claims paste without mutating the background document" do
      ctx = start_editor("document")

      Call.replace_state(ctx.editor, &OutputDrawerWorkflow.open(&1, :messages))

      state = paste(ctx, "ignored")

      assert MingaEditor.FocusOwner.derive(state).surface == :output
      assert Buffer.content(ctx.buffer) == "document"
    end

    test "focused extension sidebar without paste support protects the background document" do
      ctx = start_editor("document")
      state = editor_state(ctx)
      host = state.extension_surfaces.panel_publication

      assert :ok =
               Sidebar.register(host, :config, %{
                 id: "paste_test",
                 display_name: "Paste Test",
                 visible?: true,
                 focused?: true,
                 input_handler: SidebarWithoutPaste
               })

      updated = paste(ctx, "ignored")

      assert %{id: "paste_test", focused?: true} = Sidebar.active_left(updated)
      assert Buffer.content(ctx.buffer) == "document"
    end
  end

  defp paste(%MingaEditor.State{} = state, text), do: input(state, decoded_paste(text))

  defp paste(ctx, text) do
    send(ctx.editor, {:minga_input, decoded_paste(text)})
    editor_state(ctx)
  end

  defp decoded_paste(text) do
    assert {:ok, event} = Protocol.decode_event(<<0x06, byte_size(text)::16, text::binary>>)
    event
  end

  defp select(state, anchor, cursor, type) do
    buffer = active(state)
    :ok = Buffer.move_to(buffer, anchor)
    selected = press(state, if(type == :char, do: ?v, else: ?V))
    :ok = Buffer.move_to(buffer, cursor)
    selected
  end

  defp paste_state(options, content, opts \\ []) do
    buffer =
      CommandStateHelpers.start_buffer(content,
        options_server: options,
        events_registry: @events,
        swap_dir: nil
      )

    state = TestHelpers.base_state(buffer: buffer, rendering: :disabled, port_manager: nil)

    %{
      state
      | interaction:
          Interaction.new(
            options_server: options,
            editing_model: Keyword.get(opts, :editing_model, :vim)
          ),
        extension_surfaces:
          ExtensionSurfaces.install_events_registry(state.extension_surfaces, @events)
    }
  end

  defp active(state), do: state.workspace.buffers.active

  defp press(state, key, modifiers \\ 0), do: input(state, {:key_press, key, modifiers})

  defp input(state, event) do
    assert {:noreply, updated} = MingaEditor.handle_info({:minga_input, event}, state)
    updated
  end
end
