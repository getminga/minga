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
    test "stages release, drains running daemon, and restarts service", %{tmp_dir: dir} do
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

      test_pid = self()

      ssh_fun = fn _args, script, _stdin ->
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

          script =~ "systemctl --user restart minga-headless.service" ->
            send(test_pid, :restarted_service)
            {"", 0}

          true ->
            send(test_pid, :staged_release)

            {~s({"node":"minga_server@100.64.0.12","cookie":"#{cookie}","version":"0.1.0-dev.3450","remote_api_version":1}\n),
             0}
        end
      end

      assert {:ok, %{drained?: true, version: "0.1.0-dev.3450"}} =
               Bootstrap.upgrade("devbox",
                 config_path: config_path,
                 now?: true,
                 http_get: fn _url -> {:ok, release_json} end,
                 ssh_fun: ssh_fun,
                 set_cookie_fun: fn _n, _c -> true end,
                 connect_fun: fn _n -> true end,
                 monitor_fun: fn _n, _f -> true end,
                 drain_fun: fn ^node, opts ->
                   send(test_pid, {:drained, opts})
                   {:ok, %{draining?: true, mode: :now}}
                 end,
                 skip_nodedown_wait: true
               )

      assert_received :staged_release
      assert_received {:drained, [now?: true]}
      assert_received :restarted_service
    end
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
end
