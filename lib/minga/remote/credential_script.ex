defmodule Minga.Remote.CredentialScript do
  @moduledoc """
  Generates secret-free remote POSIX `sh` scripts for preflight inspection, stdin-only atomic single-provider credential storage, and atomic single-provider removal.

  Secrets never appear in command strings, shell arguments, environment variables, stdout, or stderr.
  """

  @type preflight_info :: %{
          remote_user: String.t(),
          remote_hostname: String.t(),
          remote_os: String.t(),
          remote_config_dir: String.t(),
          remote_data_dir: String.t(),
          credentials_path: String.t(),
          existing_in_file?: boolean()
        }

  @type install_outcome :: %{
          stored?: boolean(),
          provider: String.t(),
          existed_before?: boolean(),
          credentials_path: String.t()
        }

  @type remove_outcome :: %{
          removed?: boolean(),
          provider: String.t(),
          existed_before?: boolean(),
          credentials_path: String.t()
        }

  @valid_provider_regex ~r/^[a-z0-9_]+$/

  # Shared Python body handling preflight, install, and remove with symlink checks, 0600 flock, and atomic replace.
  # shortcut: requires python3 on the remote host; add a release-eval fallback if python-free hosts are targeted.
  @python_body """
  import fcntl, json, os, secrets, stat, sys

  mode, creds_file, provider, allow_replace = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "true"

  def fail(code, msg):
      sys.stderr.write(msg + "\\n")
      sys.exit(code)

  def resolve_target(path):
      if os.path.islink(path):
          if not os.path.exists(path):
              fail(45, "invalid_credentials_file")
          return os.path.realpath(path)
      return path

  def read_map(target):
      if not os.path.lexists(target):
          return {}
      if not stat.S_ISREG(os.stat(target).st_mode):
          fail(45, "invalid_credentials_file")
      try:
          with open(target, "r", encoding="utf-8") as f:
              raw = f.read().strip()
          data = json.loads(raw) if raw else {}
      except Exception:
          fail(45, "invalid_credentials_file")
      if not isinstance(data, dict):
          fail(45, "invalid_credentials_file")
      return data

  def atomic_write(target, data):
      serialized = (json.dumps(data, indent=2, sort_keys=True) + "\\n").encode("utf-8")
      tmp = f"{target}.minga-cred-{os.getpid()}-{secrets.token_hex(8)}.tmp"
      fd = None
      try:
          fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
          os.fchmod(fd, 0o600)
          view = memoryview(serialized)
          written = 0
          while written < len(view):
              written += os.write(fd, view[written:])
          os.fsync(fd)
          os.close(fd)
          fd = None
          os.replace(tmp, target)
      except Exception:
          if fd is not None:
              try:
                  os.close(fd)
              except Exception:
                  pass
          try:
              os.unlink(tmp)
          except Exception:
              pass
          fail(47, "credential_write_failed")

  if mode == "preflight":
      target = resolve_target(creds_file)
      data = read_map(target)
      val = data.get(provider)
      print(json.dumps({"existing_in_file": isinstance(val, str) and len(val) > 0, "credentials_path": os.path.realpath(target)}))
      sys.exit(0)

  if mode == "remove" and not os.path.lexists(creds_file):
      print(json.dumps({"removed": False, "provider": provider, "existed_before": False, "credentials_path": os.path.realpath(creds_file)}))
      sys.exit(0)

  if mode == "install":
      line = sys.stdin.readline()
      if not line:
          fail(44, "missing_payload")
      try:
          payload = json.loads(line)
      except Exception:
          fail(44, "invalid_payload")
      key = payload.get("key") if isinstance(payload, dict) else None
      if not isinstance(payload, dict) or payload.get("provider") != provider or not isinstance(key, str) or len(key) == 0 or "\\n" in key or "\\r" in key or "\\x00" in key:
          fail(44, "invalid_payload")

  target = resolve_target(creds_file)
  os.makedirs(os.path.dirname(target), mode=0o700, exist_ok=True)
  lock_fd = os.open(f"{target}.minga.lock", os.O_CREAT | os.O_RDWR, 0o600)
  os.fchmod(lock_fd, 0o600)
  try:
      fcntl.flock(lock_fd, fcntl.LOCK_EX)
      existing = read_map(target)
      if mode == "install":
          prev = existing.get(provider)
          existed = isinstance(prev, str) and len(prev) > 0
          if existed and not allow_replace:
              fail(46, "replacement_confirmation_required")
          existing[provider] = key
          atomic_write(target, existing)
          print(json.dumps({"stored": True, "provider": provider, "existed_before": existed, "credentials_path": os.path.realpath(target)}))
      else:
          if provider not in existing:
              print(json.dumps({"removed": False, "provider": provider, "existed_before": False, "credentials_path": os.path.realpath(target)}))
          else:
              del existing[provider]
              atomic_write(target, existing)
              print(json.dumps({"removed": True, "provider": provider, "existed_before": True, "credentials_path": os.path.realpath(target)}))
  finally:
      try:
          fcntl.flock(lock_fd, fcntl.LOCK_UN)
      except Exception:
          pass
      os.close(lock_fd)
  """

  @doc "Generates a read-only preflight script that reports remote host identity, verifies `python3` is available, and checks whether `provider` exists in `credentials.json` without reading secrets."
  @spec preflight_script(String.t()) :: {:ok, String.t()} | {:error, :invalid_provider}
  def preflight_script(provider) when is_binary(provider) do
    with :ok <- validate_provider(provider) do
      script = """
      set -eu
      command -v python3 >/dev/null 2>&1 || { echo "remote_writer_unavailable" >&2; exit 48; }
      remote_user=$(id -un 2>/dev/null || printf '%s' "${USER:-unknown}")
      remote_hostname=$(hostname -f 2>/dev/null || hostname 2>/dev/null || printf 'unknown')
      case "$(uname -s)" in
        Linux) remote_os="linux" ;;
        Darwin) remote_os="macos" ;;
        *) remote_os=$(uname -s | tr '[:upper:]' '[:lower:]') ;;
      esac
      config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/minga"
      data_dir="${XDG_DATA_HOME:-$HOME/.local/share}/minga"
      check=$(python3 -c #{sh_quote(@python_body)} preflight "$config_dir/credentials.json" #{sh_quote(provider)} false)
      python3 -c 'import json, sys; d = json.loads(sys.argv[6]); d.update({"remote_user": sys.argv[1], "remote_hostname": sys.argv[2], "remote_os": sys.argv[3], "remote_config_dir": sys.argv[4], "remote_data_dir": sys.argv[5]}); print(json.dumps(d))' \
        "$remote_user" "$remote_hostname" "$remote_os" "$config_dir" "$data_dir" "$check"
      """

      {:ok, script}
    end
  end

  @doc "Generates the atomic install script reading one JSON line from stdin after verifying remote identity."
  @spec install_script(map()) :: {:ok, String.t()} | {:error, :invalid_provider}
  def install_script(%{provider: provider, allow_replace?: allow_replace?} = params)
      when is_binary(provider) and is_boolean(allow_replace?) do
    mutate_script(:install, params)
  end

  @doc "Generates the atomic removal script deleting only `provider` from remote `credentials.json` after verifying remote identity."
  @spec remove_script(map()) :: {:ok, String.t()} | {:error, :invalid_provider}
  def remove_script(%{provider: provider} = params) when is_binary(provider) do
    mutate_script(:remove, Map.put(params, :allow_replace?, false))
  end

  @doc "Parses secret-free JSON preflight output emitted by `preflight_script/1`."
  @spec parse_preflight_output(String.t()) ::
          {:ok, preflight_info()} | {:error, {:invalid_preflight_output, String.t()}}
  def parse_preflight_output(output) when is_binary(output) do
    case decode_last_json_line(output) do
      {:ok,
       %{
         "remote_user" => u,
         "remote_hostname" => h,
         "remote_os" => os,
         "remote_config_dir" => cfg,
         "remote_data_dir" => data,
         "credentials_path" => creds_path,
         "existing_in_file" => existing
       }}
      when is_boolean(existing) ->
        if Enum.all?([u, h, os, cfg, data, creds_path], &non_empty_binary?/1) do
          {:ok,
           %{
             remote_user: u,
             remote_hostname: h,
             remote_os: os,
             remote_config_dir: cfg,
             remote_data_dir: data,
             credentials_path: creds_path,
             existing_in_file?: existing
           }}
        else
          {:error, {:invalid_preflight_output, String.trim(output)}}
        end

      _other ->
        {:error, {:invalid_preflight_output, String.trim(output)}}
    end
  end

  @spec non_empty_binary?(term()) :: boolean()
  defp non_empty_binary?(val), do: is_binary(val) and val != ""

  @doc "Parses the secret-free JSON line emitted by `install_script/1`."
  @spec parse_install_output(String.t()) ::
          {:ok, install_outcome()} | {:error, :invalid_install_output}
  def parse_install_output(output) when is_binary(output) do
    case decode_last_json_line(output) do
      {:ok,
       %{
         "stored" => stored,
         "provider" => provider,
         "existed_before" => existed,
         "credentials_path" => creds_path
       }}
      when is_boolean(stored) and is_binary(provider) and is_boolean(existed) and
             is_binary(creds_path) and creds_path != "" ->
        {:ok,
         %{
           stored?: stored,
           provider: provider,
           existed_before?: existed,
           credentials_path: creds_path
         }}

      _other ->
        {:error, :invalid_install_output}
    end
  end

  @doc "Parses the secret-free JSON line emitted by `remove_script/1`."
  @spec parse_remove_output(String.t()) ::
          {:ok, remove_outcome()} | {:error, :invalid_remove_output}
  def parse_remove_output(output) when is_binary(output) do
    case decode_last_json_line(output) do
      {:ok,
       %{
         "removed" => removed,
         "provider" => provider,
         "existed_before" => existed,
         "credentials_path" => creds_path
       }}
      when is_boolean(removed) and is_binary(provider) and is_boolean(existed) and
             is_binary(creds_path) and creds_path != "" ->
        {:ok,
         %{
           removed?: removed,
           provider: provider,
           existed_before?: existed,
           credentials_path: creds_path
         }}

      _other ->
        {:error, :invalid_remove_output}
    end
  end

  @doc "Classifies exit codes emitted by `preflight_script/1`, `install_script/1`, and `remove_script/1`."
  @spec classify_script_error(integer(), String.t()) ::
          :remote_identity_mismatch
          | :replacement_confirmation_required
          | :invalid_remote_credentials_file
          | :remote_credential_write_failed
          | :remote_writer_unavailable
          | :invalid_payload
          | :other
  def classify_script_error(43, _output), do: :remote_identity_mismatch
  def classify_script_error(44, _output), do: :invalid_payload
  def classify_script_error(45, _output), do: :invalid_remote_credentials_file
  def classify_script_error(46, _output), do: :replacement_confirmation_required
  def classify_script_error(47, _output), do: :remote_credential_write_failed
  def classify_script_error(48, _output), do: :remote_writer_unavailable
  def classify_script_error(_status, _output), do: :other

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec mutate_script(:install | :remove, map()) ::
          {:ok, String.t()} | {:error, :invalid_provider}
  defp mutate_script(mode, %{
         provider: provider,
         expected_user: expected_user,
         expected_hostname: expected_hostname,
         expected_config_dir: expected_config_dir,
         expected_data_dir: expected_data_dir,
         allow_replace?: allow_replace?
       }) do
    with :ok <- validate_provider(provider) do
      replace_flag = if allow_replace?, do: "true", else: "false"

      script = """
      set -eu
      actual_user=$(id -un 2>/dev/null || printf '%s' "${USER:-unknown}")
      actual_hostname=$(hostname -f 2>/dev/null || hostname 2>/dev/null || printf 'unknown')
      actual_config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/minga"
      actual_data_dir="${XDG_DATA_HOME:-$HOME/.local/share}/minga"
      if [ "$actual_user" != #{sh_quote(expected_user)} ] || [ "$actual_hostname" != #{sh_quote(expected_hostname)} ] || [ "$actual_config_dir" != #{sh_quote(expected_config_dir)} ] || [ "$actual_data_dir" != #{sh_quote(expected_data_dir)} ]; then
        echo "remote_identity_mismatch" >&2
        exit 43
      fi
      command -v python3 >/dev/null 2>&1 || { echo "remote_writer_unavailable" >&2; exit 48; }
      umask 077
      mkdir -p #{sh_quote(expected_config_dir)}
      chmod 700 #{sh_quote(expected_config_dir)}
      python3 -c #{sh_quote(@python_body)} #{mode} #{sh_quote(Path.join(expected_config_dir, "credentials.json"))} #{sh_quote(provider)} #{replace_flag}
      """

      {:ok, script}
    end
  end

  @spec validate_provider(String.t()) :: :ok | {:error, :invalid_provider}
  defp validate_provider(provider) do
    if Regex.match?(@valid_provider_regex, provider), do: :ok, else: {:error, :invalid_provider}
  end

  @spec decode_last_json_line(String.t()) :: {:ok, map()} | :error
  defp decode_last_json_line(output) do
    output
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.reverse()
    |> Enum.find_value(:error, &decode_json_object/1)
  end

  @spec decode_json_object(String.t()) :: {:ok, map()} | nil
  defp decode_json_object(line) do
    trimmed = String.trim(line)

    if String.starts_with?(trimmed, "{") do
      case JSON.decode(trimmed) do
        {:ok, map} when is_map(map) -> {:ok, map}
        _invalid -> nil
      end
    end
  end

  @spec sh_quote(String.t()) :: String.t()
  defp sh_quote(value), do: "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
end
