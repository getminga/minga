defmodule MingaAgent.Hooks.CommandRunnerTest do
  use ExUnit.Case, async: true

  alias Minga.Test.FakeCommand
  alias MingaAgent.Hooks.CommandRunner
  alias MingaAgent.Hooks.Hook
  alias MingaAgent.Hooks.PreToolUsePayload
  alias MingaAgent.Hooks.Result

  # The runner helper never starts: a fake backend answers with the helper's JSON result.
  # `CommandRunnerProcessTest` proves the real helper feeds stdin, bounds stderr and kills the hook's group.
  defp run(hook, payload, events) do
    id = make_ref()
    FakeCommand.script(id, events)

    result =
      CommandRunner.run_pre_tool_use(hook, payload,
        helper_path: "minga-hook-runner",
        command_backend: FakeCommand.backend(id),
        project_directory: nil
      )

    {result, id}
  end

  defp hook(command, timeout_ms \\ 5_000),
    do: %Hook{event: :pre_tool_use, tool_pattern: "*", command: command, timeout_ms: timeout_ms}

  test "the helper gets the hook's timeout, payload size and command, and the JSON payload on stdin" do
    payload = PreToolUsePayload.new("tc_1", "shell", %{"command" => "date"})

    {result, id} =
      run(hook("check.sh", 250), payload, [{:data, ~s({"status":"allow"})}, {:exit_status, 0}])

    assert %Result{status: :allow, stderr: "", exit_status: nil, reason: nil} = result
    assert_received {:fake_command, ^id, :started, %{args: ["250", size, "check.sh"], opts: opts}}
    assert opts[:input] =~ ~s("tool_name":"shell")
    assert size == Integer.to_string(byte_size(opts[:input]))
  end

  test "a hook that exits nonzero vetoes with its exit status and stderr" do
    result_json = ~s({"status":"veto","reason":{"type":"exit","status":4},"stderr":"blocked\\n"})
    {result, _id} = run(hook("exit 4"), payload(), [{:data, result_json}, {:exit_status, 0}])

    assert %Result{status: :veto, exit_status: 4, reason: {:exit, 4}, stderr: "blocked\n"} =
             result
  end

  test "a hook the helper timed out vetoes with its stderr and says it was killed" do
    result_json = ~s({"status":"veto","reason":{"type":"timeout"},"stderr":"tick-1\\n"})
    {result, _id} = run(hook("loop", 100), payload(), [{:data, result_json}, {:exit_status, 0}])

    assert %Result{status: :veto, reason: :timeout, stderr: stderr} = result
    assert stderr =~ "tick-1"
    assert stderr =~ "timed out after 100ms and was killed"
  end

  test "the helper's result may arrive in pieces" do
    {result, _id} =
      run(hook("x"), payload(), [
        {:data, ~s({"status":)},
        {:data, ~s("allow"})},
        {:exit_status, 0}
      ])

    assert %Result{status: :allow} = result
  end

  test "vetoes when hook payload cannot be encoded as JSON, without starting the helper" do
    payload = PreToolUsePayload.new("tc_1", "read_file", %{{:bad, :key} => "secret"})
    {result, id} = run(hook("cat >/dev/null"), payload, [])

    assert %Result{
             status: :veto,
             reason: {:failed_to_start, {:encode_failed, String.Chars}},
             stderr: stderr
           } = result

    assert stderr =~ "failed to prepare hook payload"
    assert stderr =~ "String.Chars"
    refute stderr =~ "secret"
    refute_received {:fake_command, ^id, :started, _info}
  end

  test "vetoes clearly when the helper returns malformed JSON, without leaking the payload" do
    payload = PreToolUsePayload.new("tc_secret", "shell", %{"secret" => "do-not-leak"})
    {result, _id} = run(hook("exit 0"), payload, [{:data, "not json"}, {:exit_status, 0}])

    assert %Result{
             status: :veto,
             reason: {:failed_to_start, :malformed_helper_result},
             stderr: stderr
           } = result

    assert stderr =~ "malformed hook runner result"
    refute stderr =~ "do-not-leak"
  end

  test "vetoes when the helper itself fails" do
    {result, _id} = run(hook("exit 0"), payload(), [{:exit_status, 3}])

    assert %Result{status: :veto, reason: {:failed_to_start, {:helper_exit, 3}}, stderr: stderr} =
             result

    assert stderr =~ "hook runner exited with status 3"
  end

  defp payload, do: PreToolUsePayload.new("tc_1", "shell", %{})
end
