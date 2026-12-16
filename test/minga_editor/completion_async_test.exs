defmodule MingaEditor.CompletionAsyncTest do
  @moduledoc "Coverage for processing LSP completion responses off the Editor hot path."

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Editing.Completion
  alias Minga.Editing.Completion.ProviderBatch
  alias Minga.Editing.Completion.Session, as: CompletionSession
  alias Minga.Test.Call
  alias MingaEditor.CompletionHandling
  alias MingaEditor.FocusOwner
  alias MingaEditor.PickerUI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Buffers
  alias MingaEditor.CompletionTrigger
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.UI.Picker.CommandSource

  defp items(raws), do: Completion.parse_response(%{"items" => raws})

  defp completion_from(raws, trigger_pos, prefix) do
    raws
    |> items()
    |> Completion.new(trigger_pos)
    |> Completion.filter(prefix)
  end

  defp open_completion_modal(state, completion, gen) do
    owner = state.shell_runtime.state.tab_bar.active_id
    trigger = %CompletionTrigger{gen: gen, phase: {:pending, {0, 0}}}

    payload =
      CompletionPayload.new(owner,
        buffer: state.workspace.buffers.active,
        completion: completion,
        trigger: trigger
      )

    %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}
    |> ModalWorkflow.open({:completion, payload})
  end

  defp labels(%Completion{filtered: filtered}), do: Enum.map(filtered, & &1.label)

  describe "(a) parse/sort/filter runs off the Editor process" do
    test "the synchronous handler leaves the menu pending and the built menu arrives async" do
      ctx = start_editor("hello")
      on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(ctx.buffer) end)
      state = editor_state(ctx)
      state = %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}
      buffer = state.workspace.buffers.active
      Minga.LSP.SyncServer.put_clients(buffer, [self()])
      snapshot = Minga.Buffer.file_sync_revision(buffer)
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1}
      state = ModalWorkflow.put_completion_trigger(state, trigger)

      result =
        {:ok,
         %{
           "items" => [
             %{"label" => "banana", "filterText" => "banana", "sortText" => "2"},
             %{"label" => "apple", "filterText" => "apple", "sortText" => "1"}
           ]
         }}

      returned =
        CompletionHandling.handle_completion_result(
          state,
          :primary,
          self(),
          buffer,
          snapshot,
          1,
          {0, 0},
          result
        )

      assert MingaEditor.Shell.Traditional.ModalWorkflow.completion(returned) == nil

      assert_receive {:completion_processed, 1, :primary, %Completion{} = built, {0, 0}, ^buffer,
                      ^snapshot}

      assert labels(built) == ["apple", "banana"]
    end
  end

  describe "Unicode prefix acceptance" do
    test "accept replaces the byte-indexed Unicode prefix with the selected text" do
      text = "λe\u0301_va"
      ctx = start_editor(text)
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      :ok = Minga.Buffer.move_to(buffer, {0, byte_size(text)})

      completion =
        [%{"label" => "λe\u0301_value", "insertText" => "λe\u0301_value"}]
        |> items()
        |> Completion.new({0, 0})

      _state =
        state |> open_completion_modal(completion, 1) |> CompletionHandling.accept(completion)

      assert Minga.Buffer.content(buffer) == "λe\u0301_value"
      assert Minga.Buffer.cursor(buffer) == {0, byte_size("λe\u0301_value")}
    end

    test "accept replaces only the typed prefix and keeps the text after the cursor" do
      ctx = start_editor("fo(x)\nnext")
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      :ok = Minga.Buffer.move_to(buffer, {0, 2})

      completion =
        [%{"label" => "foo", "insertText" => "foo"}]
        |> items()
        |> Completion.new({0, 0})

      _state =
        state |> open_completion_modal(completion, 1) |> CompletionHandling.accept(completion)

      assert Minga.Buffer.content(buffer) == "foo(x)\nnext"
      assert Minga.Buffer.cursor(buffer) == {0, 3}
    end
  end

  describe "accepting an LSP text edit" do
    test "the range end is exclusive, so the character after it is kept" do
      {buffer, _state} = accept_text_edit("    han(1)", 7, :utf16, {4, 7}, "handle")

      assert Minga.Buffer.content(buffer) == "    handle(1)"
      assert Minga.Buffer.cursor(buffer) == {0, byte_size("    handle")}
    end

    test "UTF-16 character offsets are converted to byte columns on a non-ASCII line" do
      line = "héllo 🎉 fo(x)"
      # "héllo " is 6 UTF-16 units and "🎉" is 2, so "fo" spans units 9..11 and bytes 12..14.
      {buffer, _state} =
        accept_text_edit(line, byte_size("héllo 🎉 fo"), :utf16, {9, 11}, "foo")

      assert Minga.Buffer.content(buffer) == "héllo 🎉 foo(x)"
      assert Minga.Buffer.cursor(buffer) == {0, byte_size("héllo 🎉 foo")}
    end

    test "a negotiated UTF-8 encoding reads character offsets as bytes" do
      line = "héllo 🎉 fo(x)"

      {buffer, _state} =
        accept_text_edit(line, byte_size("héllo 🎉 fo"), :utf8, {12, 14}, "foo")

      assert Minga.Buffer.content(buffer) == "héllo 🎉 foo(x)"
    end

    test "an offset inside a code point is rejected visibly and changes nothing" do
      line = "héllo 🎉 fo(x)"

      # UTF-16 unit 7 is the middle of the "🎉" surrogate pair.
      {buffer, state} = accept_text_edit(line, byte_size("héllo 🎉 fo"), :utf16, {7, 11}, "foo")

      assert Minga.Buffer.content(buffer) == line

      assert %{title: "Completion failed", body: ":column_not_boundary"} =
               MingaEditor.UI.NotificationCenter.newest_error(state.feedback.notifications)
    end
  end

  @tag :tmp_dir
  test "moving right across an existing suffix cannot extend a completion edit", %{tmp_dir: dir} do
    path = Path.join(dir, "completion.ex")
    File.write!(path, "    d(1)")
    ctx = start_editor("    d(1)", file_path: path)
    client = start_completion_client()
    Minga.LSP.SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(ctx.buffer) end)

    send_keys_sync(ctx, "wihan")
    assert buffer_content(ctx) == "    hand(1)"
    assert buffer_cursor(ctx) == {0, 7}

    assert_receive {^client,
                    {:request_document_async, _uri, _buffer, _snapshot, "textDocument/completion",
                     params, caller, ref}}

    assert params["position"] == %{"line" => 0, "character" => 7}

    raw = %{
      "label" => "handle",
      "textEdit" => %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 4},
          "end" => %{"line" => 0, "character" => 8}
        },
        "newText" => "handle"
      }
    }

    send(caller, {:lsp_response, ref, {:ok, [raw]}})

    wait_until(ctx, fn state ->
      match?(%Completion{}, ModalWorkflow.completion(state))
    end)

    send_key_sync(ctx, 57_351)
    assert buffer_cursor(ctx) == {0, 8}
    assert buffer_content(ctx) == "    hand(1)"

    state = send_key_sync(ctx, 9)
    assert buffer_content(ctx) == "    hand(1)"

    assert %{title: "Completion failed", body: ":stale_edit"} =
             MingaEditor.UI.NotificationCenter.newest_error(state.feedback.notifications)
  end

  test "a new buffer in the same tab can accept its own completion while the old request was pending" do
    dir = Minga.Test.TempDir.create!()
    [path_a, path_b] = Enum.map(["first.ex", "second.ex"], &Path.join(dir, &1))
    File.write!(path_a, "first")
    File.write!(path_b, "second")
    ctx = start_editor("first", file_path: path_a)
    first = ctx.buffer
    :ok = Minga.API.open(path_b, ctx.editor)
    second = active_buffer(ctx)
    on_exit(fn -> if Process.alive?(second), do: GenServer.stop(second) end)
    :ok = Minga.API.execute(:buffer_prev, ctx.editor)

    client = start_completion_client()

    for buffer <- [first, second] do
      Minga.LSP.SyncServer.put_clients(buffer, [client])
      on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)
    end

    send_keys_sync(ctx, "i.")

    assert_receive {^client,
                    {:request_document_async, _, ^first, _, "textDocument/completion", _, _caller,
                     first_ref}}

    :ok = Minga.API.execute(:buffer_next, ctx.editor)
    assert active_buffer(ctx) == second
    assert editor_mode(ctx) == :insert
    assert_receive {^client, {:cancel_request, ^first_ref}}

    send_keys_sync(ctx, ".")

    assert_receive {^client,
                    {:request_document_async, _, ^second, _, "textDocument/completion", _, caller,
                     second_ref}}

    send(caller, {:lsp_response, second_ref, {:ok, [%{"label" => "offer"}]}})
    wait_until(ctx, fn state -> match?(%Completion{}, ModalWorkflow.completion(state)) end)

    send_key_sync(ctx, 9)
    assert Minga.Buffer.content(first) == ".first"
    assert Minga.Buffer.content(second) == ".offersecond"
  end

  @tag :tmp_dir
  test "opening an API picker cancels the displaced session's held resolve before the source exits",
       %{tmp_dir: dir} do
    path = Path.join(dir, "resolve.ex")
    File.write!(path, "text")
    ctx = start_editor("text", file_path: path)
    client = start_completion_client()
    Minga.LSP.SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(ctx.buffer) end)

    send_keys_sync(ctx, "iof")

    assert_receive {^client,
                    {:request_document_async, _, _, _, "textDocument/completion", _, caller, ref}}

    raw = %{"label" => "offer"}
    send(caller, {:lsp_response, ref, {:ok, [raw]}})
    wait_until(ctx, fn state -> match?(%Completion{}, ModalWorkflow.completion(state)) end)

    state = send_key_sync(ctx, ?n, MingaEditor.Input.mod_ctrl())

    assert %CompletionSession{} =
             session =
             state |> ModalWorkflow.completion_trigger() |> CompletionTrigger.session()

    assert %Completion.Item{} =
             item = state |> ModalWorkflow.completion() |> Completion.selected_item()

    send(
      ctx.editor,
      {:completion_resolve, session.id, session.generation, item.provider_id, item.id}
    )

    assert_receive {^client,
                    {:async_request, "completionItem/resolve", ^raw, editor, resolve_ref}}

    :ok = Minga.API.execute(:buffer_list_all, ctx.editor)
    assert picker_open?(ctx)
    assert_receive {^client, {:cancel_request, ^resolve_ref}}

    send(editor, {:lsp_response, resolve_ref, {:ok, %{"documentation" => "late"}}})
    assert picker_open?(ctx)
    :ok = GenServer.stop(ctx.buffer)
  end

  defp start_completion_client do
    parent = self()

    client =
      start_supervised!(
        {Task,
         fn ->
           Minga.LSP.Client.Metadata.publish(
             %{"completionProvider" => %{"triggerCharacters" => ["."]}},
             :utf16
           )

           send(parent, {:negotiated, self()})
           completion_client_loop(parent)
         end},
        id: make_ref()
      )

    assert_receive {:negotiated, ^client}
    client
  end

  defp completion_client_loop(parent) do
    receive do
      {:"$gen_cast", message} -> send(parent, {self(), message})
    end

    completion_client_loop(parent)
  end

  describe "accepting an LSP text edit after editing since the request" do
    test "a character deleted since the request shortens the range, keeping the text after it" do
      {ctx, state} = open_text_edit_menu("    han(1)", 7, {4, 7}, "handle")

      :ok = Minga.Buffer.delete_before(ctx.buffer)
      state = CompletionHandling.maybe_handle(state, true, 127, 0)
      assert %Completion{} = completion = ModalWorkflow.completion(state)

      _state = CompletionHandling.accept(state, completion)

      assert Minga.Buffer.content(ctx.buffer) == "    handle(1)"
      assert Minga.Buffer.cursor(ctx.buffer) == {0, byte_size("    handle")}
    end

    test "characters typed since the request are replaced too" do
      {ctx, state} = open_text_edit_menu("    han(1)", 7, {4, 7}, "handle")

      :ok = Minga.Buffer.insert_text(ctx.buffer, "dl")
      state = CompletionHandling.maybe_handle(state, true, ?l, 0)

      _state = CompletionHandling.accept(state, ModalWorkflow.completion(state))

      assert Minga.Buffer.content(ctx.buffer) == "    handle(1)"
    end

    test "a server range ending past the cursor keeps its distance from the cursor" do
      # The server replaces the whole word "hanxx", which extends past the request cursor.
      {ctx, state} = open_text_edit_menu("    hanxx(1)", 7, {4, 9}, "handle")

      :ok = Minga.Buffer.insert_text(ctx.buffer, "d")
      state = CompletionHandling.maybe_handle(state, true, ?d, 0)

      _state = CompletionHandling.accept(state, ModalWorkflow.completion(state))

      assert Minga.Buffer.content(ctx.buffer) == "    handle(1)"
    end

    test "a deletion before a non-ASCII range end converts the end against the request line" do
      # "é" is one UTF-16 unit and two bytes; the request was sent after "hé".
      {ctx, state} = open_text_edit_menu("    hé(1)", byte_size("    hé"), {4, 6}, "hello")

      :ok = Minga.Buffer.delete_before(ctx.buffer)
      state = CompletionHandling.maybe_handle(state, true, 127, 0)

      _state = CompletionHandling.accept(state, ModalWorkflow.completion(state))

      assert Minga.Buffer.content(ctx.buffer) == "    hello(1)"
    end
  end

  # Opens a session-backed completion menu with one text-edit item, as if a UTF-16 LSP client had
  # answered a request sent with the cursor at `cursor_col`; the word starts at the range start.
  defp open_text_edit_menu(line, cursor_col, {start_char, end_char}, new_text) do
    ctx = start_editor(line)
    state = editor_state(ctx)
    buffer = state.workspace.buffers.active
    :ok = Minga.Buffer.move_to(buffer, {0, cursor_col})
    client = start_encoding_responder(:utf16)
    provider_id = {:lsp_client, client}
    version = Minga.Buffer.version(buffer)
    trigger_pos = {0, start_char}
    request_ref = make_ref()

    session =
      CompletionSession.new(make_ref(), 1, buffer, version, trigger_pos)
      |> CompletionSession.register_requests(
        [{provider_id, client, request_ref}],
        {{0, cursor_col}, line}
      )

    raw = %{
      "label" => new_text,
      "textEdit" => %{
        "range" => %{
          "start" => %{"line" => 0, "character" => start_char},
          "end" => %{"line" => 0, "character" => end_char}
        },
        "newText" => new_text
      }
    }

    batch =
      ProviderBatch.from_response(session.id, 1, provider_id, client, request_ref, [raw])

    {:ok, session} = CompletionSession.accept_batch(session, batch)
    completion = Completion.new(CompletionSession.index(session), trigger_pos, nil)
    trigger = CompletionTrigger.new() |> CompletionTrigger.put_session(session)
    owner = state.shell_runtime.state.tab_bar.active_id

    payload =
      CompletionPayload.new(owner,
        buffer: state.workspace.buffers.active,
        completion: completion,
        trigger: trigger
      )

    state =
      %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}
      |> ModalWorkflow.open({:completion, payload})

    {ctx, state}
  end

  # Accepts one text-edit item from an LSP client that negotiated `encoding`, with the cursor at
  # `cursor_col` on the single line `line`.
  defp accept_text_edit(line, cursor_col, encoding, {start_char, end_char}, new_text) do
    ctx = start_editor(line)
    state = editor_state(ctx)
    buffer = state.workspace.buffers.active
    :ok = Minga.Buffer.move_to(buffer, {0, cursor_col})
    client = start_encoding_responder(encoding)

    completion =
      [
        %{
          "label" => new_text,
          "textEdit" => %{
            "range" => %{
              "start" => %{"line" => 0, "character" => start_char},
              "end" => %{"line" => 0, "character" => end_char}
            },
            "newText" => new_text
          }
        }
      ]
      |> Completion.parse_response({:lsp_client, client})
      |> Completion.new({0, start_char})

    {buffer,
     state |> open_completion_modal(completion, 1) |> CompletionHandling.accept(completion)}
  end

  defp start_encoding_responder(encoding) do
    parent = self()

    client =
      start_supervised!(
        {Task,
         fn ->
           Minga.LSP.Client.Metadata.publish(%{}, encoding)
           send(parent, {:negotiated, self()})

           receive do
             :stop -> :ok
           end
         end},
        id: make_ref()
      )

    assert_receive {:negotiated, ^client}
    client
  end

  describe "completion updates" do
    test "one post-insert event reads one coherent cursor context" do
      ctx = start_editor("identifier")
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      :ok = Minga.Buffer.move_to(buffer, {0, byte_size("identifier")})

      workspace = SessionState.transition_mode(state.workspace, :insert)
      state = %{state | workspace: workspace}

      :erlang.trace(buffer, true, [:receive])

      try do
        _state = CompletionHandling.maybe_handle(state, true, ?r, 0)

        assert_receive {:trace, ^buffer, :receive, {:"$gen_call", _from, :cursor_context}}
        refute_receive {:trace, ^buffer, :receive, {:"$gen_call", _from, _other_call}}
      after
        :erlang.trace(buffer, false, [:receive])
      end
    end
  end

  describe "(b) stale processed result is discarded latest-wins" do
    test "a result tagged with an older generation never overwrites the live menu" do
      ctx = start_editor("hello")
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      snapshot = Minga.Buffer.file_sync_revision(buffer)

      existing = completion_from([%{"label" => "keep", "filterText" => "keep"}], {0, 0}, "")
      state = open_completion_modal(state, existing, 5)

      stale =
        completion_from(
          [%{"label" => "stale-sentinel", "filterText" => "stale-sentinel"}],
          {0, 0},
          ""
        )

      discarded =
        CompletionHandling.apply_processed(state, 4, :primary, stale, {0, 0}, buffer, snapshot)

      assert labels(MingaEditor.Shell.Traditional.ModalWorkflow.completion(discarded)) == ["keep"]

      applied =
        CompletionHandling.apply_processed(state, 5, :primary, stale, {0, 0}, buffer, snapshot)

      assert "stale-sentinel" in labels(
               MingaEditor.Shell.Traditional.ModalWorkflow.completion(applied)
             )
    end

    test "a result is discarded when the active buffer changed even on the same generation" do
      ctx = start_editor("hello")
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      snapshot = Minga.Buffer.file_sync_revision(buffer)
      existing = completion_from([%{"label" => "keep", "filterText" => "keep"}], {0, 0}, "")
      state = open_completion_modal(state, existing, 5)
      other = start_supervised!({BufferProcess, content: "other"}, id: {:buffer, make_ref()})
      stale = completion_from([%{"label" => "stale", "filterText" => "stale"}], {0, 0}, "")

      buffers = Buffers.set_active_override(state.workspace.buffers, other)
      changed = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

      result =
        CompletionHandling.apply_processed(changed, 5, :primary, stale, {0, 0}, buffer, snapshot)

      assert labels(MingaEditor.Shell.Traditional.ModalWorkflow.completion(result)) == ["keep"]
    end

    test "legacy processed completion rejects same-version edit+undo aliasing" do
      ctx = start_editor("hello")
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      aliased_snapshot = Minga.Buffer.file_sync_revision(buffer)
      {_, 0, 0} = aliased_snapshot
      existing = completion_from([%{"label" => "keep", "filterText" => "keep"}], {0, 0}, "")
      state = open_completion_modal(state, existing, 5)

      :ok = Minga.Buffer.insert_text(buffer, "x")
      :ok = Minga.Buffer.undo(buffer)
      assert Minga.Buffer.version(buffer) == 0
      assert {_, 0, 2} = Minga.Buffer.file_sync_revision(buffer)

      stale =
        completion_from(
          [%{"label" => "aliased-stale", "filterText" => "aliased-stale"}],
          {0, 0},
          ""
        )

      result =
        CompletionHandling.apply_processed(
          state,
          5,
          :primary,
          stale,
          {0, 0},
          buffer,
          aliased_snapshot
        )

      assert labels(MingaEditor.Shell.Traditional.ModalWorkflow.completion(result)) == ["keep"]
    end
  end

  describe "(c) merge path still produces correct merged+filtered completions" do
    test "secondary server items are unioned in, sorted, and prefix-filtered" do
      ctx = start_editor("hello")
      BufferProcess.move_to(ctx.buffer, {0, 5})
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      snapshot = Minga.Buffer.file_sync_revision(buffer)

      existing =
        completion_from(
          [%{"label" => "helloThere", "filterText" => "helloThere", "sortText" => "1"}],
          {0, 0},
          "hello"
        )

      state = open_completion_modal(state, existing, 5)

      merge_items =
        items([
          %{"label" => "helloWorld", "filterText" => "helloWorld", "sortText" => "2"},
          %{"label" => "goodbye", "filterText" => "goodbye", "sortText" => "0"}
        ])

      merged =
        CompletionHandling.apply_processed(
          state,
          5,
          :merge,
          merge_items,
          {0, 0},
          buffer,
          snapshot
        )

      completion = MingaEditor.Shell.Traditional.ModalWorkflow.completion(merged)

      assert labels(completion) == ["helloThere", "helloWorld"]
      refute "goodbye" in labels(completion)
    end

    test "a primary result that lands after a secondary merge unions instead of replacing" do
      ctx = start_editor("hello")
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      snapshot = Minga.Buffer.file_sync_revision(buffer)
      secondary = completion_from([%{"label" => "from_secondary"}], {0, 0}, "")
      state = open_completion_modal(state, secondary, 5)
      primary = completion_from([%{"label" => "from_primary"}], {0, 0}, "")

      merged =
        CompletionHandling.apply_processed(state, 5, :primary, primary, {0, 0}, buffer, snapshot)

      result_labels = labels(MingaEditor.Shell.Traditional.ModalWorkflow.completion(merged))

      assert "from_secondary" in result_labels
      assert "from_primary" in result_labels
    end
  end

  describe "(d) dismissal clears completion request ownership" do
    test "dismiss drops primary and secondary completion refs while preserving unrelated refs" do
      ctx = start_editor("hello")
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      snapshot = Minga.Buffer.file_sync_revision(buffer)
      completion = completion_from([%{"label" => "hello", "filterText" => "hello"}], {0, 0}, "")
      state = open_completion_modal(state, completion, 1)
      primary_ref = make_ref()
      secondary_ref = make_ref()
      signature_ref = make_ref()

      lsp =
        state.lsp
        |> LSPState.track_completion_result_request(
          primary_ref,
          :primary,
          self(),
          buffer,
          snapshot,
          1,
          {0, 0}
        )
        |> LSPState.track_completion_result_request(
          secondary_ref,
          :secondary,
          self(),
          buffer,
          snapshot,
          1,
          {0, 0}
        )
        |> LSPState.track_signature_help_request(signature_ref, self(), buffer, snapshot, {0, 0})

      result = CompletionHandling.dismiss(%{state | lsp: lsp})

      refute ModalOverlay.match(result.shell_runtime.state.modal, :completion)
      assert LSPState.fetch_pending_request(result.lsp, primary_ref) == :error
      assert LSPState.fetch_pending_request(result.lsp, secondary_ref) == :error

      assert LSPState.fetch_pending_request(result.lsp, signature_ref) ==
               {:ok, {:signature_help, self(), buffer, snapshot, {0, 0}}}
    end

    @tag :tmp_dir
    test "a buffer exit retires its menu and cancels the client resolve before Tab reaches its replacement",
         %{tmp_dir: dir} do
      ctx = start_editor("source")
      path = Path.join(dir, "survivor.txt")
      File.write!(path, "survivor")
      :ok = Minga.API.open(path, ctx.editor)
      replacement = active_buffer(ctx)
      :ok = Minga.API.execute(:buffer_prev, ctx.editor)
      assert active_buffer(ctx) == ctx.buffer
      send_keys_sync(ctx, "i")

      client = self()
      source = ctx.buffer
      completion = completion_from([%{"label" => "sourceItem"}], {0, 0}, "")
      snapshot = Minga.Buffer.file_sync_revision(source)
      resolve_ref = make_ref()

      Call.replace_state(ctx.editor, fn state ->
        state = open_completion_modal(state, completion, 1)
        raw_item = Completion.selected_item(completion).raw

        %{
          state
          | lsp:
              LSPState.track_completion_resolve_request(
                state.lsp,
                resolve_ref,
                client,
                source,
                snapshot,
                1,
                raw_item
              )
        }
      end)

      assert completion_visible?(ctx)
      :ok = GenServer.stop(source)
      assert_receive {:"$gen_cast", {:cancel_request, ^resolve_ref}}
      assert active_buffer(ctx) == replacement
      refute completion_visible?(ctx)

      send_key_sync(ctx, 9)
      refute Minga.Buffer.content(replacement) =~ "sourceItem"
    end

    test "accept refuses an offer left on screen for another active buffer" do
      ctx = start_editor("source")
      other = start_supervised!({BufferProcess, content: "survivor"})
      completion = completion_from([%{"label" => "wrong buffer"}], {0, 0}, "")

      state = open_completion_modal(editor_state(ctx), completion, 1)

      workspace =
        SessionState.set_buffers(state.workspace, Buffers.add(state.workspace.buffers, other))

      result = CompletionHandling.accept(%{state | workspace: workspace}, completion)

      assert Minga.Buffer.content(other) == "survivor"
      assert ModalWorkflow.completion(result) == nil
    end

    test "direct modal dismissal drops session result and resolve refs" do
      ctx = start_editor("hello")
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      {_, version, _} = snapshot = Minga.Buffer.file_sync_revision(buffer)
      session_id = make_ref()
      result_ref = make_ref()
      accepted_ref = make_ref()
      resolve_ref = make_ref()
      signature_ref = make_ref()

      session =
        CompletionSession.new(session_id, 1, buffer, version, {0, 0})
        |> CompletionSession.register_requests([
          {:accepted, self(), accepted_ref},
          {:pending, self(), result_ref}
        ])

      batch =
        ProviderBatch.from_response(
          session_id,
          1,
          :accepted,
          self(),
          accepted_ref,
          %{"items" => [%{"label" => "hello"}]}
        )

      assert {:ok, session} = CompletionSession.accept_batch(session, batch)
      item = hd(CompletionSession.items(session))
      assert {:ok, session} = CompletionSession.begin_resolve(session, item.id, self(), nil)

      identity = {session_id, :accepted, item.id}
      assert {:ok, session} = CompletionSession.track_resolve(session, identity, resolve_ref)

      completion = Completion.new(CompletionSession.items(session), {0, 0})

      payload =
        CompletionPayload.new(state.shell_runtime.state.tab_bar.active_id,
          completion: completion,
          trigger: %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1, session: session}
        )

      lsp =
        state.lsp
        |> LSPState.track_completion_result_request(
          {result_ref, :primary, :pending, self(), buffer, snapshot, session_id, 1, {0, 0}}
        )
        |> LSPState.track_completion_resolve_request(
          {resolve_ref, self(), buffer, snapshot, session_id, 1, :accepted, item.id, item.raw}
        )
        |> LSPState.track_signature_help_request(signature_ref, self(), buffer, snapshot, {0, 0})

      dismissed =
        state
        |> Map.put(:workspace, SessionState.transition_mode(state.workspace, :insert))
        |> Map.put(:lsp, lsp)
        |> ModalWorkflow.open({:completion, payload})
        |> ModalWorkflow.dismiss()

      refute ModalOverlay.match(dismissed.shell_runtime.state.modal, :completion)
      assert LSPState.fetch_pending_request(dismissed.lsp, result_ref) == :error
      assert LSPState.fetch_pending_request(dismissed.lsp, resolve_ref) == :error

      assert LSPState.fetch_pending_request(dismissed.lsp, signature_ref) ==
               {:ok, {:signature_help, self(), buffer, snapshot, {0, 0}}}

      assert_receive {:"$gen_cast", {:cancel_request, ^resolve_ref}}
    end
  end

  describe "document paste invalidates completion ownership" do
    for offer <- [:visible, :pending] do
      @tag offer: offer
      test "#{offer} completion survives a rejected paste but not a successful edit", %{
        offer: offer
      } do
        ctx = start_editor("")
        send_keys_sync(ctx, "ial")
        buffer = ctx.buffer
        version = Minga.Buffer.version(buffer)
        session_id = make_ref()
        pending_ref = make_ref()
        provider = :pending
        client = self()
        role = if offer == :visible, do: :secondary, else: :primary
        identity = Minga.Buffer.file_sync_revision(buffer)
        fact = {pending_ref, role, provider, client, buffer, identity, session_id, 1, {0, 0}}

        session =
          CompletionSession.new(session_id, 1, buffer, version, {0, 0})
          |> CompletionSession.register_requests([{provider, client, pending_ref}])

        {session, completion} =
          case offer do
            :visible ->
              ref = make_ref()

              session =
                CompletionSession.register_requests(session, [
                  {:offered, client, ref},
                  {provider, client, pending_ref}
                ])

              batch =
                ProviderBatch.from_response(session_id, 1, :offered, client, ref, [
                  %{"label" => "alphaFirst"}
                ])

              assert {:ok, session} = CompletionSession.accept_batch(session, batch)
              {session, Completion.new(CompletionSession.index(session), {0, 0})}

            :pending ->
              {session, nil}
          end

        state =
          Call.replace_state(ctx.editor, fn state ->
            payload =
              ModalWorkflow.new_completion_payload(state.shell_runtime.state.tab_bar.active_id,
                completion: completion,
                trigger: %CompletionTrigger{
                  phase: {:pending, {0, 0}},
                  gen: 1,
                  session: session
                }
              )

            state
            |> ModalWorkflow.open({:completion, payload})
            |> CompletionHandling.install_completion_tracking([fact])
          end)

        target =
          if completion do
            %MingaEditor.Target{
              surface: :completion,
              intent: :accept,
              generation: ModalWorkflow.completion_generation(state),
              item_id: Completion.Item.wire_id(Completion.selected_item(completion))
            }
          end

        if target, do: assert({:ok, {:completion, _}} = MingaEditor.Target.resolve(state, target))
        assert {:ok, pending} = LSPState.fetch_pending_request(state.lsp, pending_ref)

        send(ctx.editor, {:minga_input, {:paste_event, ""}})
        unchanged = editor_state(ctx)

        assert ModalWorkflow.completion_generation(unchanged) ==
                 ModalWorkflow.completion_generation(state)

        assert {:ok, ^pending} = LSPState.fetch_pending_request(unchanged.lsp, pending_ref)

        Minga.Buffer.set_read_only(buffer, true)
        send(ctx.editor, {:minga_input, {:paste_event, "λ"}})
        rejected = editor_state(ctx)
        assert buffer_content(ctx) == "al"
        assert buffer_cursor(ctx) == {0, 2}
        assert Minga.Buffer.version(buffer) == version
        assert NoticeWorkflow.message(rejected) == "Buffer is read-only"
        assert ModalWorkflow.completion(rejected) == completion
        assert {:ok, ^pending} = LSPState.fetch_pending_request(rejected.lsp, pending_ref)

        if target,
          do: assert({:ok, {:completion, _}} = MingaEditor.Target.resolve(rejected, target))

        Minga.Buffer.set_read_only(buffer, false)
        send(ctx.editor, {:minga_input, {:paste_event, "λ"}})
        pasted = editor_state(ctx)
        assert buffer_content(ctx) == "alλ"
        assert buffer_cursor(ctx) == {0, 4}
        assert editor_mode(ctx) == :insert
        assert ModalWorkflow.completion(pasted) == nil
        assert ModalWorkflow.completion_generation(pasted) == 0
        assert LSPState.fetch_pending_request(pasted.lsp, pending_ref) == :error

        raw = [%{"label" => "alphaLate"}]
        batch = ProviderBatch.from_response(session_id, 1, provider, client, pending_ref, raw)
        send(ctx.editor, {:lsp_response, pending_ref, {:ok, raw}})
        send(ctx.editor, {:completion_processed, fact, batch})
        if target, do: send(ctx.editor, {:minga_input, {:gui_action, target}})
        assert ModalWorkflow.completion(editor_state(ctx)) == nil
        assert buffer_content(ctx) == "alλ"

        send_key_sync(ctx, 13)
        assert buffer_content(ctx) == "alλ\n"
      end
    end
  end

  describe "(e) end-to-end through the live Editor handle_info" do
    defp inject_pending_completion(ctx, ref, client) do
      Call.replace_state(ctx.editor, fn state ->
        owner = state.shell_runtime.state.tab_bar.active_id
        buffer = state.workspace.buffers.active
        snapshot = Minga.Buffer.file_sync_revision(buffer)
        trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1}
        payload = CompletionPayload.new(owner, trigger: trigger)

        state
        |> Map.put(:workspace, SessionState.transition_mode(state.workspace, :insert))
        |> ModalWorkflow.open({:completion, payload})
        |> Map.update!(:lsp, fn lsp ->
          LSPState.track_completion_result_request(
            lsp,
            ref,
            :primary,
            client,
            buffer,
            snapshot,
            1,
            {0, 0}
          )
        end)
      end)
    end

    test "a real LSP completion response routes through handle_info and becomes visible" do
      ctx = start_editor("hello")
      ref = make_ref()
      Minga.LSP.SyncServer.put_clients(ctx.buffer, [self()])
      inject_pending_completion(ctx, ref, self())

      result =
        {:ok,
         %{
           "items" => [
             %{"label" => "zeta", "filterText" => "zeta", "sortText" => "2"},
             %{"label" => "alpha", "filterText" => "alpha", "sortText" => "1"}
           ]
         }}

      send(ctx.editor, {:lsp_response, ref, result})

      final =
        wait_until(
          ctx,
          fn state ->
            match?(%Completion{}, MingaEditor.Shell.Traditional.ModalWorkflow.completion(state))
          end,
          message: "completion never became visible via the live Editor handle_info"
        )

      completion = MingaEditor.Shell.Traditional.ModalWorkflow.completion(final)
      assert Enum.map(completion.filtered, & &1.label) == ["alpha", "zeta"]
    end

    test "a malformed item crashes the Task but clears the stuck pending menu" do
      ctx = start_editor("hello")
      ref = make_ref()
      Minga.LSP.SyncServer.put_clients(ctx.buffer, [self()])
      inject_pending_completion(ctx, ref, self())

      send(ctx.editor, {:lsp_response, ref, {:ok, %{"items" => [nil]}}})

      _ =
        wait_until(
          ctx,
          fn state ->
            not ModalOverlay.match(
              MingaEditor.Shell.Runtime.state(state.shell_runtime).modal,
              :completion
            )
          end,
          message: "pending completion modal was left stuck after a Task crash"
        )

      final = editor_state(ctx)
      refute ModalOverlay.match(final.shell_runtime.state.modal, :completion)
      assert MingaEditor.Shell.Traditional.ModalWorkflow.completion(final) == nil
    end

    test "a malformed secondary merge keeps the primary batch pending" do
      ctx = start_editor("hello")
      state = editor_state(ctx)
      state = %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}
      buffer = state.workspace.buffers.active
      snapshot = Minga.Buffer.file_sync_revision(buffer)

      owner = state.shell_runtime.state.tab_bar.active_id
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1}
      payload = CompletionPayload.new(owner, trigger: trigger)
      state = ModalWorkflow.open(state, {:completion, payload})

      result =
        CompletionHandling.apply_processed(state, 1, :merge, :failed, {0, 0}, buffer, snapshot)

      assert ModalOverlay.match(result.shell_runtime.state.modal, :completion)
      assert MingaEditor.Shell.Traditional.ModalWorkflow.completion(result) == nil
    end
  end

  test "canceling a pending debounce releases the modal slot for a picker" do
    ctx = start_editor("ab")
    send_keys_sync(ctx, "A")
    buffer = ctx.buffer
    identity = Minga.Buffer.file_sync_revision(buffer)
    timer = :erlang.start_timer(60_000, self(), :completion_debounce)
    trigger = %CompletionTrigger{phase: {:debounced, timer, [self()], buffer, identity, {0, 0}}}

    pending = Call.replace_state(ctx.editor, &ModalWorkflow.put_completion_trigger(&1, trigger))
    assert ModalWorkflow.completion_generation(pending) > 0
    :ok = Minga.Buffer.insert_char(buffer, "c")

    send(ctx.editor, {:timeout, timer, :completion_debounce})
    canceled = editor_state(ctx)
    assert Process.read_timer(timer) == false
    assert canceled.shell_runtime.state.modal == :none
    assert FocusOwner.derive(PickerUI.open(canceled, CommandSource)).surface == :picker
  end

  describe "session-owned runtime path" do
    for {kind, items} <- [empty: [], filtered: [%{"label" => "banana"}]] do
      @tag provider_items: items
      test "Enter inserts a newline while a #{kind} completion waits for another provider", %{
        provider_items: items
      } do
        ctx = start_editor("zz")
        send_keys_sync(ctx, "A")
        buffer = ctx.buffer
        identity = Minga.Buffer.file_sync_revision(buffer)
        version = Minga.Buffer.version(buffer)
        session_id = make_ref()
        first_ref = make_ref()
        later_ref = make_ref()
        client = self()
        Minga.LSP.SyncServer.put_clients(buffer, [client])
        on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)

        session =
          CompletionSession.new(session_id, 1, buffer, version, {0, 0})
          |> CompletionSession.register_requests([
            {:first, client, first_ref},
            {:later, client, later_ref}
          ])

        first_fact =
          {first_ref, :primary, :first, client, buffer, identity, session_id, 1, {0, 0}}

        later_fact =
          {later_ref, :secondary, :later, client, buffer, identity, session_id, 1, {0, 0}}

        batch = ProviderBatch.from_response(session_id, 1, :first, client, first_ref, items)

        waiting =
          Call.replace_state(ctx.editor, fn state ->
            trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1, session: session}

            state
            |> ModalWorkflow.put_completion_trigger(trigger)
            |> CompletionHandling.install_completion_tracking([later_fact])
            |> CompletionHandling.apply_processed(first_fact, batch)
          end)

        refute completion_visible?(ctx)
        assert FocusOwner.derive(waiting).surface == :editor

        assert {:ok, {:completion_result, ^later_fact}} =
                 LSPState.fetch_pending_request(waiting.lsp, later_ref)

        later_batch =
          ProviderBatch.from_response(session_id, 1, :later, client, later_ref, [
            %{"label" => "zz_match"}
          ])

        ready = CompletionHandling.apply_processed(waiting, later_fact, later_batch)
        assert FocusOwner.derive(ready).surface == :completion

        send_key_sync(ctx, 13)
        assert buffer_content(ctx) == "zz\n"
      end
    end

    test "a routed worker result is accepted only by its exact live session request" do
      ctx = start_editor("hello")
      on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(ctx.buffer) end)
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      version = Minga.Buffer.version(buffer)
      provider_id = {:lsp_client, self()}
      request_ref = make_ref()
      session_id = make_ref()

      session =
        CompletionSession.new(session_id, 1, buffer, version, {0, 0})
        |> CompletionSession.register_requests([{provider_id, self(), request_ref}])

      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1, session: session}
      owner = state.shell_runtime.state.tab_bar.active_id
      payload = CompletionPayload.new(owner, trigger: trigger)

      state =
        state
        |> Map.put(:workspace, SessionState.transition_mode(state.workspace, :insert))
        |> ModalWorkflow.open({:completion, payload})

      Minga.LSP.SyncServer.put_clients(buffer, [self()])

      result =
        {:ok,
         %{
           "isIncomplete" => true,
           "items" => [%{"label" => "hello", "sortText" => "hello"}]
         }}

      fact =
        {request_ref, :primary, provider_id, self(), buffer,
         Minga.Buffer.file_sync_revision(buffer), session_id, 1, {0, 0}}

      state = CompletionHandling.install_completion_tracking(state, [fact])

      {returned, [:render_now]} =
        MingaEditor.Handlers.LspEventHandler.handle(state, {:lsp_response, request_ref, result})

      assert LSPState.fetch_pending_request(returned.lsp, request_ref) == :error

      replacement_session =
        CompletionSession.register_requests(session, [{provider_id, self(), make_ref()}])

      superseded =
        ModalWorkflow.put_completion_trigger(
          returned,
          CompletionTrigger.put_session(trigger, replacement_session)
        )

      assert_receive {:completion_processed, ^fact, %ProviderBatch{} = batch}

      assert CompletionHandling.apply_processed(superseded, fact, batch) == superseded

      applied = CompletionHandling.apply_processed(returned, fact, batch)

      assert labels(ModalWorkflow.completion(applied)) == ["hello"]
      live_session = applied |> ModalWorkflow.completion_trigger() |> CompletionTrigger.session()
      assert CompletionSession.incomplete_providers(live_session) == [{provider_id, self()}]

      # A detached provider's result cannot open a menu or leave phantom pending work.
      Minga.LSP.SyncServer.remove_buffer(buffer)
      detached = CompletionHandling.apply_processed(returned, fact, batch)
      assert ModalWorkflow.completion(detached) == nil
      assert CompletionTrigger.session(ModalWorkflow.completion_trigger(detached)) == nil
      Minga.LSP.SyncServer.put_clients(buffer, [self()])

      # Undo restores the original version and cursor, not the exact request sequence.
      assert :ok = Minga.Buffer.insert_char(buffer, "x")
      assert :ok = Minga.Buffer.undo(buffer)
      assert Minga.Buffer.version(buffer) == version
      restored = CompletionHandling.apply_processed(returned, fact, batch)
      assert ModalWorkflow.completion(restored) == nil

      refute CompletionTrigger.retriggerable?(ModalWorkflow.completion_trigger(restored))
    end

    test "empty results release the modal only when no provider can continue" do
      state = "h" |> start_editor() |> editor_state()
      buffer = state.workspace.buffers.active
      version = Minga.Buffer.version(buffer)
      session_id = make_ref()
      empty_ref = make_ref()
      failed_ref = make_ref()

      session =
        CompletionSession.new(session_id, 1, buffer, version, {0, 0})
        |> CompletionSession.register_requests([
          {:empty, self(), empty_ref},
          {:failed, self(), failed_ref}
        ])

      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1, session: session}
      owner = state.shell_runtime.state.tab_bar.active_id
      payload = CompletionPayload.new(owner, trigger: trigger)

      state =
        state
        |> Map.put(:workspace, SessionState.transition_mode(state.workspace, :insert))
        |> ModalWorkflow.open({:completion, payload})

      Minga.LSP.SyncServer.put_clients(buffer, [self()])
      on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)
      empty = ProviderBatch.from_response(session_id, 1, :empty, self(), empty_ref, [])
      identity = Minga.Buffer.file_sync_revision(buffer)
      empty_fact = {empty_ref, :primary, :empty, self(), buffer, identity, session_id, 1, {0, 0}}

      failed_fact =
        {failed_ref, :secondary, :failed, self(), buffer, identity, session_id, 1, {0, 0}}

      empty_then_failed =
        state
        |> CompletionHandling.apply_processed(empty_fact, empty)
        |> CompletionHandling.apply_processed(failed_fact, :failed)

      assert empty_then_failed.shell_runtime.state.modal == :none

      still_pending = CompletionHandling.apply_processed(state, failed_fact, :failed)

      assert %CompletionSession{} =
               still_pending |> ModalWorkflow.completion_trigger() |> CompletionTrigger.session()

      failed_then_empty = CompletionHandling.apply_processed(still_pending, empty_fact, empty)

      assert failed_then_empty.shell_runtime.state.modal == :none

      incomplete =
        ProviderBatch.from_response(session_id, 1, :empty, self(), empty_ref, %{
          "isIncomplete" => true,
          "items" => []
        })

      waiting = CompletionHandling.apply_processed(still_pending, empty_fact, incomplete)
      assert FocusOwner.derive(waiting).surface == :editor

      session = CompletionTrigger.session(ModalWorkflow.completion_trigger(waiting))
      assert CompletionSession.incomplete_providers(session) == [{:empty, self()}]
    end

    for {revision, documentation} <- [current: "Full docs", restored: ""] do
      @tag revision: revision, documentation: documentation
      test "resolve after additional prefix input on a #{revision} revision", %{
        revision: revision,
        documentation: documentation
      } do
        ctx = start_editor("he")
        on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(ctx.buffer) end)
        state = editor_state(ctx)
        buffer = state.workspace.buffers.active
        :ok = BufferProcess.move_to(buffer, {0, 2})
        version = Minga.Buffer.version(buffer)
        provider_id = {:lsp_client, self()}
        request_ref = make_ref()
        session_id = make_ref()

        session =
          CompletionSession.new(session_id, 1, buffer, version, {0, 0})
          |> CompletionSession.register_requests([{provider_id, self(), request_ref}])

        batch =
          ProviderBatch.from_response(
            session_id,
            1,
            provider_id,
            self(),
            request_ref,
            %{"items" => [%{"label" => "hello", "filterText" => "hello"}]}
          )

        assert {:ok, session} = CompletionSession.accept_batch(session, batch)

        completion =
          Completion.new(CompletionSession.items(session), {0, 0}) |> Completion.filter("he")

        payload =
          CompletionPayload.new(state.shell_runtime.state.tab_bar.active_id,
            completion: completion,
            trigger: %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1, session: session}
          )

        state =
          state
          |> Map.put(:workspace, SessionState.transition_mode(state.workspace, :insert))
          |> ModalWorkflow.open({:completion, payload})

        Minga.LSP.SyncServer.put_clients(buffer, [self()])
        :ok = BufferProcess.insert_char(buffer, "l")

        continued = CompletionHandling.maybe_handle(state, true, ?l, 0)
        assert labels(ModalWorkflow.completion(continued)) == ["hello"]

        continued_session =
          continued |> ModalWorkflow.completion_trigger() |> CompletionTrigger.session()

        assert continued_session.id == session_id
        assert continued_session.generation == 1
        assert continued_session.buffer_version == Minga.Buffer.version(buffer)
        refute_receive {:"$gen_cast", {:request_document_async, _, _, _, _, _, _, _}}, 50

        resolving = CompletionHandling.maybe_resolve_selected(continued)

        selected =
          CompletionSession.find_item(continued_session, continued_session.selected_item_id)

        resolving =
          CompletionHandling.flush_resolve(
            resolving,
            session_id,
            1,
            provider_id,
            selected.id
          )

        assert_receive {:"$gen_cast",
                        {:async_request, "completionItem/resolve", raw_item, caller, resolve_ref}}

        assert raw_item == selected.raw
        assert caller == self()

        if revision == :restored do
          {path, version, sequence} = Minga.Buffer.file_sync_revision(buffer)
          cursor = Minga.Buffer.cursor(buffer)
          :ok = Minga.Buffer.break_undo_coalescing(buffer)
          :ok = Minga.Buffer.insert_text(buffer, "!")
          :ok = Minga.Buffer.undo(buffer)
          :ok = Minga.Buffer.move_to(buffer, cursor)

          assert {^path, ^version, restored_sequence} = Minga.Buffer.file_sync_revision(buffer)
          assert restored_sequence > sequence
          assert Minga.Buffer.content(buffer) == "hel"
          assert Minga.Buffer.cursor(buffer) == cursor
        end

        {resolved, effects} =
          MingaEditor.Handlers.LspEventHandler.handle(
            resolving,
            {:lsp_response, resolve_ref, {:ok, %{"documentation" => "Full docs"}}}
          )

        assert effects == [:render_now]

        assert Completion.selected_item(ModalWorkflow.completion(resolved)).documentation ==
                 documentation
      end
    end

    test "mode switch rejects a late provider response before background processing" do
      ctx = start_editor("hello")
      on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(ctx.buffer) end)
      state = editor_state(ctx)
      buffer = state.workspace.buffers.active
      version = Minga.Buffer.version(buffer)
      provider_id = {:lsp_client, self()}
      request_ref = make_ref()
      session_id = make_ref()

      session =
        CompletionSession.new(session_id, 1, buffer, version, {0, 0})
        |> CompletionSession.register_requests([{provider_id, self(), request_ref}])

      payload =
        CompletionPayload.new(state.shell_runtime.state.tab_bar.active_id,
          trigger: %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1, session: session}
        )

      state =
        state
        |> Map.put(:workspace, SessionState.transition_mode(state.workspace, :insert))
        |> ModalWorkflow.open({:completion, payload})
        |> Map.put(:workspace, SessionState.transition_mode(state.workspace, :normal))

      Minga.LSP.SyncServer.put_clients(buffer, [self()])

      fact =
        {request_ref, :primary, provider_id, self(), buffer,
         Minga.Buffer.file_sync_revision(buffer), session_id, 1, {0, 0}}

      returned =
        CompletionHandling.handle_completion_result(state, fact, {:ok, [%{"label" => "late"}]})

      assert ModalWorkflow.completion(returned) == nil
      refute CompletionTrigger.retriggerable?(ModalWorkflow.completion_trigger(returned))
      refute_receive {:completion_processed, ^fact, _}, 50
    end

    @tag :tmp_dir
    test "switching splits in insert mode and same tab retires completion and never edits the other buffer",
         %{tmp_dir: dir} do
      path_a = Path.join(dir, "split_a.txt")
      path_b = Path.join(dir, "split_b.txt")
      File.write!(path_a, "alpha")
      File.write!(path_b, "beta")

      ctx = start_editor("alpha", file_path: path_a)
      buf_a = active_buffer(ctx)
      {:ok, buf_b} = BufferProcess.start_link(content: "beta", file_path: path_b)

      base = editor_state(ctx)
      {:ok, tree} = MingaEditor.WindowTree.split(base.workspace.windows.tree, 1, :vertical, 2)

      windows =
        base.workspace.windows
        |> MingaEditor.State.Windows.add_window(MingaEditor.Window.new(2, buf_b, 24, 80, {0, 0}))
        |> MingaEditor.State.Windows.set_tree(tree)

      buffers = Buffers.add_background(base.workspace.buffers, buf_b)

      state = %{
        base
        | workspace:
            base.workspace
            |> SessionState.set_buffers(buffers)
            |> SessionState.set_windows(windows)
            |> SessionState.transition_mode(:insert)
      }

      completion =
        completion_from([%{"label" => "alphaMatch", "insertText" => "alphaMatch"}], {0, 0}, "")

      owner = state.shell_runtime.state.tab_bar.active_id
      payload = CompletionPayload.new(owner, completion: completion)
      opened = ModalWorkflow.open(state, {:completion, payload})

      # Moving focus to split 2 retires completion immediately while staying in Insert + same tab
      focused = MingaEditor.WindowFocus.focus(opened, 2)
      assert focused.workspace.editing.mode == :insert
      assert focused.shell_runtime.state.tab_bar.active_id == owner
      assert focused.workspace.windows.active == 2
      assert focused.workspace.buffers.active == buf_b
      assert ModalWorkflow.completion(focused) == nil

      # Even if a stale modal were still resident after pane change, accept refuses to edit buf_b or buf_a
      stale_switched = %{
        opened
        | workspace: %{
            opened.workspace
            | windows: %{opened.workspace.windows | active: 2},
              buffers: Buffers.switch_to_pid(opened.workspace.buffers, buf_b)
          }
      }

      dismissed = CompletionHandling.accept(stale_switched, completion)
      assert ModalWorkflow.completion(dismissed) == nil
      assert Minga.Buffer.content(buf_a) == "alpha"
      assert Minga.Buffer.content(buf_b) == "beta"
    end
  end
end
