defmodule MingaEditor.Agent.ProjectMoveDispatchTest do
  use ExUnit.Case, async: true

  import Minga.Test.ProjectMoveFixture, only: [dispatch_editor_event: 2, make_state: 1]
  import Minga.Test.ProjectMoveSessionGate, only: [blocking_session_loop: 3]

  alias MingaAgent.Session
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations

  for {activity, status, events} <- [
        {:thinking, :thinking, [{:status_changed, :idle}, {:display_status_changed, :idle}]},
        {:plan, :plan, [{:stop_target_changed, nil}]},
        {:compaction, :idle, [:compaction_settled]}
      ] do
    test "#{activity} completion drains the background move without focusing that conversation" do
      dir = Minga.Test.TempDir.create!()
      source = Path.join(dir, "source")
      foreground = Path.join(dir, "foreground")
      target = Path.join(dir, "target")
      for path <- [source, foreground, target], do: File.mkdir!(path)
      File.write!(Path.join(target, "mix.exs"), "")
      bg_folder = {:scratch, source}
      fg_folder = {:scratch, foreground}

      owner = self()
      bg = spawn_link(fn -> blocking_session_loop(owner, bg_folder, false) end)
      fg = spawn_link(fn -> blocking_session_loop(owner, fg_folder, false) end)

      on_exit(fn ->
        send(bg, :stop)
        send(fg, :stop)
      end)

      state = make_state(dir)

      bg_entry =
        Conversation.new("background", state.workspace.agent_ui)
        |> Conversation.attach(bg)
        |> Conversation.set_status(:thinking)

      fg_entry =
        Conversation.new("foreground", state.workspace.agent_ui) |> Conversation.attach(fg)

      queued =
        state
        |> Conversations.open(bg_entry)
        |> Conversations.open(fg_entry)
        |> Conversations.open_in_split("foreground")
        |> ProjectMove.handle_tool_request("background", target, true)

      assert EventDispatcher.conversation_event_owner(queued, bg) == {:conversation, "background"}
      assert ProjectMove.pending_tool_moves(queued) == %{"background" => target}

      queued =
        Conversations.update(queued, "background", &Conversation.set_status(&1, unquote(status)))

      drained =
        Enum.reduce(unquote(Macro.escape(events)), queued, fn event, acc ->
          dispatch_editor_event(acc, {:agent_event, bg, event})
        end)

      assert_receive {:project_move_event,
                      {:prepared, %{ref: ref, session: ^bg}, "background", ^target, :tool,
                       {:ready, ^bg_folder, {:existing, ^target}}}} = prepared

      executing = dispatch_editor_event(drained, prepared)

      assert_receive {:project_move_event,
                      {:moved, %{ref: ^ref, session: ^bg}, "background", ^target, :tool,
                       {:ok, ^target, false, false}}} = committed

      moved = dispatch_editor_event(executing, committed)

      assert Session.working_folder(bg) == {:project, target}
      assert Session.working_folder(fg) == fg_folder
      assert {:ok, %{project_root: ^target}} = Conversations.fetch(moved, "background")
      assert Conversations.focused_id(moved) == "foreground"
      assert ProjectMove.pending_tool_moves(moved) == %{}
    end
  end
end
