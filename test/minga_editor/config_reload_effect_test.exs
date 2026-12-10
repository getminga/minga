defmodule MingaEditor.ConfigReloadEffectTest do
  @moduledoc "Deterministic Editor integration coverage for scheduler-owned config reload."

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Config.LoadFailure
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.ConfigReloadEffect
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState

  @marker_feature :config_reload_marker

  defmodule ReloadProbe do
    @moduledoc false

    @spec reload(pid()) :: :ok
    def reload(test_pid) when is_pid(test_pid) do
      send(test_pid, {:config_reload_started, self()})

      receive do
        :complete_config_reload -> :ok
      end
    end
  end

  test "uses one stable zero-queue resource and rejects a duplicate deterministically" do
    first = ConfigReloadEffect.request(ReloadProbe, [self()])
    duplicate = ConfigReloadEffect.request(ReloadProbe, [self()])

    assert first.resource == {:config_reload, :ordinary_config}
    assert duplicate.resource == first.resource
    assert first.policy == Policy.fifo(0)

    ctx = start_editor("scratch")
    test_pid = self()

    state =
      Call.replace_state(
        ctx.editor,
        &BufferManagement.reload_config(&1, ReloadProbe, [test_pid])
      )

    assert_receive {:config_reload_started, worker}
    assert state.shell_runtime.state.notice.message == "Reloading config…"

    duplicate_state =
      Call.replace_state(
        ctx.editor,
        &BufferManagement.reload_config(&1, ReloadProbe, [test_pid])
      )

    assert duplicate_state.shell_runtime.state.notice.message ==
             "Config reload already in progress"

    refute_received {:config_reload_started, _duplicate_worker}

    worker_monitor = Process.monitor(worker)
    send(worker, :complete_config_reload)
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _reason}
    final_state = await_notice(ctx.editor, "Config reloaded")
    refute EffectScheduler.active?(final_state.effect_scheduler, ConfigReloadEffect)
  end

  test "completion applies to current Editor state without losing intervening state or notices" do
    ctx = start_editor("scratch")
    test_pid = self()

    Call.replace_state(
      ctx.editor,
      &BufferManagement.reload_config(&1, ReloadProbe, [test_pid])
    )

    assert_receive {:config_reload_started, worker}

    intervening =
      Call.replace_state(ctx.editor, fn state ->
        workspace =
          SessionState.put_feature_state(
            state.workspace,
            :builtin,
            @marker_feature,
            :preserved
          )

        %{state | workspace: workspace}
        |> NoticeWorkflow.publish("Intervening notice")
      end)

    intervening_notice_id = intervening.shell_runtime.state.notice.id
    assert intervening.shell_runtime.state.notice.message == "Intervening notice"

    worker_monitor = Process.monitor(worker)
    send(worker, :complete_config_reload)
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _reason}
    completed = await_notice(ctx.editor, "Config reloaded")

    assert SessionState.get_feature_state(completed.workspace, :builtin, @marker_feature) ==
             :preserved

    assert completed.shell_runtime.state.notice.id > intervening_notice_id
  end

  test "an old Editor generation cannot execute or apply into its replacement" do
    old = start_editor("old")
    replacement = start_editor("replacement")
    test_pid = self()

    old_state =
      Call.replace_state(
        old.editor,
        &BufferManagement.reload_config(&1, ReloadProbe, [test_pid])
      )

    old_scheduler = old_state.effect_scheduler
    assert_receive {:config_reload_started, old_worker}
    old_worker_monitor = Process.monitor(old_worker)

    :ok = Supervisor.stop(old.generation)
    assert_receive {:DOWN, ^old_worker_monitor, :process, ^old_worker, _reason}

    replacement_before = Call.state(replacement.editor)
    request = ConfigReloadEffect.request(ReloadProbe, [self()])
    delayed_old_outcome = Outcome.completed(request, {:ok, :unchanged, nil})
    send(replacement.editor, {:effect_result, old_scheduler, delayed_old_outcome})
    replacement_after = Call.state(replacement.editor)

    assert replacement_after == replacement_before
    assert replacement_after.shell_runtime.state.notice.message == nil
  end

  describe "reload feedback" do
    test "opens Messages without the keyboard on one error entry that says nothing was applied" do
      ctx = start_editor("scratch")

      log =
        ExUnit.CaptureLog.capture_log([level: :error], fn ->
          failed =
            Call.replace_state(
              ctx.editor,
              &ConfigReloadEffect.finish(&1, {:error, "restart Minga first"}, :unchanged)
            )

          assert drawer_shown(failed) == {true, false, :messages}
          assert failed.shell_runtime.state.notice.message == "Config reload failed"
        end)

      assert log =~ "Config reload failed, nothing was applied: restart Minga first"
    end

    test "says the config applied when the loader evaluated it and an extension did not start" do
      ctx = start_editor("scratch")
      message = "Extension :broken did not start: :boom"

      log =
        ExUnit.CaptureLog.capture_log([level: :error], fn ->
          failed =
            Call.replace_state(
              ctx.editor,
              &ConfigReloadEffect.finish(&1, {:error, message}, {:loaded, nil})
            )

          assert drawer_shown(failed) == {true, false, :messages}
        end)

      assert log =~ "Config applied, but not all of it took effect: #{message}"
      assert Enum.count(String.split(log, message)) == 2
    end

    test "a global config that did not evaluate is one error entry that says the rest applied" do
      ctx = start_editor("scratch")

      failure =
        LoadFailure.new("/tmp/config.exs", "Config error in /tmp/config.exs: boom", 3, "boom")

      log =
        ExUnit.CaptureLog.capture_log([level: :error], fn ->
          failed =
            Call.replace_state(
              ctx.editor,
              &ConfigReloadEffect.finish(&1, {:error, failure.message}, {:loaded, failure})
            )

          assert drawer_shown(failed) == {true, false, :messages}
        end)

      assert log =~
               "Config failed to load, so its settings are on defaults and the rest of the config was applied: " <>
                 failure.message

      assert Enum.count(String.split(log, failure.message)) == 2
      refute log =~ "not all of it took effect"
    end

    test "a global config failure and another failure are one entry each, not repeating each other" do
      ctx = start_editor("scratch")
      failure = LoadFailure.new("/tmp/config.exs", "Config error in /tmp/config.exs: boom", 3)
      other = "Extension :broken did not start: :boom"

      log =
        ExUnit.CaptureLog.capture_log([level: :error], fn ->
          Call.replace_state(
            ctx.editor,
            &ConfigReloadEffect.finish(
              &1,
              {:error, "#{failure.message}; #{other}"},
              {:loaded, failure}
            )
          )
        end)

      assert Enum.count(String.split(log, failure.message)) == 2
      assert log =~ "Config applied, but not all of it took effect: #{other}\n"
    end

    test "a successful reload does not open Messages" do
      ctx = start_editor("scratch")
      reloaded = Call.replace_state(ctx.editor, &ConfigReloadEffect.finish(&1, :ok))

      assert drawer_shown(reloaded) == {false, false, nil}
      assert reloaded.shell_runtime.state.notice.message == "Config reloaded"
    end
  end

  # Whether output is the drawer on screen, whether it has the keyboard, and its preset.
  @spec drawer_shown(MingaEditor.State.t()) :: {boolean(), boolean(), atom() | nil}
  defp drawer_shown(state) do
    shell = state.shell_runtime.state
    drawers = ShellState.drawers(shell)
    preset = if shell.output, do: shell.output.preset

    {Drawers.showing?(drawers, :output), Drawers.focused?(drawers, :output), preset}
  end

  # Waits on the Editor's handled messages until it shows `expected`.
  @spec await_notice(pid(), String.t()) :: MingaEditor.State.t()
  defp await_notice(editor, expected) do
    HandledObserver.await(editor, &(&1.shell_runtime.state.notice.message == expected and &1))
  end
end
