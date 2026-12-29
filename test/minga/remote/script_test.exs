defmodule Minga.Remote.ScriptTest do
  use ExUnit.Case, async: true

  alias Minga.Remote.Script

  describe "parse_probe_output/1" do
    test "parses linux glibc probe output" do
      output = """
      os=linux
      arch=x86_64
      libc=glibc
      private_ip=100.64.0.12
      home=/home/alice
      data_dir=/home/alice/.local/share/minga
      config_dir=/home/alice/.config/minga
      state_dir=/home/alice/.local/state/minga
      """

      assert {:ok,
              %{
                os: "linux",
                arch: "x86_64",
                libc: "glibc",
                private_ip: "100.64.0.12",
                home: "/home/alice",
                data_dir: "/home/alice/.local/share/minga",
                config_dir: "/home/alice/.config/minga",
                state_dir: "/home/alice/.local/state/minga"
              }} = Script.parse_probe_output(output)
    end

    test "normalizes empty private_ip to nil" do
      output = """
      os=linux
      arch=aarch64
      libc=musl
      private_ip=
      home=/root
      data_dir=/root/.local/share/minga
      config_dir=/root/.config/minga
      state_dir=/root/.local/state/minga
      """

      assert {:ok, %{os: "linux", arch: "aarch64", libc: "musl", private_ip: nil}} =
               Script.parse_probe_output(output)
    end

    test "parses install ownership fields for dnf desktop and headless hosts" do
      fedora_gtk = """
      os=linux
      arch=x86_64
      libc=glibc
      private_ip=100.64.0.12
      home=/home/alice
      data_dir=/home/alice/.local/share/minga
      config_dir=/home/alice/.config/minga
      state_dir=/home/alice/.local/state/minga
      service_exec=/usr/bin/minga
      service_target=package_manager
      package_installed=1
      gtk_installed=1
      os_id=fedora
      os_id_like=
      """

      assert {:ok, probe} = Script.parse_probe_output(fedora_gtk)
      assert probe.service_target == :package_manager
      assert probe.package_installed?
      assert probe.gtk_installed?

      assert {:package_manager,
              %{
                package: :desktop,
                command:
                  "sudo dnf upgrade minga && systemctl --user restart minga-headless.service",
                remove_command: "sudo dnf remove minga"
              }} = Script.install_ownership(probe)

      ubuntu_headless =
        String.replace(fedora_gtk, "gtk_installed=1", "gtk_installed=0")
        |> String.replace("os_id=fedora", "os_id=ubuntu")
        |> String.replace("os_id_like=", "os_id_like=debian")

      assert {:ok, headless_probe} = Script.parse_probe_output(ubuntu_headless)

      assert {:package_manager,
              %{
                package: :headless,
                command:
                  "sudo apt update && sudo apt install minga-headless && systemctl --user restart minga-headless.service",
                remove_command: "sudo apt remove minga-headless"
              }} = Script.install_ownership(headless_probe)
    end

    test "classifies tarball and custom service ownership" do
      tarball = %{
        os: "linux",
        arch: "x86_64",
        libc: "glibc",
        private_ip: "100.64.0.12",
        home: "/home/alice",
        data_dir: "/home/alice/.local/share/minga",
        config_dir: "/home/alice/.config/minga",
        state_dir: "/home/alice/.local/state/minga",
        service_exec: "/home/alice/.local/share/minga/server/current/launchers/minga",
        service_target: :tarball,
        package_installed?: false,
        gtk_installed?: false
      }

      assert :tarball = Script.install_ownership(tarball)

      custom = %{
        tarball
        | service_exec: "/opt/custom/minga",
          service_target: :custom
      }

      assert {:custom_service, "/opt/custom/minga"} = Script.install_ownership(custom)

      coexisting_tarball = %{tarball | package_installed?: true}
      assert :tarball = Script.install_ownership(coexisting_tarball)

      unmanaged = %{tarball | service_exec: nil, service_target: :none}
      assert :unknown = Script.install_ownership(unmanaged)
    end

    @tag :tmp_dir
    test "probe_script/0 executes cleanly against systemd ExecStart prefixes/quotes and macOS launchd plists",
         %{tmp_dir: dir} do
      script = Script.probe_script()

      # Verify systemd ExecStart= parsing handles strict POSIX/BSD sed range rules, prefixes, and quotes.
      systemd_dir = Path.join(dir, ".config/systemd/user")
      File.mkdir_p!(systemd_dir)
      unit_path = Path.join(systemd_dir, "minga-headless.service")

      File.write!(unit_path, """
      [Service]
      ExecStart=-@!+"/usr/bin/minga" --headless
      """)

      linux_script =
        String.replace(script, "os_raw=$(uname -s)", "os_raw=Linux")

      {linux_out, 0} =
        System.cmd("sh", ["-c", linux_script],
          env: [{"HOME", dir}, {"XDG_CONFIG_HOME", Path.join(dir, ".config")}],
          stderr_to_stdout: true
        )

      assert {:ok, linux_probe} = Script.parse_probe_output(linux_out)
      assert linux_probe.service_exec == "/usr/bin/minga"
      assert linux_probe.service_target == :package_manager

      # Verify macOS launchd plist awk parsing handles Homebrew paths without regex syntax errors.
      agents_dir = Path.join(dir, "Library/LaunchAgents")
      File.mkdir_p!(agents_dir)
      plist_path = Path.join(agents_dir, "com.minga.headless.plist")

      File.write!(plist_path, """
      <?xml version="1.0" encoding="UTF-8"?>
      <plist version="1.0">
      <dict>
        <key>ProgramArguments</key>
        <array>
          <string>/opt/homebrew/Cellar/minga/0.5.0/bin/minga</string>
          <string>--headless</string>
        </array>
      </dict>
      </plist>
      """)

      macos_script =
        String.replace(script, "os_raw=$(uname -s)", "os_raw=Darwin")

      {macos_out, 0} =
        System.cmd("sh", ["-c", macos_script],
          env: [{"HOME", dir}],
          stderr_to_stdout: true
        )

      assert {:ok, macos_probe} = Script.parse_probe_output(macos_out)
      assert macos_probe.service_exec == "/opt/homebrew/Cellar/minga/0.5.0/bin/minga"
      assert macos_probe.service_target == :package_manager
      assert macos_probe.package_installed?
      refute macos_probe.gtk_installed?

      assert {:package_manager,
              %{
                package: :headless,
                command:
                  "brew upgrade minga && launchctl kickstart -k \"gui/$(id -u)/com.minga.headless\""
              }} = Script.install_ownership(macos_probe)

      # Verify Linux probe prefers systemd effective ExecStart over the base unit file (drop-in override).
      bin_dir = Path.join(dir, "bin")
      File.mkdir_p!(bin_dir)
      fake_systemctl = Path.join(bin_dir, "systemctl")

      File.write!(fake_systemctl, """
      #!/bin/sh
      printf '{ path=/usr/bin/minga ; argv[]=/usr/bin/minga --headless ; }\\n'
      """)

      File.chmod!(fake_systemctl, 0o755)

      File.write!(unit_path, """
      [Service]
      ExecStart=#{dir}/.local/share/minga/server/current/launchers/minga --headless
      """)

      {dropin_out, 0} =
        System.cmd("sh", ["-c", linux_script],
          env: [
            {"HOME", dir},
            {"XDG_CONFIG_HOME", Path.join(dir, ".config")},
            {"PATH", "#{bin_dir}:#{System.get_env("PATH")}"}
          ],
          stderr_to_stdout: true
        )

      assert {:ok, dropin_probe} = Script.parse_probe_output(dropin_out)
      assert dropin_probe.service_exec == "/usr/bin/minga"
      assert dropin_probe.service_target == :package_manager
    end
  end

  for {os, service, running, stopped, expected} <- [
        {"linux", "systemctl", "deactivating", "inactive", "--user start minga-headless.service"},
        {"macos", "launchctl", "state = running", "state = not running", "kickstart gui/"}
      ] do
    @tag :tmp_dir
    test "a dropped link cannot restart a draining #{os} daemon", %{tmp_dir: dir} do
      command = Path.join(dir, unquote(service))
      log = Path.join(dir, "invocations")

      File.write!(command, """
      #!/bin/sh
      case "$*" in
        *show*|print*) echo "$SERVICE_STATE" ;;
        *) echo "$*" >> "$SERVICE_LOG" ;;
      esac
      """)

      File.chmod!(command, 0o755)

      run = fn state ->
        System.cmd("sh", ["-c", Script.start_if_stopped_script(unquote(os))],
          env: [
            {"PATH", "#{dir}:#{System.get_env("PATH")}"},
            {"SERVICE_STATE", state},
            {"SERVICE_LOG", log}
          ],
          stderr_to_stdout: true
        )
      end

      assert {_, 1} = run.(unquote(running))
      assert {_, 1} = run.("unknown")
      refute File.exists?(log)
      assert {_, 0} = run.(unquote(stopped))
      assert String.starts_with?(File.read!(log), unquote(expected))
    end
  end

  describe "start_after_upgrade_script/1" do
    @tag :tmp_dir
    test "restarts the loaded Linux unit without daemon-reload so pending drop-ins cannot bypass the probe",
         %{tmp_dir: dir} do
      script = Script.start_after_upgrade_script("linux")
      refute script =~ "daemon-reload"
      assert script =~ "systemctl --user restart minga-headless.service"

      bin_dir = Path.join(dir, "bin")
      log_file = Path.join(dir, "systemctl.log")
      File.mkdir_p!(bin_dir)
      fake_systemctl = Path.join(bin_dir, "systemctl")

      File.write!(fake_systemctl, """
      #!/bin/sh
      printf '%s\\n' "$*" >> #{inspect(log_file)}
      if [ "$2" = "daemon-reload" ]; then
        exit 99
      fi
      exit 0
      """)

      File.chmod!(fake_systemctl, 0o755)

      {_, 0} =
        System.cmd("sh", ["-c", script],
          env: [{"PATH", "#{bin_dir}:#{System.get_env("PATH")}"}],
          stderr_to_stdout: true
        )

      assert File.read!(log_file) == "--user restart minga-headless.service\n"
    end
  end

  describe "format_inet_dist_interface/1" do
    test "formats IPv4 and IPv6 private addresses" do
      assert {:ok, "{100,64,0,12}"} = Script.format_inet_dist_interface("100.64.0.12")
      assert {:ok, "{192,168,1,50}"} = Script.format_inet_dist_interface(" 192.168.1.50 ")
      assert {:ok, "{64768,0,0,0,0,0,0,1}"} = Script.format_inet_dist_interface("fd00::1")
    end

    test "rejects wildcard and invalid IP addresses" do
      assert {:error, :wildcard_ip_forbidden} = Script.format_inet_dist_interface("0.0.0.0")
      assert {:error, :wildcard_ip_forbidden} = Script.format_inet_dist_interface("::")

      assert {:error, {:invalid_ip_address, "not-an-ip"}} =
               Script.format_inet_dist_interface("not-an-ip")
    end
  end

  describe "systemd_unit/1 and launchd_plist/1" do
    test "systemd unit pins EPMD and inet_dist_use_interface and sets TimeoutStopSec=30" do
      assert {:ok, unit} =
               Script.systemd_unit(%{
                 private_ip: "100.64.0.12",
                 server_dir: "/home/alice/.local/share/minga/server",
                 cookie_file: "/home/alice/.local/state/minga/cookie"
               })

      assert unit =~
               "ExecStart=/home/alice/.local/share/minga/server/current/launchers/minga --headless --name minga_server@100.64.0.12 --cookie-file /home/alice/.local/state/minga/cookie"

      assert unit =~ "TimeoutStopSec=30"
      assert unit =~ "Environment=ERL_EPMD_ADDRESS=100.64.0.12"
      assert unit =~ "Environment=MINGA_DIST_INTERFACE=100.64.0.12"
      assert unit =~ "-kernel inet_dist_use_interface {100,64,0,12}"
      refute unit =~ "0.0.0.0"
    end

    test "launchd plist pins EPMD and inet_dist_use_interface" do
      assert {:ok, plist} =
               Script.launchd_plist(%{
                 private_ip: "100.64.0.99",
                 server_dir: "/Users/alice/.local/share/minga/server",
                 cookie_file: "/Users/alice/.local/state/minga/cookie",
                 home: "/Users/alice",
                 data_dir: "/Users/alice/.local/share/minga"
               })

      assert plist =~
               "<string>/Users/alice/.local/share/minga/server/current/launchers/minga</string>"

      assert plist =~ "<string>minga_server@100.64.0.99</string>"
      assert plist =~ "<key>ERL_EPMD_ADDRESS</key>"
      assert plist =~ "<string>100.64.0.99</string>"
      assert plist =~ "<string>-kernel inet_dist_use_interface {100,64,0,99}</string>"
      assert plist =~ "<key>KeepAlive</key>"
    end
  end

  describe "bootstrap_script/1" do
    test "generates POSIX sh setup script for Linux download mode" do
      sha = String.duplicate("a", 64)

      assert {:ok, script} =
               Script.bootstrap_script(%{
                 mode: :setup,
                 os: "linux",
                 version: "0.1.0-dev.3442",
                 sha256: sha,
                 source_mode: :download,
                 download_url: "https://example.com/minga_0.1.0-dev.3442_linux_x86_64.tar.gz",
                 private_ip: "100.64.0.12",
                 home: "/home/alice",
                 data_dir: "/home/alice/.local/share/minga",
                 config_dir: "/home/alice/.config/minga",
                 state_dir: "/home/alice/.local/state/minga"
               })

      assert script =~ "curl -fsSL"
      assert script =~ "exit #{Script.download_failed_exit_code()}"
      assert script =~ ~s(ln -sfn "$version" "$server_dir/current")
      assert script =~ "chmod 600"
      assert script =~ "loginctl enable-linger"
      assert script =~ "systemctl --user enable minga-headless.service"
      assert script =~ "ERL_EPMD_ADDRESS=100.64.0.12"
      assert script =~ "TimeoutStopSec=30"
    end

    test "generates upgrade script reading tarball from stdin without rewriting unit" do
      sha = String.duplicate("b", 64)

      assert {:ok, script} =
               Script.bootstrap_script(%{
                 mode: :upgrade,
                 os: "macos",
                 version: "0.1.0-dev.3450",
                 sha256: sha,
                 source_mode: :stdin,
                 private_ip: "100.64.0.99",
                 home: "/Users/alice",
                 data_dir: "/Users/alice/.local/share/minga",
                 config_dir: "/Users/alice/.config/minga",
                 state_dir: "/Users/alice/.local/state/minga"
               })

      assert script =~ ~s(cat > "$tmp_tar")
      assert script =~ ~s(ln -sfn "$version" "$server_dir/current")
      refute script =~ "launchctl bootstrap"
    end
  end

  describe "parse_handshake/1" do
    test "parses JSON handshake even with prior MOTD lines" do
      cookie = String.duplicate("ab", 24)

      output = """
      Welcome to devbox
      {"node":"minga_server@100.64.0.12","cookie":"#{cookie}","version":"0.1.0-dev.3442","remote_api_version":1}
      """

      assert {:ok,
              %{
                node: :"minga_server@100.64.0.12",
                cookie: cookie_atom,
                version: "0.1.0-dev.3442",
                remote_api_version: 1
              }} = Script.parse_handshake(output)

      assert Atom.to_string(cookie_atom) == cookie
    end

    test "rejects handshake with weak cookie or invalid node" do
      weak =
        ~s({"node":"minga_server@100.64.0.12","cookie":"short","version":"0.1.0","remote_api_version":1})

      assert {:error, {:invalid_handshake, :weak_or_invalid}} = Script.parse_handshake(weak)

      bad_node =
        ~s({"node":"bad node","cookie":"#{String.duplicate("a", 32)}","version":"0.1.0","remote_api_version":1})

      assert {:error, {:invalid_handshake, :invalid_node_name}} = Script.parse_handshake(bad_node)
    end
  end
end
