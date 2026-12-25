defmodule MingaAgent.CredentialsTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Credentials
  alias MingaAgent.ModelSelection.Credential.OAuth

  @test_dir "test/tmp/credentials_test"

  @nil_env %{
    "ANTHROPIC_API_KEY" => nil,
    "OPENAI_API_KEY" => nil,
    "GOOGLE_API_KEY" => nil,
    "OPENROUTER_API_KEY" => nil,
    "GROQ_API_KEY" => nil,
    "MISTRAL_API_KEY" => nil,
    "DEEPSEEK_API_KEY" => nil
  }

  setup do
    dir = Path.join(@test_dir, "#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    parent_dir = Path.join(dir, "config")
    File.mkdir_p!(Path.join(parent_dir, "minga"))

    on_exit(fn ->
      File.rm_rf!(dir)
    end)

    opts = [config_dir: parent_dir, env: @nil_env]

    %{
      dir: dir,
      config_dir: parent_dir,
      creds_path: Path.join([parent_dir, "minga", "credentials.json"]),
      opts: opts
    }
  end

  describe "store/3 and resolve/2" do
    test "stores and resolves a key from file", %{creds_path: creds_path, opts: opts} do
      assert :ok = Credentials.store("anthropic", "sk-ant-test-123", opts)
      assert {:ok, "sk-ant-test-123", :file} = Credentials.resolve("anthropic", opts)

      {:ok, stat} = File.stat(creds_path)
      assert stat.access == :read_write
    end

    test "env var takes precedence over file", %{opts: opts} do
      env_opts = Keyword.put(opts, :env, Map.put(@nil_env, "ANTHROPIC_API_KEY", "env-key-123"))

      :ok = Credentials.store("anthropic", "file-key-456", opts)
      assert {:ok, "env-key-123", :env} = Credentials.resolve("anthropic", env_opts)
    end

    test "returns :error when no key is configured", %{opts: opts} do
      assert :error = Credentials.resolve("anthropic", opts)
    end

    test "stores keys for multiple providers", %{opts: opts} do
      :ok = Credentials.store("anthropic", "ant-key", opts)
      :ok = Credentials.store("openai", "oai-key", opts)

      assert {:ok, "ant-key", :file} = Credentials.resolve("anthropic", opts)
      assert {:ok, "oai-key", :file} = Credentials.resolve("openai", opts)
    end

    test "overwrites existing key on re-store", %{opts: opts} do
      :ok = Credentials.store("anthropic", "old-key", opts)
      :ok = Credentials.store("anthropic", "new-key", opts)

      assert {:ok, "new-key", :file} = Credentials.resolve("anthropic", opts)
    end

    test "store and revoke preserve unreadable credential data without exposing it", %{
      creds_path: path,
      opts: opts
    } do
      for prior <- ["[]", ~s({"openai":"synthetic-prior-private-key")] do
        File.write!(path, prior)

        assert {:error, :invalid_credentials_file} =
                 Credentials.store("openai", "synthetic-replacement", opts)

        assert {:error, :invalid_credentials_file} = Credentials.revoke("openai", opts)
        assert File.read!(path) == prior
      end
    end
  end

  describe "revoke/2" do
    test "removes a stored key", %{opts: opts} do
      :ok = Credentials.store("anthropic", "sk-ant-test", opts)
      assert {:ok, _, :file} = Credentials.resolve("anthropic", opts)

      :ok = Credentials.revoke("anthropic", opts)
      assert :error = Credentials.resolve("anthropic", opts)
    end

    test "revoke is a no-op when no file exists", %{opts: opts} do
      assert :ok = Credentials.revoke("anthropic", opts)
    end

    test "revoke preserves other providers", %{opts: opts} do
      :ok = Credentials.store("anthropic", "ant-key", opts)
      :ok = Credentials.store("openai", "oai-key", opts)

      :ok = Credentials.revoke("anthropic", opts)
      assert :error = Credentials.resolve("anthropic", opts)
      assert {:ok, "oai-key", :file} = Credentials.resolve("openai", opts)
    end
  end

  describe "status/1" do
    test "reports unconfigured when nothing is set", %{opts: opts} do
      statuses = Credentials.status(opts)
      assert Enum.count(statuses) == 8
    end

    test "reports configured with correct source", %{opts: opts} do
      :ok = Credentials.store("anthropic", "ant-key", opts)

      env_opts = Keyword.put(opts, :env, Map.put(@nil_env, "OPENAI_API_KEY", "oai-env-key"))

      statuses = Credentials.status(env_opts)
      ant = Enum.find(statuses, &(&1.provider == "anthropic"))
      oai = Enum.find(statuses, &(&1.provider == "openai"))
      ggl = Enum.find(statuses, &(&1.provider == "google"))

      assert ant.configured == true
      assert ant.source == :file
      assert oai.configured == true
      assert oai.source == :env
      assert ggl.configured == false
    end

    test "acquires the credential file once and retains environment precedence", %{opts: opts} do
      test_pid = self()

      opts =
        opts
        |> Keyword.put(:env, Map.put(@nil_env, "ANTHROPIC_API_KEY", "env-secret"))
        |> Keyword.put(:credentials_reader, fn _path ->
          send(test_pid, :credentials_file_read)
          {:ok, %{"anthropic" => "stored-secret", "openai" => "stored-openai-secret"}}
        end)

      snapshot = Credentials.snapshot(opts)
      statuses = Credentials.status(snapshot)

      assert_received :credentials_file_read
      refute_received :credentials_file_read
      assert Enum.find(statuses, &(&1.provider == "anthropic")).source == :env
      assert Enum.find(statuses, &(&1.provider == "openai")).source == :file
      refute inspect(statuses) =~ "env-secret"
      refute inspect(statuses) =~ "stored-secret"
    end

    test "malformed storage remains unconfigured and OAuth remains independently configured", %{
      opts: opts,
      dir: dir
    } do
      oauth_path = Path.join(dir, "oauth.json")

      File.write!(
        oauth_path,
        JSON.encode!(%{"openai-codex" => %{"accountId" => "account-exact"}})
      )

      malformed_opts =
        opts
        |> Keyword.put(:credentials_reader, fn _path -> {:error, :malformed_json} end)
        |> Keyword.put(:oauth_path, oauth_path)

      snapshot = Credentials.snapshot(malformed_opts)
      statuses = Credentials.status(snapshot)

      assert Credentials.any_configured?(snapshot)
      assert Enum.find(statuses, &(&1.provider == "openai_codex")).configured
      refute Enum.find(statuses, &(&1.provider == "anthropic")).configured
    end
  end

  describe "any_configured?/0" do
    test "returns false when nothing is configured", %{opts: opts} do
      refute Credentials.any_configured?(opts)
    end

    test "returns true when at least one key exists", %{opts: opts} do
      :ok = Credentials.store("anthropic", "some-key", opts)
      assert Credentials.any_configured?(opts)
    end
  end

  describe "env_var_for/1" do
    test "returns correct env var names" do
      assert "ANTHROPIC_API_KEY" = Credentials.env_var_for("anthropic")
      assert "OPENAI_API_KEY" = Credentials.env_var_for("openai")
      assert "GOOGLE_API_KEY" = Credentials.env_var_for("google")
    end

    test "returns nil for unknown provider" do
      assert nil == Credentials.env_var_for("unknown")
    end
  end

  describe "request_options/2 OAuth pinning" do
    test "uses the request-local token only for the pinned account and path", %{dir: dir} do
      path = Path.join(dir, "oauth.json")

      credential = OAuth.new("account-a", path)

      resolver = fn :openai_codex, oauth_file: requested_path ->
        {:ok,
         %{
           provider_key: "openai-codex",
           account_id: "account-a",
           oauth_file: requested_path,
           token: "request-token"
         }}
      end

      assert {:ok, options} =
               Credentials.request_options(credential, oauth_resolver: resolver)

      assert options[:auth_mode] == :oauth
      assert options[:access_token] == "request-token"
      assert options[:chatgpt_account_id] == "account-a"
    end

    test "rejects a token resolved for a different account", %{dir: dir} do
      credential = OAuth.new("account-a", Path.join(dir, "oauth.json"))

      resolver = fn :openai_codex, oauth_file: requested_path ->
        {:ok,
         %{
           provider_key: "openai-codex",
           account_id: "account-b",
           oauth_file: requested_path,
           token: "other-token"
         }}
      end

      assert {:error, {:credential_unavailable, "openai-codex:account-a"}} =
               Credentials.request_options(credential, oauth_resolver: resolver)
    end
  end

  describe "OS lifetime-bound file lock serialization" do
    test "claim_new_gateway recovers from stale .lock file and killed holder while preserving unrelated credentials",
         %{dir: dir} do
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      path = Path.join(minga_dir, "credentials.json")
      File.write!(path, JSON.encode!(%{"anthropic" => "sk-ant-existing"}))
      # A pre-existing .lock file on disk never blocks future writers under flock(LOCK_EX).
      File.write!(path <> ".lock", "stale-from-crashed-vm")

      parent = self()

      {killed_holder, monitor} =
        spawn_monitor(fn ->
          Minga.FileLock.with_lock(path, fn ->
            send(parent, :lock_held)

            receive do
              :never -> :ok
            end
          end)
        end)

      assert_receive :lock_held
      Process.exit(killed_holder, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^killed_holder, :killed}

      {:ok, gateway} =
        MingaAgent.ModelGateway.new("acme", base_url: "https://gw.example.com/v1")

      task =
        Task.async(fn ->
          Minga.FileLock.with_lock(path, fn ->
            send(parent, :external_holding)

            receive do
              :release_external ->
                updated = %{"anthropic" => "sk-ant-existing", "openai" => "sk-openai-other"}
                File.write!(path, JSON.encode!(updated))
            end
          end)
        end)

      assert_receive :external_holding

      claim_task =
        Task.async(fn ->
          Credentials.claim_new_gateway(gateway, "gw-token-1", ["m1"], config_dir: dir)
        end)

      send(task.pid, :release_external)
      assert :ok = Task.await(task)

      assert {:ok, conn_id} = Task.await(claim_task)
      decoded = path |> File.read!() |> JSON.decode!()
      assert decoded["anthropic"] == "sk-ant-existing"
      assert decoded["openai"] == "sk-openai-other"

      assert get_in(decoded, ["routes", "gateway-acme", "env", "MINGA_GATEWAY_TOKEN"]) ==
               "gw-token-1"

      # Rollback also honors the lock and removes only the matching gateway entry.
      assert :ok = Credentials.rollback_new_gateway(gateway, conn_id, config_dir: dir)
      after_rollback = path |> File.read!() |> JSON.decode!()
      assert after_rollback["anthropic"] == "sk-ant-existing"
      assert after_rollback["openai"] == "sk-openai-other"
      refute Map.has_key?(after_rollback, "routes")
    end

    test "stages credential files privately inside 0o755 parent with no leftover stage dirs", %{
      dir: dir
    } do
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      File.chmod!(minga_dir, 0o755)
      path = Path.join(minga_dir, "credentials.json")

      assert :ok = Credentials.store("anthropic", "sk-secret", config_dir: dir, env: @nil_env)
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
      entries = File.ls!(minga_dir)
      refute Enum.any?(entries, &String.contains?(&1, "minga-stage"))
    end

    test "rejects write when parent symlink swaps while waiting for the directory lock", %{
      dir: dir
    } do
      dir_a = Path.join(dir, "dir_a")
      dir_b = Path.join(dir, "dir_b")
      File.mkdir_p!(dir_a)
      File.mkdir_p!(dir_b)
      target_a = Path.join(dir_a, "credentials.json")
      target_b = Path.join(dir_b, "credentials.json")
      File.write!(target_a, JSON.encode!(%{"anthropic" => "from-a"}))
      File.write!(target_b, JSON.encode!(%{"anthropic" => "from-b"}))

      cfg_dir = Path.join(dir, "cfg")
      File.mkdir_p!(cfg_dir)
      link = Path.join(cfg_dir, "minga")
      File.ln_s!(Path.expand(dir_a), link)

      parent = self()

      holder =
        Task.async(fn ->
          Minga.FileLock.with_lock(target_a, fn ->
            send(parent, :holding_a)

            receive do
              :release_a -> :ok
            end
          end)
        end)

      assert_receive :holding_a

      writer =
        Task.async(fn ->
          Credentials.store("openai", "new-key", config_dir: cfg_dir, env: @nil_env)
        end)

      # Wait until writer has pinned dir_a and entered FileLock, then swap link -> dir_b.
      wait_until_blocked_on_lock(writer.pid, 200)
      File.rm!(link)
      File.ln_s!(Path.expand(dir_b), link)
      send(holder.pid, :release_a)
      assert :ok = Task.await(holder)

      assert {:error, :write_target_changed} = Task.await(writer)
      assert JSON.decode!(File.read!(target_b)) == %{"anthropic" => "from-b"}
    end
  end

  defp wait_until_blocked_on_lock(_pid, 0), do: :ok

  defp wait_until_blocked_on_lock(pid, attempts) do
    if blocked_on_file_lock?(pid) do
      :ok
    else
      receive do
      after
        5 -> wait_until_blocked_on_lock(pid, attempts - 1)
      end
    end
  end

  defp blocked_on_file_lock?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} ->
        Enum.any?(stack, fn {mod, _fun, _arity, _loc} -> mod == Minga.FileLock end)

      nil ->
        true
    end
  end
end
