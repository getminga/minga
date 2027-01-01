defmodule MingaEditor.Journeys.ComposerHistoryTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  import MingaAgent.ArtifactRuntimeCase, only: [start_session_manager: 0]

  alias MingaAgent.{DraftSnapshot, Session, SessionManager}
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Session.Capture
  alias MingaEditor.State.Conversations

  @up 0xF700
  @down 57_353
  @ctrl 0x02

  @tag :tmp_dir
  test "a cold conversation restores the draft and bounded history, and saves edits to a recalled prompt",
       %{tmp_dir: dir} do
    manager = start_session_manager()
    path = Path.join(dir, "source.ex")
    File.write!(path, "Source")
    start_supervised!({Minga.Buffer, file_path: path, swap_dir: Path.join(dir, "swap")})

    opts = [
      empty: true,
      project_root: dir,
      session_dir: Path.join(dir, "workspace"),
      agent_session_manager: manager,
      agent_provider_module: Minga.Test.SessionMockProvider,
      agent_arrival_budget_ms: 4_000
    ]

    editor_id = make_ref()
    before = start_editor("", [child_id: editor_id] ++ opts)
    assert :ok = MingaEditor.open_file(before.editor, path)
    send_keys_sync(before, "<SPC>av")
    ready = await_draft(before)
    session = Conversations.session(ready)
    record = ready.last_conversation

    messages =
      Enum.map(1..98, &{:user, "Earlier prompt #{&1}"}) ++
        [
          {:user, "Repeated prompt"},
          {:assistant, "Fixture reply"},
          {:user, "/auth openai fixture-key"},
          {:user, "Repeated prompt"},
          {:user, "  /login --complete fixture-ref fixture-code"},
          {:user, "Latest prompt"}
        ]

    assert :ok = Session.seed_messages(session, messages)

    original = %DraftSnapshot{
      text: "  draft café  ",
      cursor: {0, 2},
      paste_blocks: [],
      attachments: []
    }

    ref = make_ref()
    assert :ok = Session.request_composer_draft(session, record, ref, {:save, 0, original})
    assert_receive {:composer_draft_result, ^session, ^record, ^ref, {:ok, 1}}

    snapshot = Capture.snapshot(editor_state(before))
    assert :ok = Minga.Session.save(snapshot, session_dir: opts[:session_dir], project_root: dir)
    assert :ok = stop_supervised(editor_id)
    down = Process.monitor(session)
    assert :ok = SessionManager.stop_session(manager, record)
    assert_receive {:DOWN, ^down, :process, ^session, _}

    reopened = start_editor("", opts)
    ready = await_draft(reopened)
    assert ready.last_conversation == record
    resumed = Conversations.session(ready)
    refute resumed == session

    ready =
      wait_until(reopened, fn state -> state.workspace.agent_ui.panel.prompt_history != [] end)

    earlier = Enum.map(98..2//-1, &"Earlier prompt #{&1}")

    assert ready.workspace.agent_ui.panel.prompt_history ==
             ["Latest prompt", "Repeated prompt", "Repeated prompt" | earlier]

    assert prompt(ready) == original.text
    assert PromptBuffer.input_cursor(ready.workspace.agent_ui) == original.cursor
    unless ready.workspace.agent_ui.panel.input_focused, do: send_keys_sync(reopened, "i")
    if editor_mode(reopened) != :insert, do: send_keys_sync(reopened, "i")

    assert reopened |> send_key_sync(@up, 0) |> prompt() == "Latest prompt"
    assert reopened |> send_key_sync(?p, @ctrl) |> prompt() == "Repeated prompt"
    assert reopened |> send_key_sync(?p, @ctrl) |> prompt() == "Repeated prompt"
    assert reopened |> send_key_sync(?n, @ctrl) |> prompt() == "Repeated prompt"
    assert reopened |> send_key_sync(@down, 0) |> prompt() == "Latest prompt"
    assert reopened |> send_key_sync(?n, @ctrl) |> prompt() == original.text

    assert reopened |> send_key_sync(@up, 0) |> prompt() == "Latest prompt"
    assert reopened |> send_keys_sync("X") |> prompt() == "XLatest prompt"
    assert reopened |> send_key_sync(@down, 0) |> prompt() == "XLatest prompt"

    wait_until(reopened, fn state ->
      match?(
        %{request: {:ready, revision, _}} when revision > 1,
        state.workspace.agent_ui.draft_save
      )
    end)

    ref = make_ref()
    assert :ok = Session.request_composer_draft(resumed, record, ref, :read)

    assert_receive {:composer_draft_result, ^resumed, ^record, ^ref,
                    {:ok, _, %{text: "XLatest prompt"}}}

    send_keys_sync(reopened, "<Esc><Esc><SPC>an")

    wait_until(reopened, fn state ->
      Conversations.focused_id(state) != record and state.workspace.agent_ui.panel.input_focused
    end)

    assert reopened |> send_key_sync(@up, 0) |> prompt() == ""
  end

  defp await_draft(ctx) do
    wait_until(
      ctx,
      fn state ->
        is_pid(Conversations.session(state)) and
          match?(%{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
      end,
      timeout: 3_000,
      message: "expected the active conversation's saved draft to load"
    )
  end

  defp prompt(state), do: PromptBuffer.input_text(state.workspace.agent_ui)
end
