defmodule Minga.Extension.BackgroundInstallTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Loader
  alias Minga.Extension.BackgroundInstall
  alias Minga.Extension.InstallChangedEvent
  alias Minga.Extension.InstallJob
  alias Minga.Extension.Registry, as: ExtRegistry

  setup do
    unique = System.unique_integer([:positive])
    registry = :"background_install_registry_#{unique}"
    bus = :"background_install_events_#{unique}"
    tasks = :"background_install_tasks_#{unique}"

    start_supervised!({ExtRegistry, name: registry})
    start_supervised!({Minga.Events, name: bus})
    start_supervised!({Task.Supervisor, name: tasks})

    :ok = ExtRegistry.register_hex(registry, :minga_org, "minga_org", [])
    :ok = ExtRegistry.register(registry, :local, "/tmp/local", [])
    :ok = ExtRegistry.register_git(registry, :from_git, "https://example.com/from_git.git", [])
    :ok = ExtRegistry.register_hex(registry, :minga_tools, "minga_tools", [])

    Minga.Events.subscribe(:extension_install_changed, registry: bus)

    {:ok, registry: registry, bus: bus, tasks: tasks}
  end

  # A runner the test drives: each batch asks the test what to do and waits for the answer.
  defp scripted_runner(test_pid) do
    fn batch, report ->
      send(test_pid, {:batch_started, batch, self()})

      receive do
        {:script, steps} -> Enum.each(steps, report)
      end
    end
  end

  # A runner that takes several scripts and returns only when told to, so a batch can be held part way through.
  defp paused_runner(test_pid) do
    fn batch, report ->
      send(test_pid, {:batch_started, batch, self()})
      run_scripts(report)
    end
  end

  defp run_scripts(report) do
    receive do
      {:script, steps} ->
        Enum.each(steps, fn
          {:ping, pid} -> send(pid, :pong)
          step -> report.(step)
        end)

        run_scripts(report)

      :finish ->
        :ok
    end
  end

  defp start_install(ctx, pending, opts \\ []) do
    start_supervised!(
      {BackgroundInstall,
       Keyword.merge(
         [
           name: :"background_install_#{System.unique_integer([:positive])}",
           pending: pending,
           registry: ctx.registry,
           tasks: ctx.tasks,
           events_registry: ctx.bus,
           runner: scripted_runner(self()),
           clock: fn -> 0 end
         ],
         opts
       )}
    )
  end

  defp job(server, name), do: Enum.find(BackgroundInstall.jobs(server), &(&1.name == name))

  defp stages(jobs), do: Map.new(jobs, &{&1.name, &1.stage})

  test "installs every Hex extension in one batch and each Git extension in its own, in config order",
       ctx do
    server = start_install(ctx, [:minga_tools, :from_git, :minga_org])

    assert_receive {:batch_started, {:hex, [:minga_org, :minga_tools]}, hex_worker}

    assert stages(BackgroundInstall.jobs(server)) == %{
             minga_org: :waiting,
             from_git: :waiting,
             minga_tools: :waiting
           }

    assert Enum.map(BackgroundInstall.jobs(server), & &1.name) == [
             :minga_org,
             :from_git,
             :minga_tools
           ]

    send(hex_worker, {:script, [{:done, :minga_org, :ok}, {:done, :minga_tools, :ok}]})
    assert_receive {:batch_started, {:git, :from_git}, _git_worker}
  end

  test "Mix's step lines move each install forward and every change is published with all jobs",
       ctx do
    _server = start_install(ctx, [:minga_org, :minga_tools])
    assert_receive {:batch_started, {:hex, names}, worker}
    flush_events()

    send(
      worker,
      {:script,
       [
         {:output, names,
          "Resolving Hex dependencies...\n* Getting minga_org (Hex package)\n==> minga_"},
         {:output, names, "org\nCompiling 3 files (.ex)\n"}
       ]}
    )

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{job: %InstallJob{name: :minga_org, stage: :resolving}}}

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{
                      job: %InstallJob{name: :minga_org, stage: :compiling},
                      jobs: jobs
                    }}

    assert stages(jobs) == %{minga_org: :compiling, minga_tools: :downloading}
  end

  test "a failed install keeps its reason and output, and retry runs only that extension again",
       ctx do
    server = start_install(ctx, [:minga_org, :minga_tools])
    assert_receive {:batch_started, {:hex, names}, worker}

    send(
      worker,
      {:script,
       [
         {:output, names, "** (Mix) httpc request failed: {:failed_connect, []}\n"},
         {:done, :minga_org, {:error, "Mix.install failed: {:failed_connect, []}"}},
         {:done, :minga_tools, :ok}
       ]}
    )

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{
                      job: %InstallJob{name: :minga_org, stage: :failed} = failed
                    }}

    assert failed.failures == 1
    assert BackgroundInstall.reason_line(failed) == "repo.hex.pm did not answer."

    assert {:ok, %{run: {_installer, 1}, text: text}} =
             BackgroundInstall.output(server, :minga_org)

    assert text =~ "httpc request failed"

    assert {:error, :not_failed} = BackgroundInstall.retry(server, :minga_tools)
    assert :ok = BackgroundInstall.retry(server, :minga_org)
    assert_receive {:batch_started, {:hex, [:minga_org]}, retry_worker}

    assert {:ok, %{run: {_installer, 2}, seq: 0, text: ""}} =
             BackgroundInstall.output(server, :minga_org)

    send(retry_worker, {:script, [{:output, [:minga_org], "ok\n"}, {:done, :minga_org, :ok}]})

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{
                      job: %InstallJob{name: :minga_org, stage: :ready, failures: 1}
                    }}

    assert {:ok, %{run: {_installer, 2}, text: "ok\n"}} =
             BackgroundInstall.output(server, :minga_org)
  end

  test "an install that crashes fails the extensions it had not finished", ctx do
    _server = start_install(ctx, [:from_git])
    assert_receive {:batch_started, {:git, :from_git}, worker}
    Process.exit(worker, :kill)

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{
                      job: %InstallJob{name: :from_git, stage: :failed, reason: reason}
                    }}

    assert reason == "The install stopped unexpectedly."
  end

  test "retries of several Hex extensions that are waiting share one install", ctx do
    server = start_install(ctx, [:minga_org, :from_git, :minga_tools])
    assert_receive {:batch_started, {:hex, [:minga_org, :minga_tools]}, hex_worker}

    send(
      hex_worker,
      {:script,
       [
         {:done, :minga_org, {:error, "no matching version"}},
         {:done, :minga_tools, {:error, "no matching version"}}
       ]}
    )

    assert_receive {:batch_started, {:git, :from_git}, git_worker}
    assert :ok = BackgroundInstall.retry(server, :minga_org)
    assert :ok = BackgroundInstall.retry(server, :minga_tools)
    assert BackgroundInstall.ownership(server).installing == [:minga_org, :from_git, :minga_tools]

    send(git_worker, {:script, [{:done, :from_git, :ok}]})
    assert_receive {:batch_started, {:hex, [:minga_org, :minga_tools]}, _retry_worker}
    refute_received {:batch_started, _batch, _worker}
  end

  test "a starting installer says where every install stands, so the editor drops what a crashed one left",
       ctx do
    _server = start_install(ctx, [])

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{job: nil, jobs: []}}
  end

  test "ownership/1 names the extensions still installing and the ones it installed and started",
       ctx do
    server = start_install(ctx, [:minga_org, :minga_tools])
    assert_receive {:batch_started, {:hex, _names}, worker}
    assert BackgroundInstall.ownership(server).installing == [:minga_org, :minga_tools]

    send(worker, {:script, [{:done, :minga_org, :ok}, {:done, :minga_tools, {:error, "boom"}}]})

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{job: %InstallJob{name: :minga_tools, stage: :failed}}}

    assert BackgroundInstall.ownership(server) == %{installing: [], installed: [:minga_org]}
  end

  test "a batch that finishes after a retry of one of its members leaves the retry alone", ctx do
    server = start_install(ctx, [:minga_org, :minga_tools], runner: paused_runner(self()))
    assert_receive {:batch_started, {:hex, [:minga_org, :minga_tools]}, worker}

    send(worker, {:script, [{:done, :minga_org, {:error, "no matching version"}}]})

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{job: %InstallJob{name: :minga_org, stage: :failed}}}

    assert :ok = BackgroundInstall.retry(server, :minga_org)
    assert %InstallJob{stage: :waiting, attempt: 2} = job(server, :minga_org)

    # The old batch still reports for both members, then ends without finishing minga_org's new attempt.
    send(
      worker,
      {:script,
       [
         {:stage, [:minga_org, :minga_tools], :compiling},
         {:output, [:minga_org, :minga_tools], "==> minga_org\n"},
         {:done, :minga_tools, :ok}
       ]}
    )

    send(worker, :finish)
    assert_receive {:batch_started, {:hex, [:minga_org]}, _retry_worker}
    assert %InstallJob{stage: :waiting, failures: 1, attempt: 2} = job(server, :minga_org)
    assert %InstallJob{stage: :ready} = job(server, :minga_tools)
  end

  test "an install that raises fails with the kind of error, never its message", ctx do
    secret = "https://deploy:s3cret-token@git.example.com/repo.git"

    raising = fn {:git, :from_git}, _report -> raise "clone of #{secret} failed" end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        _server = start_install(ctx, [:from_git], runner: raising)

        assert_receive {:minga_event, :extension_install_changed,
                        %InstallChangedEvent{job: %InstallJob{stage: :failed, reason: reason}}}

        assert reason == "The install crashed (RuntimeError)."
      end)

    refute log =~ "s3cret-token"
  end

  test "a failure reason is kept with URL credentials redacted", ctx do
    _server = start_install(ctx, [:from_git])
    assert_receive {:batch_started, {:git, :from_git}, worker}

    send(
      worker,
      {:script,
       [
         {:done, :from_git,
          {:error, "fatal: unable to access https://u:s3cret-token@example.com/x"}}
       ]}
    )

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{job: %InstallJob{stage: :failed, reason: reason}}}

    assert reason == "fatal: unable to access https://[REDACTED]@example.com/x"
  end

  test "output is kept under one limit whether or not it is shown, and published in numbered chunks",
       ctx do
    Minga.Events.subscribe(:extension_install_output, registry: ctx.bus)

    server =
      start_install(ctx, [:from_git],
        runner: paused_runner(self()),
        max_output_bytes: 100,
        flush_ms: 50
      )

    assert_receive {:batch_started, {:git, :from_git}, worker}
    lines = for i <- 1..40, do: "line #{i}\n"
    test_pid = self()

    # Nobody shows the output, and it is already capped.
    send(
      worker,
      {:script,
       Enum.concat(Enum.map(Enum.take(lines, 20), &{:output, [:from_git], &1}), [
         {:ping, test_pid}
       ])}
    )

    assert_receive :pong

    assert {:ok, %{run: {_installer, 1}, seq: seq, text: seeded}} =
             BackgroundInstall.output(server, :from_git)

    assert byte_size(seeded) <= 100
    assert String.ends_with?(seeded, "line 20\n")
    refute seeded =~ "line 1\n"

    # The chunks published up to `seq` are the output the answer already includes.
    published = receive_output(:from_git, [])
    assert Enum.map(published, & &1.seq) == Enum.to_list(1..seq)

    send(worker, {:script, Enum.map(Enum.drop(lines, 20), &{:output, [:from_git], &1})})
    send(worker, {:script, [{:done, :from_git, :ok}]})
    send(worker, :finish)

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{job: %InstallJob{name: :from_git, stage: :ready}}}

    # Twenty more lines arrive in far fewer chunks than twenty, numbered on from `seq`, and together they are the
    # lines after line 20.
    after_seed = receive_output(:from_git, [])
    assert Enum.map(after_seed, & &1.seq) == Enum.to_list((seq + 1)..(seq + length(after_seed)))
    assert Enum.count_until(after_seed, 5) < 5
    assert Enum.map_join(after_seed, & &1.text) == Enum.join(Enum.drop(lines, 20))

    assert {:ok, %{text: kept}} = BackgroundInstall.output(server, :from_git)
    assert byte_size(kept) <= 100
    assert String.ends_with?(kept, "line 40\n")
  end

  defp receive_output(name, acc) do
    receive do
      {:minga_event, :extension_install_output,
       %Minga.Extension.InstallOutputEvent{name: ^name} = event} ->
        receive_output(name, [event | acc])
    after
      150 -> Enum.reverse(acc)
    end
  end

  describe "the default runner" do
    # Records each install the Hex installer is asked for, then fails it, so nothing starts.
    defp recording_installer(test_pid) do
      fn deps, opts ->
        send(test_pid, {:hex_install, Enum.map(deps, &elem(&1, 0)), opts})
        {:error, "no matching version"}
      end
    end

    defp run(batch, ctx, overrides) do
      test_pid = self()

      report = fn report ->
        send(test_pid, {:report, report})
        :ok
      end

      context = Map.merge(%{registry: ctx.registry, supervisor: :no_supervisor}, overrides)
      Task.async(fn -> BackgroundInstall.run_batch(batch, report, context) end)
    end

    test "a Hex retry installs the whole Hex list and reports only the retried extension",
         ctx do
      {:hex, [:minga_org]}
      |> run(ctx, %{hex_opts: [installer: recording_installer(self())]})
      |> Task.await()

      assert_received {:hex_install, [:minga_sdk, :minga_org, :minga_tools], opts}
      assert is_function(opts[:on_output], 1)
      assert_received {:report, {:done, :minga_org, {:error, "no matching version"}}}
      refute_received {:report, {:done, :minga_tools, _result}}
    end

    test "activation waits for a config reload in progress", ctx do
      test_pid = self()

      reload =
        spawn(fn ->
          Loader.between_reloads(fn ->
            send(test_pid, :reloading)

            receive do
              :finish -> :ok
            end
          end)
        end)

      assert_receive :reloading

      task =
        run({:hex, [:not_declared]}, ctx, %{hex_opts: [installer: fn _deps, _opts -> :ok end]})

      assert_receive {:report, {:stage, [:not_declared], :compiling}}
      refute_receive {:report, {:done, :not_declared, _result}}, 200

      send(reload, :finish)

      assert_receive {:report,
                      {:done, :not_declared, {:error, {:extension_not_declared, :not_declared}}}}

      Task.await(task)
    end

    test "Ready is recorded before the reload lock is released", ctx do
      test_pid = self()

      # Holds the Ready report at the handoff, the moment a reload could otherwise slip in.
      report = fn
        {:done, _name, _result} = done ->
          send(test_pid, {:handing_off, self(), done})

          receive do
            :recorded -> :ok
          end

        _other ->
          :ok
      end

      context = %{
        registry: ctx.registry,
        supervisor: :no_supervisor,
        hex_opts: [installer: fn _deps, _opts -> :ok end]
      }

      task =
        Task.async(fn ->
          BackgroundInstall.run_batch({:hex, [:not_declared]}, report, context)
        end)

      assert_receive {:handing_off, reporter, {:done, :not_declared, _result}}

      reload =
        spawn(fn ->
          Loader.between_reloads(fn -> send(test_pid, :reload_started) end)
        end)

      refute_receive :reload_started, 200
      send(reporter, :recorded)
      assert_receive :reload_started
      Task.await(task)
      _ = reload
    end

    test "the Git output and failure never show the credentials in the URL", ctx do
      url = "https://someone:s3cret-token@git.example.com/private.git"
      :ok = ExtRegistry.register_git(ctx.registry, :private_git, url, [])

      clone_failure = fn :private_git, %{url: ^url} ->
        {:error, "git clone failed for private_git: fatal: unable to access '#{url}/': 403"}
      end

      {:git, :private_git} |> run(ctx, %{ensure_cloned: clone_failure}) |> Task.await()

      assert_received {:report,
                       {:output, [:private_git],
                        "Cloning https://[REDACTED]@git.example.com/private.git\n"}}

      assert_received {:report, {:output, [:private_git], failure_line}}
      assert failure_line =~ "unable to access 'https://[REDACTED]@git.example.com/private.git/'"
      assert_received {:report, {:done, :private_git, {:error, reason}}}
      refute reason =~ "s3cret-token"
    end
  end

  test "reason_line/1 keeps the installer's first words and drops its wrapper" do
    job = %InstallJob{
      InstallJob.new(:minga_org, :hex, make_ref())
      | reason:
          "Hex extension install failed. Load the extension from a local checkout.\nMix.install failed: no matching version\nInstaller output:\n..."
    }

    assert BackgroundInstall.reason_line(job) == "no matching version"
  end

  test "exposes a protected ETS snapshot version that advances before broadcast and rotates epoch on restart",
       %{registry: registry, bus: bus, tasks: tasks} do
    name = :"bg_install_ver_#{System.unique_integer([:positive])}"

    {:ok, first} =
      BackgroundInstall.start_link(
        name: name,
        pending: [:minga_org],
        registry: registry,
        tasks: tasks,
        events_registry: bus,
        runner: scripted_runner(self())
      )

    assert :ets.info(name, :protection) == :protected
    assert_raise ArgumentError, fn -> :ets.insert(name, {:rogue, :write}) end
    assert_receive {:minga_event, :extension_install_changed, _event}
    assert {epoch1, rev1} = BackgroundInstall.version(name)
    assert is_integer(epoch1) and epoch1 > 0
    assert rev1 > 1

    ref = Process.monitor(first)
    GenServer.stop(first)
    assert_receive {:DOWN, ^ref, :process, ^first, _reason}

    {:ok, second} =
      BackgroundInstall.start_link(
        name: name,
        pending: [],
        registry: registry,
        tasks: tasks,
        events_registry: bus,
        runner: scripted_runner(self())
      )

    on_exit(fn -> if Process.alive?(second), do: GenServer.stop(second) end)

    assert {epoch2, _rev2} = BackgroundInstall.version(name)
    assert is_integer(epoch2) and epoch2 > 0
    assert epoch2 != epoch1
  end

  defp flush_events do
    receive do
      {:minga_event, :extension_install_changed, _event} -> flush_events()
    after
      0 -> :ok
    end
  end
end
