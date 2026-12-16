defmodule MingaAgent.Session.ProviderLifecycleTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.CodeLease
  alias MingaAgent.Session.ProviderLifecycle

  test "normal lifecycle keeps provider identity, monitor, lease, and retry state together" do
    lease = lease()
    monitor_ref = make_ref()
    lifecycle = lifecycle()

    assert {:start, starting} = ProviderLifecycle.start(lifecycle)
    assert {:ok, leased} = ProviderLifecycle.install_lease(starting, lease)
    assert {:ok, running} = ProviderLifecycle.attach(leased, self(), monitor_ref)

    assert ProviderLifecycle.phase(running) == :running
    assert ProviderLifecycle.pid(running) == self()
    assert ProviderLifecycle.monitor_ref(running) == monitor_ref
    assert ProviderLifecycle.lease(running) == lease

    replaced =
      ProviderLifecycle.replace(
        running,
        "openai:gpt-5",
        "openai",
        model: "openai:gpt-5",
        provider: "openai"
      )

    assert ProviderLifecycle.pid(replaced) == self()
    assert ProviderLifecycle.monitor_ref(replaced) == monitor_ref
    assert ProviderLifecycle.lease(replaced) == lease
    assert replaced.model_name == "openai:gpt-5"
    assert replaced.provider_name == "openai"
    assert replaced.opts[:model] == "openai:gpt-5"

    assert {:stop_provider, stopping, pid, ^monitor_ref, health_timer} =
             ProviderLifecycle.stop(replaced)

    assert health_timer == ProviderLifecycle.health_timer(replaced)
    assert pid == self()
    assert ProviderLifecycle.phase(stopping) == :stopping
    assert ProviderLifecycle.lease(stopping) == lease
    assert ProviderLifecycle.monitor_ref(stopping) == monitor_ref

    assert {:stopped, stopped, ^lease, nil} =
             ProviderLifecycle.process_down(stopping, pid, monitor_ref)

    assert_stopped(stopped)
  end

  test "ordinary startup is allowed only when stopped without prior unresolved failure or lease" do
    phases = lifecycle_phases()
    assert {:start, starting} = ProviderLifecycle.start(phases.stopped)
    assert ProviderLifecycle.phase(starting) == :starting

    {:failed, failed_stopped, nil} = ProviderLifecycle.failure(starting, :crashed)
    assert :unchanged = ProviderLifecycle.start(failed_stopped)

    for {_name, lifecycle} <- Map.delete(phases, :stopped) do
      assert :unchanged = ProviderLifecycle.start(lifecycle)
    end
  end

  test "lease installation and provider attachment accept only the starting phase without an existing lease" do
    phases = lifecycle_phases()
    lease = lease()
    {:start, unleased_starting} = ProviderLifecycle.start(lifecycle())

    assert {:ok, leased} = ProviderLifecycle.install_lease(unleased_starting, lease)
    assert ProviderLifecycle.lease(leased) == lease
    assert {:invalid_phase, ^leased} = ProviderLifecycle.install_lease(leased, lease())

    monitor_ref = make_ref()
    assert {:ok, running} = ProviderLifecycle.attach(leased, self(), monitor_ref)
    assert ProviderLifecycle.monitor_ref(running) == monitor_ref

    for {_name, lifecycle} <- Map.drop(phases, [:starting]) do
      assert {:invalid_phase, ^lifecycle} = ProviderLifecycle.install_lease(lifecycle, lease)

      assert {:invalid_phase, ^lifecycle} =
               ProviderLifecycle.attach(lifecycle, self(), make_ref())
    end
  end

  test "failure releases starting leases directly, retains running leases in stopping until DOWN, and rejects detached phases" do
    phases = lifecycle_phases()
    starting_lease = ProviderLifecycle.lease(phases.starting)

    assert {:failed, failed_starting, ^starting_lease} =
             ProviderLifecycle.failure(phases.starting, :crashed)

    assert ProviderLifecycle.phase(failed_starting) == :stopped
    assert ProviderLifecycle.failure_reason(failed_starting) == :crashed
    assert ProviderLifecycle.lease(failed_starting) == nil

    running_lease = ProviderLifecycle.lease(phases.running)
    running_pid = ProviderLifecycle.pid(phases.running)
    running_ref = ProviderLifecycle.monitor_ref(phases.running)

    assert {:stopping, stopping, nil} = ProviderLifecycle.failure(phases.running, :crashed)
    assert ProviderLifecycle.phase(stopping) == :stopping
    assert ProviderLifecycle.failure_reason(stopping) == :crashed
    assert ProviderLifecycle.lease(stopping) == running_lease
    assert ProviderLifecycle.monitor_ref(stopping) == running_ref

    # Stale DOWN notifications cannot release the retained lease or transition :stopping.
    assert {:stale, ^stopping} = ProviderLifecycle.process_down(stopping, running_pid, make_ref())

    assert {:stale, ^stopping} =
             ProviderLifecycle.process_down(
               stopping,
               spawn(fn -> :ok end),
               running_ref
             )

    assert ProviderLifecycle.lease(stopping) == running_lease

    assert {:failed, settled_failed, ^running_lease, nil} =
             ProviderLifecycle.process_down(stopping, running_pid, running_ref, :crashed)

    assert ProviderLifecycle.phase(settled_failed) == :stopped
    assert ProviderLifecycle.failure_reason(settled_failed) == :crashed
    assert ProviderLifecycle.lease(settled_failed) == nil

    for name <- [:stopped, :retrying, :terminal_failure] do
      lifecycle = Map.fetch!(phases, name)
      assert {:invalid_phase, ^lifecycle} = ProviderLifecycle.failure(lifecycle, :crashed)
    end

    assert {:invalid_phase, ^stopping} = ProviderLifecycle.failure(stopping, :again)
  end

  test "repeated startup failures exhaust retries without an attachment" do
    phases = lifecycle_phases()
    stopped = failed_starting(phases.starting, :first)

    assert {:retry, first_retry, 10} = ProviderLifecycle.retry(stopped)
    assert ProviderLifecycle.retry_attempts(first_retry) == 1

    starting_again = retry_due(first_retry)
    stopped_again = failed_starting(starting_again, :second)
    assert {:retry, second_retry, 20} = ProviderLifecycle.retry(stopped_again)
    assert ProviderLifecycle.retry_attempts(second_retry) == 2

    starting_last = retry_due(second_retry)
    stopped_last = failed_starting(starting_last, :permanent)

    assert {:terminal_failure, terminal} =
             ProviderLifecycle.retry(stopped_last)

    assert ProviderLifecycle.terminal_failure?(terminal)
    assert ProviderLifecycle.failure_reason(terminal) == :permanent

    for name <- [:stopped, :starting, :running, :retrying, :terminal_failure] do
      lifecycle = Map.fetch!(phases, name)
      assert {:invalid_phase, ^lifecycle} = ProviderLifecycle.retry(lifecycle)
    end
  end

  test "a health check belongs to one replacement and consumes its timer identity" do
    {:start, starting} = ProviderLifecycle.start(lifecycle())
    stopped = failed_starting(starting, :first)
    assert {:retry, first_retry, 10} = ProviderLifecycle.retry(stopped)

    starting = retry_due(first_retry)
    pid = self()
    first_ref = make_ref()
    {:ok, running} = ProviderLifecycle.attach(starting, pid, first_ref)
    assert ProviderLifecycle.health_check_delay(running) == 1_001
    first_health_timer = make_ref()
    {:ok, running} = ProviderLifecycle.install_health_timer(running, first_health_timer)
    {:stopping, stopping, ^first_health_timer} = ProviderLifecycle.failure(running, :crashed)
    {:failed, crashed, nil, nil} = ProviderLifecycle.process_down(stopping, pid, first_ref)
    assert {:retry, second_retry, 20} = ProviderLifecycle.retry(crashed)

    second_ref = make_ref()
    {:ok, replacement} = second_retry |> retry_due() |> ProviderLifecycle.attach(pid, second_ref)
    replacement_timer = make_ref()
    {:ok, replacement} = ProviderLifecycle.install_health_timer(replacement, replacement_timer)

    assert :stale = ProviderLifecycle.health_check_due(replacement, first_health_timer)

    assert {:check, ^pid, replacement_gen, due} =
             ProviderLifecycle.health_check_due(replacement, replacement_timer)

    assert replacement_gen == ProviderLifecycle.generation(replacement)
    assert :stale = ProviderLifecycle.health_check_due(due, replacement_timer)

    # A stale reset from generation 1 cannot clear generation 2's retry state.
    assert {:stale, ^due} =
             ProviderLifecycle.reset_retry(due, {pid, ProviderLifecycle.generation(running)})

    assert {:stale, ^due} =
             ProviderLifecycle.reset_retry(due, {spawn(fn -> :ok end), replacement_gen})

    assert {:stale, ^due} = ProviderLifecycle.reset_retry(due)

    {:reset, healthy, nil} = ProviderLifecycle.reset_retry(due, {pid, replacement_gen})
    {:stopping, stopping_again, nil} = ProviderLifecycle.failure(healthy, :crashed)
    {:failed, crashed, nil, nil} = ProviderLifecycle.process_down(stopping_again, pid, second_ref)
    assert {:retry, reset, 10} = ProviderLifecycle.retry(crashed)
    assert ProviderLifecycle.retry_attempts(reset) == 1
  end

  test "capped backoff handles an attempt index beyond the floating point exponent range" do
    lifecycle = lifecycle(restart: [base_delay_ms: 5, max_delay_ms: 7, max_attempts: 1_025])
    {:start, starting} = ProviderLifecycle.start(lifecycle)
    stopped = failed_starting(starting, :failure)
    assert {:retry, first_retry, 5} = ProviderLifecycle.retry(stopped)

    stopped =
      Enum.reduce(2..1_025, first_retry, fn _, waiting ->
        stopped = waiting |> retry_due() |> failed_starting(:failure)
        assert {:retry, next_retry, 7} = ProviderLifecycle.retry(stopped)
        next_retry
      end)
      |> retry_due()
      |> failed_starting(:failure)

    assert {:terminal_failure, terminal} = ProviderLifecycle.retry(stopped)
    assert ProviderLifecycle.retry_attempts(terminal) == 1_025
  end

  test "retry timer installation and token consumption reject invalid and stale inputs" do
    phases = lifecycle_phases()
    timer_ref = make_ref()
    token = make_ref()

    {:start, starting} = ProviderLifecycle.start(phases.stopped)
    failed_stopped = failed_starting(starting, :failure)
    {:retry, unscheduled_retrying, _delay_ms} = ProviderLifecycle.retry(failed_stopped)

    assert {:ok, waiting} =
             ProviderLifecycle.install_retry_timer(unscheduled_retrying, timer_ref, token)

    assert {:invalid_phase, ^waiting} =
             ProviderLifecycle.install_retry_timer(waiting, make_ref(), make_ref())

    assert {:stale, ^waiting} = ProviderLifecycle.retry_due(waiting, make_ref())
    assert {:ready, ready} = ProviderLifecycle.retry_due(waiting, token)
    assert ProviderLifecycle.retry_timer(ready) == nil
    assert ProviderLifecycle.phase(ready) == :starting
    assert {:stale, ^ready} = ProviderLifecycle.retry_due(ready, token)

    for {_name, lifecycle} <- Map.drop(phases, [:retrying]) do
      assert {:invalid_phase, ^lifecycle} =
               ProviderLifecycle.install_retry_timer(lifecycle, make_ref(), make_ref())

      assert {:stale, ^lifecycle} = ProviderLifecycle.retry_due(lifecycle, make_ref())
    end
  end

  test "retry reset fences running resets on generation/pid, preserves starting/stopping leases, and resets detached phases" do
    phases = lifecycle_phases()
    running = phases.running
    pid = ProviderLifecycle.pid(running)
    gen = ProviderLifecycle.generation(running)

    assert {:stale, ^running} = ProviderLifecycle.reset_retry(running)

    assert {:stale, ^running} =
             ProviderLifecycle.reset_retry(running, {spawn(fn -> :ok end), gen})

    assert {:stale, ^running} = ProviderLifecycle.reset_retry(running, {pid, gen + 1})

    assert {:reset, reset_running, nil} = ProviderLifecycle.reset_retry(running, {pid, gen})
    assert ProviderLifecycle.pid(reset_running) == pid
    assert ProviderLifecycle.monitor_ref(reset_running) == ProviderLifecycle.monitor_ref(running)
    assert ProviderLifecycle.lease(reset_running) == ProviderLifecycle.lease(running)

    {:stopping, stopping, nil} = ProviderLifecycle.failure(running, :crashed)
    assert {:stale, ^stopping} = ProviderLifecycle.reset_retry(stopping)
    assert {:stale, ^stopping} = ProviderLifecycle.reset_retry(stopping, {pid, gen})
    assert ProviderLifecycle.lease(stopping) == ProviderLifecycle.lease(running)

    assert {:reset, reset_starting, nil} = ProviderLifecycle.reset_retry(phases.starting)
    assert ProviderLifecycle.phase(reset_starting) == :starting
    assert ProviderLifecycle.lease(reset_starting) == ProviderLifecycle.lease(phases.starting)
    assert ProviderLifecycle.retry_attempts(reset_starting) == 0
    assert ProviderLifecycle.failure_reason(reset_starting) == nil

    assert {:reset, reset_retrying, retry_timer} = ProviderLifecycle.reset_retry(phases.retrying)
    assert retry_timer == ProviderLifecycle.retry_timer(phases.retrying)
    assert_stopped(reset_retrying)

    for name <- [:stopped, :terminal_failure] do
      lifecycle = Map.fetch!(phases, name)

      assert {:reset, reset, nil} = ProviderLifecycle.reset_retry(lifecycle)
      assert ProviderLifecycle.phase(reset) == :stopped
      assert ProviderLifecycle.lease(reset) == nil
      assert ProviderLifecycle.retry_attempts(reset) == 0
      assert ProviderLifecycle.failure_reason(reset) == nil
    end
  end

  test "health timer installation rejects non-running phases and duplicate timers" do
    phases = lifecycle_phases()
    timer_ref = make_ref()

    for name <- [:stopped, :starting, :retrying, :terminal_failure] do
      lifecycle = Map.fetch!(phases, name)

      assert {:invalid_phase, ^lifecycle} =
               ProviderLifecycle.install_health_timer(lifecycle, timer_ref)
    end

    assert {:ok, armed} = ProviderLifecycle.install_health_timer(phases.running, timer_ref)

    assert {:invalid_phase, ^armed} =
             ProviderLifecycle.install_health_timer(armed, make_ref())
  end

  test "stop returns active health timer and retains lease in stopping until process DOWN arrives" do
    phases = lifecycle_phases()
    timer_ref = make_ref()
    {:ok, running} = ProviderLifecycle.install_health_timer(phases.running, timer_ref)
    expected_lease = ProviderLifecycle.lease(running)

    assert {:stop_provider, stopping, pid, monitor_ref, ^timer_ref} =
             ProviderLifecycle.stop(running)

    assert pid == ProviderLifecycle.pid(running)
    assert monitor_ref == ProviderLifecycle.monitor_ref(running)
    assert ProviderLifecycle.phase(stopping) == :stopping
    assert ProviderLifecycle.lease(stopping) == expected_lease
    assert ProviderLifecycle.health_timer(stopping) == nil

    assert {:stopped, stopped, ^expected_lease, nil} =
             ProviderLifecycle.process_down(stopping, pid, monitor_ref)

    assert_stopped(stopped)
  end

  test "replace and stop are exhaustive across every phase" do
    for {name, lifecycle} <- lifecycle_phases() do
      replaced =
        ProviderLifecycle.replace(lifecycle, "new-model", "new-provider", model: "new-model")

      assert ProviderLifecycle.phase(replaced) == ProviderLifecycle.phase(lifecycle)
      assert replaced.model_name == "new-model"
      assert replaced.provider_name == "new-provider"

      case {name, ProviderLifecycle.stop(lifecycle)} do
        {:running, {:stop_provider, stopping, pid, monitor_ref, health_timer}} ->
          assert pid == ProviderLifecycle.pid(lifecycle)
          assert monitor_ref == ProviderLifecycle.monitor_ref(lifecycle)
          assert ProviderLifecycle.lease(stopping) == ProviderLifecycle.lease(lifecycle)
          assert health_timer == ProviderLifecycle.health_timer(lifecycle)

          assert {:stopped, stopped, lease, nil} =
                   ProviderLifecycle.process_down(stopping, pid, monitor_ref)

          assert lease == ProviderLifecycle.lease(lifecycle)
          assert_stopped(stopped)

        {_detached, {:stop_detached, stopped, lease, retry_timer}} ->
          assert lease == ProviderLifecycle.lease(lifecycle)
          assert retry_timer == ProviderLifecycle.retry_timer(lifecycle)
          assert_stopped(stopped)
      end
    end
  end

  defp lifecycle(overrides \\ []) do
    [
      module: Minga.Test.StubProvider,
      id: "test",
      source: :config,
      provider_opts: [model: "anthropic:test"],
      model_name: "anthropic:test",
      provider_name: "anthropic",
      restart: [
        base_delay_ms: 10,
        max_delay_ms: 100,
        max_attempts: 2,
        window_ms: 1_000
      ]
    ]
    |> Keyword.merge(overrides)
    |> ProviderLifecycle.new()
  end

  defp lifecycle_phases do
    initial = lifecycle()
    {:start, starting} = ProviderLifecycle.start(initial)
    {:ok, leased_starting} = ProviderLifecycle.install_lease(starting, lease())
    {:ok, running} = ProviderLifecycle.attach(leased_starting, self(), make_ref())
    stopped = failed_starting(leased_starting, :failure)
    {:retry, retrying, _delay_ms} = ProviderLifecycle.retry(stopped)

    {:ok, waiting_retrying} =
      ProviderLifecycle.install_retry_timer(retrying, make_ref(), make_ref())

    starting_again = retry_due(retrying)
    stopped_again = failed_starting(starting_again, :failure)
    {:retry, retrying_again, _delay_ms} = ProviderLifecycle.retry(stopped_again)
    starting_last = retry_due(retrying_again)
    stopped_last = failed_starting(starting_last, :failure)
    {:terminal_failure, terminal} = ProviderLifecycle.retry(stopped_last)

    %{
      stopped: initial,
      starting: leased_starting,
      running: running,
      retrying: waiting_retrying,
      terminal_failure: terminal
    }
  end

  defp retry_due(retrying) do
    timer_ref = make_ref()
    token = make_ref()
    {:ok, waiting} = ProviderLifecycle.install_retry_timer(retrying, timer_ref, token)
    {:ready, starting} = ProviderLifecycle.retry_due(waiting, token)
    starting
  end

  defp failed_starting(starting, reason) do
    {:failed, stopped, _lease} = ProviderLifecycle.failure(starting, reason)
    stopped
  end

  defp assert_stopped(lifecycle) do
    assert ProviderLifecycle.phase(lifecycle) == :stopped
    assert ProviderLifecycle.pid(lifecycle) == nil
    assert ProviderLifecycle.monitor_ref(lifecycle) == nil
    assert ProviderLifecycle.lease(lifecycle) == nil
    assert ProviderLifecycle.retry_attempts(lifecycle) == 0
    assert ProviderLifecycle.retry_timer(lifecycle) == nil
    assert ProviderLifecycle.failure_reason(lifecycle) == nil
  end

  defp lease do
    %CodeLease{
      id: make_ref(),
      server: self(),
      source: :config,
      module: Minga.Test.StubProvider,
      owner: self(),
      reason: :provider,
      started_at: 0
    }
  end
end
