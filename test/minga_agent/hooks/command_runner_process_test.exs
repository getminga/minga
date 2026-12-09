defmodule MingaAgent.Hooks.CommandRunnerProcessTest do
  # Runs the real minga-hook-runner and /bin/sh through a Port, so keep it out of async test runs.
  use ExUnit.Case, async: false

  alias Minga.Test.ProcessTreeSignal
  alias MingaAgent.Hooks.CommandRunner
  alias MingaAgent.Hooks.Hook
  alias MingaAgent.Hooks.PreToolUsePayload
  alias MingaAgent.Hooks.Result

  @moduletag :heavy
  @moduletag :tmp_dir

  test "the hook reads its JSON payload on stdin, and a nonzero exit vetoes with its stderr" do
    hook = %Hook{
      event: :pre_tool_use,
      tool_pattern: "shell",
      command:
        "payload=$(cat); case \"$payload\" in *'\"tool_name\":\"shell\"'*) echo blocked >&2; exit 4;; *) exit 9;; esac"
    }

    payload = PreToolUsePayload.new("tc_1", "shell", %{"command" => "date"})

    assert %Result{status: :veto, exit_status: 4, reason: {:exit, 4}, stderr: stderr} =
             CommandRunner.run_pre_tool_use(hook, payload)

    assert stderr =~ "blocked"
  end

  test "child stdout is discarded and cannot corrupt helper result" do
    hook = %Hook{event: :pre_tool_use, tool_pattern: "*", command: "printf '%660000s\\n' x"}

    assert %Result{status: :allow} =
             CommandRunner.run_pre_tool_use(hook, PreToolUsePayload.new("tc_1", "shell", %{}))
  end

  test "stderr is bounded and marked truncated" do
    command =
      "i=0; while [ \"$i\" -lt 3000 ]; do printf '0123456789abcdef0123456789abcdef\\n' >&2; i=$((i + 1)); done; exit 7"

    hook = %Hook{event: :pre_tool_use, tool_pattern: "*", command: command}

    assert %Result{status: :veto, exit_status: 7, stderr: stderr} =
             CommandRunner.run_pre_tool_use(hook, PreToolUsePayload.new("tc_1", "shell", %{}))

    assert byte_size(stderr) < 70_000
    assert stderr =~ "truncated"
  end

  # The helper's own hook timeout is the mechanism under test, so this one waits for it in real time.
  test "the helper's timeout kills the hook's whole group, even a grandchild that ignores TERM",
       %{tmp_dir: dir} do
    signal = ProcessTreeSignal.open!(dir)

    # Every process in the group holds the signal open: it closes only when all of them are dead.
    command =
      ProcessTreeSignal.shell_open(signal) <>
        "; trap 'exit 0' TERM; (trap '' TERM HUP; exec sleep 60) & " <>
        "echo started >&9; i=0; while :; do echo tick-$i >&2; i=$((i + 1)); done"

    hook = %Hook{event: :pre_tool_use, tool_pattern: "*", command: command, timeout_ms: 100}
    payload = PreToolUsePayload.new("tc_1", "read_file", %{"path" => "README.md"})

    assert %Result{status: :veto, reason: :timeout, stderr: stderr} =
             CommandRunner.run_pre_tool_use(hook, payload)

    assert stderr =~ "tick-"
    assert stderr =~ "timed out after 100ms and was killed"
    assert ProcessTreeSignal.await_closed(signal) == "started\n"
  end

  test "vetoes clearly when the helper executable cannot be started", %{tmp_dir: dir} do
    hook = %Hook{event: :pre_tool_use, tool_pattern: "*", command: "exit 0"}

    assert %Result{status: :veto, reason: {:failed_to_start, _reason}, stderr: stderr} =
             CommandRunner.run_pre_tool_use(hook, PreToolUsePayload.new("tc_1", "shell", %{}),
               helper_path: Path.join(dir, "missing-helper")
             )

    assert stderr =~ "failed to start hook runner"
  end
end
