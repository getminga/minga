# credo:disable-for-this-file Credo.Check.Refactor.RedundantWithClauseResult

defmodule MingaAgent.ProjectView do
  @moduledoc """
  Workspace-local access to live project files (ADR-0012).

  A conditional mutation goes through the file's buffer, which checks the revision and writes the file (`Minga.Buffer.conditional_mutate/6`). A file with no buffer gets one through `Minga.Buffer.acquire_file/3`, with no window. Every mutation takes a lease on its buffer, held by the task's turn (`lease_holder`, by default the calling process), whether the buffer was open or not, so a buffer opened only for Minga closes when the last task using it ends, and a buffer you have open is never closed by Minga (ADR-0012, decision 8). An edit to a buffer with your unsaved edits waits for your save and calls `on_wait` (decision 4).

  Reads come from the file's open buffer, including your unsaved edits, or from disk. Commands run in the project root.

  Every path is checked by `Minga.Project.WriteTarget`: a symlink leading outside the project root is refused with `{:error, :outside_project_root}`. Mutations revalidate their destination at the buffer's write boundary.
  """

  alias Minga.Buffer
  alias Minga.Buffer.Author
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Persistence
  alias Minga.Buffer.Persistence.SystemFileSystem
  alias Minga.Project.WriteTarget
  alias MingaAgent.ProjectView.PathResolver
  alias MingaAgent.ProjectView.Source
  alias MingaAgent.WorkingFolder

  require Author

  @file_system {SystemFileSystem, []}

  @typedoc "A handle to a live project in one workspace."
  @type t :: %__MODULE__{
          project_root: String.t(),
          launch_folder: WorkingFolder.launch_selection() | nil,
          worktree_metadata: {WorkingFolder.launch_selection(), String.t()} | nil,
          edit_source: EditSource.undo_source()
        }
  @enforce_keys [:project_root]
  defstruct [:project_root, :launch_folder, :worktree_metadata, edit_source: :agent]

  @typedoc "Directory listing entry."
  @type directory_entry :: %{name: String.t(), type: :file | :directory}

  @typedoc """
  Options for a conditional mutation.

  - `:on_wait`: called with the buffer's pid when the edit waits for the user to save it.
  - `:lease_holder`: the process whose life the buffer lease lasts, normally the task's turn.
  - `:admission`: asks the session to grant the buffer a one-shot effect permit.
  - `:planned_target`: pins the path and, if open, the owner observed when a batch was planned.
  - `:approved_target`: pins the checkout, destination and observed owner of an offered diff.
  """
  @type mutate_opt ::
          {:on_wait, (pid() -> term())}
          | {:lease_holder, pid()}
          | {:admission,
             (pid() ->
                {:ok, FileMutation.Admission.t()} | {:error, :stale_invocation})}
          | {:planned_target, planned_target()}
          | {:approved_target, approved_target()}

  @opaque approved_target :: {FileMutation.identity(), FileMutation.target()}
  @type mutation_preview ::
          {:ok, FileMutation.source(), binary() | :deleted, approved_target()} | {:error, term()}
  @typep mutation_route :: :project_view | :buffer

  @type planned_target ::
          {requested :: String.t(), resolved :: String.t(), pid() | nil, WriteTarget.stamp()}

  @doc "Returns this handle with its conditional mutations attributed to `source`."
  @spec attribute(t(), EditSource.undo_source()) :: t()
  def attribute(%__MODULE__{} = view, source), do: %{view | edit_source: source}

  @doc "Creates a project view rooted at `project_root`."
  @spec direct(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def direct(project_root, opts \\ []) when is_binary(project_root) do
    root = Path.expand(project_root)
    launch = Keyword.get(opts, :launch_folder)

    with :ok <- check_launch(launch, root),
         :ok <- if(File.dir?(root), do: :ok, else: {:error, {:not_a_directory, root}}) do
      {:ok,
       %__MODULE__{
         project_root: root,
         launch_folder: launch
       }}
    end
  end

  @doc "Pins a registered worktree to its checkout and Git metadata directories."
  @spec worktree(String.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def worktree(root, common) do
    launch = WorkingFolder.pin_launch({:project, root})
    metadata = {WorkingFolder.pin_launch({:folder, Minga.Git.Metadata.directory(root)}), common}

    with {:ok, view} <- direct(root, launch_folder: launch),
         :ok <- check_worktree_metadata(metadata, root) do
      {:ok, %{view | worktree_metadata: metadata}}
    end
  end

  @doc "Maps a tool path to a logical path relative to the project root."
  @spec logical_path(t(), String.t()) :: {:ok, String.t()} | {:error, :path_traversal}
  def logical_path(%__MODULE__{project_root: root}, path) when is_binary(path),
    do: PathResolver.logical_path(root, path)

  @doc "Reads a file from the view."
  @spec read_file(t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def read_file(%__MODULE__{} = view, relative_path) do
    with {:ok, source} <- resolve_source(view, relative_path),
         :ok <- check_root(view),
         do: read_live(source)
  end

  @doc "Resolves one source owner without materializing the file content."
  @spec resolve_source(t(), String.t()) :: {:ok, Source.t()} | {:error, term()}
  def resolve_source(%__MODULE__{} = view, relative_path) do
    with {:ok, relative_path} <- normalize_relative_path(relative_path),
         :ok <- check_root(view),
         {:ok, real_path} <-
           WriteTarget.read_path(view.project_root, relative_path, @file_system) do
      source_id = source_id(view, relative_path)

      case Buffer.editable_file_owner(source_id) do
        {:ok, buffer} -> {:ok, Source.buffer(source_id, buffer)}
        :not_found -> {:ok, Source.disk(source_id, real_path)}
        {:error, :ambiguous_file_owner} = error -> error
      end
    end
  end

  @doc """
  Prepares the mutation without opening a new buffer, leasing a buffer, waiting, or writing.
  An open-buffer-only route has no disk fallback.
  """
  @spec preflight_mutation(
          t(),
          String.t(),
          FileMutation.expectation(),
          FileMutation.operation(),
          mutation_route()
        ) :: mutation_preview()
  def preflight_mutation(%__MODULE__{} = view, path, expected, operation, route) do
    launch = WorkingFolder.pin_launch({:folder, view.project_root})

    with {:ok, relative} <- logical_path(view, path),
         {:ok, relative} <- normalize_relative_path(relative),
         :ok <- check_root(view),
         {:ok, {_, backing} = target} <- destination(view, relative, operation),
         {:ok, stamp} <- approval_stamp(backing),
         source_id = source_id(view, relative),
         identity = {route, source_id},
         {:ok, owner} <- preview_owner(identity),
         checked =
           approval_target(view, relative, operation, identity, target, launch, owner, stamp),
         {:ok, before, proposed} <-
           prepare_at_owner(owner, backing, expected, operation, identity, checked),
         :ok <- validate_approved_target(checked, target, source_id, :admit),
         {:ok, ^owner} <- preview_owner(identity) do
      {:ok, before, proposed, {identity, checked}}
    else
      {:ok, _changed} -> {:error, :write_target_changed}
      {:error, _reason} = error -> error
    end
  end

  @doc "Checks that the approved route is the route asked to commit."
  @spec approved_file_target(approved_target() | nil, FileMutation.identity()) ::
          {:ok, FileMutation.target() | nil} | {:error, :write_target_changed}
  def approved_file_target(nil, _identity), do: {:ok, nil}
  def approved_file_target({identity, checked}, identity), do: {:ok, checked}
  def approved_file_target(_approved, _identity), do: {:error, :write_target_changed}

  @doc "Commits one complete mutation only when its owning source still matches the revision."
  @spec conditional_mutate(
          t(),
          String.t(),
          FileMutation.expectation(),
          FileMutation.operation(),
          [mutate_opt()]
        ) :: {:ok, FileMutation.Receipt.t()} | {:error, term()}
  def conditional_mutate(%__MODULE__{} = view, relative_path, expected, operation, opts \\ [])
      when is_list(opts) do
    planned = Keyword.get(opts, :planned_target)

    with {:ok, relative_path} <- normalize_relative_path(relative_path),
         source_id = source_id(view, relative_path),
         identity = {:project_view, source_id},
         {:ok, approved} <- approved_file_target(Keyword.get(opts, :approved_target), identity),
         :ok <- check_root(view),
         {:ok, target} <- destination(view, relative_path, operation),
         :ok <- validate_approved_target(approved, target, source_id, :admit),
         :ok <- validate_planned_path(view, target, planned),
         :ok <- validate_planned_stamp(planned, :admit),
         {:ok, buffer} <- acquire_buffer(view, source_id, operation, opts),
         :ok <- validate_planned_owner(buffer, planned) do
      if view.worktree_metadata, do: Minga.Session.ReviewIndex.ensure_started(view.project_root)

      checked =
        {target,
         fn path, phase ->
           with :ok <- check_root(view),
                :ok <- validate_edit_owner(source_id, buffer),
                {:ok, current} <-
                  checked_destination(view, relative_path, operation, source_id, path),
                :ok <- validate_approved_target(approved, current, path, phase),
                :ok <- validate_planned_path(view, current, planned),
                :ok <- validate_planned_stamp(planned, phase),
                do: {:ok, current}
         end}

      mutate_buffer(
        buffer,
        {expected, operation},
        identity,
        view,
        Keyword.put(opts, :target, checked)
      )
    end
  end

  @doc "Lists a directory in the view."
  @spec list_directory(t(), String.t()) :: {:ok, [directory_entry()]} | {:error, term()}
  def list_directory(%__MODULE__{} = view, relative_path) do
    with {:ok, relative_path} <- normalize_relative_path(relative_path, allow_root: true),
         :ok <- check_root(view),
         {:ok, directory} <- directory_path(view, relative_path),
         {:ok, names} <- File.ls(directory) do
      {:ok, names |> Enum.sort() |> Enum.map(&directory_entry(directory, &1))}
    end
  end

  @doc "Returns the directory shell commands should run in."
  @spec working_dir(t()) :: String.t() | {:error, term()}
  def working_dir(%__MODULE__{project_root: root} = view) do
    with :ok <- check_root(view), do: root
  end

  @doc "Returns a checked working directory suitable for shell and search tools."
  @spec prepare_working_dir(t()) :: {:ok, String.t()} | {:error, term()}
  def prepare_working_dir(%__MODULE__{project_root: root} = view) do
    with :ok <- check_root(view), do: {:ok, root}
  end

  @doc "Returns the environment variables shell commands should use."
  @spec command_env(t()) :: [{String.t(), String.t()}] | {:error, term()}
  def command_env(%__MODULE__{} = view) do
    with :ok <- check_root(view), do: []
  end

  @doc "Returns true when the launch directory remains available."
  @spec active?(t()) :: boolean()
  def active?(%__MODULE__{} = view), do: check_root(view) == :ok

  @spec check_root(t()) :: :ok | {:error, :launch_folder_changed}
  defp check_root(%__MODULE__{
         launch_folder: launch,
         project_root: root,
         worktree_metadata: metadata
       }) do
    with :ok <- check_launch(launch, root),
         :ok <- check_worktree_metadata(metadata, root),
         do: if(File.dir?(root), do: :ok, else: {:error, :launch_folder_changed})
  end

  @spec check_worktree_metadata({WorkingFolder.launch_selection(), String.t()} | nil, String.t()) ::
          :ok | {:error, :launch_folder_changed}
  defp check_worktree_metadata(nil, _root), do: :ok

  defp check_worktree_metadata({launch, common}, root) do
    with :ok <- check_launch(launch, Minga.Git.Metadata.directory(root)) do
      if Minga.Git.Metadata.worktree_member?(root, common),
        do: :ok,
        else: {:error, :launch_folder_changed}
    end
  end

  @spec check_launch(WorkingFolder.launch_selection() | nil, String.t()) ::
          :ok | {:error, :launch_folder_changed}
  defp check_launch(nil, _root), do: :ok

  defp check_launch(launch, root) do
    if WorkingFolder.launch_directory?(launch, root),
      do: :ok,
      else: {:error, :launch_folder_changed}
  end

  @spec normalize_relative_path(String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :invalid_path | :path_traversal}
  def normalize_relative_path(path, opts \\ []) when is_binary(path) do
    components = path |> Path.split() |> Enum.reject(&(&1 in [".", ""]))

    cond do
      Path.type(path) == :absolute or ".." in components -> {:error, :path_traversal}
      components != [] -> {:ok, Path.join(components)}
      Keyword.get(opts, :allow_root, false) -> {:ok, ""}
      true -> {:error, :invalid_path}
    end
  end

  # ── Live edits through buffers ──

  # The source id is the path the agent names in the project, the same for reads and writes, so the revision a read
  # returns is the one the buffer checks.
  @spec source_id(t(), String.t()) :: String.t()
  defp source_id(%__MODULE__{project_root: root}, relative_path),
    do: Path.join(root, relative_path)

  # A deletion unlinks the named entry, so an in-project symlink is removed rather than its target; every other
  # operation writes the file the path resolves to. Either way the path must stay inside the project.
  @spec destination(t(), String.t(), FileMutation.operation()) ::
          {:ok, FileMutation.destination()} | {:error, term()}
  defp destination(view, relative_path, :delete) do
    with {:ok, entry} <-
           WriteTarget.remove_path(view.project_root, relative_path, @file_system),
         {:ok, backing} <-
           WriteTarget.read_path(view.project_root, relative_path, @file_system) do
      {:ok, {entry, backing}}
    end
  end

  defp destination(view, relative_path, _operation) do
    with {:ok, path} <-
           WriteTarget.write_path(view.project_root, relative_path, @file_system),
         do: {:ok, {path, path}}
  end

  @spec checked_destination(
          t(),
          String.t(),
          FileMutation.operation(),
          String.t(),
          String.t()
        ) ::
          {:ok, FileMutation.destination()} | {:error, term()}
  defp checked_destination(view, relative_path, operation, source_id, source_id),
    do: destination(view, relative_path, operation)

  defp checked_destination(view, relative_path, operation, _source_id, buffer_path) do
    with {:ok, {_, backing} = target} <- destination(view, relative_path, operation),
         {:ok, {_, ^backing}} <-
           WriteTarget.relative_path(view.project_root, buffer_path, @file_system) do
      {:ok, target}
    else
      _ -> {:error, :write_target_changed}
    end
  end

  @spec preview_owner(FileMutation.identity()) :: {:ok, pid() | nil} | {:error, term()}
  defp preview_owner({:project_view, path}) do
    case Buffer.editable_file_owner(path) do
      :not_found -> {:ok, nil}
      found -> found
    end
  end

  defp preview_owner({:buffer, path}) do
    case Buffer.pid_for_file(path) do
      :not_found -> {:error, :editable_view_unavailable}
      found -> found
    end
  end

  @spec prepare_at_owner(
          pid() | nil,
          String.t(),
          FileMutation.expectation(),
          FileMutation.operation(),
          FileMutation.identity(),
          FileMutation.target()
        ) :: FileMutation.preflight()
  defp prepare_at_owner(
         nil,
         backing,
         expected,
         operation,
         {_, path} = identity,
         {target, _} = checked
       ) do
    with :ok <- validate_approved_target(checked, target, path, :admit),
         read = Persistence.read_text(:local, backing),
         {:ok, proposed, _geometry} <-
           FileMutation.prepare(read, nil, identity, expected, operation) do
      {:ok, read, proposed}
    end
  end

  defp prepare_at_owner(buffer, _backing, expected, operation, identity, checked),
    do: Buffer.preflight_mutation(buffer, expected, operation, identity, checked)

  @spec approval_target(
          t(),
          String.t(),
          FileMutation.operation(),
          FileMutation.identity(),
          FileMutation.destination(),
          WorkingFolder.launch_selection(),
          pid() | nil,
          WriteTarget.stamp() | :absent
        ) :: FileMutation.target()
  defp approval_target(
         view,
         relative,
         operation,
         {_, source_id} = identity,
         target,
         launch,
         owner,
         stamp
       ) do
    {target,
     fn path, phase ->
       with :ok <- check_launch(launch, view.project_root),
            :ok <- check_root(view),
            :ok <- validate_approved_owner(identity, owner),
            {:ok, {_, backing} = current} <-
              checked_destination(view, relative, operation, source_id, path),
            :ok <- validate_approval_stamp(backing, stamp, phase) do
         {:ok, current}
       end
     end}
  end

  @spec validate_approved_owner(FileMutation.identity(), pid() | nil) ::
          :ok | {:error, :write_target_changed | :ambiguous_file_owner}
  defp validate_approved_owner(_identity, nil), do: :ok

  defp validate_approved_owner(identity, owner) do
    case preview_owner(identity) do
      {:ok, ^owner} -> :ok
      {:error, :ambiguous_file_owner} = error -> error
      _changed -> {:error, :write_target_changed}
    end
  end

  @spec approval_stamp(String.t()) :: {:ok, WriteTarget.stamp() | :absent} | {:error, term()}
  defp approval_stamp(backing) do
    case WriteTarget.file_stamp(backing) do
      {:error, :enoent} -> {:ok, :absent}
      result -> result
    end
  end

  @spec validate_approval_stamp(
          String.t(),
          WriteTarget.stamp() | :absent,
          FileMutation.target_phase()
        ) :: :ok | {:error, :write_target_changed}
  # A save the write was waiting for may replace the entry's inode. Keep checking the original
  # checkout, name and owner; after admission the existing buffer protocol handles the new text.
  defp validate_approval_stamp(backing, stamp, :admit) do
    if approval_stamp(backing) == {:ok, stamp}, do: :ok, else: {:error, :write_target_changed}
  end

  defp validate_approval_stamp(_backing, _stamp, :recheck), do: :ok

  @spec validate_approved_target(
          FileMutation.target() | nil,
          FileMutation.destination(),
          String.t(),
          FileMutation.target_phase()
        ) :: :ok | {:error, :write_target_changed | :ambiguous_file_owner}
  defp validate_approved_target(nil, _current, _path, _phase), do: :ok

  defp validate_approved_target({current, resolve}, current, path, phase) do
    case resolve.(path, phase) do
      {:ok, ^current} -> :ok
      {:error, :ambiguous_file_owner} = error -> error
      _changed -> {:error, :write_target_changed}
    end
  end

  defp validate_approved_target(_approved, _current, _path, _phase),
    do: {:error, :write_target_changed}

  @spec validate_edit_owner(String.t(), pid()) ::
          :ok | {:error, :ambiguous_file_owner | :write_target_changed}
  defp validate_edit_owner(path, buffer) do
    case Buffer.editable_file_owner(path) do
      {:ok, ^buffer} -> :ok
      {:error, :ambiguous_file_owner} = error -> error
      _owner_changed -> {:error, :write_target_changed}
    end
  end

  @spec validate_planned_path(
          t(),
          FileMutation.destination(),
          planned_target() | nil
        ) ::
          :ok | {:error, :write_target_changed}
  defp validate_planned_path(_view, _target, nil), do: :ok

  defp validate_planned_path(_view, {path, path}, {path, path, _owner, _stamp}), do: :ok

  defp validate_planned_path(view, {resolved, resolved}, {requested, resolved, _owner, _stamp}) do
    case WriteTarget.relative_path(view.project_root, requested, @file_system) do
      {:ok, {_, ^resolved}} -> :ok
      _ -> {:error, :write_target_changed}
    end
  end

  defp validate_planned_path(_view, _target, _planned), do: {:error, :write_target_changed}

  @spec validate_planned_owner(pid(), planned_target() | nil) ::
          :ok | {:error, :write_target_changed}
  defp validate_planned_owner(_buffer, nil), do: :ok
  defp validate_planned_owner(_buffer, {_requested, _resolved, nil, _stamp}), do: :ok
  defp validate_planned_owner(buffer, {_requested, _resolved, buffer, _stamp}), do: :ok
  defp validate_planned_owner(_buffer, _planned), do: {:error, :write_target_changed}

  @spec validate_planned_stamp(
          planned_target() | nil,
          FileMutation.target_phase()
        ) ::
          :ok | {:error, :write_target_changed}
  # The plan's entry must be unchanged when admitted. After parking, a user's save may replace that
  # entry's inode; the buffer rechecks the destination path and the operation's exact text instead.
  defp validate_planned_stamp({_requested, resolved, _owner, stamp}, :admit) do
    if WriteTarget.file_stamp(resolved) == {:ok, stamp},
      do: :ok,
      else: {:error, :write_target_changed}
  end

  defp validate_planned_stamp(_planned, _phase), do: :ok

  @spec acquire_buffer(
          t(),
          String.t(),
          FileMutation.operation(),
          [mutate_opt()]
        ) :: {:ok, pid()} | {:error, term()}
  defp acquire_buffer(view, path, operation, opts) do
    acquisition = [
      lease: Keyword.get(opts, :lease_holder, self()),
      author: open_author(view.edit_source),
      allow_missing: creates?(operation)
    ]

    case Buffer.acquire_file(path, Minga.Events.default_registry(), acquisition) do
      {:ok, buffer, _origin} -> {:ok, buffer}
      {:error, _reason} = error -> error
    end
  end

  # Only a creation may start a buffer for a file that does not exist; anything else reports it missing.
  @spec creates?(FileMutation.operation()) :: boolean()
  defp creates?({:create, _content}), do: true
  defp creates?(_operation), do: false

  @spec open_author(Minga.Buffer.EditSource.undo_source()) :: Minga.Events.BufferEvent.author()
  defp open_author(source) when Author.is_key(source), do: source
  defp open_author(_source), do: :minga

  @spec mutate_buffer(
          pid(),
          {FileMutation.expectation(), FileMutation.operation()},
          FileMutation.identity(),
          t(),
          keyword()
        ) :: {:ok, FileMutation.Receipt.t()} | {:error, term()}
  defp mutate_buffer(buffer, {expected, operation}, identity, view, opts) do
    Buffer.conditional_mutate(
      buffer,
      expected,
      operation,
      identity,
      view.edit_source,
      Keyword.take(opts, [:on_wait, :admission, :target])
    )
  catch
    :exit, reason -> {:error, {:buffer_unavailable, reason}}
  end

  # Reads the text you would see: the open buffer's, or the file on disk when no buffer has it.
  @spec read_live(Source.t()) :: {:ok, binary()} | {:error, term()}
  defp read_live(%Source{owner: {:buffer, buffer}}) do
    {:ok, Buffer.content(buffer)}
  catch
    :exit, reason -> {:error, {:buffer_unavailable, reason}}
  end

  defp read_live(%Source{owner: {:disk, path}}), do: File.read(path)

  @spec directory_path(t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  defp directory_path(%__MODULE__{project_root: root}, ""), do: {:ok, root}

  defp directory_path(%__MODULE__{project_root: root}, relative_path),
    do: WriteTarget.read_path(root, relative_path, @file_system)

  @spec directory_entry(String.t(), String.t()) :: directory_entry()
  defp directory_entry(directory, name) do
    type = if File.dir?(Path.join(directory, name)), do: :directory, else: :file
    %{name: name, type: type}
  end
end
