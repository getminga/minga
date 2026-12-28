defmodule Minga.EtsTableRegistryTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Options
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Keymap.Active, as: KeymapActive

  describe "Minga.Config.Options lock-free PID table resolution" do
    test "reads anonymous PID server without calling its GenServer mailbox" do
      events = :"opts_events_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: events})
      server = start_supervised!({Options, name: nil, events_registry: events})

      assert {:ok, 6} = Options.set(server, :tab_width, 6)

      :sys.suspend(server)
      assert Options.get(server, :tab_width) == 6
      assert Options.all(server)[:tab_width] == 6
      :sys.resume(server)
    end

    test "reads named server by PID without calling its GenServer mailbox" do
      name = :"opts_named_#{System.unique_integer([:positive])}"
      events = :"opts_named_events_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: events})
      server = start_supervised!({Options, name: name, events_registry: events})

      assert {:ok, 8} = Options.set(name, :tab_width, 8)

      :sys.suspend(server)
      assert Options.get(server, :tab_width) == 8
      :sys.resume(server)
    end

    test "cleans up registry entry when anonymous PID server exits or is killed" do
      events = :"opts_exit_events_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: events})
      server = start_supervised!({Options, name: nil, events_registry: events})
      ref = Process.monitor(server)

      assert [{^server, _table}] = Registry.lookup(Minga.EtsTableRegistry, {Options, server})

      Process.exit(server, :kill)
      assert_receive {:DOWN, ^ref, :process, ^server, :killed}
      await_registry_cleanup()

      assert catch_exit(Options.get(server, :tab_width)) != nil
      assert Registry.lookup(Minga.EtsTableRegistry, {Options, server}) == []
    end
  end

  describe "Minga.Keymap.Active lock-free PID table resolution" do
    test "reads anonymous PID server without calling its GenServer mailbox" do
      server = start_supervised!({KeymapActive, name: nil})

      assert :ok = KeymapActive.bind(server, :normal, "SPC z z", :custom_zen, "Custom zen")

      :sys.suspend(server)
      assert KeymapActive.leader_command_at(server, [{?z, 0}, {?z, 0}]) == :custom_zen
      assert KeymapActive.leader_key(:custom_zen, server) == "SPC z z"
      assert is_map(KeymapActive.leader_trie(server))
      :sys.resume(server)
    end

    test "cleans up registry entry when anonymous PID server is killed" do
      server = start_supervised!({KeymapActive, name: nil})
      ref = Process.monitor(server)

      assert [{^server, _table}] = Registry.lookup(Minga.EtsTableRegistry, {KeymapActive, server})

      Process.exit(server, :kill)
      assert_receive {:DOWN, ^ref, :process, ^server, :killed}
      await_registry_cleanup()

      assert catch_exit(KeymapActive.leader_trie(server)) != nil
      assert Registry.lookup(Minga.EtsTableRegistry, {KeymapActive, server}) == []
    end
  end

  describe "Minga.Diagnostics lock-free PID table resolution" do
    test "reads anonymous PID server without calling its GenServer mailbox" do
      server = start_supervised!({Diagnostics, name: nil})
      uri = "file:///tmp/lockfree_diag.ex"

      diag = %Diagnostic{
        range: %{start_line: 2, start_col: 0, end_line: 2, end_col: 5},
        severity: :error,
        message: "boom",
        source: "test"
      }

      assert :ok = Diagnostics.publish(server, :test_src, uri, [diag])
      rev = Diagnostics.revision(server, uri)

      :sys.suspend(server)
      assert Diagnostics.for_uri(server, uri) == [diag]
      assert {^rev, [^diag], [:test_src]} = Diagnostics.report(server, uri)
      assert Diagnostics.revision(server, uri) == rev
      assert Diagnostics.changed_since(server, uri, rev) == :unchanged
      assert Diagnostics.count_tuple(server, uri) == {1, 0, 0, 0}

      assert Diagnostics.count_tuples_by_uri_prefix(server, "file:///tmp") == %{
               uri => {1, 0, 0, 0}
             }

      assert Diagnostics.all_for_uri_prefix(server, "file:///tmp") == [{uri, [diag]}]
      assert Diagnostics.on_line(server, uri, 2) == [diag]
      assert Diagnostics.gutter_signs_by_line(server, uri) == %{2 => :error}
      assert is_tuple(Diagnostics.version(server))
      :sys.resume(server)
    end

    test "reads named server by PID without calling its GenServer mailbox" do
      name = :"diag_named_pid_#{System.unique_integer([:positive])}"
      server = start_supervised!({Diagnostics, name: name})
      uri = "file:///tmp/named_lockfree.ex"

      diag = %Diagnostic{
        range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 1},
        severity: :warning,
        message: "warn",
        source: "test"
      }

      assert :ok = Diagnostics.publish(name, :test_src, uri, [diag])

      :sys.suspend(server)
      assert Diagnostics.for_uri(server, uri) == [diag]
      assert Diagnostics.count_tuple(server, uri) == {0, 1, 0, 0}
      :sys.resume(server)
    end

    test "cleans up registry entry when anonymous PID server is killed" do
      server = start_supervised!({Diagnostics, name: nil})
      ref = Process.monitor(server)

      assert [{^server, _tables}] = Registry.lookup(Minga.EtsTableRegistry, {Diagnostics, server})

      Process.exit(server, :kill)
      assert_receive {:DOWN, ^ref, :process, ^server, :killed}
      await_registry_cleanup()

      assert Diagnostics.version(server) == nil
      assert Diagnostics.all_for_uri_prefix(server, "file:///tmp") == []
      assert catch_exit(Diagnostics.for_uri(server, "file:///tmp/a.ex")) != nil
      assert Registry.lookup(Minga.EtsTableRegistry, {Diagnostics, server}) == []
    end
  end

  defp await_registry_cleanup do
    # Registry handles :DOWN asynchronously inside its partition worker(s), not the supervisor.
    for {_id, pid, :worker, _mods} <- Supervisor.which_children(Minga.EtsTableRegistry),
        is_pid(pid) do
      _ = :sys.get_state(pid)
    end

    :ok
  end
end
