defmodule Minga.Storyboard.WhichKeyTest do
  use ExUnit.Case, async: true

  import Minga.Test.Storyboard.Assertions

  alias Minga.Keymap.Active
  alias Minga.Session.ReviewIndex
  alias Minga.Session.Swap
  alias Minga.Test.Call
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session

  @moduletag :storyboard

  test "the optional Git group follows the active extension registration" do
    keymap = start_supervised!({Active, name: nil})
    source = {:extension, :minga_git_extended}
    session = Registry.drive("edit.whichkey.leader", keymap_server: keymap)
    refute Enum.any?(Session.model(session).which_key.entries, &(&1.key == "g"))

    assert :ok =
             Active.bind(keymap, :normal, "SPC g g", :git_status, "Git status", source: source)

    session = session |> Session.press("esc SPC (pause)")
    session |> Session.model() |> assert_group("g", "Git")

    session = Session.press(session, "g")
    session |> Session.model() |> assert_which_key("SPC g") |> assert_leaf("g", "Git status")

    assert :ok = Active.unregister_source(keymap, source)
    session = Session.press(session, "esc SPC (pause)")
    refute Enum.any?(Session.model(session).which_key.entries, &(&1.key == "g"))
    Session.stop(session)
  end

  @tag :tmp_dir
  test "review counts indexed project files independently of task attention", %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    swap_dir = Path.join(dir, "swap")
    File.mkdir_p!(root)

    review = %{
      kind: :clean,
      dirty: nil,
      saved: {:crypto.hash(:sha256, "x"), "review"},
      text: nil,
      unreviewed: true,
      pending: nil
    }

    opts = [swap_dir: swap_dir, os_pid: 99_999, incarnation: 1, generation: 1, review: review]

    for relative <- [Session.default_file(), "lib/ledger/workspace/root.ex"] do
      assert :ok = Swap.write(Path.join(root, relative), "", opts)
    end

    events = :"which_key_index_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})

    {:ok, index} =
      ReviewIndex.ensure_started(root,
        events_registry: events,
        swap_opts: [swap_dir: swap_dir, pid_alive?: fn _pid -> false end]
      )

    on_exit(fn ->
      DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, index)
    end)

    _ = Call.state(index)
    assert ReviewIndex.count(root) == 2

    session = Registry.drive("minga.whichkey", root: root)
    model = Session.model(session)
    model |> assert_count("l", "1 needs you", :needs_you) |> assert_count("r", "· 2", :muted)

    for key <- ["q", "x", "S"] do
      assert %{count: ""} = Enum.find(model.which_key.entries, &(&1.key == key))
    end

    Session.stop(session)
  end
end
