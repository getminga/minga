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
