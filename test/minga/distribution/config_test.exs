defmodule Minga.Distribution.ConfigTest do
  use ExUnit.Case, async: true

  alias Minga.Distribution.Config

  test "load/1 treats a missing registry as empty" do
    path = Path.join(System.tmp_dir!(), "missing-#{System.unique_integer([:positive])}.exs")
    assert Config.load(path) == {:ok, []}
  end

  test "load/1 accepts valid server entries" do
    path =
      temp_file("servers.exs", """
      [
        %{name: "home", node: :\"minga_server@home.test\", cookie: :abcdefghijklmnopqrstuvwxyz123456}
      ]
      """)

    assert {:ok,
            [
              %{
                name: "home",
                node: :"minga_server@home.test",
                cookie: :abcdefghijklmnopqrstuvwxyz123456
              }
            ]} = Config.load(path)
  end

  test "load/1 rejects malformed entries" do
    path = temp_file("bad_servers.exs", "[%{name: :bad, node: :node, cookie: :cookie}]")
    assert {:error, {:malformed_config, _}} = Config.load(path)
  end

  test "load/1 rejects weak cookies" do
    path = temp_file("weak_servers.exs", ~s([%{name: "home", node: :node, cookie: :short}]))
    assert {:error, {:malformed_config, _}} = Config.load(path)
  end

  test "load/1 rejects cookies with unsupported characters" do
    path =
      temp_file(
        "bad_cookie_chars.exs",
        ~s([%{name: "home", node: :node, cookie: :abcdefghijklmnopqrstuvwxyz12345/}])
      )

    assert {:error, {:malformed_config, _}} = Config.load(path)
  end

  test "load/1 rejects executable expressions" do
    path = temp_file("raising_servers.exs", ~s(raise "boom"))
    assert {:error, {:malformed_config, _}} = Config.load(path)
  end

  test "load/1 reports syntax errors" do
    path = temp_file("syntax_error_servers.exs", "[")
    assert {:error, {:malformed_config, _}} = Config.load(path)
  end

  @tag :tmp_dir
  test "empty, unreadable and executable registries stay distinct on read and update", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "servers.exs")
    File.write!(path, "[]")
    assert {:ok, []} = Config.load(path)
    assert {:error, {:unreadable_config, _}} = Config.load(dir)
    sentinel = Path.join(dir, "executed")
    source = ~s|File.touch!(#{inspect(sentinel)}); []|
    File.write!(path, source)
    assert {:error, {:malformed_config, _}} = Config.load(path)

    assert {:error, {:malformed_config, _}} =
             Config.upsert(path, %{
               name: "host",
               node: :server@host,
               cookie: :abcdefghijklmnopqrstuvwxyz123456
             })

    assert File.read!(path) == source
    refute File.exists?(sentinel)
  end

  describe "upsert/2" do
    test "creates a mode-0600 servers.exs and preserves existing hosts" do
      dir =
        Path.join(System.tmp_dir!(), "minga-config-upsert-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "servers.exs")

      cookie1 = :abcdefghijklmnopqrstuvwxyz123456
      cookie2 = :zyxwvutsrqponmlkjihgfedcba654321
      cookie3 = :"123456abcdefghijklmnopqrstuvwxyz"

      assert :ok =
               Config.upsert(path, %{
                 name: "host-a",
                 node: :"minga_server@100.64.0.1",
                 cookie: cookie1
               })

      assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600

      assert :ok =
               Config.upsert(path, %{
                 name: "host-b",
                 node: :"minga_server@100.64.0.2",
                 cookie: cookie2
               })

      assert {:ok,
              [
                %{name: "host-a", node: :"minga_server@100.64.0.1", cookie: ^cookie1},
                %{name: "host-b", node: :"minga_server@100.64.0.2", cookie: ^cookie2}
              ]} = Config.load(path)

      # Updating host-a updates in place without clobbering host-b.
      assert :ok =
               Config.upsert(path, %{
                 name: "host-a",
                 node: :"minga_server@100.64.0.10",
                 cookie: cookie3
               })

      assert {:ok,
              [
                %{name: "host-a", node: :"minga_server@100.64.0.10", cookie: ^cookie3},
                %{name: "host-b", node: :"minga_server@100.64.0.2", cookie: ^cookie2}
              ]} = Config.load(path)
    end

    test "refuses to clobber malformed existing config" do
      path = temp_file("bad_upsert.exs", "[%{bad: true}]")
      cookie = :abcdefghijklmnopqrstuvwxyz123456

      assert {:error, {:malformed_config, _}} =
               Config.upsert(path, %{
                 name: "host-a",
                 node: :"minga_server@100.64.0.1",
                 cookie: cookie
               })

      assert File.read!(path) == "[%{bad: true}]"
    end

    test "serializes concurrent upserts on different ports without losing either entry" do
      dir =
        Path.join(
          System.tmp_dir!(),
          "minga-config-concurrent-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "servers.exs")
      cookie1 = :abcdefghijklmnopqrstuvwxyz123456
      cookie2 = :zyxwvutsrqponmlkjihgfedcba654321

      entries = [
        %{name: "dev@box:22", node: :"minga_server@100.64.0.22", cookie: cookie1},
        %{name: "dev@box:2222", node: :"minga_server@100.64.0.222", cookie: cookie2}
      ]

      results =
        entries
        |> Enum.map(fn entry ->
          Task.async(fn -> Config.upsert(path, entry) end)
        end)
        |> Task.await_many(5_000)

      assert results == [:ok, :ok]
      {:ok, loaded} = Config.load(path)
      loaded_names = MapSet.new(loaded, & &1.name)
      assert loaded_names == MapSet.new(["dev@box:22", "dev@box:2222"])
    end
  end

  @spec temp_file(String.t(), String.t()) :: String.t()
  defp temp_file(name, content) do
    dir = Path.join(System.tmp_dir!(), "minga-config-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end
end
