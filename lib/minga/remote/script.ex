defmodule Minga.Remote.Script do
  @moduledoc """
  Generates idempotent POSIX `sh` bootstrap, upgrade, service, and log commands, and parses remote probe and handshake outputs.
  """

  alias Minga.Distribution.Cookie
  alias Minga.UpdateCheck

  @download_failed_exit_code 42
  @default_log_lines 100

  @typedoc "Detected target of the remote headless daemon service definition."
  @type service_target :: :tarball | :package_manager | :custom | :none

  @typedoc "Package-manager installation details detected on a remote host."
  @type package_manager_info :: %{
          package: :desktop | :headless,
          command: String.t(),
          remove_command: String.t() | nil,
          os: String.t()
        }

  @typedoc "Resolved install ownership classification for a probed remote host."
  @type install_ownership ::
          :tarball
          | {:package_manager, package_manager_info()}
          | {:custom_service, String.t()}
          | :unknown

  @type probe_info :: %{
          required(:os) => String.t(),
          required(:arch) => String.t(),
          required(:libc) => String.t(),
          required(:private_ip) => String.t() | nil,
          required(:home) => String.t(),
          required(:data_dir) => String.t(),
          required(:config_dir) => String.t(),
          required(:state_dir) => String.t(),
          optional(:service_exec) => String.t() | nil,
          optional(:service_target) => service_target(),
          optional(:package_installed?) => boolean(),
          optional(:gtk_installed?) => boolean(),
          optional(:os_id) => String.t() | nil,
          optional(:os_id_like) => String.t() | nil
        }

  @type handshake :: %{
          node: node(),
          cookie: atom(),
          version: String.t(),
          remote_api_version: pos_integer()
        }

  @doc "Exit code emitted by the remote bootstrap script when outbound download fails so local streaming fallback runs."
  @spec download_failed_exit_code() :: pos_integer()
  def download_failed_exit_code, do: @download_failed_exit_code

  @doc "Returns the POSIX `sh` script that probes OS, architecture, libc, private IP, and XDG directories."
  @spec probe_script() :: String.t()
  def probe_script do
    """
    set -eu
    os_raw=$(uname -s)
    arch_raw=$(uname -m)
    case "$os_raw" in
      Linux) os="linux" ;;
      Darwin) os="macos" ;;
      *) os=$(printf '%s' "$os_raw" | tr '[:upper:]' '[:lower:]') ;;
    esac
    case "$arch_raw" in
      x86_64|amd64) arch="x86_64" ;;
      aarch64|arm64) arch="aarch64" ;;
      *) arch="$arch_raw" ;;
    esac
    libc="unknown"
    if [ "$os" = "macos" ]; then
      libc="system"
    elif [ "$os" = "linux" ]; then
      if getconf GNU_LIBC_VERSION >/dev/null 2>&1; then
        libc="glibc"
      elif ls /lib/ld-musl-*.so* >/dev/null 2>&1 || ls /usr/lib/ld-musl-*.so* >/dev/null 2>&1; then
        libc="musl"
      else
        ldd_out=$(ldd --version 2>&1 || true)
        case "$ldd_out" in
          *musl*) libc="musl" ;;
          *GLIBC*|*"GNU libc"*) libc="glibc" ;;
        esac
      fi
    fi
    private_ip=""
    if command -v tailscale >/dev/null 2>&1; then
      private_ip=$(tailscale ip -4 2>/dev/null | head -n 1 || true)
    fi
    if [ -z "$private_ip" ] && [ "$os" = "linux" ]; then
      if command -v ip >/dev/null 2>&1; then
        private_ip=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -E '^(10\\.|172\\.(1[6-9]|2[0-9]|3[0-1])\\.|192\\.168\\.|100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.)' | head -n 1 || true)
      fi
      if [ -z "$private_ip" ] && command -v hostname >/dev/null 2>&1; then
        for cand in $(hostname -I 2>/dev/null || true); do
          case "$cand" in
            10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*)
              private_ip="$cand"
              break
              ;;
          esac
        done
      fi
    elif [ -z "$private_ip" ] && [ "$os" = "macos" ]; then
      if command -v ifconfig >/dev/null 2>&1; then
        private_ip=$(ifconfig 2>/dev/null | awk '/inet / {print $2}' | grep -E '^(10\\.|172\\.(1[6-9]|2[0-9]|3[0-1])\\.|192\\.168\\.|100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.)' | head -n 1 || true)
      fi
    fi
    data_dir="${XDG_DATA_HOME:-$HOME/.local/share}/minga"
    config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/minga"
    state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/minga"
    service_exec=""
    service_target="none"
    package_installed="0"
    gtk_installed="0"
    os_id=""
    os_id_like=""
    if [ "$os" = "linux" ]; then
      if command -v systemctl >/dev/null 2>&1; then
        effective_exec=$(systemctl --user show -p ExecStart --value minga-headless.service 2>/dev/null || true)
        if [ -n "$effective_exec" ]; then
          service_exec=$(printf '%s' "$effective_exec" | awk '{for (i=1; i<=NF; i++) {if ($i ~ /^path=/) {s=substr($i, 6); sub(/;$/, "", s); print s; exit}}}')
        fi
      fi
      if [ -z "$service_exec" ]; then
        unit_path="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/minga-headless.service"
        if [ -f "$unit_path" ]; then
          raw_exec=$(awk -F= '/^ExecStart=/ {sub(/^ExecStart=/, ""); print; exit}' "$unit_path" 2>/dev/null || true)
          raw_exec=$(printf '%s' "$raw_exec" | sed 's/^[-@+!:[:space:]]*//')
          case "$raw_exec" in
            '"'*) service_exec=$(printf '%s' "$raw_exec" | sed 's/^"//; s/".*//') ;;
            *) service_exec=$(printf '%s' "$raw_exec" | awk '{print $1}') ;;
          esac
        fi
      fi
      if [ -d /usr/lib/minga ]; then
        package_installed="1"
      elif command -v rpm >/dev/null 2>&1 && (rpm -q minga >/dev/null 2>&1 || rpm -q minga-headless >/dev/null 2>&1); then
        package_installed="1"
      elif command -v dpkg-query >/dev/null 2>&1 && (dpkg-query -W -f='${Status}' minga 2>/dev/null | grep -q "install ok installed" || dpkg-query -W -f='${Status}' minga-headless 2>/dev/null | grep -q "install ok installed"); then
        package_installed="1"
      elif command -v pacman >/dev/null 2>&1 && (pacman -Q minga >/dev/null 2>&1 || pacman -Q minga-headless >/dev/null 2>&1); then
        package_installed="1"
      fi
      for renderer in /usr/lib/minga/lib/minga-*/priv/minga-renderer-gtk; do
        if [ -e "$renderer" ]; then
          gtk_installed="1"
          break
        fi
      done
      if [ "$gtk_installed" = "0" ]; then
        if command -v rpm >/dev/null 2>&1 && rpm -q minga >/dev/null 2>&1; then
          gtk_installed="1"
        elif command -v dpkg-query >/dev/null 2>&1 && dpkg-query -W -f='${Status}' minga 2>/dev/null | grep -q "install ok installed"; then
          gtk_installed="1"
        elif command -v pacman >/dev/null 2>&1 && pacman -Q minga >/dev/null 2>&1; then
          gtk_installed="1"
        fi
      fi
      if [ -r /etc/os-release ]; then
        os_id=$(awk -F= '/^ID=/ {sub(/^ID=/, ""); gsub(/^"|"$/, ""); gsub(/^'"'"'|'"'"'$/, ""); print; exit}' /etc/os-release 2>/dev/null || true)
        os_id_like=$(awk -F= '/^ID_LIKE=/ {sub(/^ID_LIKE=/, ""); gsub(/^"|"$/, ""); gsub(/^'"'"'|'"'"'$/, ""); print; exit}' /etc/os-release 2>/dev/null || true)
      fi
    elif [ "$os" = "macos" ]; then
      plist_path="$HOME/Library/LaunchAgents/com.minga.headless.plist"
      if [ -f "$plist_path" ]; then
        service_exec=$(awk 'index($0, "<key>ProgramArguments</key>"){f=1; next} f && index($0, "<string>"){s=$0; sub(/^.*<string>/, "", s); p=index(s, "</string>"); if (p > 0) s=substr(s, 1, p-1); print s; exit}' "$plist_path" 2>/dev/null || true)
      fi
    fi
    if [ -n "$service_exec" ]; then
      case "$service_exec" in
        "$data_dir"/server/*) service_target="tarball" ;;
        /usr/bin/minga|/usr/lib/minga/*|/opt/homebrew/*|/usr/local/Cellar/*|/usr/local/bin/minga|/Applications/Minga.app/*)
          service_target="package_manager"
          ;;
        *) service_target="custom" ;;
      esac
    fi
    if [ "$os" = "macos" ]; then
      case "$service_exec" in
        /Applications/Minga.app/*)
          package_installed="1"
          gtk_installed="1"
          ;;
        /opt/homebrew/*|/usr/local/Cellar/*|/usr/local/bin/minga)
          package_installed="1"
          gtk_installed="0"
          ;;
        *)
          if [ -d /Applications/Minga.app ]; then
            package_installed="1"
            gtk_installed="1"
          elif [ -d /opt/homebrew/Cellar/minga ] || [ -d /usr/local/Cellar/minga ]; then
            package_installed="1"
            gtk_installed="0"
          fi
          ;;
      esac
    fi
    printf 'os=%s\\narch=%s\\nlibc=%s\\nprivate_ip=%s\\nhome=%s\\ndata_dir=%s\\nconfig_dir=%s\\nstate_dir=%s\\nservice_exec=%s\\nservice_target=%s\\npackage_installed=%s\\ngtk_installed=%s\\nos_id=%s\\nos_id_like=%s\\n' \\
      "$os" "$arch" "$libc" "$private_ip" "$HOME" "$data_dir" "$config_dir" "$state_dir" "$service_exec" "$service_target" "$package_installed" "$gtk_installed" "$os_id" "$os_id_like"
    """
  end

  @doc "Parses key=value lines emitted by `probe_script/0`."
  @spec parse_probe_output(String.t()) :: {:ok, probe_info()} | {:error, term()}
  def parse_probe_output(output) when is_binary(output) do
    values =
      output
      |> String.split(~r/\r?\n/, trim: true)
      |> Enum.reduce(%{}, fn line, acc ->
        case String.split(line, "=", parts: 2) do
          [key, value] -> Map.put(acc, key, String.trim(value))
          _other -> acc
        end
      end)

    with {:ok, os} <- fetch_non_empty(values, "os"),
         {:ok, arch} <- fetch_non_empty(values, "arch"),
         {:ok, libc} <- fetch_non_empty(values, "libc"),
         {:ok, home} <- fetch_non_empty(values, "home"),
         {:ok, data_dir} <- fetch_non_empty(values, "data_dir"),
         {:ok, config_dir} <- fetch_non_empty(values, "config_dir"),
         {:ok, state_dir} <- fetch_non_empty(values, "state_dir") do
      {:ok,
       %{
         os: os,
         arch: arch,
         libc: libc,
         private_ip: normalize_optional_ip(Map.get(values, "private_ip")),
         home: home,
         data_dir: data_dir,
         config_dir: config_dir,
         state_dir: state_dir,
         service_exec: normalize_optional_string(Map.get(values, "service_exec")),
         service_target: parse_service_target(Map.get(values, "service_target")),
         package_installed?: Map.get(values, "package_installed") == "1",
         gtk_installed?: Map.get(values, "gtk_installed") == "1",
         os_id: normalize_optional_string(Map.get(values, "os_id")),
         os_id_like: normalize_optional_string(Map.get(values, "os_id_like"))
       }}
    else
      :error -> {:error, {:invalid_probe_output, String.trim(output)}}
    end
  end

  @doc """
  Classifies whether a probed remote host is managed by Minga's tarball layout, an OS package manager, or a custom service unit.
  """
  @spec install_ownership(probe_info()) :: install_ownership()
  def install_ownership(probe) when is_map(probe) do
    service_target = Map.get(probe, :service_target, :none)
    package_installed? = Map.get(probe, :package_installed?, false)
    service_exec = Map.get(probe, :service_exec)

    cond do
      service_target == :tarball ->
        :tarball

      service_target == :package_manager or (service_target == :none and package_installed?) ->
        {:package_manager, package_manager_info(probe)}

      service_target == :custom and is_binary(service_exec) and service_exec != "" ->
        {:custom_service, service_exec}

      true ->
        :unknown
    end
  end

  @doc false
  @spec package_manager_info(probe_info()) :: package_manager_info()
  def package_manager_info(probe) do
    os = Map.get(probe, :os, "linux")
    package_kind = if Map.get(probe, :gtk_installed?, false), do: :desktop, else: :headless

    os_release = %{
      "id" => Map.get(probe, :os_id) || "",
      "id_like" => Map.get(probe, :os_id_like) || ""
    }

    fallback_cmd =
      if os == "macos" do
        "Update Minga via your package manager and restart com.minga.headless"
      else
        "Update #{if(package_kind == :desktop, do: "minga", else: "minga-headless")} via your package manager && systemctl --user restart minga-headless.service"
      end

    %{
      package: package_kind,
      command:
        UpdateCheck.remote_package_upgrade_command(os, os_release, package_kind) || fallback_cmd,
      remove_command: UpdateCheck.package_remove_command(os, os_release, package_kind),
      os: os
    }
  end

  @doc "Validates a private network IP (rejecting wildcard addresses like `0.0.0.0` and `::`) and formats it for `-kernel inet_dist_use_interface`."
  @spec format_inet_dist_interface(String.t()) :: {:ok, String.t()} | {:error, term()}
  def format_inet_dist_interface(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(String.trim(ip))) do
      {:ok, {0, 0, 0, 0}} ->
        {:error, :wildcard_ip_forbidden}

      {:ok, {0, 0, 0, 0, 0, 0, 0, 0}} ->
        {:error, :wildcard_ip_forbidden}

      {:ok, tuple} ->
        elements = tuple |> Tuple.to_list() |> Enum.map_join(",", &Integer.to_string/1)
        {:ok, "{#{elements}}"}

      {:error, :einval} ->
        {:error, {:invalid_ip_address, ip}}
    end
  end

  @doc "Renders the Linux systemd user service unit pinning distribution and EPMD to `private_ip`."
  @spec systemd_unit(map()) :: {:ok, String.t()} | {:error, term()}
  def systemd_unit(%{
        private_ip: ip,
        server_dir: server_dir,
        cookie_file: cookie_file
      }) do
    with {:ok, dist_tuple} <- format_inet_dist_interface(ip) do
      unit = """
      [Unit]
      Description=Minga headless agent daemon
      After=network-online.target
      Wants=network-online.target

      [Service]
      Type=simple
      ExecStart=#{server_dir}/current/launchers/minga --headless --name minga_server@#{ip} --cookie-file #{cookie_file}
      WorkingDirectory=%h
      Restart=on-failure
      RestartSec=5
      TimeoutStopSec=30
      Environment=MIX_ENV=prod
      Environment=ERL_EPMD_ADDRESS=#{ip}
      Environment=MINGA_DIST_INTERFACE=#{ip}
      Environment="ELIXIR_ERL_OPTIONS=-kernel inet_dist_use_interface #{dist_tuple}"

      [Install]
      WantedBy=default.target
      """

      {:ok, unit}
    end
  end

  @doc "Renders the macOS launchd user agent plist pinning distribution and EPMD to `private_ip`."
  @spec launchd_plist(map()) :: {:ok, String.t()} | {:error, term()}
  def launchd_plist(%{
        private_ip: ip,
        server_dir: server_dir,
        cookie_file: cookie_file,
        home: home,
        data_dir: data_dir
      }) do
    with {:ok, dist_tuple} <- format_inet_dist_interface(ip) do
      plist = """
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
        <key>Label</key>
        <string>com.minga.headless</string>
        <key>ProgramArguments</key>
        <array>
          <string>#{server_dir}/current/launchers/minga</string>
          <string>--headless</string>
          <string>--name</string>
          <string>minga_server@#{ip}</string>
          <string>--cookie-file</string>
          <string>#{cookie_file}</string>
        </array>
        <key>WorkingDirectory</key>
        <string>#{home}</string>
        <key>EnvironmentVariables</key>
        <dict>
          <key>MIX_ENV</key>
          <string>prod</string>
          <key>ERL_EPMD_ADDRESS</key>
          <string>#{ip}</string>
          <key>MINGA_DIST_INTERFACE</key>
          <string>#{ip}</string>
          <key>ELIXIR_ERL_OPTIONS</key>
          <string>-kernel inet_dist_use_interface #{dist_tuple}</string>
        </dict>
        <key>KeepAlive</key>
        <true/>
        <key>RunAtLoad</key>
        <true/>
        <key>StandardOutPath</key>
        <string>#{data_dir}/minga-headless.out.log</string>
        <key>StandardErrorPath</key>
        <string>#{data_dir}/minga-headless.err.log</string>
      </dict>
      </plist>
      """

      {:ok, plist}
    end
  end

  @doc """
  Generates the idempotent POSIX `sh` script for `setup` or `upgrade` staging.

  `opts`:
    * `:mode` - `:setup` or `:upgrade`
    * `:os` - `"linux"` or `"macos"`
    * `:version` - target release version string
    * `:sha256` - expected 64-char hex SHA256 digest
    * `:source_mode` - `:download` or `:stdin`
    * `:download_url` - HTTPS URL when `:source_mode` is `:download`
    * `:private_ip` - private network IP to pin distribution and EPMD to
    * `:home`, `:data_dir`, `:config_dir`, `:state_dir` - probed remote paths
  """
  @spec bootstrap_script(map()) :: {:ok, String.t()} | {:error, term()}
  def bootstrap_script(
        %{
          mode: mode,
          os: os,
          version: version,
          sha256: sha256,
          source_mode: source_mode,
          private_ip: ip,
          home: home,
          data_dir: data_dir,
          config_dir: config_dir,
          state_dir: state_dir
        } = params
      )
      when mode in [:setup, :upgrade] and os in ["linux", "macos"] and
             source_mode in [:download, :stdin] do
    server_dir = Path.join(data_dir, "server")
    cookie_file = Path.join(state_dir, "cookie")

    with :ok <- validate_safe_version(version),
         :ok <- validate_sha256(sha256),
         {:ok, service_block} <-
           build_service_block(mode, os, %{
             private_ip: ip,
             server_dir: server_dir,
             cookie_file: cookie_file,
             home: home,
             data_dir: data_dir,
             config_dir: config_dir
           }) do
      acquire_block = acquire_tarball_block(source_mode, Map.get(params, :download_url))

      script = """
      set -eu
      version=#{sh_quote(version)}
      expected_sha=#{sh_quote(sha256)}
      server_dir=#{sh_quote(server_dir)}
      state_dir=#{sh_quote(state_dir)}
      cookie_file=#{sh_quote(cookie_file)}
      private_ip=#{sh_quote(ip)}
      node_name="minga_server@$private_ip"
      target_dir="$server_dir/$version"

      mkdir -p "$server_dir"
      mkdir -p "$state_dir"
      chmod 700 "$state_dir"

      sha256_of() {
        if command -v sha256sum >/dev/null 2>&1; then
          sha256sum "$1" | awk '{print $1}'
        elif command -v shasum >/dev/null 2>&1; then
          shasum -a 256 "$1" | awk '{print $1}'
        elif command -v openssl >/dev/null 2>&1; then
          openssl dgst -sha256 "$1" | awk '{print $NF}'
        else
          echo "No sha256 tool found (sha256sum, shasum, or openssl required)" >&2
          return 1
        fi
      }

      release_changed=0
      prev_target=$(readlink "$server_dir/current" 2>/dev/null || true)

      if [ ! -f "$target_dir/releases/start_erl.data" ] || [ ! -x "$target_dir/launchers/minga" ]; then
        tmp_tar="$server_dir/.tmp-$version-$$.tar.gz"
        staging="$server_dir/.staging-$version-$$"
        cleanup_tmp() {
          rm -f "$tmp_tar"
          rm -rf "$staging"
        }
        trap cleanup_tmp EXIT
      #{acquire_block}
        actual_sha=$(sha256_of "$tmp_tar")
        if [ "$actual_sha" != "$expected_sha" ]; then
          echo "SHA256 mismatch for Minga $version: expected $expected_sha, got $actual_sha" >&2
          exit 1
        fi
        rm -rf "$staging"
        mkdir -p "$staging"
        tar -xzf "$tmp_tar" -C "$staging"
        if [ ! -x "$staging/minga/launchers/minga" ] || [ ! -f "$staging/minga/releases/start_erl.data" ]; then
          echo "Unpacked archive is missing minga/launchers/minga or releases/start_erl.data" >&2
          exit 1
        fi
        rm -rf "$target_dir"
        mv "$staging/minga" "$target_dir"
        rm -f "$tmp_tar"
        rm -rf "$staging"
        trap - EXIT
        release_changed=1
      fi

      ln -sfn "$version" "$server_dir/current"
      if [ "$prev_target" != "$version" ]; then
        release_changed=1
      fi

      # Prune old release directories, keeping current and at most one previous version.
      kept_previous=""
      for entry in $(ls -1t "$server_dir" 2>/dev/null || true); do
        case "$entry" in
          current|.*) continue ;;
        esac
        if [ ! -d "$server_dir/$entry" ]; then
          continue
        fi
        if [ "$entry" = "$version" ]; then
          continue
        fi
        if [ -n "$prev_target" ] && [ "$entry" = "$(basename "$prev_target")" ] && [ -z "$kept_previous" ]; then
          kept_previous="$entry"
          continue
        fi
        if [ -z "$kept_previous" ]; then
          kept_previous="$entry"
          continue
        fi
        rm -rf "$server_dir/$entry"
      done

      if [ ! -s "$cookie_file" ]; then
        tmp_cookie="$cookie_file.tmp.$$"
        (
          umask 077
          if command -v openssl >/dev/null 2>&1; then
            openssl rand -hex 32 | tr -d '\\n' > "$tmp_cookie"
          else
            LC_ALL=C od -An -N32 -tx1 /dev/urandom | tr -d ' \\n' > "$tmp_cookie"
          fi
        )
        chmod 600 "$tmp_cookie"
        mv -f "$tmp_cookie" "$cookie_file"
      else
        chmod 600 "$cookie_file"
      fi
      cookie=$(tr -d '[:space:]' < "$cookie_file")

      #{service_block}

      remote_api_version=$(RELEASE_DISTRIBUTION=none RELEASE_COOKIE="$cookie" "$server_dir/current/bin/minga" eval 'IO.puts(MingaAgent.RemoteAPI.remote_api_version())' 2>/dev/null | tail -n 1 || echo "1")
      case "$remote_api_version" in
        ''|*[!0-9]*) remote_api_version="1" ;;
      esac

      printf '{"node":"%s","cookie":"%s","version":"%s","remote_api_version":%s}\\n' \
        "$node_name" "$cookie" "$version" "$remote_api_version"
      """

      {:ok, script}
    end
  end

  @doc "Parses and validates the single JSON handshake line emitted by the remote bootstrap script."
  @spec parse_handshake(String.t()) :: {:ok, handshake()} | {:error, term()}
  def parse_handshake(output) when is_binary(output) do
    candidates =
      output
      |> String.split(~r/\r?\n/, trim: true)
      |> Enum.reverse()
      |> Enum.filter(&String.starts_with?(String.trim(&1), "{"))

    case Enum.find_value(candidates, &decode_handshake_line/1) do
      {:ok, handshake} -> {:ok, handshake}
      {:error, _reason} = error -> error
      nil -> {:error, {:missing_handshake, String.trim(output)}}
    end
  end

  @doc "Returns the POSIX `sh` command to restart the remote headless daemon."
  @spec restart_script() :: String.t()
  def restart_script do
    """
    set -eu
    if [ "$(uname -s)" = "Darwin" ]; then
      uid=$(id -u)
      plist="$HOME/Library/LaunchAgents/com.minga.headless.plist"
      launchctl kickstart -k "gui/$uid/com.minga.headless" >/dev/null 2>&1 || {
        launchctl bootstrap "gui/$uid" "$plist"
        launchctl kickstart -k "gui/$uid/com.minga.headless"
      }
    else
      systemctl --user daemon-reload
      systemctl --user restart minga-headless.service
    fi
    """
  end

  @doc "Returns the POSIX `sh` command to stop the remote headless daemon."
  @spec stop_script() :: String.t()
  def stop_script do
    """
    set -eu
    if [ "$(uname -s)" = "Darwin" ]; then
      uid=$(id -u)
      launchctl bootout "gui/$uid/com.minga.headless" >/dev/null 2>&1 || true
    else
      systemctl --user stop minga-headless.service
    fi
    """
  end

  @doc "Starts the staged release only when the service manager confirms the old daemon has exited."
  @spec start_if_stopped_script(String.t()) :: String.t()
  def start_if_stopped_script("linux") do
    """
    set -eu
    state=$(systemctl --user show --property=ActiveState --value minga-headless.service)
    case "$state" in
      inactive|failed) systemctl --user start minga-headless.service ;;
      *) echo 'Daemon still running or draining. Check remote status before retrying.' >&2; exit 1 ;;
    esac
    """
  end

  def start_if_stopped_script("macos") do
    """
    set -eu
    service="gui/$(id -u)/com.minga.headless"
    status=$(launchctl print "$service")
    if printf '%s\\n' "$status" | grep -Eq '^[[:space:]]*state = (not running|exited|waiting)$'; then
      launchctl kickstart "$service"
    else
      echo 'Daemon still running or draining. Check remote status before retrying.' >&2
      exit 1
    fi
    """
  end

  @doc "Returns the POSIX `sh` command to start/restart the newly flipped release after an upgrade drain."
  @spec start_after_upgrade_script(String.t()) :: String.t()
  def start_after_upgrade_script("linux") do
    """
    set -eu
    systemctl --user restart minga-headless.service
    """
  end

  def start_after_upgrade_script("macos") do
    """
    set -eu
    uid=$(id -u)
    plist="$HOME/Library/LaunchAgents/com.minga.headless.plist"
    if launchctl print "gui/$uid/com.minga.headless" >/dev/null 2>&1; then
      launchctl kickstart -k "gui/$uid/com.minga.headless"
    else
      launchctl bootstrap "gui/$uid" "$plist"
      launchctl enable "gui/$uid/com.minga.headless" >/dev/null 2>&1 || true
      launchctl kickstart -k "gui/$uid/com.minga.headless"
    fi
    """
  end

  @doc "Returns the POSIX `sh` command to tail remote daemon logs."
  @spec logs_script(keyword()) :: String.t()
  def logs_script(opts \\ []) do
    lines = Keyword.get(opts, :lines, @default_log_lines)
    follow? = Keyword.get(opts, :follow?, false)
    follow_flag = if follow?, do: " -f", else: ""

    """
    set -eu
    data_dir="${XDG_DATA_HOME:-$HOME/.local/share}/minga"
    if [ "$(uname -s)" = "Linux" ] && command -v journalctl >/dev/null 2>&1 && systemctl --user status minga-headless.service >/dev/null 2>&1; then
      exec journalctl --user -u minga-headless.service -n #{lines}#{follow_flag} --no-pager
    fi
    for candidate in "$data_dir/minga.log" "$data_dir/minga-headless.err.log" "$data_dir/minga-headless.out.log"; do
      if [ -f "$candidate" ]; then
        exec tail -n #{lines}#{follow_flag} "$candidate"
      fi
    done
    echo "No remote Minga daemon logs found in journald or $data_dir" >&2
    exit 1
    """
  end

  @spec acquire_tarball_block(:download | :stdin, String.t() | nil) :: String.t()
  defp acquire_tarball_block(:stdin, _url) do
    "  cat > \"$tmp_tar\""
  end

  defp acquire_tarball_block(:download, url) when is_binary(url) do
    quoted_url = sh_quote(url)

    """
      if command -v curl >/dev/null 2>&1; then
        curl -fsSL #{quoted_url} -o "$tmp_tar" || exit #{@download_failed_exit_code}
      elif command -v wget >/dev/null 2>&1; then
        wget -qO "$tmp_tar" #{quoted_url} || exit #{@download_failed_exit_code}
      else
        exit #{@download_failed_exit_code}
      fi
    """
  end

  @spec build_service_block(:setup | :upgrade, String.t(), map()) ::
          {:ok, String.t()} | {:error, term()}
  defp build_service_block(:upgrade, _os, _opts), do: {:ok, "# Upgrade staging only"}

  defp build_service_block(:setup, "linux", %{config_dir: config_dir} = opts) do
    with {:ok, unit} <- systemd_unit(opts) do
      systemd_dir = Path.join([Path.dirname(config_dir), "systemd", "user"])
      unit_path = Path.join(systemd_dir, "minga-headless.service")

      block = """
      systemd_dir=#{sh_quote(systemd_dir)}
      unit_path=#{sh_quote(unit_path)}
      mkdir -p "$systemd_dir"
      unit_tmp="$unit_path.tmp.$$"
      cat <<'MINGA_UNIT_EOF' > "$unit_tmp"
      #{String.trim_trailing(unit)}
      MINGA_UNIT_EOF
      unit_changed=0
      if [ ! -f "$unit_path" ] || ! cmp -s "$unit_tmp" "$unit_path"; then
        mv -f "$unit_tmp" "$unit_path"
        unit_changed=1
      else
        rm -f "$unit_tmp"
      fi
      systemctl --user daemon-reload >&2
      systemctl --user enable minga-headless.service >&2
      if command -v loginctl >/dev/null 2>&1; then
        loginctl enable-linger "$USER" >&2 2>/dev/null || true
      fi
      if [ "$unit_changed" -eq 1 ] || [ "$release_changed" -eq 1 ]; then
        systemctl --user restart minga-headless.service >&2
      else
        systemctl --user start minga-headless.service >&2
      fi
      """

      {:ok, block}
    end
  end

  defp build_service_block(:setup, "macos", %{home: home} = opts) do
    with {:ok, plist} <- launchd_plist(opts) do
      agents_dir = Path.join([home, "Library", "LaunchAgents"])
      plist_path = Path.join(agents_dir, "com.minga.headless.plist")

      block = """
      agents_dir=#{sh_quote(agents_dir)}
      plist_path=#{sh_quote(plist_path)}
      mkdir -p "$agents_dir"
      plist_tmp="$plist_path.tmp.$$"
      cat <<'MINGA_PLIST_EOF' > "$plist_tmp"
      #{String.trim_trailing(plist)}
      MINGA_PLIST_EOF
      plist_changed=0
      if [ ! -f "$plist_path" ] || ! cmp -s "$plist_tmp" "$plist_path"; then
        mv -f "$plist_tmp" "$plist_path"
        plist_changed=1
      else
        rm -f "$plist_tmp"
      fi
      uid=$(id -u)
      if [ "$plist_changed" -eq 1 ] || [ "$release_changed" -eq 1 ] || ! launchctl print "gui/$uid/com.minga.headless" >/dev/null 2>&1; then
        launchctl bootout "gui/$uid/com.minga.headless" >&2 2>/dev/null || true
        launchctl bootstrap "gui/$uid" "$plist_path" >&2
        launchctl enable "gui/$uid/com.minga.headless" >&2 2>/dev/null || true
        launchctl kickstart -k "gui/$uid/com.minga.headless" >&2
      fi
      """

      {:ok, block}
    end
  end

  @spec decode_handshake_line(String.t()) :: {:ok, handshake()} | {:error, term()} | nil
  defp decode_handshake_line(line) do
    case JSON.decode(line) do
      {:ok,
       %{
         "node" => node_str,
         "cookie" => cookie_str,
         "version" => version,
         "remote_api_version" => api_version
       }} ->
        validate_handshake_fields(node_str, cookie_str, version, api_version)

      {:ok, _other_map} ->
        nil

      {:error, _reason} ->
        nil
    end
  end

  @spec validate_handshake_fields(term(), term(), term(), term()) ::
          {:ok, handshake()} | {:error, term()}
  defp validate_handshake_fields(node_str, cookie_str, version, api_version)
       when is_binary(node_str) and is_binary(cookie_str) and is_binary(version) and
              version != "" and is_integer(api_version) and api_version > 0 do
    with {:ok, node_atom} <- parse_node_name(node_str),
         {:ok, cookie_atom} <- Cookie.to_atom(cookie_str) do
      {:ok,
       %{
         node: node_atom,
         cookie: cookie_atom,
         version: version,
         remote_api_version: api_version
       }}
    else
      {:error, reason} -> {:error, {:invalid_handshake, reason}}
    end
  end

  defp validate_handshake_fields(node_str, _cookie, version, api_version) do
    {:error,
     {:invalid_handshake, %{node: node_str, version: version, remote_api_version: api_version}}}
  end

  @spec parse_node_name(String.t()) :: {:ok, node()} | {:error, :invalid_node_name}
  defp parse_node_name(name) do
    if byte_size(name) <= 255 and Regex.match?(~r/^[A-Za-z0-9_.@-]+$/, name) do
      {:ok, :erlang.binary_to_atom(name, :utf8)}
    else
      {:error, :invalid_node_name}
    end
  end

  @spec validate_safe_version(String.t()) :: :ok | {:error, :invalid_version}
  defp validate_safe_version(version) when is_binary(version) do
    if Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/, version) do
      :ok
    else
      {:error, :invalid_version}
    end
  end

  @spec validate_sha256(String.t()) :: :ok | {:error, :invalid_sha256}
  defp validate_sha256(sha256) when is_binary(sha256) do
    if Regex.match?(~r/^[0-9a-f]{64}$/, sha256), do: :ok, else: {:error, :invalid_sha256}
  end

  @spec fetch_non_empty(map(), String.t()) :: {:ok, String.t()} | :error
  defp fetch_non_empty(map, key) do
    case Map.get(map, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _other -> :error
    end
  end

  @spec normalize_optional_ip(String.t() | nil) :: String.t() | nil
  defp normalize_optional_ip(nil), do: nil
  defp normalize_optional_ip(""), do: nil
  defp normalize_optional_ip(ip), do: ip

  @spec normalize_optional_string(String.t() | nil) :: String.t() | nil
  defp normalize_optional_string(nil), do: nil
  defp normalize_optional_string(""), do: nil
  defp normalize_optional_string(value), do: value

  @spec parse_service_target(String.t() | nil) :: service_target()
  defp parse_service_target("tarball"), do: :tarball
  defp parse_service_target("package_manager"), do: :package_manager
  defp parse_service_target("custom"), do: :custom
  defp parse_service_target(_other), do: :none

  @spec sh_quote(String.t()) :: String.t()
  defp sh_quote(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end
end
