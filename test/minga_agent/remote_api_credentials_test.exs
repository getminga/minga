defmodule MingaAgent.RemoteAPICredentialsTest do
  # Uses global SessionManager via RemoteAPI.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Minga.Distribution.Config
  alias Minga.Remote.CredentialTransfer
  alias Minga.Remote.CredentialTransfer.Plan
  alias MingaAgent.Credentials
  alias MingaAgent.RemoteAPI
  alias MingaAgent.Session
  alias MingaAgent.SessionManager

  @moduletag :tmp_dir

  @cookie String.duplicate("b", 32) |> String.to_atom()
  @host_key_b64 Base.encode64("ssh-ed25519-live-daemon-host-key-bytes")
  @secret_key "sk-ant-live-daemon-secret-4242424242"

  test "authorized transfer makes fresh headless daemon sessions usable via RemoteAPI.reload_credentials without exposing secrets",
       %{tmp_dir: dir} do
    local_xdg = Path.join(dir, "local_xdg")
    remote_home = Path.join(dir, "remote_home")
    remote_xdg = Path.join(remote_home, ".config")
    servers_path = Path.join(dir, "servers.exs")
    known_hosts = Path.join(dir, "known_hosts")

    Enum.each([local_xdg, remote_xdg], &File.mkdir_p!/1)
    :ok = Config.upsert(servers_path, %{name: "devbox", node: node(), cookie: @cookie})
    File.write!(known_hosts, "devbox ssh-ed25519 #{@host_key_b64}\n")
    :ok = Credentials.store("anthropic", @secret_key, config_dir: local_xdg)

    remote_cred_opts = [config_dir: remote_xdg, env: %{}, oauth_identity_probe: fn -> nil end]

    anthropic_models =
      Enum.filter(LLMDB.models(), fn m ->
        m.provider == :anthropic and
          m.id in ["claude-sonnet-4-20250514", "claude-opus-4-20250514"]
      end)

    start_native = fn id, model ->
      RemoteAPI.start_session(
        session_id: id,
        session_store_dir: Path.join(dir, "sessions"),
        provider: MingaAgent.Providers.Native,
        provider_opts: [
          model: model,
          skip_api_key_env: true,
          model_resolver_opts: [models: anthropic_models],
          credential_opts: remote_cred_opts,
          tool_allowlist: []
        ],
        credentials_configured_fn: fn -> Credentials.any_configured?(remote_cred_opts) end,
        credentials_snapshot_fn: fn -> Credentials.snapshot(remote_cred_opts) end
      )
    end

    unconfigured_id = "headless-cred-unconfigured-#{System.unique_integer([:positive])}"
    targeted_id = "headless-cred-targeted-#{System.unique_integer([:positive])}"

    assert {:ok, unconfigured} =
             start_native.(unconfigured_id, MingaAgent.Config.unconfigured_model())

    assert {:ok, targeted} = start_native.(targeted_id, "anthropic:claude-sonnet-4-20250514")

    on_exit(fn ->
      SessionManager.stop_session(unconfigured_id)
      SessionManager.stop_session(targeted_id)
    end)

    assert %{configured?: false, stored_in_file?: false} =
             RemoteAPI.credential_status("anthropic", remote_cred_opts)

    assert {:error, :credentials_not_configured} = Session.send_prompt(unconfigured.pid, "hello")
    assert Session.editor_snapshot(targeted.pid).credential_readiness == :unconfigured
    assert Session.get_provider(targeted.pid) == nil

    ssh_fun = fn _args, script, stdin ->
      env = [
        {"HOME", remote_home},
        {"XDG_CONFIG_HOME", remote_xdg},
        {"XDG_DATA_HOME", Path.join(remote_home, ".local/share")}
      ]

      case stdin do
        nil ->
          System.cmd("sh", ["-c", script], env: env, stderr_to_stdout: true)

        payload ->
          port =
            Port.open({:spawn_executable, System.find_executable("sh")}, [
              :binary,
              :exit_status,
              :stderr_to_stdout,
              {:args, ["-c", script]},
              {:env,
               Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)}
            ])

          Port.command(port, payload)
          collect_port(port, [])
      end
    end

    opts = [
      config_dir: local_xdg,
      config_path: servers_path,
      known_hosts_path: known_hosts,
      ssh_fun: ssh_fun,
      daemon_status_fun: fn _node, p ->
        if RemoteAPI.credential_status(p, remote_cred_opts).configured?,
          do: :configured_file,
          else: :unconfigured
      end,
      daemon_reload_fun: fn _node, p -> RemoteAPI.reload_credentials(p, remote_cred_opts) end
    ]

    log =
      capture_log(fn ->
        assert {:ok, plan} = CredentialTransfer.prepare("devbox", "anthropic", opts)
        assert {:ok, confirmed} = Plan.confirm(plan)

        assert {:ok, %{stored?: true, daemon_usable?: true, local_unchanged?: true}} =
                 CredentialTransfer.execute(confirmed, opts)
      end)

    refute log =~ @secret_key

    after_status = RemoteAPI.credential_status("anthropic", remote_cred_opts)

    assert %{configured?: true, source: :file, stored_in_file?: true, env_overrides_file?: false} =
             after_status

    refute inspect(after_status) =~ @secret_key

    assert Session.editor_snapshot(targeted.pid).credential_readiness == :configured
    assert is_pid(Session.get_provider(targeted.pid))
    assert :ok = Session.set_model(unconfigured.pid, "anthropic:claude-sonnet-4-20250514")

    assert {:ok, selected} =
             MingaAgent.Providers.Native.get_state(Session.get_provider(unconfigured.pid))

    assert selected.model_selection.credential.source == :file

    assert {:ok, @secret_key, :file} =
             Credentials.resolve("anthropic", config_dir: local_xdg, env: %{})
  end

  defp collect_port(port, acc) do
    receive do
      {^port, {:data, chunk}} -> collect_port(port, [chunk | acc])
      {^port, {:exit_status, code}} -> {acc |> Enum.reverse() |> IO.iodata_to_binary(), code}
    after
      10_000 ->
        Port.close(port)
        {"timeout", 124}
    end
  end
end
