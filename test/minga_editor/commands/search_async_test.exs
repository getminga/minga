defmodule MingaEditor.Commands.SearchAsyncTest do
  @moduledoc """
  Verifies project search confirmation hands off to the async picker path
  instead of running the `rg`/`grep` scan synchronously on the editor input
  path (ticket #2376, AC1/AC6).
  """

  use ExUnit.Case, async: true

  import MingaEditor.RenderPipeline.TestHelpers, only: [base_state: 1]

  alias Minga.Mode.SearchPromptState
  alias MingaEditor.Commands.Search
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.UI.Picker.FetchEffect

  defp with_search_prompt(state, input) do
    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.transition_mode(
                workspace,
                :search_prompt,
                %SearchPromptState{
                  input: input
                }
              )
            end)
      }
    end)
  end

  defp with_scheduler(state) do
    task_supervisor =
      start_supervised!(Supervisor.child_spec({Task.Supervisor, []}, id: make_ref()))

    scheduler =
      start_supervised!(
        Supervisor.child_spec(
          {EffectScheduler, task_supervisor: task_supervisor},
          id: make_ref()
        )
      )

    :ok = EffectScheduler.attach(scheduler, self())
    %{state | effect_scheduler: scheduler}
  end

  describe ":confirm_project_search" do
    test "opens the picker immediately in a loading state without blocking on the scan" do
      state =
        base_state(content: "scratch")
        |> with_scheduler()
        |> with_search_prompt("some-query-that-need-not-match-anything")

      # The command must return promptly. If it blocked on a real subprocess scan,
      # it could not return a :loading picker synchronously — the picker would
      # already hold results (or the call would hang on a large repo).
      new_state = Search.execute(state, :confirm_project_search)

      assert ModalOverlay.match(
               MingaEditor.Shell.Runtime.state(new_state.shell_runtime).modal,
               :picker
             )

      {:picker, %{picker_ui: picker_ui}} =
        MingaEditor.Shell.Runtime.state(new_state.shell_runtime).modal

      assert picker_ui.load_status == :loading
      assert picker_ui.source == MingaEditor.UI.Picker.ProjectSearchSource

      # A fresh fetch revision was minted: this is the latest-wins guard token,
      # carried on the deferred fetch and checked when results land.
      assert is_reference(picker_ui.fetch_revision)
    end

    test "stashes the query for the off-path source to read" do
      state =
        base_state(content: "scratch")
        |> with_scheduler()
        |> with_search_prompt("widget")

      new_state = Search.execute(state, :confirm_project_search)
      assert new_state.workspace.search.project_query == "widget"
    end

    test "submits a typed fetch request instead of a private Editor message" do
      state =
        base_state(content: "scratch")
        |> with_scheduler()
        |> with_search_prompt("widget")

      new_state = Search.execute(state, :confirm_project_search)

      assert EffectScheduler.active?(new_state.effect_scheduler, FetchEffect)
    end

    test "records an explicit admission failure when no scheduler is available" do
      state =
        base_state(content: "scratch")
        |> with_search_prompt("widget")

      new_state = Search.execute(state, :confirm_project_search)
      {:picker, %{picker_ui: picker}} = new_state.shell_runtime.state.modal

      assert picker.load_status ==
               {:error, "Picker fetch not scheduled: :scheduler_unavailable"}
    end

    test "empty query reports a status instead of opening the picker" do
      state =
        base_state(content: "scratch")
        |> with_search_prompt("")

      new_state = Search.execute(state, :confirm_project_search)

      refute ModalOverlay.match(
               MingaEditor.Shell.Runtime.state(new_state.shell_runtime).modal,
               :picker
             )
    end

    @tag :tmp_dir
    test "query edits replace the offered scan and discard an older completion", %{tmp_dir: dir} do
      alias Minga.Project.Root
      alias MingaEditor.PickerUI
      alias MingaEditor.UI.Picker.ProjectSearchSource

      {:ok, root} = Root.directory(dir)
      :ok = Minga.Test.ProjectSearchStub.set_results(dir, [], :visible, 4)
      state = base_state(content: "scratch") |> with_scheduler()

      {:ok, state, first_revision} =
        PickerUI.open_loading(state, ProjectSearchSource, %{
          project_query: "old",
          project_root: root
        })

      {:picker, %{picker_ui: first}} = state.shell_runtime.state.modal
      assert first.picker.query == "old"

      assert {:ok, completed} =
               PickerUI.apply_fetch_result(
                 state,
                 ProjectSearchSource,
                 first_revision,
                 "old",
                 {:ok, [], [], %{project_search: {root, :visible, 4}}}
               )

      edited = PickerUI.replace_query(completed, first.query_generation, 1, "new -- -g *.txt")
      {:picker, %{picker_ui: second}} = edited.shell_runtime.state.modal
      assert second.picker.query == "new -- -g *.txt"
      assert second.picker.filtered == []
      assert second.picker.empty == nil
      assert second.load_status == :loading

      assert :stale =
               PickerUI.apply_fetch_result(
                 edited,
                 ProjectSearchSource,
                 first_revision,
                 "old",
                 {:ok, [], [], %{project_search: {root, :visible, 4}}}
               )

      assert {:ok, landed} =
               PickerUI.apply_fetch_result(
                 edited,
                 ProjectSearchSource,
                 second.fetch_revision,
                 "new -- -g *.txt",
                 {:ok, [], [], %{project_search: {root, :visible, 2}}}
               )

      {:picker, %{picker_ui: current}} = landed.shell_runtime.state.modal
      assert current.picker.empty.title == "No results in 2 files for “new”."

      assert [%{id: {:next_step, {:search, "new -- -g *.txt -u", ^root}}} | _] =
               current.picker.filtered
    end
  end
end
