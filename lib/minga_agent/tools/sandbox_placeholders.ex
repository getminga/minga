defmodule MingaAgent.Tools.SandboxPlaceholders do
  @moduledoc """
  Owns the placeholders the Linux sandbox puts on the host for protected paths that do not exist yet.

  Bubblewrap can only keep a path from being created by mounting something on it, which needs something to mount on. Removing that from the host detaches the mount in every running sandbox that has it, and the command there can then create the path. So one process counts who uses each placeholder: a command claims the ones it mounts before it starts and releases them when it has ended, and the process monitors the caller so a caller that dies releases too. A placeholder is removed only when nobody holds it and no running `bwrap` has it mounted (a sandbox started by another Minga, or one that outlived its caller). Claude Code's sandbox runtime defers its cleanup the same way while a sandbox is active.

  A placeholder is an empty directory, which Git ignores, except where Git insists on reading a file: `commondir` holds `.` (the directory is its own common directory) and `config.worktree` is empty.

  What was created is also written to a journal in Minga's data directory, one file per running Minga, so the next start removes whatever a crash left behind. A command whose writable directories include the data directory could write a journal of its own, so recovery believes only entries that look like something Minga makes: one of the protected names, or a protected file of a Git directory, of the matching kind. A leftover for a `deny_write` path of your own is therefore not removed after a crash.
  """

  use GenServer

  alias Minga.UserPaths
  alias MingaAgent.Tools.SandboxGit
  alias MingaAgent.Tools.SandboxPolicy

  @retry_ms 200
  # What Minga protects inside a Git directory.
  @git_dir_names ~w(hooks config commondir gitdir config.worktree)

  @type kind :: :directory | {:file, String.t()}
  @type placeholder :: {String.t(), kind()}
  @typep entry :: %{kind: kind(), holders: MapSet.t(pid())}
  @typep state :: %{
           journal_dir: String.t(),
           records: %{String.t() => entry()},
           monitors: %{pid() => reference()},
           files: %{pid() => [String.t()]},
           retry: reference() | nil
         }

  # ── API ──────────────────────────────────────────────────────────────────

  @doc "Starts the owner. `:journal_dir` and `:name` replace the defaults (for tests)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Creates what is missing to keep `paths` from being created below the writable directories `roots`, and holds it for the calling process until `release/1` or the caller exits.

  Returns every placeholder the caller now holds, including ones another command created.
  """
  @spec claim(GenServer.server(), [String.t()], [String.t()]) :: [String.t()]
  def claim(server \\ __MODULE__, paths, roots),
    do: GenServer.call(server, {:claim, paths, roots}, :infinity)

  @doc "Deletes `file` when the calling process releases or exits, in case the command that was to delete it never ran."
  @spec discard_on_release(GenServer.server(), String.t()) :: :ok
  def discard_on_release(server \\ __MODULE__, file),
    do: GenServer.call(server, {:discard_on_release, file}, :infinity)

  @doc "Releases everything the calling process holds, removing placeholders nobody else uses."
  @spec release(GenServer.server()) :: :ok
  def release(server \\ __MODULE__) do
    if GenServer.whereis(server), do: GenServer.call(server, :release, :infinity), else: :ok
  end

  @doc "Removes every placeholder nobody uses now, and returns the ones that remain."
  @spec sweep(GenServer.server()) :: [String.t()]
  def sweep(server \\ __MODULE__), do: GenServer.call(server, :sweep, :infinity)

  @doc """
  The placeholders needed so that none of `paths` can be created below `roots`, given the ones already `known`.

  A path that exists needs none. A missing one needs one at its first missing component, and only where the command could create it: in an existing directory inside a root.
  """
  @spec wanted([String.t()], [String.t()], %{String.t() => term()}) :: [placeholder()]
  def wanted(paths, roots, known \\ %{}) do
    paths
    |> Enum.flat_map(&placeholder_for(&1, roots, known))
    |> Enum.uniq_by(fn {path, _kind} -> path end)
    |> Enum.sort()
  end

  # ── Server ───────────────────────────────────────────────────────────────

  @impl GenServer
  @spec init(keyword()) :: {:ok, state(), {:continue, :recover}}
  def init(opts) do
    journal_dir =
      Keyword.get_lazy(opts, :journal_dir, fn ->
        Path.join(UserPaths.data_dir(), "sandbox-placeholders")
      end)

    SandboxGit.create_cache()
    state = %{journal_dir: journal_dir, records: %{}, monitors: %{}, files: %{}, retry: nil}
    {:ok, state, {:continue, :recover}}
  end

  @impl GenServer
  def handle_continue(:recover, state) do
    {records, stale} = read_leftovers(state.journal_dir)
    state = sweep_records(%{state | records: records})
    Enum.each(stale, &File.rm/1)
    {:noreply, state}
  end

  @impl GenServer
  def handle_call({:claim, paths, roots}, {caller, _tag}, state) do
    wanted = wanted(paths, roots, state.records)

    records =
      Enum.reduce(wanted, state.records, fn {path, kind}, records ->
        Map.update(records, path, %{kind: kind, holders: MapSet.new([caller])}, fn record ->
          %{record | holders: MapSet.put(record.holders, caller)}
        end)
      end)

    # The journal names a placeholder before it exists, so a crash in between leaves nothing unrecorded.
    state = write_journal(%{state | records: records})
    Enum.each(wanted, fn {path, _kind} -> create(path, records[path].kind) end)

    {:reply, Enum.map(wanted, &elem(&1, 0)), monitor(state, caller)}
  end

  def handle_call({:discard_on_release, file}, {caller, _tag}, state) do
    files = Map.update(state.files, caller, [file], &[file | &1])
    {:reply, :ok, monitor(%{state | files: files}, caller)}
  end

  def handle_call(:release, {caller, _tag}, state), do: {:reply, :ok, drop_holder(state, caller)}

  def handle_call(:sweep, _from, state) do
    state = sweep_records(state)
    {:reply, state.records |> Map.keys() |> Enum.sort(), state}
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state),
    do: {:noreply, drop_holder(state, pid)}

  def handle_info(:retry, state), do: {:noreply, sweep_records(%{state | retry: nil})}

  # ── Holders ──────────────────────────────────────────────────────────────

  @spec monitor(state(), pid()) :: state()
  defp monitor(%{monitors: monitors} = state, pid) when is_map_key(monitors, pid), do: state

  defp monitor(state, pid),
    do: %{state | monitors: Map.put(state.monitors, pid, Process.monitor(pid))}

  @spec drop_holder(state(), pid()) :: state()
  defp drop_holder(state, pid) do
    {ref, monitors} = Map.pop(state.monitors, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    {files, remaining} = Map.pop(state.files, pid, [])
    Enum.each(files, &File.rm/1)

    records =
      Map.new(state.records, fn {path, record} ->
        {path, %{record | holders: MapSet.delete(record.holders, pid)}}
      end)

    sweep_records(%{state | records: records, monitors: monitors, files: remaining})
  end

  # ── Removal ──────────────────────────────────────────────────────────────

  @spec sweep_records(state()) :: state()
  defp sweep_records(state) do
    unheld =
      for {path, %{holders: holders}} <- state.records, MapSet.size(holders) == 0, do: path

    mounted = mounted_by_a_sandbox(unheld)
    # Deepest first, so a directory is empty by the time it is its turn.
    removable = unheld |> Enum.reject(&(&1 in mounted)) |> Enum.sort(:desc)
    Enum.each(removable, &remove(&1, state.records[&1].kind))

    state = write_journal(%{state | records: Map.drop(state.records, removable)})
    schedule_retry(state, mounted != [])
  end

  @spec schedule_retry(state(), boolean()) :: state()
  defp schedule_retry(%{retry: nil} = state, true),
    do: %{state | retry: Process.send_after(self(), :retry, @retry_ms)}

  defp schedule_retry(state, _needed), do: state

  # The paths a running sandbox has something mounted on. Its first process is a `bwrap` inside the sandbox's own mount
  # namespace, so reading the `bwrap` processes is enough, whatever they were started with.
  @spec mounted_by_a_sandbox([String.t()]) :: [String.t()]
  defp mounted_by_a_sandbox([]), do: []

  defp mounted_by_a_sandbox(paths) do
    mounted =
      "/proc/[0-9]*"
      |> Path.wildcard()
      |> Enum.filter(&(File.read(Path.join(&1, "comm")) == {:ok, "bwrap\n"}))
      |> Enum.reduce(MapSet.new(), &add_mount_points/2)

    Enum.filter(paths, &MapSet.member?(mounted, &1))
  end

  # The fifth field of `mountinfo` is the mount point. While `bwrap` is still setting up it is below `/newroot`.
  @spec add_mount_points(String.t(), MapSet.t(String.t())) :: MapSet.t(String.t())
  defp add_mount_points(process, acc) do
    case File.read(Path.join(process, "mountinfo")) do
      {:ok, contents} ->
        contents
        |> String.split("\n", trim: true)
        |> Enum.reduce(acc, fn line, acc ->
          point = line |> String.split(" ") |> Enum.at(4) |> unescape_mount_point()
          MapSet.put(acc, String.replace_prefix(point, "/newroot/", "/"))
        end)

      {:error, _reason} ->
        acc
    end
  end

  # `mountinfo` writes space, tab, newline and backslash as octal escapes.
  @spec unescape_mount_point(String.t()) :: String.t()
  defp unescape_mount_point(point) do
    Regex.replace(~r/\\([0-7]{3})/, point, fn _all, octal -> <<String.to_integer(octal, 8)>> end)
  end

  # ── Files ────────────────────────────────────────────────────────────────

  @spec placeholder_for(String.t(), [String.t()], map()) :: [placeholder()]
  defp placeholder_for(path, roots, known) do
    case Enum.find([path | ancestors(path)], &Map.has_key?(known, &1)) do
      nil -> missing_placeholder(path, roots)
      held -> [{held, kind_of(known[held], held)}]
    end
  end

  @spec kind_of(term(), String.t()) :: kind()
  defp kind_of(%{kind: kind}, _path), do: kind
  defp kind_of(_other, path), do: new_kind(path)

  @spec missing_placeholder(String.t(), [String.t()]) :: [placeholder()]
  defp missing_placeholder(path, roots) do
    if present?(path) do
      []
    else
      first = first_missing(path)
      parent = Path.dirname(first)

      if File.dir?(parent) and Enum.any?(roots, &inside?(parent, &1)),
        do: [{first, new_kind(first)}],
        else: []
    end
  end

  @spec new_kind(String.t()) :: kind()
  defp new_kind(path) do
    if git_dir?(Path.dirname(path)), do: git_kind(Path.basename(path)), else: :directory
  end

  # Git dies on a `commondir` it cannot read and on an empty one, and reads `config.worktree` as a file.
  @spec git_kind(String.t()) :: kind()
  defp git_kind("commondir"), do: {:file, ".\n"}
  defp git_kind("config.worktree"), do: {:file, ""}
  defp git_kind(_name), do: :directory

  @spec create(String.t(), kind()) :: :ok | {:error, File.posix()}
  defp create(path, :directory) do
    case File.mkdir(path) do
      {:error, :eexist} -> :ok
      result -> result
    end
  end

  defp create(path, {:file, contents}) do
    case File.write(path, contents, [:exclusive]) do
      {:error, :eexist} -> :ok
      result -> result
    end
  end

  # Only what is still as it was made: a directory that gained contents or a file somebody rewrote is theirs.
  @spec remove(String.t(), kind()) :: :ok | {:error, File.posix()}
  defp remove(path, :directory), do: File.rmdir(path)

  defp remove(path, {:file, contents}) do
    case File.read(path) do
      {:ok, ^contents} -> File.rm(path)
      _changed -> :ok
    end
  end

  @spec write_journal(state()) :: state()
  defp write_journal(%{records: records} = state) when map_size(records) == 0 do
    _missing_is_fine = File.rm(journal_file(state.journal_dir))
    state
  end

  defp write_journal(state) do
    entries = Enum.map(state.records, fn {path, %{kind: kind}} -> {path, kind} end)

    with :ok <- File.mkdir_p(state.journal_dir),
         :ok <- File.write(journal_file(state.journal_dir), :erlang.term_to_binary(entries)) do
      state
    else
      {:error, reason} ->
        Minga.Log.warning(
          :agent,
          "Could not record sandbox placeholders: #{inspect(reason)}. A crash would leave them behind."
        )

        state
    end
  end

  @spec journal_file(String.t()) :: String.t()
  defp journal_file(dir), do: Path.join(dir, System.pid())

  # Journals of Minga processes that are gone (and this one's, after a restart of this process).
  @spec read_leftovers(String.t()) :: {%{String.t() => entry()}, [String.t()]}
  defp read_leftovers(dir) do
    own = System.pid()

    names =
      case File.ls(dir) do
        {:ok, names} -> Enum.filter(names, &(&1 == own or not File.dir?("/proc/#{&1}")))
        {:error, _reason} -> []
      end

    records =
      for name <- names, {path, kind} <- read_journal(Path.join(dir, name)), into: %{} do
        {path, %{kind: kind, holders: MapSet.new()}}
      end

    stale = for name <- names, name != own, do: Path.join(dir, name)
    {records, stale}
  end

  @spec read_journal(String.t()) :: [placeholder()]
  defp read_journal(file) do
    with {:ok, binary} <- File.read(file),
         entries when is_list(entries) <- :erlang.binary_to_term(binary, [:safe]) do
      Enum.filter(entries, &placeholder?/1)
    else
      _unreadable -> []
    end
  rescue
    ArgumentError -> []
  end

  @spec placeholder?(term()) :: boolean()
  defp placeholder?({path, kind}) when is_binary(path) do
    name = Path.basename(path)
    parent = Path.dirname(path)

    Path.type(path) == :absolute and Path.expand(path) == path and
      ((name in SandboxPolicy.protected_names() and kind == :directory) or
         (name == "skills" and Path.basename(parent) == ".agents" and kind == :directory) or
         (name in @git_dir_names and git_dir?(parent) and kind == git_kind(name)))
  end

  defp placeholder?(_other), do: false

  @spec git_dir?(String.t()) :: boolean()
  defp git_dir?(dir), do: File.regular?(Path.join(dir, "HEAD"))

  @spec present?(String.t()) :: boolean()
  defp present?(path), do: match?({:ok, _stat}, File.lstat(path))

  @spec first_missing(String.t()) :: String.t()
  defp first_missing(path) do
    parent = Path.dirname(path)
    if parent == path or present?(parent), do: path, else: first_missing(parent)
  end

  @spec ancestors(String.t()) :: [String.t()]
  defp ancestors(path) do
    case Path.dirname(path) do
      ^path -> []
      parent -> [parent | ancestors(parent)]
    end
  end

  @spec inside?(String.t(), String.t()) :: boolean()
  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")
end
