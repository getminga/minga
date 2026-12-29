defmodule Minga.Remote.Target do
  @moduledoc """
  Resolves CLI host arguments and `ssh://` targets against configured `servers.exs` entries.
  """

  alias Minga.Distribution.Config
  alias Minga.Remote.SessionURL

  @enforce_keys [:ssh_url, :server_name]
  defstruct [:ssh_url, :server_name, :server_entry]

  @type t :: %__MODULE__{
          ssh_url: SessionURL.t(),
          server_name: String.t(),
          server_entry: Config.server_entry() | nil
        }

  @doc """
  Resolves an SSH target string (`devbox`, `user@host[:port]`, `ssh://[user@]host[:port]`) or configured server name.
  """
  @spec resolve(String.t(), String.t() | nil) :: {:ok, t()} | {:error, term()}
  def resolve(input, config_path \\ nil) when is_binary(input) do
    with {:ok, entries} <- load_entries(config_path) do
      trimmed = String.trim(input)

      case find_by_name(entries, trimmed) do
        nil -> resolve_ssh_input(trimmed, entries)
        entry -> resolve_configured_entry(entry)
      end
    end
  end

  @doc "Resolves a `SessionURL` against configured `servers.exs` entries."
  @spec from_session_url(SessionURL.t(), String.t() | nil) ::
          {:ok, t()} | {:error, Config.error()}
  def from_session_url(%SessionURL{} = url, config_path \\ nil) do
    with {:ok, entries} <- load_entries(config_path) do
      server_name = SessionURL.server_name(url)
      entry = lookup_entry(entries, url, server_name)
      {:ok, %__MODULE__{ssh_url: url, server_name: server_name, server_entry: entry}}
    end
  end

  @doc "Returns SSH destination arguments suitable for `System.cmd(\"ssh\", ...)`."
  @spec ssh_args(t()) :: [String.t()]
  def ssh_args(%__MODULE__{ssh_url: %SessionURL{port: nil} = url}),
    do: ssh_destination_args(url)

  def ssh_args(%__MODULE__{ssh_url: %SessionURL{port: port} = url}) do
    ["-p", Integer.to_string(port)] ++ ssh_destination_args(url)
  end

  @spec resolve_configured_entry(Config.server_entry()) :: {:ok, t()} | {:error, term()}
  defp resolve_configured_entry(%{name: name} = entry) do
    with {:ok, url} <- parse_host_string(name) do
      {:ok, %__MODULE__{ssh_url: url, server_name: name, server_entry: entry}}
    end
  end

  @spec resolve_ssh_input(String.t(), [Config.server_entry()]) :: {:ok, t()} | {:error, term()}
  defp resolve_ssh_input(input, entries) do
    with {:ok, url} <- parse_host_string(input) do
      server_name = SessionURL.server_name(url)
      entry = lookup_entry(entries, url, server_name)
      {:ok, %__MODULE__{ssh_url: url, server_name: server_name, server_entry: entry}}
    end
  end

  @spec lookup_entry([Config.server_entry()], SessionURL.t(), String.t()) ::
          Config.server_entry() | nil
  defp lookup_entry(entries, %SessionURL{port: nil} = url, server_name) do
    find_by_name(entries, server_name) ||
      find_legacy_unbracketed_ipv6(entries, url) ||
      find_by_name(entries, url.host)
  end

  defp lookup_entry(entries, %SessionURL{}, server_name) do
    find_by_name(entries, server_name)
  end

  @spec find_legacy_unbracketed_ipv6([Config.server_entry()], SessionURL.t()) ::
          Config.server_entry() | nil
  defp find_legacy_unbracketed_ipv6(entries, %SessionURL{user: user, host: host})
       when is_binary(user) and user != "" do
    if String.contains?(host, ":") do
      find_by_name(entries, "#{user}@#{host}")
    end
  end

  defp find_legacy_unbracketed_ipv6(_entries, _url), do: nil

  @spec parse_host_string(String.t()) :: {:ok, SessionURL.t()} | {:error, term()}
  defp parse_host_string(""), do: {:error, :invalid_url}

  defp parse_host_string("ssh://" <> _rest = url) do
    SessionURL.parse(url, require_path?: false)
  end

  defp parse_host_string(bare) do
    if String.contains?(bare, "/") or String.contains?(bare, "://") do
      {:error, :invalid_url}
    else
      SessionURL.parse("ssh://" <> bare, require_path?: false)
    end
  end

  @spec load_entries(String.t() | nil) ::
          {:ok, [Config.server_entry()]} | {:error, Config.error()}
  defp load_entries(nil), do: Config.load()
  defp load_entries(path), do: Config.load(path)

  @spec find_by_name([Config.server_entry()], String.t()) :: Config.server_entry() | nil
  defp find_by_name(entries, name) do
    Enum.find(entries, &(&1.name == name))
  end

  @spec ssh_destination_args(SessionURL.t()) :: [String.t()]
  defp ssh_destination_args(%SessionURL{user: nil, host: host}), do: ["--", host]
  defp ssh_destination_args(%SessionURL{user: user, host: host}), do: ["-l", user, "--", host]
end
