defmodule Minga.Remote.CredentialTransferTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Minga.Distribution.Config
  alias Minga.Remote.CredentialPolicy
  alias Minga.Remote.CredentialPolicy.Candidate
  alias Minga.Remote.CredentialScript
  alias Minga.Remote.CredentialTransfer
  alias Minga.Remote.CredentialTransfer.Plan
  alias Minga.Remote.HostTrust
  alias Minga.Remote.Target
  alias MingaAgent.Credentials
  alias MingaAgent.InferenceRoute.SetupAction
  alias MingaAgent.InferenceRoute.Spec, as: InferenceRouteSpec
  alias MingaAgent.OAuth
  alias MingaAgent.RemoteAPI
  alias MingaAgent.Tools.SandboxPolicy

  @moduletag :tmp_dir

  @cookie String.duplicate("a", 32) |> String.to_atom()
  @key_b64 Base.encode64("ssh-ed25519-sample-public-key-bytes-for-test-1")
  @key_b64_alt Base.encode64("ssh-ed25519-sample-public-key-bytes-for-test-2")
  @secret_key "sk-ant-test-top-secret-value-9876543210"
  @other_local_key "sk-openai-local-only-should-never-copy-11111"
  @existing_remote_key "sk-ant-existing-remote-value-0000000000"
  @unrelated_remote_key "sk-openai-remote-unrelated-2222222222"

  defp setup_env(dir) do
    local_xdg = Path.join(dir, "local_xdg")
    remote_home = Path.join(dir, "remote_home")
    remote_xdg = Path.join(remote_home, ".config")
    servers_path = Path.join(dir, "servers.exs")
    known_hosts = Path.join(dir, "known_hosts")

    Enum.each([local_xdg, remote_home, remote_xdg], &File.mkdir_p!/1)

    :ok =
      Config.upsert(servers_path, %{
        name: "devbox",
        node: :"minga_server@100.64.0.12",
        cookie: @cookie
      })

    File.write!(known_hosts, "devbox ssh-ed25519 #{@key_b64}\n")
    :ok = Credentials.store("anthropic", @secret_key, config_dir: local_xdg)
    :ok = Credentials.store("openai", @other_local_key, config_dir: local_xdg)

    %{
      local_xdg: local_xdg,
      remote_home: remote_home,
      remote_xdg: remote_xdg,
      remote_creds_path: Path.join([remote_xdg, "minga", "credentials.json"]),
      servers_path: servers_path,
      known_hosts: known_hosts
    }
  end

  defp local_sh_ssh_fun(remote_home, remote_xdg, observer \\ nil) do
    fn ssh_args, script, stdin_payload ->
      if is_pid(observer), do: send(observer, {:ssh_call, ssh_args, script, stdin_payload})

      env = [
        {"HOME", remote_home},
        {"XDG_CONFIG_HOME", remote_xdg},
        {"XDG_DATA_HOME", Path.join(remote_home, ".local/share")}
      ]

      case stdin_payload do
        nil ->
          System.cmd("sh", ["-c", script], env: env, stderr_to_stdout: true)

        payload when is_binary(payload) ->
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

  defp transfer_opts(env, overrides \\ []) do
    expected_path = SandboxPolicy.canonical_path(env.remote_creds_path)

    [
      config_dir: env.local_xdg,
      config_path: env.servers_path,
      known_hosts_path: env.known_hosts,
      ssh_fun: local_sh_ssh_fun(env.remote_home, env.remote_xdg),
      daemon_status_fun: fn _node, "anthropic" -> :unconfigured end,
      daemon_reload_fun: fn _node, "anthropic" ->
        {:ok,
         %{
           provider: "anthropic",
           configured?: true,
           source: :file,
           stored_in_file?: true,
           env_overrides_file?: false,
           credentials_path: expected_path
         }}
      end
    ]
    |> Keyword.merge(overrides)
  end

  describe "HostTrust verification" do
    test "verifies known_hosts, enforces hardened SSH args, rejects untrusted/revoked/changed hosts, and handles ssh -G aliases",
         %{tmp_dir: dir} do
      env = setup_env(dir)
      {:ok, target} = Target.resolve("devbox", env.servers_path)

      assert {:ok, %HostTrust{} = trust} =
               HostTrust.verify_known_host(target, known_hosts_path: env.known_hosts)

      assert trust.key_type == "ssh-ed25519"
      assert String.starts_with?(trust.primary_fingerprint, "SHA256:")
      assert :ok = HostTrust.verify_unchanged(target, trust, known_hosts_path: env.known_hosts)

      args = HostTrust.strict_ssh_args(target, known_hosts_path: env.known_hosts)

      for expected <- [
            "-T",
            "RequestTTY=no",
            "BatchMode=yes",
            "StrictHostKeyChecking=yes",
            "ControlMaster=no",
            "ControlPath=none",
            "ClearAllForwardings=yes",
            "UpdateHostKeys=no",
            "VerifyHostKeyDNS=no",
            "GlobalKnownHostsFile=/dev/null",
            "KnownHostsCommand=none",
            "UserKnownHostsFile=#{env.known_hosts}"
          ] do
        assert expected in args
      end

      empty_kh = Path.join(dir, "empty_kh")
      File.write!(empty_kh, "")

      assert {:error, :host_untrusted} =
               HostTrust.verify_known_host(target, known_hosts_path: empty_kh)

      revoked_kh = Path.join(dir, "revoked_kh")
      File.write!(revoked_kh, "@revoked devbox ssh-ed25519 #{@key_b64}\n")

      assert {:error, :host_key_revoked} =
               HostTrust.verify_known_host(target, known_hosts_path: revoked_kh)

      assert HostTrust.classify_ssh_error(255, "REMOTE HOST IDENTIFICATION HAS CHANGED") ==
               :host_key_changed

      assert HostTrust.classify_ssh_error(255, "Host key verification failed.") == :host_untrusted

      assert HostTrust.classify_ssh_error(255, "Permission denied (publickey).") ==
               :ssh_auth_failed

      # End-to-end prepare -> confirm -> execute via `ssh -G` alias resolution + drift rejection.
      alias_kh = Path.join(dir, "alias_kh")
      File.write!(alias_kh, "[100.64.0.12]:2222 ssh-ed25519 #{@key_b64}\n")

      alias_cfg =
        start_supervised!(
          {Agent,
           fn ->
             "hostname 100.64.0.12\nport 2222\nhostkeyalias none\nuserknownhostsfile #{alias_kh}\n"
           end}
        )

      alias_opts =
        transfer_opts(env,
          cmd_fun: fn
            "ssh", ["-G" | _], _ -> {Agent.get(alias_cfg, & &1), 0}
            "ssh-keygen", a, o -> System.cmd("ssh-keygen", a, o)
          end
        )
        |> Keyword.delete(:known_hosts_path)

      assert {:ok, plan} = CredentialTransfer.prepare("devbox", "anthropic", alias_opts)
      assert plan.host_trust.host_lookup == "[100.64.0.12]:2222"
      assert plan.host_trust.ssh_config_resolved? == true
      assert {:ok, confirmed} = Plan.confirm(plan)
      assert {:ok, %{stored?: true}} = CredentialTransfer.execute(confirmed, alias_opts)

      File.write!(
        alias_kh,
        "[100.64.0.12]:2222 ssh-ed25519 #{@key_b64}\n[100.64.0.99]:2222 ssh-ed25519 #{@key_b64}\n"
      )

      Agent.update(alias_cfg, fn _ ->
        "hostname 100.64.0.99\nport 2222\nhostkeyalias none\nuserknownhostsfile #{alias_kh}\n"
      end)

      assert {:error, :host_identity_changed} = CredentialTransfer.execute(confirmed, alias_opts)
    end
  end

  describe "CredentialPolicy provider-by-provider rules" do
    test "allows stored API keys and blocks env-only, OAuth, gateways, and external tool routes",
         %{
           tmp_dir: dir
         } do
      env = setup_env(dir)
      oauth_path = Path.join(dir, "oauth.json")

      :ok =
        OAuth.write_oauth_file(
          %{
            access: "access-token-secret",
            refresh: "refresh-token-secret",
            expires: System.system_time(:millisecond) + 3_600_000,
            account_id: "acct_123"
          },
          oauth_path
        )

      antigravity = %InferenceRouteSpec{
        id: "antigravity",
        display_name: "Antigravity",
        source: {:extension, :minga_antigravity},
        module: __MODULE__,
        setup_action: %SetupAction{
          label: "Check Antigravity (agy)",
          description: "Run `agy` to sign in on this host"
        }
      }

      policy_opts = [
        config_dir: env.local_xdg,
        oauth_path: oauth_path,
        env: %{"GOOGLE_API_KEY" => "google-env-only-secret"},
        gateway_names: MapSet.new(["corp"]),
        routes: [antigravity]
      ]

      assert %Candidate{exportable?: true, source: :file} =
               CredentialPolicy.classify("anthropic", policy_opts)

      assert %Candidate{exportable?: false, unsupported_reason: :external_env_not_exportable} =
               CredentialPolicy.classify("google", policy_opts)

      assert %Candidate{
               exportable?: false,
               unsupported_reason: :rotating_refresh_token_unsupported
             } =
               oauth = CredentialPolicy.classify("openai_codex", policy_opts)

      assert oauth.manual_sign_in =~ "/login --manual"

      assert %Candidate{
               exportable?: false,
               unsupported_reason: :gateway_requires_remote_route_config
             } =
               CredentialPolicy.classify("GATEWAY:corp", policy_opts)

      assert %Candidate{exportable?: false, unsupported_reason: :route_owned_external_login} =
               route = CredentialPolicy.classify("antigravity", policy_opts)

      assert route.manual_sign_in =~ "agy"

      candidates = CredentialPolicy.local_candidates(policy_opts)
      assert Enum.map(candidates, & &1.provider) |> Enum.member?("antigravity")
      refute inspect(candidates) =~ @secret_key
      refute inspect(candidates) =~ "google-env-only-secret"
      refute inspect(candidates) =~ "refresh-token-secret"
    end
  end

  describe "Consent flow and wire/storage boundaries" do
    test "fresh server transfers only the selected key over SSH stdin without exposing secrets or changing local login",
         %{tmp_dir: dir} do
      env = setup_env(dir)

      opts =
        transfer_opts(env, ssh_fun: local_sh_ssh_fun(env.remote_home, env.remote_xdg, self()))

      assert {:ok,
              %Plan{action: :send, state: :pending_transfer, existing_in_file?: false} = plan} =
               CredentialTransfer.prepare("devbox", "anthropic", opts)

      summary = plan |> Plan.summary_lines() |> Enum.join("\n")
      assert summary =~ "devbox"
      assert summary =~ plan.host_trust.primary_fingerprint
      assert summary =~ "No existing credential"
      refute summary =~ @secret_key
      refute inspect(plan) =~ @secret_key

      assert {:error, :confirmation_required} = CredentialTransfer.execute(plan, opts)
      refute File.exists?(env.remote_creds_path)

      assert {:ok, %Plan{state: :confirmed} = confirmed} = Plan.confirm(plan)

      log =
        capture_log(fn ->
          assert {:ok, result} = CredentialTransfer.execute(confirmed, opts)
          assert result.stored? == true
          assert result.replaced? == false
          assert result.daemon_usable? == true
          assert result.daemon_verification == :usable
          assert result.local_unchanged? == true
          refute inspect(result) =~ @secret_key
          refute CredentialTransfer.format_result(result) =~ @secret_key
        end)

      refute log =~ @secret_key

      assert_receive {:ssh_call, preflight_args, preflight_script, nil}
      assert "StrictHostKeyChecking=yes" in preflight_args
      refute preflight_script =~ @secret_key

      assert_receive {:ssh_call, install_args, install_script, stdin_payload}
      refute Enum.any?(install_args, &String.contains?(&1, @secret_key))
      refute install_script =~ @secret_key
      assert stdin_payload == JSON.encode!(%{provider: "anthropic", key: @secret_key}) <> "\n"

      assert {:ok, dir_stat} = File.stat(Path.dirname(env.remote_creds_path))
      assert Bitwise.band(dir_stat.mode, 0o777) == 0o700
      assert {:ok, file_stat} = File.stat(env.remote_creds_path)
      assert Bitwise.band(file_stat.mode, 0o777) == 0o600

      assert env.remote_creds_path |> File.read!() |> JSON.decode!() == %{
               "anthropic" => @secret_key
             }

      assert {:ok, @secret_key, :file} =
               Credentials.resolve("anthropic", config_dir: env.local_xdg, env: %{})

      assert {:ok, @other_local_key, :file} =
               Credentials.resolve("openai", config_dir: env.local_xdg, env: %{})
    end

    test "existing credential requires separate replacement confirmation, cancellation preserves both ends, and TOCTOU blocks silent overwrite",
         %{tmp_dir: dir} do
      env = setup_env(dir)
      File.mkdir_p!(Path.dirname(env.remote_creds_path))

      initial = %{"anthropic" => @existing_remote_key, "openai" => @unrelated_remote_key}
      File.write!(env.remote_creds_path, JSON.encode!(initial))

      opts = transfer_opts(env, daemon_status_fun: fn _node, "anthropic" -> :configured_file end)

      assert {:ok,
              %Plan{existing_in_file?: true, requires_replacement_confirmation?: true} = plan} =
               CredentialTransfer.prepare("devbox", "anthropic", opts)

      assert {:ok, %Plan{state: :pending_replacement} = pending_replace} = Plan.confirm(plan)

      assert {:error, :replacement_confirmation_required} =
               CredentialTransfer.execute(pending_replace, opts)

      assert env.remote_creds_path |> File.read!() |> JSON.decode!() == initial

      assert {:error, :transfer_cancelled} =
               CredentialTransfer.execute(Plan.cancel(pending_replace), opts)

      assert env.remote_creds_path |> File.read!() |> JSON.decode!() == initial

      assert {:ok, %Plan{state: :confirmed} = confirmed} =
               Plan.confirm_replacement(pending_replace)

      assert {:ok, %{stored?: true, replaced?: true, daemon_usable?: true}} =
               CredentialTransfer.execute(confirmed, opts)

      assert env.remote_creds_path |> File.read!() |> JSON.decode!() == %{
               "anthropic" => @secret_key,
               "openai" => @unrelated_remote_key
             }

      # TOCTOU: fresh plan refuses overwrite if a key appears concurrently on the destination.
      File.rm!(env.remote_creds_path)
      assert {:ok, fresh_plan} = CredentialTransfer.prepare("devbox", "anthropic", opts)
      assert {:ok, fresh_confirmed} = Plan.confirm(fresh_plan)
      File.write!(env.remote_creds_path, JSON.encode!(%{"anthropic" => @existing_remote_key}))

      assert {:error, :replacement_confirmation_required} =
               CredentialTransfer.execute(fresh_confirmed, opts)

      assert env.remote_creds_path |> File.read!() |> JSON.decode!() == %{
               "anthropic" => @existing_remote_key
             }
    end

    test "untrusted, changed, unsupported, corrupt, missing-writer, and failed transfers preserve credentials without leaking secrets",
         %{tmp_dir: dir} do
      env = setup_env(dir)

      ssh_spy = fn _, _, _ ->
        send(self(), :ssh_called)
        {"", 0}
      end

      # Untrusted host stops before SSH.
      empty_kh = Path.join(dir, "empty_kh")
      File.write!(empty_kh, "")

      assert {:error, :host_untrusted} =
               CredentialTransfer.prepare(
                 "devbox",
                 "anthropic",
                 transfer_opts(env, known_hosts_path: empty_kh, ssh_fun: ssh_spy)
               )

      refute_received :ssh_called

      # Unsupported OAuth stops before SSH with manual sign-in guidance.
      assert {:error,
              {:unsupported_credential,
               %Candidate{unsupported_reason: :rotating_refresh_token_unsupported}}} =
               CredentialTransfer.prepare(
                 "devbox",
                 "openai_codex",
                 transfer_opts(env, ssh_fun: ssh_spy)
               )

      refute_received :ssh_called

      # Corrupt remote credentials.json and dangling symlink fail at preflight with :invalid_remote_credentials_file.
      File.mkdir_p!(Path.dirname(env.remote_creds_path))
      File.write!(env.remote_creds_path, "{corrupt json")

      assert {:error, :invalid_remote_credentials_file} =
               CredentialTransfer.prepare("devbox", "anthropic", transfer_opts(env))

      assert {:error, :invalid_remote_credentials_file} =
               CredentialTransfer.prepare_removal("devbox", "anthropic", transfer_opts(env))

      File.rm!(env.remote_creds_path)
      File.ln_s!(Path.join(dir, "dangling.json"), env.remote_creds_path)

      assert {:error, :invalid_remote_credentials_file} =
               CredentialTransfer.prepare("devbox", "anthropic", transfer_opts(env))

      File.rm!(env.remote_creds_path)

      # Missing python3 fails at preflight with :remote_writer_unavailable.
      minimal_bin = Path.join(dir, "minimal_bin")
      File.mkdir_p!(minimal_bin)

      for tool <- ["id", "hostname", "uname", "tr"] do
        if exe = System.find_executable(tool), do: File.ln_s!(exe, Path.join(minimal_bin, tool))
      end

      no_py_ssh = fn _args, script, _stdin ->
        System.cmd("sh", ["-c", script],
          env: [
            {"PATH", minimal_bin},
            {"HOME", env.remote_home},
            {"XDG_CONFIG_HOME", env.remote_xdg}
          ],
          stderr_to_stdout: true
        )
      end

      assert {:error, :remote_writer_unavailable} =
               CredentialTransfer.prepare(
                 "devbox",
                 "anthropic",
                 transfer_opts(env, ssh_fun: no_py_ssh)
               )

      # Host key change between prepare and execute aborts without SSH.
      opts = transfer_opts(env)
      assert {:ok, plan} = CredentialTransfer.prepare("devbox", "anthropic", opts)
      assert {:ok, confirmed} = Plan.confirm(plan)

      File.write!(env.known_hosts, "devbox ssh-ed25519 #{@key_b64_alt}\n")
      assert {:error, :host_identity_changed} = CredentialTransfer.execute(confirmed, opts)
      refute File.exists?(env.remote_creds_path)

      # Restore known_hosts and verify secret-carrying SSH failure redacts raw echoed output.
      File.write!(env.known_hosts, "devbox ssh-ed25519 #{@key_b64}\n")

      echo_fail = fn _args, _script, stdin -> {"echoed: #{stdin}", 255} end

      assert {:error, {:ssh_command_failed, 255, :redacted} = err} =
               CredentialTransfer.execute(confirmed, transfer_opts(env, ssh_fun: echo_fail))

      refute inspect(err) =~ @secret_key
      refute CredentialTransfer.format_error(err) =~ @secret_key

      assert {:error, :invalid_provider} =
               CredentialScript.preflight_script("anthropic; rm -rf /")
    end

    test "disconnected-server execute connects with per-server cookie to reload daemon, and removal preserves unrelated & local keys with revocation guidance",
         %{tmp_dir: dir} do
      env = setup_env(dir)
      test_pid = self()
      expected_path = SandboxPolicy.canonical_path(env.remote_creds_path)

      connect_opts =
        [
          config_dir: env.local_xdg,
          config_path: env.servers_path,
          known_hosts_path: env.known_hosts,
          ssh_fun: local_sh_ssh_fun(env.remote_home, env.remote_xdg),
          set_cookie_fun: fn n, c ->
            send(test_pid, {:set_cookie, n, c})
            true
          end,
          connect_fun: fn n ->
            send(test_pid, {:node_connect, n})
            true
          end,
          erpc_fun: fn
            n, MingaAgent.RemoteAPI, :credential_status, ["anthropic"], _ ->
              send(test_pid, {:erpc_status, n})

              %{
                configured?: false,
                source: nil,
                stored_in_file?: false,
                env_overrides_file?: false,
                credentials_path: expected_path
              }

            n, MingaAgent.RemoteAPI, :reload_credentials, ["anthropic"], _ ->
              send(test_pid, {:erpc_reload, n})

              {:ok,
               %{
                 provider: "anthropic",
                 configured?: true,
                 source: :file,
                 stored_in_file?: true,
                 env_overrides_file?: false,
                 credentials_path: expected_path
               }}
          end
        ]

      assert {:ok, plan} = CredentialTransfer.prepare("devbox", "anthropic", connect_opts)
      assert_receive {:set_cookie, :"minga_server@100.64.0.12", @cookie}
      assert_receive {:node_connect, :"minga_server@100.64.0.12"}
      assert_receive {:erpc_status, :"minga_server@100.64.0.12"}

      assert {:ok, confirmed} = Plan.confirm(plan)

      assert {:ok, %{daemon_usable?: true}} =
               CredentialTransfer.execute(
                 confirmed,
                 Keyword.delete(connect_opts, :known_hosts_path)
               )

      assert_receive {:erpc_reload, :"minga_server@100.64.0.12"}

      # Seed an unrelated remote key, then remove only anthropic.
      File.write!(
        env.remote_creds_path,
        JSON.encode!(%{"anthropic" => @secret_key, "openai" => @unrelated_remote_key})
      )

      remove_opts =
        transfer_opts(env,
          daemon_reload_fun: fn _node, "anthropic" ->
            {:ok,
             %{
               provider: "anthropic",
               configured?: false,
               source: nil,
               stored_in_file?: false,
               env_overrides_file?: false,
               credentials_path: expected_path
             }}
          end
        )

      assert {:ok, %Plan{action: :remove, existing_in_file?: true} = rm_plan} =
               CredentialTransfer.prepare_removal("devbox", "anthropic", remove_opts)

      assert {:error, :confirmation_required} = CredentialTransfer.execute(rm_plan, remove_opts)
      assert {:ok, rm_confirmed} = Plan.confirm(rm_plan)
      assert {:ok, rm_res} = CredentialTransfer.execute(rm_confirmed, remove_opts)

      assert rm_res.removed? == true
      assert rm_res.daemon_verification == :cleared
      assert rm_res.provider_revocation_required? == true
      assert CredentialTransfer.format_result(rm_res) =~ "console.anthropic.com"

      assert env.remote_creds_path |> File.read!() |> JSON.decode!() == %{
               "openai" => @unrelated_remote_key
             }

      assert {:ok, @secret_key, :file} =
               Credentials.resolve("anthropic", config_dir: env.local_xdg, env: %{})
    end

    test "reports daemon verification as unverified when the daemon reads a different config directory or cannot confirm its path",
         %{tmp_dir: dir} do
      env = setup_env(dir)
      daemon_xdg = Path.join(dir, "daemon_service_xdg")
      File.mkdir_p!(daemon_xdg)
      :ok = Credentials.store("anthropic", @existing_remote_key, config_dir: daemon_xdg)
      daemon_opts = [config_dir: daemon_xdg, env: %{}, oauth_identity_probe: fn -> nil end]

      mismatch_opts =
        transfer_opts(env,
          daemon_reload_fun: fn _node, provider ->
            RemoteAPI.reload_credentials(provider, daemon_opts)
          end
        )

      assert {:ok, plan} = CredentialTransfer.prepare("devbox", "anthropic", mismatch_opts)
      assert {:ok, confirmed} = Plan.confirm(plan)
      assert {:ok, result} = CredentialTransfer.execute(confirmed, mismatch_opts)

      assert result.stored? == true
      assert result.daemon_usable? == false
      assert result.daemon_verification == :daemon_unverified
      msg = CredentialTransfer.format_result(result)
      assert msg =~ "Stored in remote credentials.json on devbox."
      assert msg =~ "Could not confirm that the running daemon reads that file"
      refute msg =~ "active on the running daemon"

      assert {:ok, @existing_remote_key, :file} =
               Credentials.resolve("anthropic", config_dir: daemon_xdg, env: %{})

      # Removal preflight detects daemon path mismatch even when SSH credentials.json has no key.
      File.rm!(env.remote_creds_path)

      mismatch_rm_preflight_opts =
        transfer_opts(env,
          set_cookie_fun: fn _n, _c -> true end,
          connect_fun: fn _n -> true end,
          erpc_fun: fn _n, MingaAgent.RemoteAPI, :credential_status, ["anthropic"], _ ->
            RemoteAPI.credential_status("anthropic", daemon_opts)
          end
        )
        |> Keyword.delete(:daemon_status_fun)

      assert {:ok,
              %Plan{action: :remove, existing_in_file?: false, daemon_status: :path_mismatch}} =
               CredentialTransfer.prepare_removal(
                 "devbox",
                 "anthropic",
                 mismatch_rm_preflight_opts
               )

      # Unverified removal reports only the file change and revocation guidance, never daemon access end.
      File.write!(env.remote_creds_path, JSON.encode!(%{"anthropic" => @secret_key}))

      missing_path_opts =
        transfer_opts(env,
          daemon_reload_fun: fn _node, "anthropic" ->
            {:ok, %{provider: "anthropic", configured?: true, source: :file}}
          end
        )

      assert {:ok, rm_plan} =
               CredentialTransfer.prepare_removal("devbox", "anthropic", missing_path_opts)

      assert {:ok, rm_confirmed} = Plan.confirm(rm_plan)
      assert {:ok, rm_result} = CredentialTransfer.execute(rm_confirmed, missing_path_opts)
      assert rm_result.removed? == true
      assert rm_result.daemon_verification == :daemon_unverified
      assert rm_result.daemon_still_configured_via_env? == false

      rm_msg = CredentialTransfer.format_result(rm_result)
      assert rm_msg =~ "Removed stored Anthropic credential from credentials.json on devbox"
      assert rm_msg =~ "could not confirm the running daemon reads that file"
      assert rm_msg =~ "console.anthropic.com"
      refute rm_msg =~ "stops the daemon from reading"
      refute rm_msg =~ "daemon no longer reads"
    end
  end
end
