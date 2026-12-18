defmodule Minga.Remote.SetupUpgradeTest do
  use ExUnit.Case, async: true

  alias Minga.Distribution.Config
  alias Minga.Remote.Bootstrap
  alias Minga.Remote.Script
  alias Minga.Remote.Target

  @moduletag :tmp_dir

  describe "Target.resolve/2" do
    test "resolves bare SSH targets, ssh:// URLs, and configured servers.exs entries", %{
      tmp_dir: dir
    } do
      config_path = Path.join(dir, "servers.exs")
      cookie = String.duplicate("c", 32) |> String.to_atom()

      :ok =
        Config.upsert(config_path, %{
          name: "home-box",
          node: :"minga_server@100.64.0.5",
          cookie: cookie
        })

      assert {:ok, %Target{server_name: "home-box", server_entry: %{name: "home-box"}}} =
               Target.resolve("home-box", config_path)

      assert {:ok,
              %Target{
                server_name: "alice@devbox",
                ssh_url: %{user: "alice", host: "devbox", port: 2222},
                server_entry: nil
              }} = Target.resolve("ssh://alice@devbox:2222", config_path)

      assert {:ok, %Target{server_name: "alice@devbox"}} =
               Target.resolve("alice@devbox", config_path)

      assert {:error, :invalid_url} = Target.resolve("devbox/work/app", config_path)
    end
  end

  describe "Bootstrap.setup/2" do
    test "bootstraps host, falls back to local stream on exit 42, and upserts mode-0600 servers.exs",
         %{tmp_dir: dir} do
      config_path = Path.join(dir, "servers.exs")
      payload = "fake-tarball-bytes"
      sha = :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)
      cookie = String.duplicate("d", 32)

      release_json =
        JSON.encode!([
          %{
            "tag_name" => "v0.1.0-dev.3442",
            "draft" => false,
            "assets" => [
              %{
                "name" => "minga_0.1.0-dev.3442_linux_x86_64.tar.gz",
                "browser_download_url" => "https://example.com/minga.tar.gz",
                "digest" => "sha256:#{sha}"
              }
            ]
          }
        ])

      test_pid = self()

      ssh_fun = fn ssh_args, script, stdin_file ->
        send(test_pid, {:ssh_call, ssh_args, script, stdin_file})

        cond do
          script =~ "os_raw=$(uname -s)" ->
            {"""
             os=linux
             arch=x86_64
             libc=glibc
             private_ip=100.64.0.12
             home=/home/alice
             data_dir=/home/alice/.local/share/minga
             config_dir=/home/alice/.config/minga
             state_dir=/home/alice/.local/state/minga
             """, 0}

          stdin_file == nil ->
            {"curl failed", Script.download_failed_exit_code()}

          is_binary(stdin_file) ->
            assert File.read!(stdin_file) == payload

            {~s({"node":"minga_server@100.64.0.12","cookie":"#{cookie}","version":"0.1.0-dev.3442","remote_api_version":1}\n),
             0}
        end
      end

      assert {:ok, result} =
               Bootstrap.setup("alice@devbox",
                 config_path: config_path,
                 tmp_dir: dir,
                 http_get: fn _url -> {:ok, release_json} end,
                 download_fun: fn _url, dest -> File.write(dest, payload) end,
                 ssh_fun: ssh_fun
               )

      assert result.server_name == "alice@devbox"
      assert result.node == :"minga_server@100.64.0.12"
      assert result.version == "0.1.0-dev.3442"
      assert result.remote_api_version == 1

      assert_received {:ssh_call, ["-l", "alice", "--", "devbox"], _probe, nil}
      assert_received {:ssh_call, ["-l", "alice", "--", "devbox"], _download_attempt, nil}
      assert_received {:ssh_call, ["-l", "alice", "--", "devbox"], _streamed, stdin_path}
      assert is_binary(stdin_path)

      mode = File.stat!(config_path).mode |> Bitwise.band(0o777)
      assert mode == 0o600

      assert [%{name: "alice@devbox", node: :"minga_server@100.64.0.12"}] =
               Config.load(config_path)
    end

    test "fails clearly on musl/Alpine hosts naming OS, architecture, and libc", %{tmp_dir: dir} do
      ssh_fun = fn _args, _script, _stdin ->
        {"""
         os=linux
         arch=x86_64
         libc=musl
         private_ip=100.64.0.12
         home=/root
         data_dir=/root/.local/share/minga
         config_dir=/root/.config/minga
         state_dir=/root/.local/state/minga
         """, 0}
      end

      assert {:error, {:unsupported_platform, %{os: "linux", arch: "x86_64", libc: "musl"}}} =
               Bootstrap.setup("alpine-box",
                 config_path: Path.join(dir, "servers.exs"),
                 ssh_fun: ssh_fun
               )
    end
  end

  describe "Bootstrap.upgrade/2" do
    setup %{tmp_dir: dir} do
      config_path = Path.join(dir, "servers.exs")
      cookie = String.duplicate("e", 32)
      node = :"minga_server@100.64.0.12"

      :ok =
        Config.upsert(config_path, %{name: "devbox", node: node, cookie: String.to_atom(cookie)})

      sha = String.duplicate("f", 64)

      release_json =
        JSON.encode!([
          %{
            "tag_name" => "v0.1.0-dev.3450",
            "draft" => false,
            "assets" => [
              %{
                "name" => "minga_0.1.0-dev.3450_linux_x86_64.tar.gz",
                "browser_download_url" => "https://example.com/minga.tar.gz",
                "digest" => "sha256:#{sha}"
              }
            ]
          }
        ])

      %{config_path: config_path, cookie: cookie, node: node, release_json: release_json}
    end

    test "starts only after the exact old daemon exits and verifies the staged release", ctx do
      opts = upgrade_opts(ctx, pid_state: "gone")

      assert {:ok, %{drained?: true, version: "0.1.0-dev.3450"}} =
               Bootstrap.upgrade("devbox", opts)

      assert_received :staged_release
      assert_received {:drained, [now?: true, failure_receipt: {_owner, _receipt}]}
      assert_received {:exit_probed, 4832}
      assert_received :started_service
      assert_received :replacement_verified
    end

    test "a disconnect while the old daemon is alive cannot restart the service",
         %{node: node} = ctx do
      opts = upgrade_opts(ctx, pid_state: "live")

      assert {:error, {:daemon_still_running, ^node}} = Bootstrap.upgrade("devbox", opts)
      assert_received {:exit_probed, 4832}
      refute_received :started_service
    end

    test "an explicit writer failure is not treated as a harmless disconnect",
         %{node: node} = ctx do
      drain = fn ^node, opts ->
        {owner, receipt} = Keyword.fetch!(opts, :failure_receipt)
        send(owner, {:minga_drain_failed, receipt, :writer_exit_unconfirmed})
        {:ok, %{daemon_pid: 4832, drain_receipt: receipt}}
      end

      opts = upgrade_opts(ctx, drain_fun: drain)
      assert {:error, {:drain_writer_exit_unconfirmed, ^node}} = Bootstrap.upgrade("devbox", opts)
      refute_received :started_service
    end

    for mode <- [:legacy, :unreachable] do
      @tag mode: mode
      test "#{mode} daemon evidence requires independently verified inactivity",
           %{mode: mode} = ctx do
        opts = upgrade_opts(ctx, mode: mode, service_state: "unknown")

        assert {:error, {:daemon_inactivity_unverified, "devbox"}} =
                 Bootstrap.upgrade("devbox", opts)

        assert_received :service_probed
        refute_received :started_service
      end
    end

    test "an inactive service can be started non-destructively without a legacy PID", ctx do
      opts = upgrade_opts(ctx, mode: :legacy, service_state: "inactive")

      assert {:ok, %{drained?: false}} = Bootstrap.upgrade("devbox", opts)
      assert_received :service_probed
      assert_received :started_service
      assert_received :replacement_verified
    end

    test "connection to the old version is not successful upgrade verification",
         %{node: node} = ctx do
      opts = upgrade_opts(ctx, pid_state: "gone", replacement_version: "0.1.0-dev.3449")

      assert {:error, {:upgrade_version_unverified, ^node, "0.1.0-dev.3450"}} =
               Bootstrap.upgrade("devbox", opts)

      assert_received :started_service
    end
  end

  defp upgrade_opts(ctx, overrides) do
    %{config_path: config_path, cookie: cookie, node: node, release_json: release_json} = ctx
    test_pid = self()
    mode = Keyword.get(overrides, :mode, :current)

    ssh_fun = fn _args, script, _stdin ->
      refute script =~ "systemctl --user restart"
      refute script =~ "kickstart -k"

      cond do
        script =~ "os_raw=$(uname -s)" ->
          {"""
           os=linux
           arch=x86_64
           libc=glibc
           private_ip=100.64.0.12
           home=/home/alice
           data_dir=/home/alice/.local/share/minga
           config_dir=/home/alice/.config/minga
           state_dir=/home/alice/.local/state/minga
           """, 0}

        script =~ "pid=4832" ->
          send(test_pid, {:exit_probed, 4832})
          {Keyword.fetch!(overrides, :pid_state), 0}

        script =~ "systemctl --user show --property=ActiveState" ->
          send(test_pid, :service_probed)
          {Keyword.fetch!(overrides, :service_state), 0}

        script =~ "systemctl --user start minga-headless.service" ->
          send(test_pid, :started_service)
          {"", 0}

        true ->
          send(test_pid, :staged_release)

          {~s({"node":"minga_server@100.64.0.12","cookie":"#{cookie}","version":"0.1.0-dev.3450","remote_api_version":1}\n),
           0}
      end
    end

    drain = fn ^node, opts ->
      send(test_pid, {:drained, opts})
      {owner, receipt} = Keyword.fetch!(opts, :failure_receipt)

      if mode == :legacy do
        {:ok, :legacy_node}
      else
        send(owner, {:nodedown, node})
        {:ok, %{draining?: true, mode: :now, daemon_pid: 4832, drain_receipt: receipt}}
      end
    end

    [
      config_path: config_path,
      now?: true,
      http_get: fn _url -> {:ok, release_json} end,
      ssh_fun: ssh_fun,
      set_cookie_fun: fn _node, _cookie -> true end,
      connect_fun: fn _node -> mode != :unreachable end,
      monitor_fun: fn _node, _monitor -> true end,
      drain_fun: Keyword.get(overrides, :drain_fun, drain),
      drain_wait_timeout_ms: 500,
      upgrade_verify_timeout_ms: 500,
      remote_status_fun: fn ^node ->
        send(test_pid, :replacement_verified)
        version = Keyword.get(overrides, :replacement_version, "0.1.0-dev.3450")
        {:ok, %{version: version, daemon_pid: 5983, remote_api_version: 1, draining?: false}}
      end
    ]
  end

  describe "Bootstrap.status/2" do
    test "reports connected, upgrade_required, and disconnected hosts", %{tmp_dir: dir} do
      config_path = Path.join(dir, "servers.exs")
      cookie = String.duplicate("g", 32) |> String.to_atom()

      :ok = Config.upsert(config_path, %{name: "ok-host", node: :"ok@10.0.0.1", cookie: cookie})
      :ok = Config.upsert(config_path, %{name: "old-host", node: :"old@10.0.0.2", cookie: cookie})
      :ok = Config.upsert(config_path, %{name: "off-host", node: :"off@10.0.0.3", cookie: cookie})

      assert {:ok, statuses} =
               Bootstrap.status(nil,
                 config_path: config_path,
                 set_cookie_fun: fn _n, _c -> true end,
                 connect_fun: fn
                   :"off@10.0.0.3" -> false
                   _other -> true
                 end,
                 version_check_fun: fn
                   :"ok@10.0.0.1" -> :ok
                   :"old@10.0.0.2" -> {:upgrade_required, {:version_mismatch, 0, 1}}
                 end,
                 remote_status_fun: fn :"ok@10.0.0.1" ->
                   {:ok,
                    %{
                      version: "0.1.0-dev.3442",
                      remote_api_version: 1,
                      active_tasks: 2,
                      session_count: 3,
                      draining?: false,
                      uptime_seconds: 125
                    }}
                 end
               )

      assert [ok_row, old_row, off_row] = statuses
      assert ok_row.status == :connected
      assert ok_row.active_tasks == 2
      assert ok_row.uptime_seconds == 125
      assert old_row.status == :upgrade_required
      assert old_row.compatible? == false
      assert off_row.status == :disconnected
    end
  end

  describe "SSH command quoting" do
    test "Bootstrap.stop/2 and Bootstrap.logs/2 pass one shell-escaped sh -c remote command to ssh",
         %{tmp_dir: dir} do
      config_path = Path.join(dir, "servers.exs")
      cookie = String.duplicate("h", 32) |> String.to_atom()
      :ok = Config.upsert(config_path, %{name: "devbox", node: :"m@10.0.0.4", cookie: cookie})

      test_pid = self()

      cmd_fun = fn bin, args, opts ->
        send(test_pid, {:cmd_call, bin, args, opts})
        {"", 0}
      end

      assert :ok = Bootstrap.stop("devbox", config_path: config_path, cmd_fun: cmd_fun)

      assert_received {:cmd_call, "ssh", stop_args, [stderr_to_stdout: true]}
      assert ["--", "devbox", stop_cmd] = stop_args
      assert String.starts_with?(stop_cmd, "sh -c '")
      assert stop_cmd =~ "\n"
      assert stop_cmd =~ "systemctl --user stop minga-headless.service"

      assert :ok =
               Bootstrap.logs("devbox",
                 config_path: config_path,
                 follow?: true,
                 lines: 50,
                 cmd_fun: cmd_fun
               )

      assert_received {:cmd_call, "ssh", logs_args, stream_opts}
      assert Keyword.get(stream_opts, :stderr_to_stdout) == true
      assert ["--", "devbox", logs_cmd] = logs_args
      assert String.starts_with?(logs_cmd, "sh -c '")
      assert logs_cmd =~ "-n 50"
      assert logs_cmd =~ "journalctl --user -u minga-headless.service"
    end

    test "Bootstrap.setup/2 with local archive wraps sh -c remote command intact across local sh -c and stdin redirect",
         %{tmp_dir: dir} do
      config_path = Path.join(dir, "servers.exs")
      archive_path = Path.join(dir, "minga_linux_x86_64.tar.gz")
      bin_dir = Path.join(dir, "fake-bin")
      captured_argv = Path.join(dir, "ssh_argv.txt")
      captured_stdin = Path.join(dir, "ssh_stdin.bin")
      File.mkdir_p!(bin_dir)

      :ok =
        :erl_tar.create(
          String.to_charlist(archive_path),
          [{~c"minga/releases/start_erl.data", "16.0 0.1.0-dev.9999\n"}],
          [:compressed]
        )

      fake_ssh = Path.join(bin_dir, "ssh")

      File.write!(fake_ssh, """
      #!/bin/sh
      printf '%s\\0' "$@" > #{inspect(captured_argv)}
      cat > #{inspect(captured_stdin)}
      """)

      File.chmod!(fake_ssh, 0o755)

      probe_output =
        [
          "os=linux",
          "arch=x86_64",
          "libc=glibc",
          "private_ip=100.64.0.44",
          "home=/home/alice",
          "config_dir=/home/alice/.config",
          "data_dir=/home/alice/.local/share",
          "state_dir=/home/alice/.local/state"
        ]
        |> Enum.join("\n")

      handshake =
        JSON.encode!(%{
          node: "minga_server@100.64.0.44",
          cookie: String.duplicate("i", 32),
          version: "0.1.0-dev.9999",
          remote_api_version: 1
        })

      test_pid = self()

      cmd_fun = fn
        "ssh", args, _opts ->
          send(test_pid, {:probe_ssh, args})
          {probe_output, 0}

        "sh", ["-c", cmd] = args, opts ->
          send(test_pid, {:stream_sh, args})

          # Execute the generated `exec ssh ... < <archive>` against our fake `ssh` shim to prove
          # local `sh -c` delivers one intact `sh -c '...'` remote command and streams archive bytes.
          patched_env = [{"PATH", "#{bin_dir}:#{System.get_env("PATH")}"}]
          {_, 0} = System.cmd("sh", ["-c", cmd], Keyword.put(opts, :env, patched_env))
          {handshake, 0}
      end

      assert {:ok, %{version: "0.1.0-dev.9999", node: :"minga_server@100.64.0.44"}} =
               Bootstrap.setup("alice@100.64.0.44",
                 archive: archive_path,
                 config_path: config_path,
                 cmd_fun: cmd_fun,
                 set_cookie_fun: fn _n, _c -> true end,
                 connect_fun: fn _n -> true end,
                 monitor_fun: fn _n, _f -> true end
               )

      assert_received {:probe_ssh, ["-l", "alice", "--", "100.64.0.44", probe_cmd]}
      assert String.starts_with?(probe_cmd, "sh -c '")

      assert_received {:stream_sh, ["-c", stream_cmd]}
      assert stream_cmd =~ "exec ssh "
      assert stream_cmd =~ archive_path

      argv = captured_argv |> File.read!() |> String.split(<<0>>, trim: true)
      assert ["-l", "alice", "--", "100.64.0.44", remote_cmd] = argv
      assert String.starts_with?(remote_cmd, "sh -c '")
      assert remote_cmd =~ "set -eu"
      assert File.read!(captured_stdin) == File.read!(archive_path)
    end
  end
end
