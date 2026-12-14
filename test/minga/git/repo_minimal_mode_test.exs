defmodule Minga.Git.RepoMinimalModeTest do
  # Minimal mode does not start Minga.Services.Supervisor, so the git registry does not exist.
  # The suite's own node runs the services, so these checks run on a peer VM.
  # The peer has the code loaded and no application started.
  # Peer VMs spawn real OS processes; keep them out of the async test queue.
  use ExUnit.Case, async: false

  @moduletag timeout: 60_000
  @moduletag :tmp_dir

  setup_all do
    {:ok, peer, :nonode@nohost} = :peer.start(%{connection: :standard_io})
    on_exit(fn -> :peer.stop(peer) end)
    :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])

    %{peer: peer}
  end

  test "Repo answers not tracked and not found without the git services", %{
    peer: peer,
    tmp_dir: dir
  } do
    assert :peer.call(peer, Process, :whereis, [Minga.Git.Repo.Registry]) == nil
    assert :peer.call(peer, Minga.Git.Repo, :cached_status_for_path, [dir]) == :not_tracked
    assert :peer.call(peer, Minga.Git.Repo, :cached_degraded_for_path, [dir]) == :not_tracked
    assert :peer.call(peer, Minga.Git.Repo, :lookup, [dir]) == nil

    assert :peer.call(peer, Minga.Git.Repo, :ensure_started, [dir]) ==
             {:error, :git_services_not_running}
  end

  test "Home builds for a project root with no file and shows no git information", %{
    peer: peer,
    tmp_dir: dir
  } do
    File.write!(Path.join(dir, "mix.exs"), "")

    home = :peer.call(peer, MingaEditor.State.Launchpad, :new, [[project_root: dir]], 15_000)

    assert %MingaEditor.State.Launchpad{place: :project, git: nil} = home
  end
end
