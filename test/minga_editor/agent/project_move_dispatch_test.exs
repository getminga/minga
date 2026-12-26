defmodule MingaEditor.Agent.ProjectMoveDispatchTest do
  use ExUnit.Case, async: true

  import Minga.Test.ProjectMoveFixture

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

      bg =
        start_session(
          session_id: "background",
          provider_opts: [working_folder: bg_folder, project_root: source]
        )

      fg =
        start_session(
          session_id: "foreground",
          provider_opts: [working_folder: fg_folder, project_root: foreground]
        )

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

      moved =
        Enum.reduce(unquote(Macro.escape(events)), queued, fn event, acc ->
          dispatch_editor_event(acc, {:agent_event, bg, event})
        end)
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert Session.working_folder(bg) == {:project, target}
      assert Session.working_folder(fg) == fg_folder
      assert Conversations.focused_id(moved) == "foreground"
      assert ProjectMove.pending_tool_moves(moved) == %{}
    end
  end
end
