defmodule Minga.Distribution.ConfigTest do
  use ExUnit.Case, async: true

  alias Minga.Distribution.Config

  test "load/1 returns [] when file is missing" do
    path = Path.join(System.tmp_dir!(), "missing-#{System.unique_integer([:positive])}.exs")
    assert Config.load(path) == []
  end

  test "load/1 accepts valid server entries" do
    path =
      temp_file("servers.exs", """
      [
        %{name: "home", node: :\"minga_server@home.test\", cookie: :abcdefghijklmnopqrstuvwxyz123456}
      ]
      """)

    assert [
             %{
               name: "home",
               node: :"minga_server@home.test",
               cookie: :abcdefghijklmnopqrstuvwxyz123456
             }
           ] = Config.load(path)
  end

  test "load/1 rejects malformed entries" do
    path = temp_file("bad_servers.exs", "[%{name: :bad, node: :node, cookie: :cookie}]")
    assert Config.load(path) == []
  end

  test "load/1 rejects weak cookies" do
    path = temp_file("weak_servers.exs", ~s([%{name: "home", node: :node, cookie: :short}]))
    assert Config.load(path) == []
  end

  test "load/1 rejects cookies with unsupported characters" do
    path =
      temp_file(
        "bad_cookie_chars.exs",
        ~s([%{name: "home", node: :node, cookie: :abcdefghijklmnopqrstuvwxyz12345/}])
      )

    assert Config.load(path) == []
  end

  test "load/1 returns [] when config evaluation raises" do
    path = temp_file("raising_servers.exs", ~s(raise "boom"))
    assert Config.load(path) == []
  end

  test "load/1 returns [] when config has a syntax error" do
    path = temp_file("syntax_error_servers.exs", "[")
    assert Config.load(path) == []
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

      assert [
               %{name: "host-a", node: :"minga_server@100.64.0.1", cookie: ^cookie1},
               %{name: "host-b", node: :"minga_server@100.64.0.2", cookie: ^cookie2}
             ] = Config.load(path)

      # Updating host-a updates in place without clobbering host-b.
      assert :ok =
               Config.upsert(path, %{
                 name: "host-a",
                 node: :"minga_server@100.64.0.10",
                 cookie: cookie3
               })

      assert [
               %{name: "host-a", node: :"minga_server@100.64.0.10", cookie: ^cookie3},
               %{name: "host-b", node: :"minga_server@100.64.0.2", cookie: ^cookie2}
             ] = Config.load(path)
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
      loaded_names = path |> Config.load() |> Enum.map(& &1.name) |> MapSet.new()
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
