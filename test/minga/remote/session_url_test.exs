defmodule Minga.Remote.SessionURLTest do
  use ExUnit.Case, async: true

  alias Minga.Remote.SessionURL

  test "parses ssh URL with user, host, port, and server-side path" do
    assert {:ok, url} = SessionURL.parse("ssh://dev@box.example:2222/work/app")

    assert url.user == "dev"
    assert url.host == "box.example"
    assert url.port == 2222
    assert url.path == "/work/app"
    assert SessionURL.ssh_target(url) == "dev@box.example"
    assert SessionURL.server_name(url) == "dev@box.example:2222"
  end

  test "keeps unspecified port, port 22, and custom port server_name identities distinct" do
    {:ok, unspecified} = SessionURL.parse("ssh://dev@box", require_path?: false)
    {:ok, explicit_22} = SessionURL.parse("ssh://dev@box:22", require_path?: false)
    {:ok, explicit_2222} = SessionURL.parse("ssh://dev@box:2222", require_path?: false)
    {:ok, host_only} = SessionURL.parse("ssh://box", require_path?: false)
    {:ok, host_only_port} = SessionURL.parse("ssh://box:2222", require_path?: false)

    assert SessionURL.server_name(unspecified) == "dev@box"
    assert SessionURL.server_name(explicit_22) == "dev@box:22"
    assert SessionURL.server_name(explicit_2222) == "dev@box:2222"
    assert SessionURL.server_name(host_only) == "box"
    assert SessionURL.server_name(host_only_port) == "box:2222"

    assert [_, _, _] =
             Enum.uniq([
               SessionURL.server_name(unspecified),
               SessionURL.server_name(explicit_22),
               SessionURL.server_name(explicit_2222)
             ])
  end

  test "brackets IPv6 hosts with or without ports so server_name round-trips" do
    {:ok, ipv6_bare_no_port} = SessionURL.parse("ssh://[::1]", require_path?: false)
    {:ok, ipv6_user_no_port} = SessionURL.parse("ssh://dev@[2001:db8::1]", require_path?: false)
    {:ok, ipv6_bare} = SessionURL.parse("ssh://[::1]:2222", require_path?: false)
    {:ok, ipv6_user} = SessionURL.parse("ssh://dev@[2001:db8::1]:2222", require_path?: false)

    assert SessionURL.server_name(ipv6_bare_no_port) == "[::1]"
    assert SessionURL.server_name(ipv6_user_no_port) == "dev@[2001:db8::1]"
    assert SessionURL.server_name(ipv6_bare) == "[::1]:2222"
    assert SessionURL.server_name(ipv6_user) == "dev@[2001:db8::1]:2222"

    assert {:ok, %SessionURL{host: "::1", port: nil, user: nil}} =
             SessionURL.parse("ssh://" <> SessionURL.server_name(ipv6_bare_no_port),
               require_path?: false
             )

    assert {:ok, %SessionURL{host: "2001:db8::1", port: nil, user: "dev"}} =
             SessionURL.parse("ssh://" <> SessionURL.server_name(ipv6_user_no_port),
               require_path?: false
             )

    assert {:ok, %SessionURL{host: "::1", port: 2222, user: nil}} =
             SessionURL.parse("ssh://" <> SessionURL.server_name(ipv6_bare), require_path?: false)

    assert {:ok, %SessionURL{host: "2001:db8::1", port: 2222, user: "dev"}} =
             SessionURL.parse("ssh://" <> SessionURL.server_name(ipv6_user), require_path?: false)
  end

  test "requires an ssh scheme and host" do
    assert {:error, :invalid_url} = SessionURL.parse("http://box/work")
    assert {:error, :invalid_url} = SessionURL.parse("ssh:///work")
  end

  test "requires a path for session URLs but not host URLs" do
    assert {:error, :missing_path} = SessionURL.parse("ssh://box")
    assert {:ok, %{path: nil}} = SessionURL.parse("ssh://box", require_path?: false)
  end

  test "rejects SSH option-like or whitespace-bearing targets" do
    assert {:error, :invalid_url} = SessionURL.parse("ssh://-oProxyCommand=calc/work")
    assert {:error, :invalid_url} = SessionURL.parse("ssh://-dev@box/work")
    assert {:error, :invalid_url} = SessionURL.parse("ssh://dev box/work")
  end
end
