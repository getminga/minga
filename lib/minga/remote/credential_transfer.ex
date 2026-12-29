defmodule Minga.Remote.CredentialTransfer do
  @moduledoc """
  Explicit, user-authorized transfer and removal of one local Minga provider credential on a verified remote headless Minga server.

  Transfers only one exportable API key from local `credentials.json` over hardened, host-verified SSH stdin inside a `:sensitive` process, redacting raw SSH output on failure, and verifies live daemon readiness via secret-free `MingaAgent.RemoteAPI.reload_credentials/1`.
  """

  alias Minga.Distribution.ConnectionManager
  alias Minga.Remote.CredentialPolicy
  alias Minga.Remote.CredentialPolicy.Candidate
  alias Minga.Remote.CredentialScript
  alias Minga.Remote.CredentialTransfer.Plan
  alias Minga.Remote.HostTrust
  alias Minga.Remote.Target
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Secret

  @type daemon_verification ::
          :usable
          | :usable_via_env_override
          | :not_usable
          | :cleared
          | :still_configured_via_env
          | :still_configured
          | :daemon_unverified
          | :daemon_unreachable
          | :daemon_unsupported

  @type outcome :: %{
          required(:action) => :send | :remove,
          required(:server_name) => String.t(),
          required(:provider) => String.t(),
          required(:label) => String.t(),
          required(:daemon_verification) => daemon_verification(),
          required(:local_unchanged?) => true,
          required(:revocation_guidance) => String.t(),
          optional(:stored?) => boolean(),
          optional(:replaced?) => boolean(),
          optional(:daemon_usable?) => boolean(),
          optional(:env_overrides_file?) => boolean(),
          optional(:removed?) => boolean(),
          optional(:existed_before?) => boolean(),
          optional(:daemon_still_configured_via_env?) => boolean(),
          optional(:provider_revocation_required?) => boolean()
        }

  @ssh_timeout_ms 30_000

  @doc "Preflights sending one exportable local credential to a registered, verified remote server."
  @spec prepare(String.t(), String.t(), keyword()) :: {:ok, Plan.t()} | {:error, term()}
  def prepare(server_name, provider, opts \\ [])
      when is_binary(server_name) and is_binary(provider) and is_list(opts) do
    do_prepare(:send, server_name, provider, opts)
  end

  @doc "Preflights removing one provider's stored credential copy from a registered, verified remote server."
  @spec prepare_removal(String.t(), String.t(), keyword()) :: {:ok, Plan.t()} | {:error, term()}
  def prepare_removal(server_name, provider, opts \\ [])
      when is_binary(server_name) and is_binary(provider) and is_list(opts) do
    do_prepare(:remove, server_name, provider, opts)
  end

  @doc "Executes a fully confirmed `:send` or `:remove` `%Plan{}`, re-verifying host trust before touching SSH or local secrets."
  @spec execute(Plan.t(), keyword()) :: {:ok, outcome()} | {:error, term()}
  def execute(plan, opts \\ [])

  def execute(%Plan{action: :send} = plan, opts) when is_list(opts) do
    pinned_opts = Keyword.put(opts, :known_hosts_path, plan.host_trust.known_hosts_path)

    with :ok <- Plan.check_authorized(plan),
         :ok <- verify_destination(plan.target, opts),
         :ok <- HostTrust.verify_unchanged(plan.target, plan.host_trust, opts),
         {:ok, script} <-
           CredentialScript.install_script(
             script_identity(plan)
             |> Map.put(:allow_replace?, plan.requires_replacement_confirmation?)
           ),
         {:ok, install} <- transfer_secret_in_sensitive_process(plan, script, pinned_opts) do
      {daemon_verification, daemon_usable?, env_override?} =
        verify_daemon_after_install(
          plan.target,
          plan.provider,
          install.credentials_path,
          pinned_opts
        )

      Minga.Log.info(
        :distribution,
        "Transferred #{plan.provider} credential to #{plan.host_trust.server_name} (replaced=#{install.existed_before?}, daemon=#{daemon_verification})"
      )

      {:ok,
       %{
         action: :send,
         server_name: plan.host_trust.server_name,
         provider: plan.provider,
         label: plan.label,
         stored?: install.stored?,
         replaced?: install.existed_before?,
         daemon_usable?: daemon_usable?,
         daemon_verification: daemon_verification,
         env_overrides_file?: env_override?,
         local_unchanged?: true,
         revocation_guidance:
           CredentialPolicy.revocation_guidance(plan.provider, plan.host_trust.server_name)
       }}
    end
  end

  def execute(%Plan{action: :remove} = plan, opts) when is_list(opts) do
    pinned_opts = Keyword.put(opts, :known_hosts_path, plan.host_trust.known_hosts_path)

    with :ok <- Plan.check_authorized(plan),
         :ok <- verify_destination(plan.target, opts),
         :ok <- HostTrust.verify_unchanged(plan.target, plan.host_trust, opts),
         {:ok, script} <- CredentialScript.remove_script(script_identity(plan)),
         {:ok, output} <- run_strict_ssh(plan.target, script, nil, pinned_opts),
         {:ok, removal} <- CredentialScript.parse_remove_output(output) do
      {daemon_verification, still_via_env?} =
        verify_daemon_after_removal(
          plan.target,
          plan.provider,
          removal.credentials_path,
          pinned_opts
        )

      Minga.Log.info(
        :distribution,
        "Removed stored #{plan.provider} credential from #{plan.host_trust.server_name} (existed=#{removal.existed_before?}, daemon=#{daemon_verification})"
      )

      {:ok,
       %{
         action: :remove,
         server_name: plan.host_trust.server_name,
         provider: plan.provider,
         label: plan.label,
         removed?: removal.removed?,
         existed_before?: removal.existed_before?,
         daemon_verification: daemon_verification,
         daemon_still_configured_via_env?: still_via_env?,
         provider_revocation_required?: removal.existed_before?,
         revocation_guidance:
           CredentialPolicy.revocation_guidance(plan.provider, plan.host_trust.server_name),
         local_unchanged?: true
       }}
    end
  end

  @doc "Formats a concise, secret-free summary message for a `:send` or `:remove` outcome."
  @spec format_result(outcome()) :: String.t()
  def format_result(%{action: :send} = res) do
    verb = if res.replaced?, do: "Replaced", else: "Sent"

    detail =
      case res.daemon_verification do
        :usable ->
          "Stored on #{res.server_name} and active on the running daemon. Your local login is unchanged; submit your prompt again when ready."

        :usable_via_env_override ->
          "Stored on #{res.server_name}, but an environment variable on that host currently takes precedence over credentials.json. Your local login is unchanged."

        :not_usable ->
          "Stored in remote credentials.json on #{res.server_name}, but the running daemon did not report #{res.label} as ready."

        :daemon_unverified ->
          "Stored in remote credentials.json on #{res.server_name}. Could not confirm that the running daemon reads that file. Your local login is unchanged."

        :daemon_unreachable ->
          "Stored in remote credentials.json on #{res.server_name}. Could not verify with the running daemon because it is not connected."

        :daemon_unsupported ->
          "Stored in remote credentials.json on #{res.server_name}. The running daemon does not support live credential reload yet; restart it to load the key."
      end

    "#{verb} #{res.label} credential to #{res.server_name}. #{detail}"
  end

  def format_result(
        %{
          action: :remove,
          existed_before?: false,
          daemon_verification: :daemon_unverified
        } = res
      ) do
    "No stored #{res.label} credential was present in credentials.json on #{res.server_name}, but could not confirm the running daemon reads that file. If the daemon uses a different config directory, remove the key directly on #{res.server_name}. Local credentials are unchanged."
  end

  def format_result(%{action: :remove, existed_before?: false} = res) do
    "No stored #{res.label} credential was present in credentials.json on #{res.server_name}. Local credentials are unchanged."
  end

  def format_result(%{action: :remove} = res) do
    detail =
      case res.daemon_verification do
        :cleared ->
          "Removed stored #{res.label} credential from #{res.server_name} and confirmed the running daemon no longer reads it (local credentials unchanged)."

        :still_configured_via_env ->
          "Removed stored #{res.label} credential from credentials.json on #{res.server_name} (local credentials unchanged), but an environment variable on #{res.server_name} still configures #{res.label}."

        :still_configured ->
          "Removed stored #{res.label} credential from credentials.json on #{res.server_name} (local credentials unchanged), but the running daemon still reports #{res.label} as configured. Remove any remaining copy on #{res.server_name} directly."

        :daemon_unverified ->
          "Removed stored #{res.label} credential from credentials.json on #{res.server_name} (local credentials unchanged), but could not confirm the running daemon reads that file. If the daemon uses a different config directory, remove the key directly on #{res.server_name}."

        :daemon_unreachable ->
          "Removed stored #{res.label} credential from credentials.json on #{res.server_name} (local credentials unchanged). Could not verify with the running daemon because it is not connected."

        :daemon_unsupported ->
          "Removed stored #{res.label} credential from credentials.json on #{res.server_name} (local credentials unchanged). The running daemon does not support live credential reload yet; restart it to clear cached credentials."
      end

    "#{detail} #{res.revocation_guidance}"
  end

  @doc "Formats a secret-free error message for transfer or removal failures."
  @spec format_error(term()) :: String.t()
  def format_error({:host_not_configured, name}),
    do:
      "Remote host #{name} is not registered in servers.exs. Run `minga remote setup #{name}` first."

  def format_error({:unsupported_credential, %Candidate{} = c}),
    do: "#{c.explanation} #{c.manual_sign_in}"

  def format_error(:host_untrusted),
    do:
      "Stopped: SSH host identity is not trusted in known_hosts. Verify the host key before sending credentials."

  def format_error(:host_key_revoked),
    do: "Stopped: SSH host key is marked @revoked in known_hosts. No credentials were sent."

  def format_error(:host_key_changed),
    do: "Stopped: remote SSH host key changed or failed verification. No credentials were sent."

  def format_error(:host_identity_changed),
    do:
      "Stopped: verified SSH host identity changed after confirmation. No credentials were sent."

  def format_error({:invalid_known_hosts_path, _}),
    do: "Stopped: known_hosts path contains unsafe characters. No credentials were sent."

  def format_error(:remote_identity_mismatch),
    do:
      "Stopped: remote user, hostname, or directory changed after preflight. No credentials were sent."

  def format_error(:confirmation_required),
    do: "Explicit confirmation is required before modifying remote credentials."

  def format_error(:replacement_confirmation_required),
    do:
      "The remote host already has a stored credential for this provider; separate replacement confirmation is required."

  def format_error(:transfer_cancelled),
    do: "Credential transfer cancelled. Existing credentials on both ends were preserved."

  def format_error(:removal_cancelled),
    do: "Remote credential removal cancelled. Existing credentials were preserved."

  def format_error(:not_configured_locally),
    do: "The selected API key is no longer present in local credentials.json."

  def format_error(:unsupported_provider),
    do: "Only hosted API-key providers stored in credentials.json can be managed this way."

  def format_error(:invalid_remote_credentials_file),
    do:
      "Stopped: remote credentials.json could not be parsed cleanly. Existing remote file was left untouched."

  def format_error(:remote_credential_write_failed),
    do:
      "Failed to write remote credentials.json atomically. Existing credentials on both ends were preserved."

  def format_error(:remote_writer_unavailable),
    do: "Remote host is missing python3 needed to update credentials.json safely."

  def format_error(:ssh_auth_failed),
    do: "SSH authentication failed in non-interactive mode. No credentials were sent."

  def format_error(:ssh_unreachable),
    do: "Could not reach remote host over SSH. No credentials were sent."

  def format_error(:ssh_timeout),
    do: "SSH credential operation timed out. Existing credentials were preserved."

  def format_error(:timeout),
    do: "Credential operation timed out. Check the host before retrying."

  def format_error(:transfer_worker_failed),
    do: "Credential transfer worker terminated unexpectedly. Existing credentials were preserved."

  def format_error({:ssh_command_failed, status, _detail}),
    do: "SSH command failed (exit #{status}). Existing credentials on both ends were preserved."

  def format_error(reason), do: "Credential operation failed (#{inspect(reason)})."

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec do_prepare(:send | :remove, String.t(), String.t(), keyword()) ::
          {:ok, Plan.t()} | {:error, term()}
  defp do_prepare(action, server_name, provider, opts) do
    with {:ok, %Target{server_entry: %{node: remote_node}} = target} <-
           resolve_registered_target(server_name, Keyword.get(opts, :config_path)),
         :ok <- verify_destination(target, opts),
         {:ok, {normalized_provider, label}} <-
           validate_provider_for_action(action, provider, opts),
         {:ok, %HostTrust{} = host_trust} <- HostTrust.verify_known_host(target, opts),
         ssh_opts = Keyword.put(opts, :known_hosts_path, host_trust.known_hosts_path),
         {:ok, script} <- CredentialScript.preflight_script(normalized_provider),
         {:ok, output} <- run_strict_ssh(target, script, nil, ssh_opts),
         {:ok, preflight} <- CredentialScript.parse_preflight_output(output) do
      daemon_status =
        query_daemon_status(target, normalized_provider, preflight.credentials_path, opts)

      {:ok,
       Plan.new(action, %{
         target: target,
         host_trust: host_trust,
         provider: normalized_provider,
         label: label,
         remote_node: remote_node,
         remote_user: preflight.remote_user,
         remote_hostname: preflight.remote_hostname,
         remote_os: preflight.remote_os,
         remote_config_dir: preflight.remote_config_dir,
         remote_data_dir: preflight.remote_data_dir,
         existing_in_file?: preflight.existing_in_file?,
         daemon_status: daemon_status
       })}
    end
  end

  @spec resolve_registered_target(String.t(), String.t() | nil) ::
          {:ok, Target.t()} | {:error, term()}
  defp resolve_registered_target(server_name, config_path) do
    case Target.resolve(server_name, config_path) do
      {:ok, %Target{server_entry: %{node: _}} = target} ->
        {:ok, target}

      {:ok, %Target{server_name: name, server_entry: nil}} ->
        {:error, {:host_not_configured, name}}

      {:error, _reason} = error ->
        error
    end
  end

  @spec validate_provider_for_action(:send | :remove, String.t(), keyword()) ::
          {:ok, {String.t(), String.t()}} | {:error, term()}
  defp validate_provider_for_action(:send, provider, opts) do
    case CredentialPolicy.classify(provider, opts) do
      %Candidate{exportable?: true, provider: p, label: l} -> {:ok, {p, l}}
      %Candidate{} = unsupported -> {:error, {:unsupported_credential, unsupported}}
    end
  end

  defp validate_provider_for_action(:remove, provider, _opts) do
    normalized = String.downcase(String.trim(provider))

    if CredentialPolicy.removable_provider?(normalized),
      do: {:ok, {normalized, CredentialPolicy.provider_label(normalized)}},
      else: {:error, :unsupported_provider}
  end

  @spec script_identity(Plan.t()) :: map()
  defp script_identity(%Plan{} = plan) do
    %{
      provider: plan.provider,
      expected_user: plan.remote_user,
      expected_hostname: plan.remote_hostname,
      expected_config_dir: plan.remote_config_dir,
      expected_data_dir: plan.remote_data_dir
    }
  end

  @spec transfer_secret_in_sensitive_process(Plan.t(), String.t(), keyword()) ::
          {:ok, CredentialScript.install_outcome()} | {:error, term()}
  defp transfer_secret_in_sensitive_process(%Plan{} = plan, script, opts) do
    if Keyword.has_key?(opts, :destination),
      do: run_sensitive_transfer(plan, script, opts),
      else: isolated_transfer(plan, script, opts)
  end

  defp isolated_transfer(plan, script, opts) do
    parent = self()
    ref = make_ref()

    {:ok, pid} =
      Task.start(fn ->
        send(parent, {ref, run_sensitive_transfer(plan, script, opts)})
      end)

    monitor = Process.monitor(pid)
    timeout = Keyword.get(opts, :ssh_timeout_ms, @ssh_timeout_ms)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        {:error, :transfer_worker_failed}
    after
      timeout + 2_000 ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        {:error, :ssh_timeout}
    end
  end

  @spec run_sensitive_transfer(Plan.t(), String.t(), keyword()) ::
          {:ok, CredentialScript.install_outcome()} | {:error, term()}
  defp run_sensitive_transfer(%Plan{} = plan, script, opts) do
    Process.flag(:sensitive, true)

    with :ok <- verify_destination(plan.target, opts),
         {:ok, secret} <- Credentials.export_api_key_secret(plan.provider, opts),
         {:ok, output} <-
           Secret.with_api_key_payload(secret, plan.provider, fn payload ->
             run_strict_ssh(plan.target, script, payload, opts)
           end) do
      CredentialScript.parse_install_output(output)
    end
  end

  @spec run_strict_ssh(Target.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defp run_strict_ssh(target, script, stdin_payload, opts) do
    with :ok <- verify_destination(target, opts),
         do: exec_strict_ssh(target, script, stdin_payload, opts)
  end

  defp verify_destination(%Target{server_entry: entry}, opts) do
    case Keyword.fetch(opts, :destination) do
      :error ->
        :ok

      {:ok, row} when is_map(row) ->
        case Target.resolve(entry.name, opts[:config_path]) do
          {:ok, %Target{server_entry: ^entry}} -> ConnectionManager.verify(row, entry)
          _ -> {:error, :destination_changed}
        end

      _ ->
        {:error, :destination_changed}
    end
  end

  defp exec_strict_ssh(target, script, stdin_payload, opts) do
    ssh_args = HostTrust.strict_ssh_args(target, opts)

    {output, status} =
      case Keyword.get(opts, :ssh_fun) do
        fun when is_function(fun, 3) -> fun.(ssh_args, script, stdin_payload)
        nil -> exec_port_ssh(ssh_args, script, stdin_payload, opts)
      end

    case status do
      0 ->
        {:ok, output}

      :timeout ->
        {:error, :ssh_timeout}

      code when is_integer(code) ->
        {:error, classify_failure(code, output, is_binary(stdin_payload))}
    end
  end

  @spec classify_failure(integer(), String.t(), boolean()) :: term()
  defp classify_failure(code, output, secret_in_stdin?) do
    reason =
      case CredentialScript.classify_script_error(code, output) do
        :other -> HostTrust.classify_ssh_error(code, output)
        script_error -> script_error
      end

    case {reason, secret_in_stdin?} do
      {{:ssh_command_failed, status, _raw}, true} -> {:ssh_command_failed, status, :redacted}
      {classified, _} -> classified
    end
  end

  @spec exec_port_ssh([String.t()], String.t(), String.t() | nil, keyword()) ::
          {String.t(), integer() | :timeout}
  defp exec_port_ssh(ssh_args, script, stdin_payload, opts) do
    case System.find_executable("ssh") do
      nil ->
        {"ssh executable not found", 127}

      ssh_bin ->
        remote_cmd = "sh -c '" <> String.replace(script, "'", "'\"'\"'") <> "'"
        timeout = Keyword.get(opts, :ssh_timeout_ms, @ssh_timeout_ms)

        port =
          Port.open({:spawn_executable, ssh_bin}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            {:args, Enum.concat(ssh_args, [remote_cmd])}
          ])

        if is_binary(stdin_payload), do: safe_port_command(port, stdin_payload)
        collect_port_output(port, [], timeout)
    end
  end

  @spec safe_port_command(port(), binary()) :: :ok
  defp safe_port_command(port, payload) do
    Port.command(port, payload)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec collect_port_output(port(), [binary()], pos_integer()) ::
          {String.t(), integer() | :timeout}
  defp collect_port_output(port, acc, timeout) do
    receive do
      {^port, {:data, chunk}} ->
        collect_port_output(port, [chunk | acc], timeout)

      {^port, {:exit_status, status}} ->
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), status}
    after
      timeout ->
        safe_close_port(port)
        {"", :timeout}
    end
  end

  @spec safe_close_port(port()) :: :ok
  defp safe_close_port(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec query_daemon_status(Target.t(), String.t(), String.t(), keyword()) :: Plan.daemon_status()
  defp query_daemon_status(
         %Target{server_entry: %{node: remote_node}} = target,
         provider,
         expected_path,
         opts
       ) do
    case Keyword.get(opts, :daemon_status_fun) do
      fun when is_function(fun, 2) ->
        fun.(remote_node, provider)

      nil ->
        case call_daemon(target, :credential_status, [provider], 5_000, opts) do
          {:ok, %{credentials_path: ^expected_path, source: :env}} ->
            :configured_env

          {:ok, %{credentials_path: ^expected_path, source: :file}} ->
            :configured_file

          {:ok, %{credentials_path: ^expected_path, configured?: false}} ->
            :unconfigured

          {:ok, %{credentials_path: daemon_path}}
          when is_binary(daemon_path) and daemon_path != "" ->
            :path_mismatch

          _other ->
            :unreachable
        end
    end
  end

  @spec verify_daemon_after_install(Target.t(), String.t(), String.t(), keyword()) ::
          {daemon_verification(), boolean(), boolean()}
  defp verify_daemon_after_install(target, provider, expected_path, opts) do
    case reload_daemon(target, provider, opts) do
      {:ok, %{credentials_path: ^expected_path, configured?: true, env_overrides_file?: true}} ->
        {:usable_via_env_override, true, true}

      {:ok, %{credentials_path: ^expected_path, configured?: true}} ->
        {:usable, true, false}

      {:ok, %{credentials_path: ^expected_path, configured?: false}} ->
        {:not_usable, false, false}

      {:ok, _unmatched_or_missing_path} ->
        {:daemon_unverified, false, false}

      {:error, :daemon_unsupported} ->
        {:daemon_unsupported, false, false}

      {:error, _reason} ->
        {:daemon_unreachable, false, false}
    end
  end

  @spec verify_daemon_after_removal(Target.t(), String.t(), String.t(), keyword()) ::
          {daemon_verification(), boolean()}
  defp verify_daemon_after_removal(target, provider, expected_path, opts) do
    case reload_daemon(target, provider, opts) do
      {:ok, %{credentials_path: ^expected_path, configured?: false}} ->
        {:cleared, false}

      {:ok, %{credentials_path: ^expected_path, configured?: true, source: :env}} ->
        {:still_configured_via_env, true}

      {:ok, %{credentials_path: ^expected_path, configured?: true}} ->
        {:still_configured, false}

      {:ok, _unmatched_or_missing_path} ->
        {:daemon_unverified, false}

      {:error, :daemon_unsupported} ->
        {:daemon_unsupported, false}

      {:error, _reason} ->
        {:daemon_unreachable, false}
    end
  end

  @spec reload_daemon(Target.t(), String.t(), keyword()) ::
          {:ok, Credentials.single_provider_status()} | {:error, term()}
  defp reload_daemon(%Target{server_entry: %{node: remote_node}} = target, provider, opts) do
    case Keyword.get(opts, :daemon_reload_fun) do
      fun when is_function(fun, 2) ->
        fun.(remote_node, provider)

      nil ->
        case call_daemon(target, :reload_credentials, [provider], 10_000, opts) do
          {:ok, {:ok, status}} when is_map(status) -> {:ok, status}
          {:ok, {:error, _} = err} -> err
          {:ok, other} -> {:error, other}
          {:error, _} = err -> err
        end
    end
  end

  @spec call_daemon(Target.t(), atom(), [term()], pos_integer(), keyword()) ::
          {:ok, term()} | {:error, :daemon_unreachable | :daemon_unsupported | term()}
  defp call_daemon(%Target{server_entry: %{node: remote_node}} = target, fun, args, timeout, opts) do
    if ensure_node_connected?(target, opts) do
      erpc_fun = Keyword.get(opts, :erpc_fun, &:erpc.call/5)
      {:ok, erpc_fun.(remote_node, MingaAgent.RemoteAPI, fun, args, timeout)}
    else
      {:error, :daemon_unreachable}
    end
  rescue
    UndefinedFunctionError ->
      {:error, :daemon_unsupported}

    error in ErlangError ->
      case error.original do
        {:exception, :undef, _stack} -> {:error, :daemon_unsupported}
        reason -> {:error, reason}
      end

    error ->
      {:error, error}
  catch
    :exit, _reason -> {:error, :daemon_unreachable}
  end

  @spec ensure_node_connected?(Target.t(), keyword()) :: boolean()
  defp ensure_node_connected?(%Target{server_entry: entry} = target, opts) do
    case Target.resolve(entry.name, opts[:config_path]) do
      {:ok, %Target{server_entry: ^entry}} ->
        verify_destination(target, opts) == :ok and
          Keyword.get(opts, :authorized?, &authorized?/1).(entry)

      _ ->
        false
    end
  end

  defp authorized?(entry) do
    match?({:ok, _}, ConnectionManager.grant(entry)) and entry.node in Node.list(:connected)
  end
end
