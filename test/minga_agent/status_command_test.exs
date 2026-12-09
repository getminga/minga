defmodule MingaAgent.StatusCommandTest do
  # Uses System.cmd through the status command runner; OS process tests stay serialized.
  use ExUnit.Case, async: false

  @moduletag :heavy

  @moduletag timeout: 60_000

  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.StatusCommand

  setup do
    options = start_supervised!({Options, name: nil})

    task_supervisor =
      Module.concat(__MODULE__, "TaskSupervisor#{System.unique_integer([:positive])}")

    start_supervised!({Task.Supervisor, name: task_supervisor})

    pid =
      start_supervised!(
        {StatusCommand, name: nil, config_server: options, task_supervisor: task_supervisor}
      )

    %{options: options, command: pid}
  end

  test "runs configured command with agent env and caches stdout", ctx do
    dir = File.cwd!()

    Options.set(
      ctx.options,
      :agent_status_command,
      ~s[printf '%s|%s|%s|%s' "$MINGA_SESSION_ID" "$MINGA_MODEL" "$MINGA_STATUS" "$MINGA_WORKDIR"]
    )

    context = %{session_id: "s1", model: "sonnet", status: :thinking, workdir: dir}
    expected = "s1|sonnet|thinking|#{dir}"
    HandledObserver.observe(ctx.command)

    assert StatusCommand.content(context, ctx.command) == nil
    await_output(ctx.command, expected)
    assert StatusCommand.content(context, ctx.command) == expected
  end

  test "render reads do not rerun before the interval", ctx do
    path =
      Path.join(System.tmp_dir!(), "minga-status-command-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm(path) end)

    Options.set(
      ctx.options,
      :agent_status_command,
      "n=$(cat #{path} 2>/dev/null || echo 0); n=$((n + 1)); echo $n > #{path}; printf $n"
    )

    context = %{session_id: "s1", model: "sonnet", status: :idle, workdir: File.cwd!()}
    HandledObserver.observe(ctx.command)

    assert StatusCommand.content(context, ctx.command) == nil
    await_output(ctx.command, "1")

    for _ <- 1..5 do
      assert StatusCommand.content(context, ctx.command) == "1"
    end

    assert File.read!(path) == "1\n"
  end

  test "config changes replace the cached value without restart", ctx do
    Options.set(ctx.options, :agent_status_command, "printf first")
    context = %{session_id: "s1", model: "sonnet", status: :idle, workdir: File.cwd!()}
    HandledObserver.observe(ctx.command)

    assert StatusCommand.content(context, ctx.command) == nil
    await_output(ctx.command, "first")
    assert StatusCommand.content(context, ctx.command) == "first"

    Options.set(ctx.options, :agent_status_command, "printf second")

    # The changed command drops the cached value and starts again.
    assert StatusCommand.content(context, ctx.command) == nil
    await_output(ctx.command, "second")
    assert StatusCommand.content(context, ctx.command) == "second"
  end

  test "failures fall back to nil and log once per command", ctx do
    Events.subscribe(:log_message)
    Options.set(ctx.options, :agent_status_command, "exit 7")
    context = %{session_id: "s1", model: "sonnet", status: :idle, workdir: File.cwd!()}

    :ok = :sys.install(ctx.command, {:command_failure, &observe_failure/3, self()})
    assert StatusCommand.content(context, ctx.command) == nil
    assert_receive {:minga_event, :log_message, %{text: text}}
    assert String.contains?(text, "Agent status command failed")

    assert_receive {:command_failed, first}
    # Make the same command eligible again without waiting for the production interval.
    Call.replace_state(ctx.command, &%{&1 | next_run_at_ms: nil})
    assert StatusCommand.content(context, ctx.command) == nil
    assert_receive {:command_failed, second}
    refute first == second

    # The task result is handled before this call, including any log publication.
    assert StatusCommand.content(context, ctx.command) == nil
    refute_received {:minga_event, :log_message, %{text: ^text}}
  end

  @spec observe_failure(pid(), term(), term()) :: pid()
  defp observe_failure(owner, {:in, {ref, {:error, {:exit_status, 7}}}}, _process)
       when is_reference(ref) do
    send(owner, {:command_failed, ref})
    owner
  end

  defp observe_failure(owner, _event, _process), do: owner

  # Waits until the command server has cached `output` from its task.
  @spec await_output(pid(), String.t()) :: :ok
  defp await_output(command, output) do
    assert_receive {:handled, ^command, {ref, {:ok, ^output}}, %{value: ^output}}
                   when is_reference(ref)

    :ok
  end
end
