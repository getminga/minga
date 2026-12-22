defmodule MingaEditor.Shell.Traditional.ModalWorkflowTest do
  use ExUnit.Case, async: true

  alias Minga.Mode.CommandState
  alias MingaEditor.KeyDispatch
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: WorkspaceState
  alias MingaEditor.Shell.Traditional.ModalWorkflow

  test "command input changes invalidate generations, including input ABA with empty candidates" do
    first = refresh_input(TestHelpers.base_state(), "zzzz-no-command")
    second = refresh_input(first, "zzzz-no-command-x")
    repeated = refresh_input(second, "zzzz-no-command")

    assert ModalWorkflow.command_completion(first).candidates == []
    assert ModalWorkflow.command_completion(second).candidates == []

    generations =
      Enum.map([first, second, repeated], &ModalWorkflow.command_completion(&1).generation)

    assert Enum.all?(generations, &(&1 > 0))
    assert Enum.uniq(generations) == generations
  end

  test "cursor and selection refreshes retain the owning generation" do
    state = refresh_input(TestHelpers.base_state(), "")
    generation = ModalWorkflow.command_completion(state).generation

    mode_state =
      CommandState.new("")
      |> CommandState.move_candidate(1)
      |> CommandState.move_cursor(:left)

    refreshed =
      %{state | workspace: WorkspaceState.transition_mode(state.workspace, :command, mode_state)}
      |> KeyDispatch.refresh_command_completion()

    assert ModalWorkflow.command_completion(refreshed).selected == 1
    assert ModalWorkflow.command_completion(refreshed).generation == generation
  end

  test "closing or dismissing then reopening the same command gets a fresh generation" do
    original = refresh_input(TestHelpers.base_state(), "write")
    generation = ModalWorkflow.command_completion(original).generation

    for close <- [&ModalWorkflow.close/1, &ModalWorkflow.dismiss/1] do
      closed = close.(original)
      assert ModalWorkflow.command_completion(closed) == nil
      reopened = refresh_input(closed, "write")
      assert ModalWorkflow.command_completion(reopened).generation != generation
    end
  end

  test "candidate changes invalidate an unchanged input presentation" do
    state = refresh_input(TestHelpers.base_state(), "w")
    previous = ModalWorkflow.command_completion(state)
    [_removed | retained] = previous.candidates

    replacement =
      ModalWorkflow.new_command_completion_payload(state,
        filter_text: previous.filter_text,
        candidates: retained,
        total: length(retained)
      )

    assert replacement.generation != previous.generation
  end

  test "generic modal close and dismiss leave a disk conflict for its exact owner" do
    alias MingaEditor.State.ModalOverlay.Conflict

    owner = self()
    other = spawn(fn -> receive do: (:stop -> :ok) end)
    state = TestHelpers.base_state()
    opened = ModalWorkflow.open(state, {:conflict, Conflict.new(owner, "changed.txt")})

    assert ModalWorkflow.close(opened).shell_runtime.state.modal ==
             opened.shell_runtime.state.modal

    assert ModalWorkflow.dismiss(opened).shell_runtime.state.modal ==
             opened.shell_runtime.state.modal

    assert ModalWorkflow.resolve_conflict(opened, other).shell_runtime.state.modal ==
             opened.shell_runtime.state.modal

    updated =
      ModalWorkflow.transition(
        opened,
        {:conflict, Conflict.new(owner, "changed.txt", notice: "changed.txt reload failed")}
      )

    assert {:conflict, %Conflict{buffer: ^owner, notice: "changed.txt reload failed"}} =
             updated.shell_runtime.state.modal

    ignored =
      ModalWorkflow.transition(
        updated,
        {:conflict, Conflict.new(other, "other.txt", notice: "other notice")}
      )

    assert ignored.shell_runtime.state.modal == updated.shell_runtime.state.modal
    assert ModalWorkflow.resolve_conflict(updated, owner).shell_runtime.state.modal == :none
    send(other, :stop)
  end

  test "opening :conflict over :completion cancels resolve timers and drops LSP completion requests" do
    alias Minga.Editing.Completion
    alias MingaEditor.State.LSP, as: LSPState
    alias MingaEditor.State.ModalOverlay.Conflict, as: ConflictPayload

    resolve_timer = Process.send_after(self(), :stale_resolve, 60_000)
    req_ref = make_ref()

    completion = %{
      Completion.new([%{label: "foo", insert_text: "foo"}], {0, 0})
      | resolve_timer: resolve_timer
    }

    base = TestHelpers.base_state()
    payload = ModalWorkflow.new_completion_payload(nil, completion: completion)

    in_completion =
      %{
        base
        | workspace: WorkspaceState.transition_mode(base.workspace, :insert),
          lsp:
            LSPState.track_completion_result_request(
              base.lsp,
              req_ref,
              :primary,
              self(),
              self(),
              {"/tmp/a.ex", 1, 0},
              1,
              {0, 0}
            )
      }
      |> ModalWorkflow.open({:completion, payload})

    conflicted =
      ModalWorkflow.open(in_completion, {:conflict, ConflictPayload.new(self(), "/tmp/a.ex")})

    assert {:conflict, _} = conflicted.shell_runtime.state.modal
    assert Process.read_timer(resolve_timer) == false
    assert LSPState.fetch_pending_request(conflicted.lsp, req_ref) == :error
  end

  defp refresh_input(state, input) do
    workspace =
      WorkspaceState.transition_mode(state.workspace, :command, CommandState.new(input))

    %{state | workspace: workspace}
    |> KeyDispatch.refresh_command_completion()
  end
end
