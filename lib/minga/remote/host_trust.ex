defmodule Minga.Remote.HostTrust do
  @moduledoc """
  Verifies SSH host identity against OpenSSH `known_hosts` before sending secrets or modifying remote credentials.

  Enforces non-interactive, hardened SSH flags (`-T`, `RequestTTY=no`, `BatchMode=yes`, `StrictHostKeyChecking=yes`, `ControlMaster=no`, `ControlPath=none`, `ClearAllForwardings=yes`, `UpdateHostKeys=no`, `VerifyHostKeyDNS=no`, `GlobalKnownHostsFile=/dev/null`, and an explicit `UserKnownHostsFile`) and pins `ssh -G` lookup, `known_hosts` path, and SHA-256 fingerprints across preflight and execution.
  """

  alias Minga.Remote.SessionURL
  alias Minga.Remote.Target

  @enforce_keys [
    :server_name,
    :ssh_target,
    :host_lookup,
    :primary_fingerprint,
    :key_type,
    :fingerprints,
    :known_hosts_path
  ]
  defstruct [
    :server_name,
    :ssh_target,
    :host_lookup,
    :primary_fingerprint,
    :key_type,
    :fingerprints,
    :known_hosts_path,
    ssh_config_resolved?: false
  ]

  @type t :: %__MODULE__{
          server_name: String.t(),
          ssh_target: String.t(),
          host_lookup: String.t(),
          primary_fingerprint: String.t(),
          key_type: String.t(),
          fingerprints: [String.t()],
          known_hosts_path: String.t(),
          ssh_config_resolved?: boolean()
        }

  @type trust_error ::
          :host_untrusted
          | :host_key_revoked
          | :host_key_changed
          | :host_identity_changed
          | {:invalid_known_hosts_path, String.t()}
          | {:invalid_known_hosts_entry, String.t()}

  @key_priority %{
    "ssh-ed25519" => 0,
    "sk-ssh-ed25519@openssh.com" => 1,
    "ecdsa-sha2-nistp256" => 2,
    "ecdsa-sha2-nistp384" => 3,
    "ecdsa-sha2-nistp521" => 4,
    "sk-ecdsa-sha2-nistp256@openssh.com" => 5,
    "ssh-rsa" => 6
  }

  @error_markers [
    {:host_key_changed, ["REMOTE HOST IDENTIFICATION HAS CHANGED", "OFFENDING", "Host key for"]},
    {:host_untrusted,
     [
       "No ECDSA host key is known",
       "No ED25519 host key is known",
       "No RSA host key is known",
       "host key is known",
       "Host key verification failed"
     ]},
    {:ssh_auth_failed, ["Permission denied", "Authentication failed"]},
    {:ssh_unreachable,
     [
       "Connection refused",
       "Operation timed out",
       "Connection timed out",
       "Could not resolve hostname"
     ]}
  ]

  @doc "Formats the OpenSSH `known_hosts` lookup key for a target URL."
  @spec host_lookup(SessionURL.t()) :: String.t()
  def host_lookup(%SessionURL{host: host, port: port}), do: format_lookup(host, port)

  @doc "Returns the default user `known_hosts` file path."
  @spec default_known_hosts_path() :: String.t()
  def default_known_hosts_path, do: Path.join([System.user_home!(), ".ssh", "known_hosts"])

  @doc "Verifies that `target` has a trusted, non-revoked entry in `known_hosts` and returns its pinned fingerprints."
  @spec verify_known_host(Target.t(), keyword()) :: {:ok, t()} | {:error, trust_error()}
  def verify_known_host(%Target{ssh_url: url, server_name: server_name} = target, opts \\ [])
      when is_list(opts) do
    cmd_fun = Keyword.get(opts, :cmd_fun, &System.cmd/3)

    with {:ok, {lookup, kh_path, resolved?}} <- resolve_ssh_identity(target, opts),
         {output, 0} <-
           cmd_fun.("ssh-keygen", ["-F", lookup, "-f", kh_path], stderr_to_stdout: true),
         {:ok, [_ | _] = entries} <- parse_known_hosts_output(output) do
      {primary_type, primary_fp} =
        Enum.min_by(entries, fn {type, fp} -> {Map.get(@key_priority, type, 99), type, fp} end)

      {:ok,
       %__MODULE__{
         server_name: server_name,
         ssh_target: SessionURL.server_name(url),
         host_lookup: lookup,
         primary_fingerprint: primary_fp,
         key_type: primary_type,
         fingerprints: entries |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort(),
         known_hosts_path: kh_path,
         ssh_config_resolved?: resolved?
       }}
    else
      {:ok, []} -> {:error, :host_untrusted}
      {:error, _reason} = error -> error
      {_output, code} when is_integer(code) -> {:error, :host_untrusted}
    end
  end

  @doc "Re-verifies that the resolved SSH lookup, `known_hosts` file, and fingerprints still exactly match `pinned`."
  @spec verify_unchanged(Target.t(), t(), keyword()) :: :ok | {:error, trust_error()}
  def verify_unchanged(%Target{} = target, %__MODULE__{} = pinned, opts \\ [])
      when is_list(opts) do
    verify_opts =
      if pinned.ssh_config_resolved? or Keyword.has_key?(opts, :known_hosts_path),
        do: opts,
        else: Keyword.put(opts, :known_hosts_path, pinned.known_hosts_path)

    case verify_known_host(target, verify_opts) do
      {:ok,
       %__MODULE__{
         host_lookup: lookup,
         known_hosts_path: path,
         fingerprints: fps
       }}
      when lookup == pinned.host_lookup and path == pinned.known_hosts_path and
             fps == pinned.fingerprints ->
        :ok

      {:error, :host_key_revoked} ->
        {:error, :host_key_revoked}

      _changed_or_missing ->
        {:error, :host_identity_changed}
    end
  end

  @doc "Builds hardened, non-interactive OpenSSH arguments enforcing strict host key checking and pinning `UserKnownHostsFile`."
  @spec strict_ssh_args(Target.t(), keyword()) :: [String.t()]
  def strict_ssh_args(%Target{} = target, opts \\ []) when is_list(opts) do
    kh_path =
      case Keyword.get(opts, :known_hosts_path) do
        path when is_binary(path) and path != "" -> path
        _default -> default_known_hosts_path()
      end

    [
      "-T",
      "-o",
      "RequestTTY=no",
      "-o",
      "BatchMode=yes",
      "-o",
      "StrictHostKeyChecking=yes",
      "-o",
      "ControlMaster=no",
      "-o",
      "ControlPath=none",
      "-o",
      "ClearAllForwardings=yes",
      "-o",
      "UpdateHostKeys=no",
      "-o",
      "VerifyHostKeyDNS=no",
      "-o",
      "GlobalKnownHostsFile=/dev/null",
      "-o",
      "KnownHostsCommand=none",
      "-o",
      "UserKnownHostsFile=#{kh_path}",
      "-o",
      "ConnectTimeout=15"
    ] ++ Target.ssh_args(target)
  end

  @doc "Classifies an SSH exit status and stderr/stdout output into a domain trust or transport error."
  @spec classify_ssh_error(integer(), String.t()) ::
          :host_key_changed
          | :host_untrusted
          | :ssh_auth_failed
          | :ssh_unreachable
          | {:ssh_command_failed, integer(), String.t()}
  def classify_ssh_error(status, output) when is_integer(status) and is_binary(output) do
    Enum.find_value(@error_markers, {:ssh_command_failed, status, String.trim(output)}, fn {tag,
                                                                                            markers} ->
      if Enum.any?(markers, &String.contains?(output, &1)), do: tag
    end)
  end

  @doc "Parses `ssh-keygen -F` output lines into `{key_type, sha256_fingerprint}` pairs."
  @spec parse_known_hosts_output(String.t()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, trust_error()}
  def parse_known_hosts_output(output) when is_binary(output) do
    output
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
      case parse_entry_line(line) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec resolve_ssh_identity(Target.t(), keyword()) ::
          {:ok, {String.t(), String.t(), boolean()}} | {:error, trust_error()}
  defp resolve_ssh_identity(%Target{} = target, opts) do
    {lookup, path, resolved?} = resolve_lookup_and_path(target, opts)

    if path != "" and not Regex.match?(~r/[\s"'`\\\x00-\x1F\x7F]/, path),
      do: {:ok, {lookup, path, resolved?}},
      else: {:error, {:invalid_known_hosts_path, path}}
  end

  @spec resolve_lookup_and_path(Target.t(), keyword()) :: {String.t(), String.t(), boolean()}
  defp resolve_lookup_and_path(%Target{ssh_url: url} = target, opts) do
    case Keyword.get(opts, :known_hosts_path) do
      explicit when is_binary(explicit) and explicit != "" ->
        resolve_explicit_known_hosts(target, explicit, Keyword.get(opts, :ssh_config_fun))

      _default ->
        case fetch_ssh_config(target, opts) do
          {:ok, out} ->
            {l, p} = parse_ssh_config(out, url)
            {l, p, true}

          :error ->
            {host_lookup(url), default_known_hosts_path(), false}
        end
    end
  end

  @spec resolve_explicit_known_hosts(Target.t(), String.t(), (Target.t() -> term()) | nil) ::
          {String.t(), String.t(), boolean()}
  defp resolve_explicit_known_hosts(%Target{ssh_url: url} = target, explicit, fun)
       when is_function(fun, 1) do
    case fun.(target) do
      {:ok, out} -> {elem(parse_ssh_config(out, url), 0), explicit, true}
      _err -> {host_lookup(url), explicit, false}
    end
  end

  defp resolve_explicit_known_hosts(%Target{ssh_url: url}, explicit, _fun) do
    {host_lookup(url), explicit, false}
  end

  @spec fetch_ssh_config(Target.t(), keyword()) :: {:ok, String.t()} | :error
  defp fetch_ssh_config(target, opts) do
    case Keyword.get(opts, :ssh_config_fun) do
      fun when is_function(fun, 1) ->
        case fun.(target) do
          {:ok, out} when is_binary(out) -> {:ok, out}
          _other -> :error
        end

      nil ->
        cmd_fun = Keyword.get(opts, :cmd_fun, &System.cmd/3)

        case cmd_fun.("ssh", ["-G" | Target.ssh_args(target)], stderr_to_stdout: true) do
          {out, 0} when is_binary(out) and out != "" -> {:ok, out}
          _error -> :error
        end
    end
  rescue
    _error -> :error
  end

  @spec parse_ssh_config(String.t(), SessionURL.t()) :: {String.t(), String.t()}
  defp parse_ssh_config(output, %SessionURL{} = fallback_url) do
    values =
      output
      |> String.split(~r/\r?\n/, trim: true)
      |> Enum.reduce(%{}, fn line, acc ->
        case String.split(String.trim(line), ~r/\s+/, parts: 2) do
          [k, v] -> Map.put_new(acc, String.downcase(k), String.trim(v))
          _ -> acc
        end
      end)

    host =
      case Map.get(values, "hostkeyalias") do
        a when is_binary(a) and a not in ["", "none"] -> a
        _ -> Map.get(values, "hostname", fallback_url.host)
      end

    port =
      case Integer.parse(Map.get(values, "port", "")) do
        {p, ""} when p > 0 -> p
        _ -> fallback_url.port
      end

    kh_path =
      case Map.get(values, "userknownhostsfile") do
        raw when is_binary(raw) and raw != "" ->
          raw |> String.split(~r/\s+/, trim: true) |> List.first() |> expand_tilde()

        _ ->
          default_known_hosts_path()
      end

    {format_lookup(host, port), kh_path}
  end

  @spec parse_entry_line(String.t()) :: {:ok, {String.t(), String.t()}} | {:error, trust_error()}
  defp parse_entry_line(line) do
    case String.split(line, ~r/\s+/, parts: 5) do
      ["@revoked" | _] -> {:error, :host_key_revoked}
      ["@cert-authority", _hosts, type, blob | _] -> decode_key(type, blob, line)
      [_hosts, type, blob | _] -> decode_key(type, blob, line)
      _other -> {:error, {:invalid_known_hosts_entry, line}}
    end
  end

  @spec decode_key(String.t(), String.t(), String.t()) ::
          {:ok, {String.t(), String.t()}} | {:error, trust_error()}
  defp decode_key(type, blob, line) do
    case Base.decode64(blob) do
      {:ok, raw} when byte_size(raw) > 0 ->
        {:ok, {type, "SHA256:" <> Base.encode64(:crypto.hash(:sha256, raw), padding: false)}}

      _invalid ->
        {:error, {:invalid_known_hosts_entry, line}}
    end
  end

  @spec format_lookup(String.t(), pos_integer() | nil) :: String.t()
  defp format_lookup(host, port) when port in [nil, 22], do: host
  defp format_lookup(host, port), do: "[#{host}]:#{port}"

  @spec expand_tilde(String.t() | nil) :: String.t()
  defp expand_tilde(nil), do: default_known_hosts_path()
  defp expand_tilde("~/" <> rest), do: Path.join(System.user_home!(), rest)
  defp expand_tilde(path), do: path
end
