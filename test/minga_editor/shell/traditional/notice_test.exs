defmodule MingaEditor.Shell.Traditional.NoticeTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Shell.Traditional.Notice
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.StatusBar.Data

  import MingaEditor.RenderPipeline.TestHelpers

  test "publish is latest-wins with monotonic identities" do
    first = Notice.publish(%Notice{}, "first")
    timer = make_ref()
    first = Notice.record_timer(first, first.id, timer)
    second = Notice.publish(first, "second")

    assert %Notice{id: 1, message: "first", timer: ^timer} = first
    assert %Notice{id: 2, message: "second", timer: nil} = second
  end

  test "timer recording and timeout reject stale identities" do
    notice = Notice.publish(%Notice{}, "current")
    stale_timer = make_ref()
    assert Notice.record_timer(notice, 0, stale_timer) == notice
    assert Notice.timeout(notice, 0) == notice

    timer = make_ref()
    notice = Notice.record_timer(notice, notice.id, timer)
    assert %Notice{timer: ^timer} = notice
    assert %Notice{id: 1, message: nil, timer: nil} = Notice.timeout(notice, notice.id)
  end

  test "acknowledge and dismiss clear content but retain identity" do
    notice = Notice.publish(%Notice{}, "current")
    assert %Notice{id: 1, message: nil} = Notice.acknowledge(notice)
    assert %Notice{id: 1, message: nil} = Notice.dismiss(notice)
  end

  test "the presented action key follows the live binding without changing the offer identity" do
    keymap = start_supervised!({Minga.Keymap.Active, name: nil})

    action = %Minga.RenderModel.UI.EmptyList.Action{
      id: "search_project",
      key: "SPC s p",
      label: "search the project"
    }

    state = state_with_notice(keymap, "No matches", [action])
    notice = state.shell_runtime.state.notice
    [original] = Data.notice_actions(state)
    assert original.key == "SPC s p"

    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC s p")
    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC /")
    :ok = Minga.Keymap.Active.bind(keymap, :normal, "SPC s Z", :search_project, "Search project")
    [rebound] = Data.notice_actions(state)
    assert rebound.key == "SPC s Z"
    assert rebound.id == original.id
    assert Notice.resolve_action(notice, rebound.id) == action

    options = start_supervised!({Minga.Config.Options, name: nil})
    {:ok, _} = Minga.Config.Options.set(options, :space_leader, :off)

    cua = %{
      state
      | interaction: %{state.interaction | editing_model: :cua, options_server: options}
    }

    [hidden] = Data.notice_actions(cua)
    assert hidden.id == original.id
    assert hidden.label == original.label
    assert hidden.key == ""
    assert Notice.resolve_action(notice, hidden.id) == action

    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC s Z")
    [unbound] = Data.notice_actions(state)
    assert unbound == hidden
  end

  test "unbinding one restoration hint preserves both ordered targets" do
    keymap = start_supervised!({Minga.Keymap.Active, name: nil})

    [fresh_action, home_action] =
      actions = [
        %Minga.RenderModel.UI.EmptyList.Action{
          id: "session_start_fresh",
          key: "",
          label: "start fresh"
        },
        %Minga.RenderModel.UI.EmptyList.Action{id: "project_home", key: "", label: "project home"}
      ]

    state = state_with_notice(keymap, "Restored 2 files", actions)
    notice = state.shell_runtime.state.notice
    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC q n")

    assert [
             %{id: fresh, label: "start fresh", key: ""},
             %{id: home, label: "project home", key: "SPC p h"}
           ] = Data.notice_actions(state)

    assert Notice.resolve_action(notice, fresh) == fresh_action
    assert Notice.resolve_action(notice, home) == home_action
  end

  defp state_with_notice(keymap, message, actions) do
    state = base_state()
    state = %{state | interaction: %{state.interaction | keymap_server: keymap}}
    NoticeWorkflow.publish(state, message, actions)
  end
end
