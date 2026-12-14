defmodule Minga.Git.RepoMinimalModeTest do
  # Minimal mode does not start Minga.Services.Supervisor, so the git registry does not exist.
  # The suite's own node runs the services, so these checks run on a peer node.
  # The peer has the code loaded and no application started.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  setup do
    {:ok, peer, _node} =
      :peer.start_link(%{
        connection: :standard_io,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    # The peer is linked to the test process, so it stops with it.
    %{peer: peer}
  end

  test "the peer has no git registry", %{peer: peer} do
    assert :peer.call(peer, Process, :whereis, [Minga.Git.Repo.Registry]) == nil
  end

  test "Repo answers not tracked and not found without the git services", %{
    peer: peer,
    tmp_dir: dir
  } do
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
