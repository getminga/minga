defmodule Minga.Remote.TargetTest do
  use ExUnit.Case, async: true

  alias Minga.Distribution.Config
  alias Minga.Remote.SessionURL
  alias Minga.Remote.Target

  @moduletag :tmp_dir

  test "explicit port requires an exact saved endpoint match and refuses bare-host fallback", %{
    tmp_dir: dir
  } do
    config_path = Path.join(dir, "servers.exs")
    cookie = String.duplicate("a", 32) |> String.to_atom()

    :ok =
      Config.upsert(config_path, %{
        name: "box",
        node: :"minga_server@100.64.0.1",
        cookie: cookie
      })

    :ok =
      Config.upsert(config_path, %{
        name: "dev@box:2222",
        node: :"minga_server@100.64.0.2",
        cookie: cookie
      })

    # Explicit port 22 does NOT fall back to bare host "box" (which may alias Port 2222 in SSH config).
    assert {:ok, %Target{server_name: "dev@box:22", server_entry: nil}} =
             Target.resolve("ssh://dev@box:22", config_path)

    {:ok, explicit_22_url} = SessionURL.parse("ssh://dev@box:22", require_path?: false)

    assert {:ok, %Target{server_name: "dev@box:22", server_entry: nil}} =
             Target.from_session_url(explicit_22_url, config_path)

    # Exact match for explicit port 2222 resolves to the saved entry.
    assert {:ok, %Target{server_name: "dev@box:2222", server_entry: %{name: "dev@box:2222"}}} =
             Target.resolve("ssh://dev@box:2222", config_path)

    {:ok, explicit_2222_url} = SessionURL.parse("ssh://dev@box:2222", require_path?: false)

    assert {:ok, %Target{server_name: "dev@box:2222", server_entry: %{name: "dev@box:2222"}}} =
             Target.from_session_url(explicit_2222_url, config_path)
  end

  test "preserves bare-host fallback when port is unspecified for legacy servers.exs entries", %{
    tmp_dir: dir
  } do
    config_path = Path.join(dir, "servers.exs")
    cookie = String.duplicate("b", 32) |> String.to_atom()

    :ok =
      Config.upsert(config_path, %{
        name: "box",
        node: :"minga_server@100.64.0.9",
        cookie: cookie
      })

    assert {:ok, %Target{server_name: "dev@box", server_entry: %{name: "box"}}} =
             Target.resolve("dev@box", config_path)

    {:ok, no_port_url} = SessionURL.parse("ssh://dev@box", require_path?: false)

    assert {:ok, %Target{server_name: "dev@box", server_entry: %{name: "box"}}} =
             Target.from_session_url(no_port_url, config_path)
  end

  test "round-trips IPv6 hosts with explicit ports and refuses bare-host fallback", %{
    tmp_dir: dir
  } do
    config_path = Path.join(dir, "servers.exs")
    cookie = String.duplicate("c", 32) |> String.to_atom()

    :ok =
      Config.upsert(config_path, %{
        name: "::1",
        node: :"minga_server@100.64.0.1",
        cookie: cookie
      })

    :ok =
      Config.upsert(config_path, %{
        name: "dev@[::1]:2222",
        node: :"minga_server@100.64.0.2",
        cookie: cookie
      })

    # Explicit port 22 must not fall back to bare IPv6 host "::1".
    assert {:ok, %Target{server_name: "dev@[::1]:22", server_entry: nil}} =
             Target.resolve("ssh://dev@[::1]:22", config_path)

    # Exact match for bracketed IPv6 host with explicit port resolves cleanly.
    assert {:ok,
            %Target{
              server_name: "dev@[::1]:2222",
              ssh_url: %SessionURL{user: "dev", host: "::1", port: 2222},
              server_entry: %{name: "dev@[::1]:2222"}
            }} = Target.resolve("dev@[::1]:2222", config_path)
  end

  test "round-trips IPv6 hosts without ports preserving brackets and nil port", %{
    tmp_dir: dir
  } do
    config_path = Path.join(dir, "servers.exs")
    cookie = String.duplicate("d", 32) |> String.to_atom()

    {:ok, url} = SessionURL.parse("ssh://dev@[2001:db8::1]", require_path?: false)
    name = SessionURL.server_name(url)
    assert name == "dev@[2001:db8::1]"

    :ok =
      Config.upsert(config_path, %{
        name: name,
        node: :"minga_server@100.64.0.3",
        cookie: cookie
      })

    assert {:ok,
            %Target{
              server_name: "dev@[2001:db8::1]",
              ssh_url: %SessionURL{user: "dev", host: "2001:db8::1", port: nil},
              server_entry: %{name: "dev@[2001:db8::1]"}
            }} = Target.resolve(name, config_path)
  end

  test "resolves legacy unbracketed user-qualified IPv6 entry when port is omitted but refuses on explicit port",
       %{tmp_dir: dir} do
    config_path = Path.join(dir, "servers.exs")
    cookie = String.duplicate("e", 32) |> String.to_atom()

    :ok =
      Config.upsert(config_path, %{
        name: "dev@2001:db8::1",
        node: :"minga_server@100.64.0.4",
        cookie: cookie
      })

    assert {:ok,
            %Target{
              server_name: "dev@[2001:db8::1]",
              ssh_url: %SessionURL{user: "dev", host: "2001:db8::1", port: nil},
              server_entry: %{name: "dev@2001:db8::1"}
            }} = Target.resolve("dev@[2001:db8::1]", config_path)

    assert {:ok, %Target{server_name: "dev@[2001:db8::1]:22", server_entry: nil}} =
             Target.resolve("ssh://dev@[2001:db8::1]:22", config_path)
  end
end
