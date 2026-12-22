defmodule Minga.Buffer.CancellationGate do
  @moduledoc """
  Lock-free cancellation gates checked synchronously by buffer mutations and retries.

  Turn stop (`Cmd-.`) and reject-save confirmation (`SPC a d` `y` and `SPC a u` `y`) must stop edits immediately when the user acts, before asynchronous `Session` or `Buffer` mailbox round-trips complete. Each active turn gets a shared `:atomics` flag in ETS that callers flip at press time. An in-file reject-save registers a token for `{buffer_pid, task_id}`; rejecting the whole task reserves its ID until all its files are decided.

  A successful review-buffer reject seals the canonical file for the durable task ID, independently of any buffer or turn lifetime.
  """

  alias Minga.Buffer.Author
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation.Admission
  alias Minga.Buffer.Persistence.Backing
  alias Minga.Core.FileIdentity
  alias Minga.Project.Root

  require Author

  @turn_table :minga_cancellation_turns
  @reject_table :minga_cancellation_rejects
  @review_reject_table :minga_cancellation_review_rejects
  @review_move_table :minga_cancellation_review_moves
  @path_admission Minga.Buffer.PathAdmission
  @task_registry __MODULE__.Registry

  @type turn_target :: {String.t(), String.t()}
  @type reject_token :: {pid(), [Author.id()], reference()}
  @type review_file :: String.t() | {node(), String.t()}
  @typep review_fence :: {Author.id(), review_file(), FileIdentity.t() | nil}
  @typep move_key :: {String.t(), reference()}
  @typep pending_move ::
           {move_key(), String.t(), [review_fence()], FileIdentity.t() | :directory, boolean()}
  @typep file_move :: {String.t(), String.t(), [review_fence()]}
  @typep rename_method :: (String.t(), String.t() -> :ok | {:error, term()})
  @typep move_proof :: :same_object | :same_entry | :unverified
  @typep review_path_identity :: FileIdentity.t() | {:missing, FileIdentity.t(), String.t()}
  @opaque task_halt :: {String.t(), reference()}
  @opaque file_commit :: {String.t(), reference()}
  @opaque reject_step :: {:reject_step, pid(), task_halt() | nil, reference()}
  @type write_participant :: file_commit() | reject_step()

  @doc "Publishes the calling Session under its durable task ID before it can admit work."
  @spec register_task_session(String.t()) :: :ok
  @spec register_task_session(String.t(), String.t() | nil) :: :ok
  def register_task_session(task_id, previous_id \\ nil)
  def register_task_session(task_id, task_id), do: :ok

  def register_task_session(task_id, previous_id) do
    {:ok, _} = Registry.register(@task_registry, task_id, :session)
    if previous_id, do: Registry.unregister_match(@task_registry, previous_id, :session)
    :ok
  end

  @doc "Finds Session owners that may have admitted work for the task."
  @spec task_sessions(String.t()) :: [pid()]
  def task_sessions(task_id) do
    for {pid, :session} <- Registry.lookup(@task_registry, task_id), do: pid
  end

  @doc "Reserves the task until the calling editor finishes rejection or exits."
  @spec begin_task_halt(String.t() | nil) :: {:ok, task_halt() | nil} | {:error, :busy}
  def begin_task_halt(nil), do: {:ok, nil}

  def begin_task_halt(task_id) do
    ref = make_ref()
    token = {task_id, ref}
    owner = self()
    {:ok, _} = Registry.register(@task_registry, task_id, {:halt, ref})

    if Enum.any?(Registry.lookup(@task_registry, task_id), fn
         {^owner, {:halt, ^ref}} -> false
         entry -> excludes_task?(entry)
       end) do
      end_task_halt(token)
      {:error, :busy}
    else
      {:ok, token}
    end
  end

  @doc "Releases only this operation's reservation, owned by the caller."
  @spec end_task_halt(task_halt() | nil) :: :ok
  def end_task_halt(nil), do: :ok

  def end_task_halt({task_id, ref}),
    do: Registry.unregister_match(@task_registry, task_id, {:halt, ref})

  @doc "Checks that an editor still owns this exact halt reservation."
  @spec task_halt_current?(task_halt() | nil) :: boolean()
  @spec task_halt_current?(task_halt() | nil, pid()) :: boolean()
  def task_halt_current?(token, owner \\ self())
  def task_halt_current?(nil, owner), do: Process.alive?(owner)

  def task_halt_current?({task_id, ref}, owner),
    do: Process.alive?(owner) and {:halt, ref} in Registry.values(@task_registry, task_id, owner)

  @doc "Checks task-wide admission before a Session starts a request."
  @spec task_halt_reserved?(String.t() | nil) :: boolean()
  def task_halt_reserved?(nil), do: false

  def task_halt_reserved?(task_id),
    do: Enum.any?(Registry.lookup(@task_registry, task_id), &excludes_task?/1)

  # Registry retires dead owners. Checking liveness after a lookup could discard
  # the old lease from a snapshot taken before its writer registered.
  @spec excludes_task?({pid(), term()}) :: boolean()
  defp excludes_task?({_owner, {:halt, _ref}}), do: true
  defp excludes_task?({_owner, {:reject_writer, _, _}}), do: true
  defp excludes_task?(_entry), do: false

  @doc "Identifies the durable task covered by this reservation."
  @spec task_halt_id(task_halt()) :: String.t()
  def task_halt_id({task_id, _ref}), do: task_id

  @doc "Publishes a named task's disk writer before checking whether it may commit."
  @spec begin_file_commit(EditSource.undo_source(), Admission.t() | nil) :: file_commit() | nil
  def begin_file_commit(source, admission) when Author.is_key(source) do
    ref = if admission, do: admission.ref, else: make_ref()
    commit = {elem(source, 1), ref}
    :ok = join_file_commit(commit)
    commit
  end

  def begin_file_commit(_source, _admission), do: nil

  @doc "Keeps an authorized write visible independently of the process that sent it."
  @spec join_file_commit(write_participant() | nil) :: :ok
  def join_file_commit(nil), do: :ok

  def join_file_commit(participant) do
    {key, value} = participant_entry(participant)
    {:ok, _} = Registry.register(@task_registry, key, value)
    :ok
  end

  @doc "Retires the calling writer's participation after it can no longer commit."
  @spec end_file_commit(write_participant() | nil) :: :ok
  def end_file_commit(nil), do: :ok

  def end_file_commit(participant) do
    {key, value} = participant_entry(participant)
    Registry.unregister_match(@task_registry, key, value)
  end

  @spec participant_entry(write_participant()) :: {term(), term()}
  defp participant_entry({task_id, ref}), do: {task_id, {:file_commit, ref}}

  defp participant_entry({:reject_step, _, {task_id, halt_ref}, step_ref}),
    do: {task_id, {:reject_writer, halt_ref, step_ref}}

  defp participant_entry({:reject_step, _, nil, step_ref}),
    do: {{:untasked_reject, step_ref}, {:reject_writer, nil, step_ref}}

  @doc "Identifies one file decision authorized only by the original editor and its exact halt."
  @spec reject_step(task_halt() | nil, pid()) :: reject_step()
  def reject_step(halt, owner), do: {:reject_step, owner, halt, make_ref()}

  @doc "Checks the primary authority, not the writer registrations that only keep the task halted."
  @spec authorize_reject_step(reject_step()) :: :ok | {:error, :reject_abandoned}
  def authorize_reject_step({:reject_step, owner, halt, _ref}) do
    if task_halt_current?(halt, owner), do: :ok, else: {:error, :reject_abandoned}
  end

  @doc "After losing the Buffer reply, waits for this step's already-authorized workers off the editor."
  @spec await_reject_writers(reject_step()) :: :ok
  def await_reject_writers(step) do
    {key, value} = participant_entry(step)

    for {writer, ^value} <- Registry.lookup(@task_registry, key) do
      monitor = Process.monitor(writer)

      receive do
        {:DOWN, ^monitor, :process, ^writer, _reason} -> :ok
      end
    end

    :ok
  end

  @doc "Checks for outstanding writers while the editor holds the task halt."
  @spec file_commit_pending?(task_halt() | nil) :: boolean()
  def file_commit_pending?(nil), do: false

  def file_commit_pending?({task_id, _ref}) do
    Enum.any?(Registry.lookup(@task_registry, task_id), fn
      {writer, {:file_commit, _ref}} -> Process.alive?(writer)
      _other -> false
    end)
  end

  @doc "Ensures the cancellation gate ETS tables exist."
  @spec init() :: :ok
  def init do
    ensure_table(@turn_table, [
      :named_table,
      :public,
      :set,
      {:read_concurrency, true},
      {:write_concurrency, true}
    ])

    ensure_table(@reject_table, [
      :named_table,
      :public,
      :bag,
      {:read_concurrency, true},
      {:write_concurrency, true}
    ])

    ensure_table(@review_reject_table, [
      :named_table,
      :public,
      :bag,
      {:read_concurrency, true},
      {:write_concurrency, true}
    ])

    ensure_table(@review_move_table, [
      :named_table,
      :public,
      :ordered_set,
      {:read_concurrency, true},
      {:write_concurrency, true}
    ])

    :ok
  end

  @doc "Seals a successfully rejected file against further writes from exactly these tasks."
  @spec seal_review_reject(review_file(), Backing.t() | nil, [Author.id()]) :: :ok
  def seal_review_reject(file, backing, tasks) do
    identity = Backing.identity(backing)
    :ets.insert(@review_reject_table, Enum.map(tasks, &{&1, file, identity}))
    :ok
  end

  @doc "Moves a local entry, guarding its fenced destinations before the rename becomes visible."
  @spec rename_local_entry(String.t(), String.t(), rename_method()) :: :ok | {:error, term()}
  def rename_local_entry(source, destination, rename \\ &File.rename/2) do
    # The operation owns its reservations until the syscall result is settled,
    # even if the editor or its effect worker goes away in the meantime.
    caller = self()
    token = make_ref()

    {worker, monitor} =
      spawn_monitor(fn ->
        result = reserve_review_move(source, destination, rename, token)
        send(caller, {token, result})
      end)

    receive do
      {^token, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^worker, reason} ->
        exit(reason)
    end
  end

  @doc "Holds a specific file against overlapping review moves until its reject has installed."
  @spec with_review_commit(String.t(), (-> result)) :: result | {:error, :review_move_in_progress}
        when result: term()
  def with_review_commit(file, action) do
    case with_path_keys([{:review_commit, file}], fn -> commit_unless_moving(file, action) end) do
      {:error, :destination_open} -> {:error, :review_move_in_progress}
      result -> result
    end
  end

  @spec commit_unless_moving(String.t(), (-> result)) ::
          result | {:error, :review_move_in_progress}
        when result: term()
  defp commit_unless_moving(file, action) do
    if review_move_covers?(file), do: {:error, :review_move_in_progress}, else: action.()
  end

  @spec reserve_review_move(String.t(), String.t(), rename_method(), reference()) ::
          :ok | {:error, term()}
  defp reserve_review_move(source, destination, rename, token) do
    with {:ok, to} <- Root.canonical_path(destination, allow_missing: true),
         {:ok, %File.Stat{type: type}} <- File.lstat(source),
         {:ok, from} <- review_move_source(source, type) do
      keys = Enum.uniq([to, {:review_move, from}, {:review_move, to}])

      with_path_keys(keys, fn ->
        finish_reserved_move(source, destination, rename, token, {from, to, type})
      end)
    end
  end

  @spec finish_reserved_move(
          String.t(),
          String.t(),
          rename_method(),
          reference(),
          {String.t(), String.t(), atom()}
        ) :: :ok | {:error, term()}
  defp finish_reserved_move(source, destination, rename, token, {from, to, type}) do
    if review_move_conflict?(from, to) do
      {:error, :review_move_in_progress}
    else
      # A previous review could have replaced the inode before we acquired
      # the scopes. Take both the backing evidence and fence rows under them.
      with :ok <- unoccupied_move_destination(destination),
           {:ok, ^to} <- Root.canonical_path(destination, allow_missing: true),
           {:ok, %File.Stat{type: ^type} = stat} <- File.lstat(source),
           {:ok, ^from} <- review_move_source(source, type) do
        identity = FileIdentity.from_stat(stat)
        moves = review_moves(type, from, to, identity)
        install_review_move({source, destination, to}, rename, identity, moves, token)
      else
        {:error, _reason} = error -> error
        _changed -> {:error, :review_move_in_progress}
      end
    end
  end

  @spec unoccupied_move_destination(String.t()) ::
          :ok | {:error, {:destination_exists, String.t()}}
  defp unoccupied_move_destination(destination) do
    case File.lstat(destination) do
      {:error, :enoent} -> :ok
      _existing_or_unverified -> {:error, {:destination_exists, destination}}
    end
  end

  @spec review_move_source(String.t(), atom()) :: {:ok, String.t()} | {:error, term()}
  defp review_move_source(source, :symlink), do: {:ok, Path.expand(source)}
  defp review_move_source(source, _type), do: Root.canonical_path(source)

  @spec with_path_keys([String.t() | {atom(), String.t()}], (-> result)) ::
          result | {:error, :destination_open}
        when result: term()
  defp with_path_keys([], action), do: action.()

  defp with_path_keys([key | rest], action) do
    case Registry.register(@path_admission, key, nil) do
      {:ok, _owner} ->
        try do
          with_path_keys(rest, action)
        after
          Registry.unregister(@path_admission, key)
        end

      {:error, {:already_registered, _pid}} ->
        {:error, :destination_open}
    end
  end

  @spec review_move_covers?(String.t()) :: boolean()
  defp review_move_covers?(file) do
    @path_admission
    |> Registry.select([{{{:review_move, :"$1"}, :_, :_}, [], [:"$1"]}])
    |> Enum.any?(&under_review_path?(file, &1))
  end

  @spec review_move_conflict?(String.t(), String.t()) :: boolean()
  defp review_move_conflict?(from, to) do
    owner = self()

    @path_admission
    |> Registry.select([{{{:"$1", :"$2"}, :"$3", :_}, [], [{{:"$1", :"$2", :"$3"}}]}])
    |> Enum.any?(fn
      {:review_commit, file, _pid} ->
        under_review_path?(file, from) or under_review_path?(file, to)

      {:review_move, path, pid} when pid != owner ->
        paths_overlap?(from, path) or paths_overlap?(to, path)

      _own_move ->
        false
    end)
  end

  @spec paths_overlap?(String.t(), String.t()) :: boolean()
  defp paths_overlap?(left, right),
    do: under_review_path?(left, right) or under_review_path?(right, left)

  @spec under_review_path?(String.t(), String.t()) :: boolean()
  defp under_review_path?(path, root), do: relative_review_path(path, root) != nil

  @spec relative_review_path(String.t(), String.t()) :: String.t() | nil
  defp relative_review_path(path, root) do
    case Path.relative_to(path, root) do
      ^path ->
        # Canonical symlink resolution preserves spelling on case-insensitive
        # volumes. Match the ancestor at the same depth by its actual identity.
        case current_file_identity(root) do
          nil -> nil
          identity -> relative_to_alias(path, root, identity)
        end

      relative ->
        relative
    end
  end

  @spec relative_to_alias(String.t(), String.t(), FileIdentity.t()) :: String.t() | nil
  defp relative_to_alias(path, root, identity) do
    depth = length(Path.split(root))
    {ancestor, suffix} = path |> Path.split() |> Enum.split(depth)

    if length(ancestor) == depth and current_file_identity(Path.join(ancestor)) == identity do
      case suffix do
        [] -> "."
        parts -> Path.join(parts)
      end
    end
  end

  @spec review_moves(atom(), String.t(), String.t(), FileIdentity.t()) :: [file_move()]
  defp review_moves(:regular, from, to, identity) do
    named = :ets.match_object(@review_reject_table, {:_, from, :_})

    aliases =
      for path <- local_review_fence_paths(),
          path != from,
          current_file_identity(path) == identity,
          entry <- :ets.match_object(@review_reject_table, {:_, path, :_}),
          do: entry

    case named ++ aliases do
      [] -> []
      entries -> [{from, to, entries}]
    end
  end

  defp review_moves(:directory, from, to, _identity) do
    for path <- local_review_fence_paths(),
        relative when relative not in [nil, "."] <- [relative_review_path(path, from)],
        Root.canonical_path(path, allow_missing: true) == {:ok, path} do
      {path, Path.join(to, relative), :ets.match_object(@review_reject_table, {:_, path, :_})}
    end
  end

  # Moving a symlink moves the link, not the reviewed backing.
  defp review_moves(_type, _from, _to, _identity), do: []

  @spec local_review_fence_paths() :: [String.t()]
  defp local_review_fence_paths do
    @review_reject_table
    |> :ets.select([{{:_, :"$1", :_}, [{:is_binary, :"$1"}], [:"$1"]}])
    |> Enum.uniq()
  end

  @spec install_review_move(
          {String.t(), String.t(), String.t()},
          rename_method(),
          FileIdentity.t(),
          [file_move()],
          reference()
        ) :: :ok | {:error, term()}
  defp install_review_move({source, destination, _canonical}, rename, _identity, [], _token),
    do: rename.(source, destination)

  defp install_review_move({source, destination, canonical}, rename, identity, moves, token) do
    witness = if elem(identity, 3) == :directory, do: :directory, else: identity

    pending =
      for {from, to, entries} <- moves, do: {{to, token}, from, entries, witness, false}

    :ets.insert(@review_move_table, pending)

    try do
      with :ok <- rename.(source, destination) do
        proof = review_move_proof(destination, canonical, identity, pending)
        Enum.each(pending, &commit_review_move(&1, proof))
      end
    after
      Enum.each(pending, &:ets.delete(@review_move_table, elem(&1, 0)))
    end
  end

  @spec review_move_proof(String.t(), String.t(), FileIdentity.t(), [pending_move()]) ::
          move_proof()
  defp review_move_proof(destination, canonical, identity, pending) do
    if Root.canonical_path(destination, allow_missing: true) == {:ok, canonical},
      do: installed_move_proof(canonical, identity, pending),
      else: :unverified
  end

  @spec installed_move_proof(String.t(), FileIdentity.t(), [pending_move()]) :: move_proof()
  defp installed_move_proof(destination, identity, pending) do
    proof =
      case File.lstat(destination) do
        {:ok, stat} -> observed_move_proof(stat, identity)
        {:error, _reason} -> :unverified
      end

    if proof == :same_object or
         Enum.any?(pending, &:ets.lookup_element(@review_move_table, elem(&1, 0), 5)),
       do: :same_object,
       else: proof
  end

  @spec observed_move_proof(File.Stat.t(), FileIdentity.t()) :: move_proof()
  defp observed_move_proof(stat, identity) do
    cond do
      FileIdentity.from_stat(stat) == identity -> :same_object
      stat.type == :regular and elem(identity, 3) == :regular -> :same_entry
      true -> :unverified
    end
  end

  @spec commit_review_move(pending_move(), move_proof()) :: :ok
  defp commit_review_move(_move, :unverified), do: :ok

  defp commit_review_move({{destination, _token}, source, entries, _expected, _observed?}, proof) do
    # A confirmed rename moves a logical file name even when another task
    # atomically replaced its regular-file inode before the syscall.
    entries =
      if proof == :same_entry, do: Enum.filter(entries, &(elem(&1, 1) == source)), else: entries

    if Root.canonical_path(destination, allow_missing: true) == {:ok, destination} do
      current = current_file_identity(destination)

      :ets.insert(
        @review_reject_table,
        Enum.map(entries, fn {task, _, _} -> {task, destination, current} end)
      )

      Enum.each(entries, &retire_moved_fence(&1, source))
    end

    :ok
  end

  @spec retire_moved_fence(review_fence(), String.t()) :: :ok
  defp retire_moved_fence({_, path, _} = entry, source) do
    if path == source or File.stat(path) == {:error, :enoent},
      do: :ets.delete_object(@review_reject_table, entry)

    :ok
  end

  @doc "Carries the old file's fences through a same-object editor rename, not a Save As."
  @spec relocate_review_rejects(Backing.t() | nil, Backing.t() | nil) :: :ok
  def relocate_review_rejects({{old, _}, _} = before, {{new, _}, _} = moved) when old != new do
    identity = Backing.identity(before)
    named = :ets.match_object(@review_reject_table, {:_, old, :_})
    aliases = :ets.match_object(@review_reject_table, {:_, :_, identity})

    entries =
      named ++
        Enum.filter(aliases, fn {_, path, _} ->
          path != old and File.stat(path) == {:error, :enoent}
        end)

    new_identity = Backing.identity(moved)

    :ets.insert(
      @review_reject_table,
      Enum.map(entries, fn {task, _, _} ->
        {task, new, new_identity}
      end)
    )

    Enum.each(entries, &:ets.delete_object(@review_reject_table, &1))
    :ok
  end

  def relocate_review_rejects(_before, _unproven), do: :ok

  @doc "Refuses a write when its task was rejected in this file."
  @spec check_review_write(review_file(), EditSource.undo_source()) :: :ok | {:error, :stopped}
  def check_review_write(file, {:minga, task, _step}),
    do: check_review_fences(file, task, :ets.lookup(@review_reject_table, task))

  def check_review_write(_file, _source), do: :ok

  @spec pending_review_move?(review_file(), Author.id()) :: boolean()
  defp pending_review_move?(file, task) when is_binary(file) do
    case :ets.first(@review_move_table) do
      :"$end_of_table" ->
        false

      _active ->
        Enum.any?(pending_moves_for(file), &pending_move_blocks?(&1, task))
    end
  end

  defp pending_review_move?(_remote, _task), do: false

  @spec pending_move_blocks?(pending_move(), Author.id()) :: boolean()
  defp pending_move_blocks?({_, _, entries, _, _} = move, task) do
    if Enum.any?(entries, &(elem(&1, 0) == task)) do
      true
    else
      observe_before_unrelated_write(move)
      false
    end
  end

  @spec pending_moves_for(String.t()) :: [pending_move()]
  defp pending_moves_for(file) do
    case :ets.match_object(@review_move_table, {{file, :_}, :_, :_, :_, :_}) do
      [] -> pending_alias_moves(review_path_identity(file))
      matches -> matches
    end
  end

  @spec pending_alias_moves(review_path_identity() | nil) :: [pending_move()]
  defp pending_alias_moves(nil), do: []

  defp pending_alias_moves(identity) do
    Enum.filter(:ets.tab2list(@review_move_table), fn {{path, _}, _, _, _, _} ->
      review_path_identity(path) == identity
    end)
  end

  @spec observe_before_unrelated_write(pending_move()) :: :ok
  defp observe_before_unrelated_write({{file, _} = key, source, _entries, identity, false})
       when identity != :directory do
    # A regular write can replace the destination inode. Preserve proof of the
    # move before that write installs, without stopping the unrelated task.
    if current_file_identity(file) == identity and current_file_identity(source) != identity,
      do: :ets.update_element(@review_move_table, key, {5, true})

    :ok
  end

  defp observe_before_unrelated_write(_move), do: :ok

  @spec check_review_fences(review_file(), Author.id(), [review_fence()]) ::
          :ok | {:error, :stopped}
  defp check_review_fences(file, task, entries) do
    cond do
      Enum.any?(entries, &(elem(&1, 1) == file)) -> {:error, :stopped}
      entries != [] and review_alias?(file, entries) -> {:error, :stopped}
      true -> confirm_review_fences(file, task, entries)
    end
  end

  @spec confirm_review_fences(review_file(), Author.id(), [review_fence()]) ::
          :ok | {:error, :stopped}
  defp confirm_review_fences(file, task, entries) do
    # The old alias can disappear while it is being checked. Revisit a negative
    # result against pending names, or against permanent rows if they changed.
    if pending_review_move?(file, task) do
      {:error, :stopped}
    else
      case :ets.lookup(@review_reject_table, task) do
        ^entries -> :ok
        current -> check_review_fences(file, task, current)
      end
    end
  end

  @spec review_alias?(review_file(), [review_fence()]) ::
          boolean()
  defp review_alias?(file, entries) do
    case review_path_identity(file) do
      nil ->
        false

      identity ->
        Enum.any?(entries, fn {_, path, _} -> review_path_identity(path) == identity end)
    end
  end

  @spec review_path_identity(review_file()) :: review_path_identity() | nil
  defp review_path_identity(path) when is_binary(path) do
    case File.stat(path) do
      {:ok, stat} -> FileIdentity.from_stat(stat)
      {:error, :enoent} -> missing_review_path_identity(path)
      {:error, _reason} -> nil
    end
  end

  defp review_path_identity(_remote), do: nil

  @spec missing_review_path_identity(String.t()) :: review_path_identity() | nil
  defp missing_review_path_identity(path) do
    case current_file_identity(Path.dirname(path)) do
      {_, _, _, :directory} = parent -> {:missing, parent, Path.basename(path)}
      _unobserved -> nil
    end
  end

  @spec current_file_identity(review_file()) :: FileIdentity.t() | nil
  defp current_file_identity(path) when is_binary(path) do
    case File.stat(path) do
      {:ok, stat} -> FileIdentity.from_stat(stat)
      {:error, _reason} -> nil
    end
  end

  defp current_file_identity(_remote), do: nil

  @doc "Synchronizes ETS turn-gate entries for a session's active turn target transition."
  @spec sync_turn(pid(), String.t(), turn_target() | nil, turn_target() | nil) ::
          :atomics.atomics_ref() | nil
  def sync_turn(session_pid, session_id, prev_target, next_target)
      when is_pid(session_pid) and is_binary(session_id) do
    init()

    case next_target do
      {^session_id, _request_id} = target ->
        ensure_turn_gate(session_pid, session_id, target)

      nil ->
        clear_inactive_turn(session_pid, session_id, prev_target)
        nil
    end
  end

  @doc "Ensures and returns the `:atomics` stop gate for an active `{session_id, request_id}` turn."
  @spec ensure_turn_gate(pid(), String.t(), turn_target()) :: :atomics.atomics_ref()
  def ensure_turn_gate(session_pid, session_id, {session_id, _request_id} = target)
      when is_pid(session_pid) and is_binary(session_id) do
    init()

    gate =
      case :ets.lookup(@turn_table, {:turn, target}) do
        [{{:turn, ^target}, existing}] ->
          existing

        [] ->
          fresh = :atomics.new(1, [])

          if :ets.insert_new(@turn_table, {{:turn, target}, fresh}) do
            fresh
          else
            [{{:turn, ^target}, existing}] = :ets.lookup(@turn_table, {:turn, target})
            existing
          end
      end

    :ets.insert(@turn_table, {{:session_pid, session_pid}, {target, gate}})
    :ets.insert(@turn_table, {{:task_turn, session_id}, {target, gate}})
    gate
  end

  @doc "Removes a terminating session's ETS turn-gate entries."
  @spec retire_session(pid(), String.t(), turn_target() | nil) :: :ok
  def retire_session(session_pid, session_id, active_target)
      when is_pid(session_pid) and is_binary(session_id) do
    if :ets.whereis(@turn_table) != :undefined do
      :ets.delete(@turn_table, {:session_pid, session_pid})

      case :ets.lookup(@turn_table, {:task_turn, session_id}) do
        [{{:task_turn, ^session_id}, {target, _gate}}] ->
          :ets.delete(@turn_table, {:task_turn, session_id})
          :ets.delete(@turn_table, {:turn, target})

        [] ->
          :ok
      end

      if active_target, do: :ets.delete(@turn_table, {:turn, active_target})
    end

    :ok
  end

  @doc "Marks the turn stop gate cancelled synchronously for a `{session_id, request_id}` target."
  @spec cancel_turn(GenServer.server(), term()) :: :ok
  def cancel_turn(session, {session_id, request_id} = target)
      when is_binary(session_id) and is_binary(request_id) do
    if :ets.whereis(@turn_table) != :undefined do
      case :ets.lookup(@turn_table, {:turn, target}) do
        [{{:turn, ^target}, gate}] -> :atomics.put(gate, 1, 1)
        [] -> :ok
      end

      with pid when is_pid(pid) <- local_pid(session),
           [{{:session_pid, ^pid}, {^target, gate}}] <-
             :ets.lookup(@turn_table, {:session_pid, pid}) do
        :atomics.put(gate, 1, 1)
      else
        _ -> :ok
      end
    end

    :ok
  end

  def cancel_turn(_session, _target), do: :ok

  @doc "Marks the active turn stop gate cancelled synchronously for a session server."
  @spec cancel_session(GenServer.server()) :: :ok
  def cancel_session(session) do
    if :ets.whereis(@turn_table) != :undefined do
      with pid when is_pid(pid) <- local_pid(session),
           [{{:session_pid, ^pid}, {_target, gate}}] <-
             :ets.lookup(@turn_table, {:session_pid, pid}) do
        :atomics.put(gate, 1, 1)
      else
        _ -> :ok
      end
    end

    :ok
  end

  @doc "Marks the active turn stop gate cancelled synchronously for a session ID."
  @spec cancel_for_id(GenServer.server(), String.t()) :: :ok
  def cancel_for_id(session, expected_session_id) when is_binary(expected_session_id) do
    if :ets.whereis(@turn_table) != :undefined do
      case :ets.lookup(@turn_table, {:task_turn, expected_session_id}) do
        [{{:task_turn, ^expected_session_id}, {_target, gate}}] -> :atomics.put(gate, 1, 1)
        [] -> :ok
      end

      with pid when is_pid(pid) <- local_pid(session),
           [{{:session_pid, ^pid}, {{^expected_session_id, _request_id}, gate}}] <-
             :ets.lookup(@turn_table, {:session_pid, pid}) do
        :atomics.put(gate, 1, 1)
      else
        _ -> :ok
      end
    end

    :ok
  end

  @doc "Acquires a confirmation-time reject-save token blocking `task_ids` edits on `buffer`."
  @spec begin_reject_save(pid(), [Author.id()]) :: reject_token()
  def begin_reject_save(buffer, task_ids) when is_pid(buffer) and is_list(task_ids) do
    ids =
      task_ids
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    ref = make_ref()

    if ids != [] do
      init()

      Enum.each(ids, fn task_id ->
        :ets.insert(@reject_table, {{:reject_save, buffer, task_id}, ref})
      end)
    end

    {buffer, ids, ref}
  end

  @doc "Releases a previously acquired confirmation-time reject-save token."
  @spec end_reject_save(reject_token() | nil) :: :ok
  def end_reject_save(nil), do: :ok
  def end_reject_save({_buffer, [], _ref}), do: :ok

  def end_reject_save({buffer, ids, ref}) when is_pid(buffer) and is_list(ids) do
    if :ets.whereis(@reject_table) != :undefined do
      Enum.each(ids, fn task_id ->
        :ets.delete_object(@reject_table, {{:reject_save, buffer, task_id}, ref})
      end)
    end

    :ok
  end

  @doc "Returns true when the given `:atomics` stop reference has been cancelled."
  @spec cancelled_ref?(:atomics.atomics_ref() | nil) :: boolean()
  def cancelled_ref?(nil), do: false
  def cancelled_ref?(ref), do: :atomics.get(ref, 1) == 1

  @doc "Resolves the turn-stop `:atomics` gate for a buffer mutation or parked wait."
  @spec gate_for(EditSource.undo_source(), Admission.t() | nil) :: :atomics.atomics_ref() | nil
  def gate_for(source, %Admission{turn_gate: nil, session: session}) when is_pid(session) do
    if node(session) == node() do
      session_turn_gate(session) || task_turn_gate(source)
    else
      task_turn_gate(source)
    end
  end

  def gate_for(source, %Admission{turn_gate: nil}), do: task_turn_gate(source)
  def gate_for(_source, %Admission{turn_gate: gate}), do: gate
  def gate_for(source, _admission), do: task_turn_gate(source)

  @doc "Returns true when an admission's turn stop gate or active reject-save flag is cancelled."
  @spec cancelled_admission?(Admission.t() | nil) :: boolean()
  def cancelled_admission?(nil), do: false

  def cancelled_admission?(
        %Admission{
          turn_gate: turn_gate,
          owner: owner,
          task_id: task_id,
          session: session
        } = admission
      ) do
    unclaimed_session_gone?(admission) or
      cancelled_ref?(turn_gate) or
      task_halt_reserved?(task_id) or
      reject_save_active?(owner, task_id) or
      session_cancelled_or_rejected?(owner, session, task_id)
  end

  @doc "Returns true when `task_or_source` has an active confirmation-time reject-save flag on `buffer`."
  @spec reject_save_active?(pid(), EditSource.undo_source() | String.t() | nil) :: boolean()
  def reject_save_active?(buffer, source) when is_pid(buffer) and Author.is_key(source) do
    reject_save_active?(buffer, elem(source, 1))
  end

  def reject_save_active?(buffer, task_id) when is_pid(buffer) and is_binary(task_id) do
    :ets.whereis(@reject_table) != :undefined and
      :ets.member(@reject_table, {:reject_save, buffer, task_id})
  end

  def reject_save_active?(_buffer, _other), do: false

  @doc "Checks whether a buffer mutation for `source` and `admission` is cancelled by stop or reject-save."
  @spec check_mutation(pid(), EditSource.undo_source(), Admission.t() | nil) ::
          :ok | {:error, :stopped}
  def check_mutation(buffer, source, admission) when is_pid(buffer) do
    cond do
      admission_sealed?(admission) -> {:error, :stopped}
      unclaimed_session_gone?(admission) -> {:error, :stopped}
      cancelled_ref?(gate_for(source, admission)) -> {:error, :stopped}
      task_review_halt?(source) -> {:error, :stopped}
      reject_save_active?(buffer, source) -> {:error, :stopped}
      true -> :ok
    end
  end

  defp task_review_halt?(source) when Author.is_key(source),
    do: task_halt_reserved?(elem(source, 1))

  defp task_review_halt?(_source), do: false

  @doc "Returns true when a parked wait has been cancelled by stop press or reject-save confirmation."
  @spec wait_cancelled?(pid(), map()) :: boolean()
  def wait_cancelled?(buffer, wait) when is_pid(buffer) and is_map(wait) do
    {_target, admission} = Map.get(wait, :checked, {nil, nil})

    cancelled_ref?(Map.get(wait, :turn_gate)) or
      check_mutation(buffer, wait.source, admission) != :ok
  end

  @spec clear_inactive_turn(pid(), String.t(), turn_target() | nil) :: :ok
  defp clear_inactive_turn(session_pid, session_id, prev_target) do
    :ets.delete(@turn_table, {:session_pid, session_pid})
    clear_turn_target(session_id, prev_target)
  end

  @spec clear_turn_target(String.t(), turn_target() | nil) :: :ok
  defp clear_turn_target(_session_id, nil), do: :ok

  defp clear_turn_target(session_id, prev_target) do
    case :ets.lookup(@turn_table, {:turn, prev_target}) do
      [{{:turn, ^prev_target}, gate}] ->
        if :atomics.get(gate, 1) == 0 do
          :ets.delete(@turn_table, {:turn, prev_target})
          delete_matching_task_turn(session_id, prev_target)
        end

      [] ->
        delete_matching_task_turn(session_id, prev_target)
    end

    :ok
  end

  @spec delete_matching_task_turn(String.t(), turn_target()) :: :ok
  defp delete_matching_task_turn(session_id, target) do
    case :ets.lookup(@turn_table, {:task_turn, session_id}) do
      [{{:task_turn, ^session_id}, {^target, _gate}}] ->
        :ets.delete(@turn_table, {:task_turn, session_id})

      _ ->
        :ok
    end

    :ok
  end

  @spec session_cancelled_or_rejected?(pid(), pid(), String.t() | nil) :: boolean()
  defp session_cancelled_or_rejected?(owner, session, task_id)
       when is_pid(session) and node(session) == node() do
    case session_turn_entry(session) do
      {{sid, _req}, gate} ->
        cancelled_ref?(gate) or (is_nil(task_id) and reject_save_active?(owner, sid))

      nil ->
        false
    end
  end

  defp session_cancelled_or_rejected?(_owner, _session, _task_id), do: false

  @spec session_turn_entry(pid()) :: {turn_target(), :atomics.atomics_ref()} | nil
  defp session_turn_entry(session_pid) do
    if :ets.whereis(@turn_table) != :undefined do
      case :ets.lookup(@turn_table, {:session_pid, session_pid}) do
        [{{:session_pid, ^session_pid}, entry}] -> entry
        [] -> nil
      end
    end
  end

  @spec session_turn_gate(pid()) :: :atomics.atomics_ref() | nil
  defp session_turn_gate(session_pid) do
    case session_turn_entry(session_pid) do
      {_target, gate} -> gate
      nil -> nil
    end
  end

  @spec task_turn_gate(EditSource.undo_source()) :: :atomics.atomics_ref() | nil
  defp task_turn_gate(source) when Author.is_key(source) do
    if :ets.whereis(@turn_table) != :undefined do
      task_id = elem(source, 1)

      case :ets.lookup(@turn_table, {:task_turn, task_id}) do
        [{{:task_turn, ^task_id}, {_target, gate}}] -> gate
        [] -> nil
      end
    end
  end

  defp task_turn_gate(_source), do: nil

  @spec unclaimed_session_gone?(Admission.t() | nil) :: boolean()
  defp unclaimed_session_gone?(%Admission{session: session, gate: gate})
       when node(session) == node(),
       do: not Process.alive?(session) and :atomics.get(gate, 1) == 0

  defp unclaimed_session_gone?(_admission), do: false

  @spec admission_sealed?(Admission.t() | nil) :: boolean()
  defp admission_sealed?(%Admission{gate: gate}), do: :atomics.get(gate, 1) == 2
  defp admission_sealed?(nil), do: false

  @spec local_pid(GenServer.server()) :: pid() | nil
  defp local_pid(pid) when is_pid(pid) and node(pid) == node(), do: pid
  defp local_pid(pid) when is_pid(pid), do: nil

  defp local_pid(server) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) and node(pid) == node() -> pid
      _ -> nil
    end
  end

  @spec ensure_table(atom(), [term()]) :: :ok
  defp ensure_table(name, opts) do
    if :ets.whereis(name) == :undefined do
      try do
        :ets.new(name, opts)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end
end
