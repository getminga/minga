defmodule Minga.Test.TempDir do
  @moduledoc """
  A per-test directory on the system's temporary filesystem.

  Use it for fixtures that do durable writes so their cost does not depend on the checkout's filesystem. Like ExUnit's `:tmp_dir`, each test gets its own directory; this one is removed when the test exits.

  Every path it returns is a real path with no trailing slash. On macOS the default `TMPDIR` is `/var/folders/.../T/`, which ends in a slash and is a symlink into `/private/var`, and the editor reports the real path of the files and roots it resolves, so a test that compares against the unresolved spelling fails there while passing on Linux.
  """

  @doc "Returns the system temporary directory as a real path with no trailing slash."
  @spec root!() :: Path.t()
  def root! do
    {:ok, root} = Minga.Project.Root.canonical_path(System.tmp_dir!())
    root
  end

  @spec create!() :: Path.t()
  def create! do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    path = Path.join(root!(), "minga-test-case-#{suffix}")
    File.mkdir!(path)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(path) end)
    File.chmod!(path, 0o700)
    path
  end
end
