defmodule MingaEditor.UI.Picker.AgentChecklistSourceTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.TodoItem
  alias MingaAgent.Tool.Output.Reference
  alias MingaEditor.State.{Buffers, Conversation, Windows}
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.{AgentChecklistSource, AgentRetainedOutputSource, Item}
  alias MingaEditor.Window

  test "offers Open retained output alongside Copy summary only for items with a result reference" do
    {:ok, token} = Reference.token("sess-checklist", String.duplicate("c", 32))

    {:ok, ref} =
      Reference.new(
        token: token,
        media_type: "text/plain",
        bytes: 42,
        sha256: Reference.digest("output")
      )

    target = %ConnectionTarget{session: self(), session_id: "sess-checklist", epoch: make_ref()}
    origin = {"sess-checklist", target}

    item_with_ref = %Item{
      id: "1",
      label: "Run checks",
      meta: %{
        origin: origin,
        todo: %TodoItem{id: "1", description: "Run checks", status: :done, result_ref: ref}
      }
    }

    item_without_ref = %Item{
      id: "2",
      label: "Draft notes",
      meta: %{
        origin: origin,
        todo: %TodoItem{id: "2", description: "Draft notes", status: :pending, result_ref: nil}
      }
    }

    assert AgentChecklistSource.actions(item_with_ref) == [
             {"Open retained output", :open_output},
             {"Copy summary", :copy}
           ]

    assert AgentChecklistSource.actions(item_without_ref) == [{"Copy summary", :copy}]

    state = editor_with_conversation("sess-checklist", target)
    opened = AgentChecklistSource.on_action(:open_output, item_with_ref, state)

    assert {:picker, %{picker_ui: %{source: AgentRetainedOutputSource, context: context}}} =
             opened.shell_runtime.state.modal

    assert context.origin == origin
    assert context.checklist_item_id == "1"
    assert context.reference == ref

    other_target = %ConnectionTarget{session: self(), session_id: "other-sess", epoch: make_ref()}
    other_state = editor_with_conversation("other-sess", other_target)
    rejected = AgentChecklistSource.on_action(:open_output, item_with_ref, other_state)

    refute match?(
             {:picker, %{picker_ui: %{source: AgentRetainedOutputSource}}},
             rejected.shell_runtime.state.modal
           )
  end

  test "current_fetch? handles untracked dead and remote job PIDs without raising" do
    dead_pid = spawn(fn -> :ok end)
    ref = Process.monitor(dead_pid)
    assert_receive {:DOWN, ^ref, :process, ^dead_pid, _reason}

    state =
      editor_with_conversation(
        "sess-job",
        %ConnectionTarget{session: self(), session_id: "sess-job", epoch: make_ref()}
      )

    refute AgentRetainedOutputSource.current_fetch?(state, %{
             origin: {:job, dead_pid, "sess-job", "job-1", 1}
           })

    assert AgentRetainedOutputSource.current_fetch?(state, %{
             origin: {:job, self(), "sess-job", "job-1", 1}
           })

    remote_pid = fake_remote_pid()

    refute AgentRetainedOutputSource.current_fetch?(state, %{
             origin: {:job, remote_pid, "sess-job", "job-1", 1}
           })

    ctx =
      %{
        MingaEditor.UI.Picker.Context.from_editor_state(state)
        | picker_ui: %{
            source: AgentRetainedOutputSource,
            context: %{
              origin:
                {"sess-job",
                 %ConnectionTarget{session: remote_pid, session_id: "sess-job", epoch: make_ref()}},
              checklist_item_id: "1",
              reference: nil,
              selection: {:page, 0}
            }
          }
      }

    assert {:error, "This session is not authorized to read the retained output."} =
             AgentRetainedOutputSource.async_fetch(ctx)
  end

  defp fake_remote_pid do
    # Build a valid Erlang external PID term belonging to a different node name without starting distribution.
    node_name = ~c"other@example.invalid"
    node_bin = List.to_string(node_name)

    <<131, 88, 100, byte_size(node_bin)::16, node_bin::binary, 1::32, 0::32, 1::32>>
    |> :erlang.binary_to_term()
  end

  defp editor_with_conversation(id, %ConnectionTarget{session: pid} = target) do
    snapshot = %ConnectionSnapshot{
      target: target,
      credential_readiness: :ready,
      model_selection: nil,
      provider_phase: :ready,
      operation: :idle,
      problem: nil
    }

    conv = %Conversation{
      id: id,
      session: pid,
      ui: %MingaEditor.Agent.UIState{connection: snapshot}
    }

    %EditorState{
      workspace: %MingaEditor.Session.State{
        buffers: %Buffers{},
        windows: %Windows{
          tree: {:leaf, 1},
          map: %{1 => Window.new_agent_chat(1, id, MingaEditor.Viewport.new(24, 80), nil)},
          active: 1,
          next_id: 2
        }
      },
      conversations: %{id => conv},
      last_conversation: id
    }
  end
end
