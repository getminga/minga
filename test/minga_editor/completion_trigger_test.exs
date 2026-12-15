defmodule MingaEditor.CompletionTriggerTest do
  @moduledoc "Tests for CompletionTrigger: debounce fan-out to multiple LSP clients."

  # The fake providers are registered in the application's SyncServer.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.CursorContext
  alias Minga.LSP.SyncServer
  alias Minga.Editing.Completion.Session
  alias Minga.Editing.Completion.ProviderBatch
  alias MingaEditor.CompletionTrigger

  describe "new/0" do
    test "returns only the tagged phase struct and generation" do
      trigger = CompletionTrigger.new()

      assert trigger == %CompletionTrigger{phase: :idle, gen: 0}
      assert CompletionTrigger.generation(trigger) == 0
    end
  end

  describe "maybe_trigger/4" do
    test "tracks distinct providers in order when superseding a session", %{
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "test_replace_trigger.ex")
      File.write!(path, "λ.")
      {:ok, buf} = BufferProcess.start_link(file_path: path)

      primary = start_client(:utf8)
      secondary = start_client(:utf16)
      BufferProcess.move_to(buf, {0, 3})
      context = Minga.Buffer.cursor_context(buf)
      identity = CursorContext.identity(context)
      old_ref = make_ref()

      old_session =
        Session.new(make_ref(), 1, buf, context.version, {0, 0})
        |> Session.register_requests([{{:lsp_client, primary}, primary, old_ref}])

      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1, session: old_session}
      Minga.LSP.SyncServer.put_clients(buf, [primary, secondary])

      try do
        assert {%CompletionTrigger{
                  phase: {:pending, {0, 3}},
                  gen: 2,
                  session: %Session{id: session_id} = session
                },
                [
                  {primary_ref, :primary, {:lsp_client, ^primary}, ^primary, ^buf, ^identity,
                   session_id, 2, {0, 3}},
                  {secondary_ref, :secondary, {:lsp_client, ^secondary}, ^secondary, ^buf,
                   ^identity, session_id, 2, {0, 3}}
                ]} = CompletionTrigger.maybe_trigger(trigger, ".", buf, context)

        assert session_id != old_session.id
        assert session.provider_order == [{:lsp_client, primary}, {:lsp_client, secondary}]

        assert session.provider_requests == %{
                 {:lsp_client, primary} => {primary, primary_ref},
                 {:lsp_client, secondary} => {secondary, secondary_ref}
               }

        assert_receive {^primary, first_message}

        assert {:request_document_async, _uri, ^buf, _snapshot, "textDocument/completion",
                first_params, _caller, ^primary_ref} = first_message

        assert_receive {^secondary,
                        {:request_document_async, _uri, ^buf, _snapshot,
                         "textDocument/completion", second_params, _caller, ^secondary_ref}}

        assert first_params["position"] == %{"line" => 0, "character" => 3}
        assert second_params["position"] == %{"line" => 0, "character" => 2}
      after
        Minga.LSP.SyncServer.remove_buffer(buf)
        GenServer.stop(buf)
      end
    end

    test "identifier debounce phase sends only the generation message", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "test_debounce.ex")
      File.write!(path, "")
      {:ok, buf} = BufferProcess.start_link(file_path: path)
      :ok = BufferProcess.insert_char(buf, "a")
      :ok = BufferProcess.insert_char(buf, "b")
      clients = [self()]
      identity = Minga.Buffer.file_sync_revision(buf)
      Minga.LSP.SyncServer.put_clients(buf, clients)

      try do
        assert {%CompletionTrigger{
                  phase: {:debounced, timer, ^clients, ^buf, ^identity, {0, 0}},
                  gen: 1
                }, []} =
                 CompletionTrigger.maybe_trigger(
                   CompletionTrigger.new(),
                   "b",
                   buf,
                   Minga.Buffer.cursor_context(buf)
                 )

        assert is_reference(timer)
        assert_receive {:completion_debounce, 1}
      after
        Minga.LSP.SyncServer.remove_buffer(buf)
        GenServer.stop(buf)
      end
    end

    test "Unicode identifiers and combining marks retain byte-indexed trigger positions", %{
      tmp_dir: tmp_dir
    } do
      text = "λe\u0301"
      path = Path.join(tmp_dir, "test_unicode.ex")
      File.write!(path, text)
      {:ok, buf} = BufferProcess.start_link(file_path: path)
      BufferProcess.move_to(buf, {0, byte_size(text)})
      Minga.LSP.SyncServer.put_clients(buf, [self()])

      try do
        assert {%CompletionTrigger{
                  phase: {:debounced, _timer, [_client], ^buf, _version, {0, 0}}
                }, []} =
                 CompletionTrigger.maybe_trigger(
                   CompletionTrigger.new(),
                   "\u0301",
                   buf,
                   Minga.Buffer.cursor_context(buf)
                 )
      after
        Minga.LSP.SyncServer.remove_buffer(buf)
        GenServer.stop(buf)
      end
    end

    test "one multibyte grapheme does not satisfy the two-grapheme debounce threshold", %{
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "test_single_unicode.ex")
      File.write!(path, "λ")
      {:ok, buf} = BufferProcess.start_link(file_path: path)
      BufferProcess.move_to(buf, {0, byte_size("λ")})
      Minga.LSP.SyncServer.put_clients(buf, [self()])

      try do
        assert {%CompletionTrigger{phase: :idle}, []} =
                 CompletionTrigger.maybe_trigger(
                   CompletionTrigger.new(),
                   "λ",
                   buf,
                   Minga.Buffer.cursor_context(buf)
                 )
      after
        Minga.LSP.SyncServer.remove_buffer(buf)
        GenServer.stop(buf)
      end
    end

    test "typed text slices a Unicode line with internal byte positions" do
      text = "λe\u0301_value"
      {:ok, buf} = BufferProcess.start_link(content: text)
      BufferProcess.move_to(buf, {0, byte_size("λe\u0301_val")})

      assert CompletionTrigger.get_typed_since_trigger(
               Minga.Buffer.cursor_context(buf),
               {0, byte_size("λe\u0301_")}
             ) == "val"
    end
  end

  describe "flush_debounce/2" do
    test "wrong generation debounce flush sends no LSP request" do
      {:ok, buf} = BufferProcess.start_link(file_path: "/tmp/test_wrong_gen.ex", content: "ab")
      timer = Process.send_after(self(), :old_debounce, 10_000)

      trigger = %CompletionTrigger{
        phase: {:debounced, timer, [self()], buf, Minga.Buffer.file_sync_revision(buf), {0, 0}},
        gen: 3
      }

      assert {^trigger, []} = CompletionTrigger.flush_debounce(trigger, 2)
      refute_receive {:"$gen_cast", {:request_document_async, _, _, _, _, _, _, _}}
      GenServer.stop(buf)
    end

    test "current debounce flush sends requests and returns captured origin facts", %{
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "test_completion.ex")
      File.write!(path, "hello")
      {:ok, buf} = BufferProcess.start_link(file_path: path)

      me = self()
      BufferProcess.move_to(buf, {0, 5})
      identity = Minga.Buffer.file_sync_revision(buf)
      timer = Process.send_after(self(), :old_debounce, 10_000)

      trigger = %CompletionTrigger{
        phase: {:debounced, timer, [me], buf, identity, {0, 3}},
        gen: 4
      }

      register_client(buf, me)

      assert {%CompletionTrigger{
                phase: {:pending, {0, 3}},
                gen: 4,
                session: %Session{id: session_id}
              },
              [
                {ref, :primary, {:lsp_client, ^me}, ^me, ^buf, ^identity, session_id, 4, {0, 3}}
              ]} =
               CompletionTrigger.flush_debounce(trigger, 4)

      assert_receive {:"$gen_cast",
                      {:request_document_async, _uri, ^buf, _snapshot, "textDocument/completion",
                       _params, _caller, ^ref}}

      GenServer.stop(buf)
    end

    test "newer generation makes an older debounce message inert", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "test_stale_debounce.ex")
      File.write!(path, "ab")
      {:ok, buf} = BufferProcess.start_link(file_path: path)

      old_timer = Process.send_after(self(), :old_debounce, 10_000)
      new_timer = Process.send_after(self(), :new_debounce, 10_000)

      trigger = %CompletionTrigger{
        phase:
          {:debounced, new_timer, [self()], buf, Minga.Buffer.file_sync_revision(buf), {0, 0}},
        gen: 6
      }

      assert {^trigger, []} = CompletionTrigger.flush_debounce(trigger, 5)
      assert Process.cancel_timer(old_timer) != false
      refute_receive {:"$gen_cast", {:request_document_async, _, _, _, _, _, _, _}}
      GenServer.stop(buf)
    end
  end

  describe "dismiss/1" do
    test "clears pending state and keeps generation" do
      trigger = %CompletionTrigger{phase: {:pending, {5, 10}}, gen: 4}
      assert CompletionTrigger.dismiss(trigger) == %CompletionTrigger{phase: :idle, gen: 4}
    end

    test "clears a debounced timer phase and keeps generation" do
      timer = Process.send_after(self(), :dismissed_debounce, 10_000)

      trigger = %CompletionTrigger{
        phase: {:debounced, timer, [self()], self(), {nil, 1, 1}, {0, 0}},
        gen: 6
      }

      assert CompletionTrigger.dismiss(trigger) == %CompletionTrigger{phase: :idle, gen: 6}
      assert Process.read_timer(timer) == false
    end

    test "cancels every provider request independently" do
      first_ref = make_ref()
      second_ref = make_ref()

      session =
        Session.new(make_ref(), 1, self(), 0, {0, 0})
        |> Session.register_requests([
          {:first, self(), first_ref},
          {:second, self(), second_ref}
        ])

      first = watch_attempt(first_ref)
      second = watch_attempt(second_ref)

      trigger = %CompletionTrigger{
        phase: {:pending, {0, 0}},
        gen: 1,
        session: session,
        attempts: %{first_ref => first, second_ref => second}
      }

      assert CompletionTrigger.dismiss(trigger) == %CompletionTrigger{phase: :idle, gen: 1}
      assert_receive {:canceled, ^first_ref}
      assert_receive {:canceled, ^second_ref}
    end
  end

  describe "retrigger_incomplete/2" do
    test "uses trigger kind 3 and retains the stable session id", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "test_incomplete_retrigger.ex")
      File.write!(path, "hello")
      {:ok, buf} = BufferProcess.start_link(file_path: path)
      BufferProcess.move_to(buf, {0, 5})
      context = Minga.Buffer.cursor_context(buf)
      identity = CursorContext.identity(context)
      register_client(buf, self())
      session = Session.new(make_ref(), 1, buf, context.version, {0, 0})
      request_ref = make_ref()
      session = Session.register_requests(session, [{:provider, self(), request_ref}])

      batch =
        ProviderBatch.from_response(
          session.id,
          1,
          :provider,
          self(),
          request_ref,
          %{"isIncomplete" => true, "items" => [%{"label" => "hello"}]}
        )

      assert {:ok, session} = Session.accept_batch(session, batch)
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1, session: session}

      assert {%CompletionTrigger{session: %Session{id: session_id, generation: 2}},
              [{ref, :primary, :provider, client, ^buf, ^identity, session_id, 2, {0, 0}}]} =
               CompletionTrigger.retrigger_incomplete(trigger, context)

      assert client == self()

      assert_receive {:"$gen_cast",
                      {:request_document_async, _uri, ^buf, _snapshot, "textDocument/completion",
                       params, _caller, ^ref}}

      assert params["context"] == %{"triggerKind" => 3}
      GenServer.stop(buf)
    end

    test "cancels an in-flight provider request when requesting its replacement", %{
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "test_pending_retrigger.ex")
      {:ok, buf} = BufferProcess.start_link(file_path: path, content: "hello")
      context = Minga.Buffer.cursor_context(buf)
      client = self()
      old_ref = make_ref()
      register_client(buf, client)

      session =
        Session.new(make_ref(), 1, buf, context.version, {0, 0})
        |> Session.register_requests([{:provider, client, old_ref}])

      trigger = %CompletionTrigger{
        phase: {:pending, {0, 0}},
        gen: 1,
        session: session,
        attempts: %{old_ref => watch_attempt(old_ref)}
      }

      assert {%CompletionTrigger{gen: 2},
              [{ref, :primary, :provider, ^client, ^buf, _version, _session_id, 2, {0, 0}}]} =
               CompletionTrigger.retrigger_incomplete(trigger, context)

      assert_receive {:canceled, ^old_ref}

      assert_receive {:"$gen_cast",
                      {:request_document_async, _uri, ^buf, _snapshot, "textDocument/completion",
                       params, _caller, ^ref}}

      assert params["context"] == %{"triggerKind" => 3}
      GenServer.stop(buf)
    end
  end

  defp register_client(buffer, client) do
    if client == self(), do: Minga.LSP.Client.Metadata.publish(%{}, :utf16)
    SyncServer.put_clients(buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(buffer) end)
  end

  defp watch_attempt(ref) do
    parent = self()

    start_supervised!(
      {Task,
       fn ->
         receive do
           :cancel_document_request -> send(parent, {:canceled, ref})
         end
       end},
      id: ref
    )
  end

  defp start_client(encoding) do
    parent = self()

    client =
      start_supervised!(
        {Task,
         fn ->
           Minga.LSP.Client.Metadata.publish(
             %{"completionProvider" => %{"triggerCharacters" => ["."]}},
             encoding
           )

           send(parent, {:negotiated, self()})
           client_loop(parent)
         end},
        id: make_ref()
      )

    assert_receive {:negotiated, ^client}
    client
  end

  defp client_loop(parent) do
    receive do
      {:"$gen_cast", message} -> send(parent, {self(), message})
    end

    client_loop(parent)
  end
end
