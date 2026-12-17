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

  defp start_install(ctx, pending) do
    start_supervised!(
      {BackgroundInstall,
       name: :"background_install_#{System.unique_integer([:positive])}",
       pending: pending,
       registry: ctx.registry,
       tasks: ctx.tasks,
       events_registry: ctx.bus,
       runner: scripted_runner(self()),
       clock: fn -> 0 end}
    )
  end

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

    {:ok, buffer} = BackgroundInstall.output_buffer(server, :minga_org)
    assert Minga.Buffer.content(buffer) =~ "httpc request failed"
    assert Minga.Buffer.buffer_name(buffer) == "*install minga_org*"

    assert {:error, :not_failed} = BackgroundInstall.retry(server, :minga_tools)
    assert :ok = BackgroundInstall.retry(server, :minga_org)
    assert_receive {:batch_started, {:hex, [:minga_org]}, retry_worker}
    assert Minga.Buffer.content(buffer) == ""

    send(retry_worker, {:script, [{:output, [:minga_org], "ok\n"}, {:done, :minga_org, :ok}]})

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{
                      job: %InstallJob{name: :minga_org, stage: :ready, failures: 1}
                    }}

    assert Minga.Buffer.content(buffer) == "ok\n"
  end

  test "an install that crashes fails the extensions it had not finished", ctx do
    _server = start_install(ctx, [:from_git])
    assert_receive {:batch_started, {:git, :from_git}, worker}
    Process.exit(worker, :kill)

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{
                      job: %InstallJob{name: :from_git, stage: :failed, reason: reason}
                    }}

    assert reason =~ "crashed"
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
    assert BackgroundInstall.installing(server) == [:minga_org, :from_git, :minga_tools]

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

  test "installing/1 names the extensions still waiting or running, and not the finished ones",
       ctx do
    server = start_install(ctx, [:minga_org, :minga_tools])
    assert_receive {:batch_started, {:hex, _names}, worker}
    assert BackgroundInstall.installing(server) == [:minga_org, :minga_tools]

    send(worker, {:script, [{:done, :minga_org, :ok}, {:done, :minga_tools, {:error, "boom"}}]})

    assert_receive {:minga_event, :extension_install_changed,
                    %InstallChangedEvent{job: %InstallJob{name: :minga_tools, stage: :failed}}}

    assert BackgroundInstall.installing(server) == []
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

    test "a Hex retry installs the whole Hex list outside this VM and reports only the retried extension",
         ctx do
      {:hex, [:minga_org]}
      |> run(ctx, %{hex_opts: [installer: recording_installer(self())]})
      |> Task.await()

      assert_received {:hex_install, [:minga_sdk, :minga_org, :minga_tools], opts}
      assert opts[:isolated] == true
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
      InstallJob.new(:minga_org, :hex)
      | reason:
          "Hex extension install failed. Load the extension from a local checkout.\nMix.install failed: no matching version\nInstaller output:\n..."
    }

    assert BackgroundInstall.reason_line(job) == "no matching version"
  end

  defp flush_events do
    receive do
      {:minga_event, :extension_install_changed, _event} -> flush_events()
    after
      0 -> :ok
    end
  end
end
