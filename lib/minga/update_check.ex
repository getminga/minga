defmodule Minga.UpdateCheck do
  @moduledoc """
  Release version comparison, cache gating, and background release check.

  Installed Minga builds check `https://packages.mingacode.dev/repo.json` (falling back to the GitHub Releases API) at most once per 24 hours, caching `last_checked_at`, `latest_version`, and `notified_version` in `$XDG_STATE_HOME/minga/update_check.json`. Source builds, development launches, and test runs never contact remote release endpoints.
  """

  alias Minga.Config.Options
  alias Minga.Log
  alias Minga.UserPaths

  @mix_env Mix.env()

  @default_interval_seconds 86_400
  @http_timeout_ms 3_000
  @repo_url "https://packages.mingacode.dev/repo.json"
  @github_url "https://api.github.com/repos/getminga/minga/releases?per_page=5"
  @releases_url "https://github.com/getminga/minga/releases"
  @cache_filename "update_check.json"

  @typedoc "Cached update-check metadata persisted across launches."
  @type cache :: %{
          last_checked_at: integer() | nil,
          latest_version: String.t() | nil,
          notified_version: String.t() | nil
        }

  @typedoc "Metadata returned when a newer release should be shown to the user."
  @type update_info :: %{
          current_version: String.t(),
          latest_version: String.t(),
          upgrade_command: String.t()
        }

  @typedoc "Result of running the update check."
  @type check_result :: {:update_available, update_info()} | :up_to_date | :skipped | :error

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Runs the gated update check and returns whether a newer release should be surfaced.

  Returns `:skipped` when disabled or when the cache is fresh without an un-notified release, `:up_to_date` when no newer version exists or the user was already notified for it, `:error` when remote checks fail, and `{:update_available, info}` when a new release should be announced.
  """
  @spec check(keyword()) :: check_result()
  def check(opts \\ []) do
    if enabled?(opts) do
      run_check(opts)
    else
      :skipped
    end
  end

  @doc """
  Returns whether update checking is allowed for the current build, environment, and config.

  Always returns `false` for non-`:prod` builds, `bin/minga` / `bin/minga-mac` source launches, `MIX_ENV=dev` or `MIX_ENV=test`, non-release runs, when `MINGA_NO_UPDATE_CHECK` is truthy, or when the `:update_check` config option is `false`.
  """
  @spec enabled?(keyword()) :: boolean()
  def enabled?(opts \\ []) do
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)
    options_server = Keyword.get(opts, :options_server, Options.default_server())

    release_build?(opts) and not disabled_by_env?(env) and option_enabled?(options_server)
  end

  @doc """
  Returns whether this process is running an installed release build rather than a source or test launch.
  """
  @spec release_build?(keyword()) :: boolean()
  def release_build?(opts \\ []) do
    build_env = Keyword.get(opts, :build_env, @mix_env)
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)

    build_env == :prod and
      non_empty_env?(env, "RELEASE_ROOT") and
      non_empty_env?(env, "RELEASE_VSN") and
      blank_env?(env, "MINGA_DEV_PROFILE") and
      Map.get(env, "MIX_ENV") not in ["dev", "test"]
  end

  @doc """
  Returns whether `MINGA_NO_UPDATE_CHECK` disables update checking in `env`.
  """
  @spec disabled_by_env?(%{optional(String.t()) => String.t()}) :: boolean()
  def disabled_by_env?(env \\ System.get_env()) when is_map(env) do
    case Map.get(env, "MINGA_NO_UPDATE_CHECK") do
      value when is_binary(value) ->
        String.downcase(String.trim(value)) in ["1", "true", "yes"]

      _other ->
        false
    end
  end

  @doc """
  Parses a Minga version string (`0.1.0-dev.N` or stable semver, with optional leading `v`).
  """
  @spec parse_version(term()) :: {:ok, Version.t()} | :error
  def parse_version(raw) when is_binary(raw) do
    raw
    |> String.trim()
    |> String.trim_leading("v")
    |> Version.parse()
  end

  def parse_version(_other), do: :error

  @doc """
  Compares two version strings per SemVer 2.0 and `docs/RELEASING.md` (`0.1.0-dev.9 < 0.1.0-dev.10 < 0.1.0`).
  """
  @spec compare_versions(term(), term()) :: {:ok, :lt | :eq | :gt} | :error
  def compare_versions(left, right) do
    with {:ok, left_ver} <- parse_version(left),
         {:ok, right_ver} <- parse_version(right) do
      {:ok, Version.compare(left_ver, right_ver)}
    end
  end

  @doc """
  Returns `true` when `candidate` is strictly newer than `current`.
  """
  @spec newer_version?(term(), term()) :: boolean()
  def newer_version?(current, candidate) do
    compare_versions(current, candidate) == {:ok, :lt}
  end

  @doc """
  Returns `true` when `latest` is newer than `current` and has not yet been notified.
  """
  @spec should_notify?(term(), term(), String.t() | nil) :: boolean()
  def should_notify?(current, latest, nil), do: newer_version?(current, latest)

  def should_notify?(current, latest, notified) when is_binary(notified) do
    newer_version?(current, latest) and newer_version?(notified, latest)
  end

  @doc """
  Returns the path to the update check cache JSON file.
  """
  @spec cache_path(keyword()) :: String.t()
  def cache_path(opts \\ []) do
    Keyword.get_lazy(opts, :cache_path, fn ->
      Path.join(UserPaths.state_dir(), @cache_filename)
    end)
  end

  @doc """
  Reads the cached update-check state from disk, returning empty defaults when absent or invalid.
  """
  @spec read_cache(String.t()) :: cache()
  def read_cache(path) when is_binary(path) do
    case File.read(path) do
      {:ok, contents} -> decode_cache(contents)
      {:error, _reason} -> empty_cache()
    end
  end

  @doc """
  Atomically writes the cached update-check state to `path`.
  """
  @spec write_cache(String.t(), cache()) :: :ok | {:error, term()}
  def write_cache(path, cache) when is_binary(path) and is_map(cache) do
    write_json_cache(path, encode_cache(cache))
  end

  @doc """
  Atomically writes an already-encoded JSON-serializable `payload_map` to `path`.
  """
  @spec write_json_cache(String.t(), map()) :: :ok | {:error, term()}
  def write_json_cache(path, payload_map) when is_binary(path) and is_map(payload_map) do
    dir = Path.dirname(path)
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    payload = JSON.encode!(payload_map)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp, payload <> "\n"),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, _reason} = error ->
        File.rm(tmp)
        error
    end
  end

  @doc """
  Returns `true` when the cache is missing `last_checked_at` or its TTL has elapsed.
  """
  @spec stale?(
          %{:last_checked_at => integer() | nil, optional(term()) => term()},
          integer(),
          pos_integer()
        ) :: boolean()
  def stale?(%{last_checked_at: nil}, _now_seconds, _interval_seconds), do: true

  def stale?(%{last_checked_at: checked_at}, now_seconds, interval_seconds)
      when is_integer(checked_at) and is_integer(now_seconds) and is_integer(interval_seconds) do
    age = now_seconds - checked_at
    age < 0 or age >= interval_seconds
  end

  @doc """
  Fetches the latest published Minga version from `repo.json` or the GitHub Releases API fallback.
  """
  @spec fetch_latest_version(keyword()) :: {:ok, String.t()} | {:error, term()}
  def fetch_latest_version(opts \\ []) do
    repo_url = Keyword.get(opts, :repo_url, @repo_url)
    github_url = Keyword.get(opts, :github_url, @github_url)

    case fetch_repo_index(repo_url, opts) do
      {:ok, _version} = ok ->
        ok

      {:error, primary_reason} ->
        Log.debug(
          :editor,
          "UpdateCheck repo.json unavailable (#{inspect(primary_reason)}), trying GitHub fallback"
        )

        fetch_github_release(github_url, opts)
    end
  end

  @doc """
  Returns the platform-appropriate upgrade command for the running Minga installation.
  """
  @spec upgrade_command(keyword()) :: String.t()
  def upgrade_command(opts \\ []) do
    os_type = Keyword.get_lazy(opts, :os_type, &:os.type/0)
    backend = Keyword.get(opts, :backend, :headless)
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)
    release_name = Keyword.get_lazy(opts, :release_name, fn -> Map.get(env, "RELEASE_NAME") end)

    case os_type do
      {:unix, :darwin} ->
        macos_upgrade_command(backend, release_name)

      {:unix, :linux} ->
        os_release = Keyword.get_lazy(opts, :os_release, &read_os_release/0)
        linux_upgrade_command(backend, os_release)

      _other ->
        "Download the latest release from #{@releases_url}"
    end
  end

  @doc """
  Returns the platform-appropriate package-manager upgrade command for `os` (`"linux"` or `"macos"`), parsed `os_release` map/text, and `package_kind` (`:desktop` or `:headless`), or `nil` when no package manager matches.
  """
  @spec package_upgrade_command(
          String.t() | :linux | :macos,
          String.t() | map() | nil,
          :desktop | :headless
        ) ::
          String.t() | nil
  def package_upgrade_command(os, os_release, package_kind)
      when os in ["macos", :macos] and package_kind in [:desktop, :headless] do
    _ = os_release
    if package_kind == :desktop, do: "brew upgrade --cask minga-mac", else: "brew upgrade minga"
  end

  def package_upgrade_command(os, os_release, package_kind)
      when os in ["linux", :linux] and package_kind in [:desktop, :headless] do
    parsed = normalize_os_release(os_release)
    pkg = linux_package_for_kind(package_kind)
    ids = linux_distro_ids(parsed)

    cond do
      Enum.any?(ids, &(&1 in ["arch", "omarchy", "manjaro", "endeavouros", "cachyos", "garuda"])) ->
        "sudo pacman -Syu #{pkg}"

      Enum.any?(ids, &(&1 in ["ubuntu", "debian", "pop", "linuxmint", "neon", "elementary"])) ->
        "sudo apt update && sudo apt install #{pkg}"

      Enum.any?(ids, &(&1 in ["fedora", "rhel", "centos", "rocky", "almalinux", "nobara"])) ->
        "sudo dnf upgrade #{pkg}"

      true ->
        nil
    end
  end

  def package_upgrade_command(_os, _os_release, _package_kind), do: nil

  @doc """
  Returns the package-manager removal command for `os`, `os_release`, and `package_kind`, or `nil` when no package manager matches.
  """
  @spec package_remove_command(
          String.t() | :linux | :macos,
          String.t() | map() | nil,
          :desktop | :headless
        ) ::
          String.t() | nil
  def package_remove_command(os, _os_release, package_kind)
      when os in ["macos", :macos] and package_kind in [:desktop, :headless] do
    if package_kind == :desktop,
      do: "brew uninstall --cask minga-mac",
      else: "brew uninstall minga"
  end

  def package_remove_command(os, os_release, package_kind)
      when os in ["linux", :linux] and package_kind in [:desktop, :headless] do
    parsed = normalize_os_release(os_release)
    pkg = linux_package_for_kind(package_kind)
    ids = linux_distro_ids(parsed)

    cond do
      Enum.any?(ids, &(&1 in ["arch", "omarchy", "manjaro", "endeavouros", "cachyos", "garuda"])) ->
        "sudo pacman -R #{pkg}"

      Enum.any?(ids, &(&1 in ["ubuntu", "debian", "pop", "linuxmint", "neon", "elementary"])) ->
        "sudo apt remove #{pkg}"

      Enum.any?(ids, &(&1 in ["fedora", "rhel", "centos", "rocky", "almalinux", "nobara"])) ->
        "sudo dnf remove #{pkg}"

      true ->
        nil
    end
  end

  def package_remove_command(_os, _os_release, _package_kind), do: nil

  @typedoc "Allowlisted OS package managers supported for remote host upgrade templates."
  @type package_manager :: :dnf | :apt | :pacman | :brew

  @doc """
  Detects the allowlisted package manager for `os` (`"linux"` or `"macos"`) and parsed `os_release` map/text, or `nil` when unknown.
  """
  @spec detect_package_manager(String.t() | :linux | :macos, String.t() | map() | nil) ::
          package_manager() | nil
  def detect_package_manager(os, _os_release) when os in ["macos", :macos], do: :brew

  def detect_package_manager(os, os_release) when os in ["linux", :linux] do
    ids = os_release |> normalize_os_release() |> linux_distro_ids()

    cond do
      Enum.any?(ids, &(&1 in ["arch", "omarchy", "manjaro", "endeavouros", "cachyos", "garuda"])) ->
        :pacman

      Enum.any?(ids, &(&1 in ["ubuntu", "debian", "pop", "linuxmint", "neon", "elementary"])) ->
        :apt

      Enum.any?(ids, &(&1 in ["fedora", "rhel", "centos", "rocky", "almalinux", "nobara"])) ->
        :dnf

      true ->
        nil
    end
  end

  def detect_package_manager(_os, _os_release), do: nil

  @doc """
  Returns the client-owned upgrade-and-restart command template for an allowlisted `{package_manager, package_kind}` pair, or `nil`.
  """
  @spec remote_package_upgrade_command_for(package_manager() | nil, :desktop | :headless | nil) ::
          String.t() | nil
  def remote_package_upgrade_command_for(:dnf, :desktop),
    do: "sudo dnf upgrade minga && systemctl --user restart minga-headless.service"

  def remote_package_upgrade_command_for(:dnf, :headless),
    do: "sudo dnf upgrade minga-headless && systemctl --user restart minga-headless.service"

  def remote_package_upgrade_command_for(:apt, :desktop),
    do:
      "sudo apt update && sudo apt install minga && systemctl --user restart minga-headless.service"

  def remote_package_upgrade_command_for(:apt, :headless),
    do:
      "sudo apt update && sudo apt install minga-headless && systemctl --user restart minga-headless.service"

  def remote_package_upgrade_command_for(:pacman, :desktop),
    do: "sudo pacman -Syu minga && systemctl --user restart minga-headless.service"

  def remote_package_upgrade_command_for(:pacman, :headless),
    do: "sudo pacman -Syu minga-headless && systemctl --user restart minga-headless.service"

  def remote_package_upgrade_command_for(:brew, :desktop),
    do:
      "brew upgrade --cask minga-mac && launchctl kickstart -k \"gui/$(id -u)/com.minga.headless\""

  def remote_package_upgrade_command_for(:brew, :headless),
    do: "brew upgrade minga && launchctl kickstart -k \"gui/$(id -u)/com.minga.headless\""

  def remote_package_upgrade_command_for(_pm, _pkg), do: nil

  @doc """
  Returns the package-manager upgrade command followed by the remote headless service restart command when a package manager matches.
  """
  @spec remote_package_upgrade_command(
          String.t() | :linux | :macos,
          String.t() | map() | nil,
          :desktop | :headless
        ) :: String.t() | nil
  def remote_package_upgrade_command(os, os_release, package_kind) do
    os
    |> detect_package_manager(os_release)
    |> remote_package_upgrade_command_for(package_kind)
  end

  @doc """
  Parses `/etc/os-release` key-value lines into a lowercase map.
  """
  @spec parse_os_release(String.t()) :: %{optional(String.t()) => String.t()}
  def parse_os_release(contents) when is_binary(contents) do
    contents
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      trimmed = String.trim(line)

      if trimmed == "" or String.starts_with?(trimmed, "#") do
        acc
      else
        insert_os_release_pair(acc, trimmed)
      end
    end)
  end

  # ── Private: Check orchestration ────────────────────────────────────────────

  @spec run_check(keyword()) :: check_result()
  defp run_check(opts) do
    current_version = Keyword.get_lazy(opts, :current_version, &Minga.version/0)
    path = cache_path(opts)
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end)
    interval = Keyword.get(opts, :interval_seconds, @default_interval_seconds)
    cache = read_cache(path)

    if stale?(cache, now, interval) do
      refresh_and_evaluate(opts, path, cache, current_version, now)
    else
      evaluate_cached(opts, path, cache, current_version)
    end
  end

  @spec refresh_and_evaluate(keyword(), String.t(), cache(), String.t(), integer()) ::
          check_result()
  defp refresh_and_evaluate(opts, path, cache, current_version, now) do
    case fetch_latest_version(opts) do
      {:ok, latest_version} ->
        updated_cache = %{cache | last_checked_at: now, latest_version: latest_version}
        maybe_notify_and_persist(opts, path, updated_cache, current_version, latest_version)

      {:error, _reason} ->
        :error
    end
  end

  @spec evaluate_cached(keyword(), String.t(), cache(), String.t()) :: check_result()
  defp evaluate_cached(_opts, _path, %{latest_version: nil}, _current_version), do: :skipped

  defp evaluate_cached(opts, path, %{latest_version: latest_version} = cache, current_version) do
    if should_notify?(current_version, latest_version, cache.notified_version) do
      persist_notified(path, cache, latest_version)
      {:update_available, build_update_info(current_version, latest_version, opts)}
    else
      :skipped
    end
  end

  @spec maybe_notify_and_persist(keyword(), String.t(), cache(), String.t(), String.t()) ::
          check_result()
  defp maybe_notify_and_persist(opts, path, cache, current_version, latest_version) do
    if should_notify?(current_version, latest_version, cache.notified_version) do
      persist_notified(path, cache, latest_version)
      {:update_available, build_update_info(current_version, latest_version, opts)}
    else
      persist_cache(path, cache)
      :up_to_date
    end
  end

  @spec persist_notified(String.t(), cache(), String.t()) :: :ok
  defp persist_notified(path, cache, latest_version) do
    persist_cache(path, %{cache | notified_version: latest_version})
  end

  @spec persist_cache(String.t(), cache()) :: :ok
  defp persist_cache(path, cache) do
    case write_cache(path, cache) do
      :ok ->
        :ok

      {:error, reason} ->
        Log.debug(:editor, "Failed to write update check cache #{path}: #{inspect(reason)}")
        :ok
    end
  end

  @spec build_update_info(String.t(), String.t(), keyword()) :: update_info()
  defp build_update_info(current_version, latest_version, opts) do
    %{
      current_version: normalize_version_string(current_version),
      latest_version: normalize_version_string(latest_version),
      upgrade_command: upgrade_command(opts)
    }
  end

  @spec normalize_version_string(String.t()) :: String.t()
  defp normalize_version_string(version) do
    case parse_version(version) do
      {:ok, parsed} -> Version.to_string(parsed)
      :error -> version
    end
  end

  # ── Private: Gating helpers ─────────────────────────────────────────────────

  @spec non_empty_env?(%{optional(String.t()) => String.t()}, String.t()) :: boolean()
  defp non_empty_env?(env, key) do
    case Map.get(env, key) do
      value when is_binary(value) -> String.trim(value) != ""
      _other -> false
    end
  end

  @spec blank_env?(%{optional(String.t()) => String.t()}, String.t()) :: boolean()
  defp blank_env?(env, key), do: not non_empty_env?(env, key)

  @spec option_enabled?(Options.server()) :: boolean()
  defp option_enabled?(options_server) do
    Options.get(options_server, :update_check) != false
  rescue
    _error -> true
  catch
    :exit, _reason -> true
  end

  # ── Private: Cache serialization ────────────────────────────────────────────

  @spec empty_cache() :: cache()
  defp empty_cache do
    %{last_checked_at: nil, latest_version: nil, notified_version: nil}
  end

  @spec decode_cache(String.t()) :: cache()
  defp decode_cache(contents) do
    case JSON.decode(contents) do
      {:ok, map} when is_map(map) ->
        %{
          last_checked_at: decode_timestamp(Map.get(map, "last_checked_at")),
          latest_version: decode_cached_version(Map.get(map, "latest_version")),
          notified_version: decode_cached_version(Map.get(map, "notified_version"))
        }

      _other ->
        empty_cache()
    end
  end

  @doc "Decodes a non-negative integer or ISO8601 timestamp into Unix seconds."
  @spec decode_timestamp(term()) :: integer() | nil
  def decode_timestamp(ts) when is_integer(ts) and ts >= 0, do: ts

  def decode_timestamp(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt)
      {:error, _reason} -> nil
    end
  end

  def decode_timestamp(_other), do: nil

  @spec decode_cached_version(term()) :: String.t() | nil
  defp decode_cached_version(value) when is_binary(value) do
    case parse_version(value) do
      {:ok, version} -> Version.to_string(version)
      :error -> nil
    end
  end

  defp decode_cached_version(_other), do: nil

  @spec encode_cache(cache()) :: map()
  defp encode_cache(cache) do
    %{
      "last_checked_at" => encode_timestamp(cache.last_checked_at),
      "latest_version" => cache.latest_version,
      "notified_version" => cache.notified_version
    }
  end

  @doc "Encodes Unix seconds into an ISO8601 timestamp string."
  @spec encode_timestamp(integer() | nil) :: String.t() | nil
  def encode_timestamp(nil), do: nil

  def encode_timestamp(ts) when is_integer(ts) do
    ts |> DateTime.from_unix!() |> DateTime.to_iso8601()
  end

  # ── Private: HTTP fetch ─────────────────────────────────────────────────────

  @spec fetch_repo_index(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defp fetch_repo_index(url, opts) do
    with {:ok, body} <- http_get_json(url, [{"accept", "application/json"}], opts),
         %{"version" => raw_version} <- body,
         {:ok, parsed} <- parse_version(raw_version) do
      {:ok, Version.to_string(parsed)}
    else
      {:error, _reason} = error -> error
      _invalid -> {:error, :invalid_repo_index}
    end
  end

  @spec fetch_github_release(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defp fetch_github_release(url, opts) do
    headers = [{"accept", "application/vnd.github+json"}]

    case http_get_json(url, headers, opts) do
      {:ok, body} -> extract_github_version(body)
      {:error, _reason} = error -> error
    end
  end

  @spec extract_github_version(term()) :: {:ok, String.t()} | {:error, atom()}
  defp extract_github_version(releases) when is_list(releases) do
    releases
    |> Enum.reject(&match?(%{"draft" => true}, &1))
    |> Enum.reduce([], fn
      %{"tag_name" => tag}, acc ->
        case parse_version(tag) do
          {:ok, parsed} -> [parsed | acc]
          :error -> acc
        end

      _other, acc ->
        acc
    end)
    |> case do
      [] ->
        {:error, :no_releases}

      versions ->
        latest = Enum.max_by(versions, & &1, &(Version.compare(&1, &2) != :lt))
        {:ok, Version.to_string(latest)}
    end
  end

  defp extract_github_version(%{"tag_name" => tag} = release) do
    if Map.get(release, "draft") == true do
      {:error, :no_releases}
    else
      case parse_version(tag) do
        {:ok, parsed} -> {:ok, Version.to_string(parsed)}
        :error -> {:error, :invalid_tag}
      end
    end
  end

  defp extract_github_version(_other), do: {:error, :invalid_github_release}

  @doc "Performs an HTTP GET for JSON with Minga's user-agent and optional `:plug` / `:fetcher`."
  @spec http_get_json(String.t(), [{String.t(), String.t()}], keyword()) ::
          {:ok, term()} | {:error, term()}
  def http_get_json(url, extra_headers, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @http_timeout_ms)
    current_version = Keyword.get_lazy(opts, :current_version, &Minga.version/0)

    request_opts =
      [
        url: url,
        headers: [{"user-agent", "minga/#{current_version}"} | extra_headers],
        receive_timeout: timeout_ms,
        connect_options: [timeout: timeout_ms],
        retry: false,
        max_retries: 0
      ] ++ Keyword.take(opts, [:plug])

    case perform_get(request_opts, opts) do
      {:ok, %{status: 200, body: body}} -> decode_http_body(body)
      {:ok, %{status: status}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec perform_get(keyword(), keyword()) :: {:ok, map()} | {:error, term()}
  defp perform_get(request_opts, opts) do
    case Keyword.get(opts, :fetcher) do
      fetcher when is_function(fetcher, 1) -> fetcher.(request_opts)
      nil -> Req.get(request_opts)
    end
  rescue
    exception -> {:error, exception}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @spec decode_http_body(term()) :: {:ok, term()} | {:error, term()}
  defp decode_http_body(body) when is_map(body) or is_list(body), do: {:ok, body}

  defp decode_http_body(body) when is_binary(body) do
    JSON.decode(body)
  end

  defp decode_http_body(_other), do: {:error, :invalid_body}

  # ── Private: Platform upgrade command ───────────────────────────────────────

  @spec macos_upgrade_command(atom(), String.t() | nil) :: String.t()
  defp macos_upgrade_command(:gui, _release_name), do: "brew upgrade --cask minga-mac"
  defp macos_upgrade_command(_backend, "minga_macos"), do: "brew upgrade --cask minga-mac"
  defp macos_upgrade_command(_backend, _release_name), do: "brew upgrade minga"

  @spec linux_upgrade_command(atom(), String.t() | map() | nil) :: String.t()
  defp linux_upgrade_command(backend, os_release) do
    package_kind = if backend == :gtk, do: :desktop, else: :headless

    package_upgrade_command("linux", os_release, package_kind) ||
      "Download the latest release from #{@releases_url}"
  end

  @spec linux_package_for_kind(:desktop | :headless) :: String.t()
  defp linux_package_for_kind(:desktop), do: "minga"
  defp linux_package_for_kind(:headless), do: "minga-headless"

  @spec normalize_os_release(String.t() | map() | nil) :: map()
  defp normalize_os_release(os_release) when is_binary(os_release),
    do: parse_os_release(os_release)

  defp normalize_os_release(os_release) when is_map(os_release), do: os_release
  defp normalize_os_release(_other), do: %{}

  @spec linux_distro_ids(map()) :: [String.t()]
  defp linux_distro_ids(os_release) do
    id = Map.get(os_release, "id", "")
    id_like = Map.get(os_release, "id_like", "")

    [id | String.split(id_like, ~r/\s+/, trim: true)]
    |> Enum.map(&String.downcase/1)
    |> Enum.reject(&(&1 == ""))
  end

  @spec read_os_release() :: %{optional(String.t()) => String.t()} | nil
  defp read_os_release do
    case File.read("/etc/os-release") do
      {:ok, contents} -> parse_os_release(contents)
      {:error, _reason} -> nil
    end
  end

  @spec insert_os_release_pair(map(), String.t()) :: map()
  defp insert_os_release_pair(acc, line) do
    case String.split(line, "=", parts: 2) do
      [key, value] ->
        Map.put(acc, String.downcase(String.trim(key)), strip_quotes(String.trim(value)))

      _other ->
        acc
    end
  end

  @spec strip_quotes(String.t()) :: String.t()
  defp strip_quotes(<<"\"", rest::binary>>) do
    String.trim_trailing(rest, "\"")
  end

  defp strip_quotes(<<"'", rest::binary>>) do
    String.trim_trailing(rest, "'")
  end

  defp strip_quotes(value), do: value
end
