defmodule Minga.FileWatcherTest do
  @moduledoc """
  FileWatcher behavior through its public API and subscriber messages.
  """

  # Each watcher has a private name and receives synthetic events without subscribing to the OS watcher.
  use ExUnit.Case, async: true

  alias Minga.FileWatcher
  alias Minga.FileWatcher.ReadyEvent
  alias Minga.Test.Call

  @moduletag :tmp_dir
  @manual_debounce_ms :timer.hours(1)

  # Synthetic events need watch intent, not a native listener. FileWatcher only starts one for existing directories.
  setup %{tmp_dir: dir}, do: %{watch_root: Path.join(dir, "not-created")}

  defp start_watcher(opts \\ []) do
    opts =
      opts
      |> Keyword.put_new(:debounce_ms, @manual_debounce_ms)
      |> Keyword.put(:name, :"watcher_#{:erlang.unique_integer([:positive])}")
      |> Keyword.put_new(
        :events_registry,
        :"missing_watcher_events_#{:erlang.unique_integer([:positive])}"
      )

    start_supervised!({FileWatcher, opts}, id: opts[:name])
  end

  test "watch and unwatch calls are safe", %{watch_root: dir} do
    watcher = start_watcher()
    file = Path.join(dir, "test.txt")
    project = Path.join(dir, "project")

    assert :ok == FileWatcher.watch_path(watcher, file)
    assert :ok == FileWatcher.unwatch_path(watcher, file)
    assert :ok == FileWatcher.unwatch_path(watcher, file)
    assert :ok == FileWatcher.watch_directory(watcher, project)
    assert :ok == FileWatcher.unwatch_directory(watcher, project)
    assert :ok == FileWatcher.unwatch_directory_tree(watcher, dir)
  end

  test "file events are debounced", %{watch_root: dir} do
    watcher = start_watcher(subscriber: self())
    path = Path.join(dir, "debounce_test.txt")
    FileWatcher.watch_path(watcher, path)

    send(watcher, {:file_event, nil, {path, [:modified]}})
    assert %{pending: %{^path => first_timer}} = Call.state(watcher)

    for _ <- 1..4 do
      send(watcher, {:file_event, nil, {path, [:modified]}})
    end

    assert %{pending: %{^path => timer}} = Call.state(watcher)
    assert Process.read_timer(first_timer) == false
    assert is_integer(Process.read_timer(timer))
    refute_received {:file_changed_on_disk, ^path}

    fire_debounces(watcher, [path, path])
    assert_received {:file_changed_on_disk, ^path}
    refute_received {:file_changed_on_disk, ^path}
  end

  test "events under watched project directories are forwarded", %{watch_root: dir} do
    watcher = start_watcher(subscriber: self())
    root = Path.join(dir, "project-tree-watch")
    path = Path.join(root, "new_file.ex")

    FileWatcher.watch_directory(watcher, root)
    send(watcher, {:file_event, nil, {path, [:created]}})
    fire_debounces(watcher, [path])

    assert_received {:file_changed_on_disk, ^path}
  end

  test "unwatch_directory_tree stops nested project directory events", %{watch_root: dir} do
    watcher = start_watcher(subscriber: self())
    root = Path.join(dir, "project-tree-root-unwatch")
    nested = Path.join(root, "lib")
    path = Path.join(nested, "new_file.ex")

    FileWatcher.watch_directory(watcher, root)
    FileWatcher.watch_directory(watcher, nested)
    FileWatcher.unwatch_directory_tree(watcher, root)
    send(watcher, {:file_event, nil, {path, [:created]}})
    fire_debounces(watcher, [path])

    refute_received {:file_changed_on_disk, ^path}
  end

  test "releasing subtree coverage drops only uncovered pending events with unchanged native dirs",
       %{watch_root: dir} do
    watcher = start_watcher(subscriber: self())
    root = Path.join(dir, "project")
    explicit = Path.join(root, "open.txt")
    descendant = Path.join(root, "lib/new.ex")
    neighbor = root <> "-neighbor/file.ex"

    FileWatcher.watch_path(watcher, explicit)
    FileWatcher.watch_directory(watcher, root)

    for path <- [root, descendant, neighbor],
        do: send(watcher, {:file_event, nil, {path, [:modified]}})

    fire_debounces(watcher, [root, descendant, neighbor])
    assert_received {:file_changed_on_disk, ^root}
    assert_received {:file_changed_on_disk, ^descendant}
    refute_received {:file_changed_on_disk, ^neighbor}

    for path <- [explicit, descendant] do
      send(watcher, {:file_event, nil, {path, [:modified]}})
    end

    assert %{pending: %{^explicit => explicit_timer, ^descendant => descendant_timer}} =
             Call.state(watcher)

    FileWatcher.unwatch_directory_tree(watcher, root)

    assert %{pending: %{^explicit => ^explicit_timer}} = Call.state(watcher)
    assert is_integer(Process.read_timer(explicit_timer))
    assert Process.read_timer(descendant_timer) == false

    fire_debounces(watcher, [explicit, descendant])

    assert_received {:file_changed_on_disk, ^explicit}
    refute_received {:file_changed_on_disk, ^descendant}
  end

  test "repeated file registration is idempotent and one release removes its watch", %{
    watch_root: dir
  } do
    watcher = start_watcher(subscriber: self())
    first = Path.join(dir, "first.txt")
    second = Path.join(dir, "second.txt")

    FileWatcher.watch_path(watcher, first)
    FileWatcher.watch_path(watcher, first)
    FileWatcher.watch_path(watcher, second)
    FileWatcher.unwatch_path(watcher, first)

    state = Call.state(watcher)
    assert state.intent.files == MapSet.new([second])
    assert state.watched_dirs == MapSet.new([dir])

    send(watcher, {:file_event, nil, {second, [:modified]}})
    fire_debounces(watcher, [second])
    assert_received {:file_changed_on_disk, ^second}

    send(watcher, {:file_event, nil, {second, [:modified]}})
    assert %{pending: %{^second => timer}} = Call.state(watcher)
    FileWatcher.unwatch_path(watcher, second)

    state = Call.state(watcher)
    assert state.intent.files == MapSet.new()
    assert state.watched_dirs == MapSet.new()
    assert state.pending == %{}
    assert Process.read_timer(timer) == false

    fire_debounces(watcher, [second])
    refute_received {:file_changed_on_disk, ^second}
  end

  test "authority restore monitors the subscriber before reconstructed events publish", %{
    watch_root: dir
  } do
    watcher = start_watcher()
    file = Path.join(dir, "restored.txt")
    project = Path.join(dir, "project")
    project_file = Path.join(project, "created.txt")

    send(watcher, {:file_event, nil, {file, [:modified]}})
    FileWatcher.restore_authority(watcher, self(), [file, file], [project, project])
    state = Call.state(watcher)

    assert state.subscriber == self()
    assert is_reference(state.subscriber_monitor)
    assert state.intent.files == MapSet.new([file])
    assert state.intent.project_dirs == MapSet.new([project])
    assert watcher in elem(Process.info(self(), :monitored_by), 1)
    fire_debounces(watcher, [file])
    refute_received {:file_changed_on_disk, ^file}

    send(watcher, {:file_event, nil, {file, [:modified]}})
    send(watcher, {:file_event, nil, {project_file, [:created]}})
    fire_debounces(watcher, [file, project_file])

    assert_received {:file_changed_on_disk, ^file}
    assert_received {:file_changed_on_disk, ^project_file}
  end

  test "replacement watcher announces readiness and accepts reconstructed authority", %{
    watch_root: dir
  } do
    registry = start_events_registry()
    Minga.Events.subscribe(:file_watcher_ready, registry)
    name = :"restartable_watcher_#{:erlang.unique_integer([:positive])}"
    file = Path.join(dir, "open.txt")
    project = Path.join(dir, "project")
    project_file = Path.join(project, "new.ex")

    watcher =
      start_supervised!(
        {FileWatcher, name: name, debounce_ms: @manual_debounce_ms, events_registry: registry},
        id: name
      )

    assert_receive {:minga_event, :file_watcher_ready, %ReadyEvent{watcher: ^watcher}}
    FileWatcher.restore_authority(watcher, self(), [file], [project])

    ref = Process.monitor(watcher)
    Process.exit(watcher, :kill)
    assert_receive {:DOWN, ^ref, :process, ^watcher, :killed}

    assert_receive {:minga_event, :file_watcher_ready, %ReadyEvent{watcher: replacement}}
    refute replacement == watcher

    FileWatcher.restore_authority(replacement, self(), [file], [project])
    send(replacement, {:file_event, nil, {file, [:modified]}})
    send(replacement, {:file_event, nil, {project_file, [:created]}})
    fire_debounces(replacement, [file, project_file])

    assert_received {:file_changed_on_disk, ^file}
    assert_received {:file_changed_on_disk, ^project_file}
  end

  defp start_events_registry do
    registry = :"file_watcher_events_#{:erlang.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry}, id: registry)
    registry
  end

  defp fire_debounces(watcher, paths) do
    Enum.each(paths, &send(watcher, {:debounce_fire, &1}))
    Call.state(watcher)
  end
end
