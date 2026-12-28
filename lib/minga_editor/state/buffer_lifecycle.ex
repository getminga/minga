defmodule MingaEditor.State.BufferLifecycle do
  @moduledoc """
  Editor-mailbox correlation for buffer process lifecycle events.

  The Editor process creates monitors; this value only records their identity
  and the shell context associated with the next buffer registration.

  It also holds the crash a monitored buffer announced before it exited. The buffer sends `:buffer_crashed` from `terminate/2`, so the announcement always arrives before the buffer's `:DOWN`; the Editor takes it when it retires the dead buffer.

  A buffer that crash recovery reopened is remembered. If that buffer crashes too, its crash is taken as `:repeated`, so the Editor does not reopen the same text in a loop.
  """

  alias Minga.Events.BufferCrashedEvent
  alias MingaEditor.State.BufferLifecycle.FileIdentities
  alias MingaEditor.State.VirtualBuffers

  @type conflict_reason :: Minga.Events.BufferSaveConflictEvent.reason() | :external
  @type deferred_conflict :: {pid(), String.t(), conflict_reason()}

  @max_recent_cursors 64

  @type t :: %__MODULE__{
          buffer_monitors: %{pid() => reference()},
          file_identities: FileIdentities.t(),
          buffer_crashes: %{pid() => BufferCrashedEvent.t()},
          deferred_conflicts: [deferred_conflict()],
          crash_recovered: MapSet.t(pid()),
          retained_files: MapSet.t(pid()),
          result_lists: %{
            optional(pid()) =>
              {{non_neg_integer(), Minga.Buffer.ChangeLog.sequence()}, MingaEditor.ResultList.t()}
          },
          result_open: MingaEditor.ResultListWorkflow.batch() | nil,
          buffer_add_context: MingaEditor.Shell.buffer_add_context(),
          virtual_buffers: VirtualBuffers.t(),
          recent_cursors: %{String.t() => non_neg_integer()},
          recent_cursor_order: [String.t()],
          dirty_by_pid: %{pid() => String.t()},
          dirty_paths: MapSet.t(String.t()),
          dirty_paths_rev: non_neg_integer()
        }

  @typedoc """
  The crash a retired buffer announced. `:first` is a buffer the user or an agent opened. `:repeated` is a buffer that crash recovery had reopened.
  """
  @type crash :: {:first, BufferCrashedEvent.t()} | {:repeated, BufferCrashedEvent.t()}

  defstruct buffer_monitors: %{},
            file_identities: %FileIdentities{},
            buffer_crashes: %{},
            deferred_conflicts: [],
            crash_recovered: MapSet.new(),
            retained_files: MapSet.new(),
            result_lists: %{},
            result_open: nil,
            buffer_add_context: :open,
            virtual_buffers: VirtualBuffers.new(),
            recent_cursors: %{},
            recent_cursor_order: [],
            dirty_by_pid: %{},
            dirty_paths: MapSet.new(),
            dirty_paths_rev: 0

  @doc "Returns whether a monitor is already recorded for a buffer."
  @spec monitored?(t(), pid()) :: boolean()
  def monitored?(%__MODULE__{buffer_monitors: monitors}, pid) when is_pid(pid),
    do: Map.has_key?(monitors, pid)

  @doc "Records the first monitor reference created for a buffer."
  @spec record_monitor(t(), pid(), reference()) :: t()
  def record_monitor(%__MODULE__{} = lifecycle, pid, ref)
      when is_pid(pid) and is_reference(ref) do
    %{lifecycle | buffer_monitors: Map.put_new(lifecycle.buffer_monitors, pid, ref)}
  end

  @doc "Forgets the monitor correlated with a terminal buffer exit, and any crash it announced."
  @spec retire_monitor(t(), pid()) :: t()
  def retire_monitor(%__MODULE__{} = lifecycle, pid) when is_pid(pid) do
    cleaned = mark_clean(lifecycle, pid)

    %{
      cleaned
      | buffer_monitors: Map.delete(cleaned.buffer_monitors, pid),
        file_identities: FileIdentities.remove(cleaned.file_identities, pid),
        buffer_crashes: Map.delete(cleaned.buffer_crashes, pid),
        deferred_conflicts: Enum.reject(cleaned.deferred_conflicts, &(elem(&1, 0) == pid)),
        crash_recovered: MapSet.delete(cleaned.crash_recovered, pid),
        retained_files: MapSet.delete(cleaned.retained_files, pid),
        result_lists: Map.delete(cleaned.result_lists, pid),
        virtual_buffers: VirtualBuffers.delete_pid(cleaned.virtual_buffers, pid)
    }
  end

  @doc "Marks a buffer's expanded file path dirty, bumping `dirty_paths_rev` only when the dirty set changes."
  @spec mark_dirty(t(), pid(), String.t() | nil) :: t()
  def mark_dirty(%__MODULE__{} = lifecycle, pid, path)
      when is_pid(pid) and is_binary(path) and path != "" do
    expanded = Path.expand(path)

    case Map.get(lifecycle.dirty_by_pid, pid) do
      ^expanded ->
        lifecycle

      _other ->
        next_by_pid = Map.put(lifecycle.dirty_by_pid, pid, expanded)
        rebuild_dirty_paths(lifecycle, next_by_pid)
    end
  end

  def mark_dirty(%__MODULE__{} = lifecycle, _pid, _path), do: lifecycle

  @doc "Marks a buffer clean, bumping `dirty_paths_rev` only when the dirty set changes."
  @spec mark_clean(t(), pid()) :: t()
  def mark_clean(%__MODULE__{} = lifecycle, pid) when is_pid(pid) do
    if Map.has_key?(lifecycle.dirty_by_pid, pid) do
      next_by_pid = Map.delete(lifecycle.dirty_by_pid, pid)
      rebuild_dirty_paths(lifecycle, next_by_pid)
    else
      lifecycle
    end
  end

  @doc "Returns the current set of expanded dirty file paths maintained from buffer events."
  @spec dirty_paths(t()) :: MapSet.t(String.t())
  def dirty_paths(%__MODULE__{dirty_paths: paths}), do: paths

  @doc "Returns the monotonic revision counter for `dirty_paths`."
  @spec dirty_paths_rev(t()) :: non_neg_integer()
  def dirty_paths_rev(%__MODULE__{dirty_paths_rev: rev}), do: rev

  @spec rebuild_dirty_paths(t(), %{pid() => String.t()}) :: t()
  defp rebuild_dirty_paths(%__MODULE__{} = lifecycle, next_by_pid) do
    next_paths = next_by_pid |> Map.values() |> MapSet.new()

    rev =
      if next_paths == lifecycle.dirty_paths,
        do: lifecycle.dirty_paths_rev,
        else: lifecycle.dirty_paths_rev + 1

    %{lifecycle | dirty_by_pid: next_by_pid, dirty_paths: next_paths, dirty_paths_rev: rev}
  end

  @doc "Records an extension-owned virtual buffer entry."
  @spec put_virtual_buffer(
          t(),
          pid(),
          VirtualBuffers.source(),
          term(),
          VirtualBuffers.attrs()
        ) :: t()
  def put_virtual_buffer(%__MODULE__{} = lifecycle, pid, source, key, attrs) do
    %{
      lifecycle
      | virtual_buffers: VirtualBuffers.put(lifecycle.virtual_buffers, pid, source, key, attrs)
    }
  end

  @doc "Updates stored metadata or title for an extension-owned virtual buffer."
  @spec update_virtual_buffer(t(), pid(), map() | keyword()) :: t()
  def update_virtual_buffer(%__MODULE__{} = lifecycle, pid, updates) do
    %{
      lifecycle
      | virtual_buffers: VirtualBuffers.update_entry(lifecycle.virtual_buffers, pid, updates)
    }
  end

  @doc "Removes a virtual buffer pid from the ownership index."
  @spec delete_virtual_buffer(t(), pid()) :: t()
  def delete_virtual_buffer(%__MODULE__{} = lifecycle, pid) do
    %{lifecycle | virtual_buffers: VirtualBuffers.delete_pid(lifecycle.virtual_buffers, pid)}
  end

  @doc "Finds the virtual buffer pid registered for `{source, key}`, or `nil`."
  @spec find_virtual_buffer(t(), VirtualBuffers.source(), term()) :: pid() | nil
  def find_virtual_buffer(%__MODULE__{virtual_buffers: vb}, source, key),
    do: VirtualBuffers.find_by_key(vb, source, key)

  @doc "Returns the virtual buffer entry for `pid` when owned by `source`."
  @spec get_owned_virtual_buffer(t(), VirtualBuffers.source(), pid()) ::
          {:ok, VirtualBuffers.entry()} | :error
  def get_owned_virtual_buffer(%__MODULE__{virtual_buffers: vb}, source, pid),
    do: VirtualBuffers.get_owned(vb, source, pid)

  @doc "Lists all virtual buffer `{pid, entry}` pairs owned by `source`."
  @spec list_virtual_buffers(t(), VirtualBuffers.source()) :: [{pid(), VirtualBuffers.entry()}]
  def list_virtual_buffers(%__MODULE__{virtual_buffers: vb}, source),
    do: VirtualBuffers.list_for_source(vb, source)

  @doc "Records the identity prepared by the buffer registration workflow, keeping dirty path tracking aligned on path rebinds."
  @spec record_file_identity(t(), pid(), FileIdentities.source() | nil) :: t()
  def record_file_identity(%__MODULE__{} = lifecycle, pid, source) do
    identities = FileIdentities.put(lifecycle.file_identities, pid, source)
    updated = %{lifecycle | file_identities: identities}

    if Map.has_key?(updated.dirty_by_pid, pid) do
      case FileIdentities.local_paths(identities, pid) do
        [path | _] -> mark_dirty(updated, pid, path)
        [] -> mark_clean(updated, pid)
      end
    else
      updated
    end
  end

  @doc "Maximum number of closed or stepped-aside cursor locations retained in memory."
  @spec max_recent_cursors() :: pos_integer()
  def max_recent_cursors, do: @max_recent_cursors

  @doc "Records the last known 0-based cursor line for a file path, keeping at most `max_recent_cursors/0` most recent paths."
  @spec record_cursor(t(), String.t(), non_neg_integer()) :: t()
  def record_cursor(%__MODULE__{} = lifecycle, path, line)
      when is_binary(path) and path != "" and is_integer(line) and line >= 0 do
    expanded = Path.expand(path)
    cursors = Map.put(lifecycle.recent_cursors, expanded, line)
    order = [expanded | List.delete(lifecycle.recent_cursor_order, expanded)]

    if length(order) > @max_recent_cursors do
      {kept, evicted} = Enum.split(order, @max_recent_cursors)
      %{lifecycle | recent_cursors: Map.drop(cursors, evicted), recent_cursor_order: kept}
    else
      %{lifecycle | recent_cursors: cursors, recent_cursor_order: order}
    end
  end

  @doc "Records last known 0-based cursor lines for a list of `{path, line}` pairs."
  @spec record_cursors(t(), [{String.t(), non_neg_integer()}]) :: t()
  def record_cursors(%__MODULE__{} = lifecycle, entries) when is_list(entries) do
    Enum.reduce(entries, lifecycle, fn
      {path, line}, acc when is_binary(path) and path != "" and is_integer(line) and line >= 0 ->
        record_cursor(acc, path, line)

      _other, acc ->
        acc
    end)
  end

  @doc "Records last known 0-based cursor lines only for paths not already present."
  @spec record_cursors_if_absent(t(), [{String.t(), non_neg_integer()}]) :: t()
  def record_cursors_if_absent(%__MODULE__{} = lifecycle, entries) when is_list(entries) do
    Enum.reduce(entries, lifecycle, fn
      {path, line}, acc when is_binary(path) and path != "" and is_integer(line) and line >= 0 ->
        if Map.has_key?(acc.recent_cursors, Path.expand(path)),
          do: acc,
          else: record_cursor(acc, path, line)

      _other, acc ->
        acc
    end)
  end

  @doc "Retires display identities after a tab closes without stopping its buffers."
  @spec retain_file_identities(t(), MapSet.t(pid())) :: t()
  def retain_file_identities(%__MODULE__{} = lifecycle, open_pids),
    do: %{
      lifecycle
      | file_identities: FileIdentities.retain(lifecycle.file_identities, open_pids)
    }

  @doc "Associates an immutable result list with its registered read-only buffer."
  @spec retain_result_list(
          t(),
          pid(),
          {non_neg_integer(), Minga.Buffer.ChangeLog.sequence()},
          MingaEditor.ResultList.t()
        ) :: t()
  def retain_result_list(%__MODULE__{} = lifecycle, pid, {_version, _seq} = revision, list)
      when is_pid(pid),
      do: %{lifecycle | result_lists: Map.put_new(lifecycle.result_lists, pid, {revision, list})}

  @spec result_list(t(), pid()) ::
          {{non_neg_integer(), Minga.Buffer.ChangeLog.sequence()}, MingaEditor.ResultList.t()}
          | nil
  def result_list(%__MODULE__{result_lists: lists}, pid), do: Map.get(lists, pid)

  @doc "Installs or clears the result-open batch owned by the Editor mailbox."
  @spec put_result_open(t(), MingaEditor.ResultListWorkflow.batch() | nil) :: t()
  def put_result_open(%__MODULE__{} = lifecycle, batch), do: %{lifecycle | result_open: batch}

  @doc "Keeps an unplaced file in Editor inventory until its process retires."
  @spec retain_file(t(), pid()) :: t()
  def retain_file(%__MODULE__{} = lifecycle, buffer) when is_pid(buffer),
    do: %{lifecycle | retained_files: MapSet.put(lifecycle.retained_files, buffer)}

  @doc "Remembers that crash recovery reopened this buffer, so a crash of it is not recovered automatically again."
  @spec mark_crash_recovered(t(), pid()) :: t()
  def mark_crash_recovered(%__MODULE__{} = lifecycle, pid) when is_pid(pid),
    do: %{lifecycle | crash_recovered: MapSet.put(lifecycle.crash_recovered, pid)}

  @doc """
  Records the crash a monitored buffer announced.

  A crash from a buffer this Editor does not monitor is ignored: another owner retires that buffer.
  """
  @spec record_crash(t(), BufferCrashedEvent.t()) :: t()
  def record_crash(%__MODULE__{} = lifecycle, %BufferCrashedEvent{buffer: pid} = crash) do
    if monitored?(lifecycle, pid) do
      %{lifecycle | buffer_crashes: Map.put(lifecycle.buffer_crashes, pid, crash)}
    else
      lifecycle
    end
  end

  @doc "Takes the crash a buffer announced, or `nil` when it stopped without one."
  @spec take_crash(t(), pid()) :: {crash() | nil, t()}
  def take_crash(%__MODULE__{} = lifecycle, pid) when is_pid(pid) do
    case Map.pop(lifecycle.buffer_crashes, pid) do
      {nil, _crashes} ->
        {nil, lifecycle}

      {%BufferCrashedEvent{} = event, crashes} ->
        kind = if MapSet.member?(lifecycle.crash_recovered, pid), do: :repeated, else: :first
        {{kind, event}, %{lifecycle | buffer_crashes: crashes}}
    end
  end

  @doc "Records how the shell should integrate the next added buffer."
  @spec expect_buffer(t(), MingaEditor.Shell.buffer_add_context()) :: t()
  def expect_buffer(%__MODULE__{} = lifecycle, context),
    do: %{lifecycle | buffer_add_context: context}

  @doc "Consumes the pending add context and restores the default open behavior."
  @spec consume_buffer_context(t()) :: {MingaEditor.Shell.buffer_add_context(), t()}
  def consume_buffer_context(%__MODULE__{} = lifecycle),
    do: {lifecycle.buffer_add_context, %{lifecycle | buffer_add_context: :open}}

  @doc "Records a buffer's unresolved conflict while another buffer holds the conflict modal."
  @spec defer_conflict(t(), pid(), String.t(), conflict_reason()) :: t()
  def defer_conflict(%__MODULE__{deferred_conflicts: conflicts} = lifecycle, buffer, path, reason)
      when is_pid(buffer) and is_binary(path) and reason in [:deleted, :file_changed, :external] do
    %{lifecycle | deferred_conflicts: upsert_deferred_conflict(conflicts, buffer, path, reason)}
  end

  @doc "Takes the oldest deferred conflict to recheck once the active conflict slot frees."
  @spec take_deferred_conflict(t()) :: {deferred_conflict() | nil, t()}
  def take_deferred_conflict(%__MODULE__{deferred_conflicts: []} = lifecycle),
    do: {nil, lifecycle}

  def take_deferred_conflict(%__MODULE__{deferred_conflicts: [first | rest]} = lifecycle),
    do: {first, %{lifecycle | deferred_conflicts: rest}}

  @doc "Drops any queued conflict entry for a buffer after it saves or resolves cleanly."
  @spec clear_deferred_conflict(t(), pid()) :: t()
  def clear_deferred_conflict(%__MODULE__{deferred_conflicts: conflicts} = lifecycle, buffer)
      when is_pid(buffer) do
    %{lifecycle | deferred_conflicts: Enum.reject(conflicts, &(elem(&1, 0) == buffer))}
  end

  @spec upsert_deferred_conflict(
          [deferred_conflict()],
          pid(),
          String.t(),
          conflict_reason()
        ) :: [deferred_conflict()]
  defp upsert_deferred_conflict([], buffer, path, reason), do: [{buffer, path, reason}]

  defp upsert_deferred_conflict(
         [{buffer, _old_path, old_reason} = existing | rest],
         buffer,
         _path,
         :external
       )
       when old_reason in [:deleted, :file_changed] do
    [existing | rest]
  end

  defp upsert_deferred_conflict([{buffer, _old_path, _old_reason} | rest], buffer, path, reason) do
    [{buffer, path, reason} | rest]
  end

  defp upsert_deferred_conflict([head | rest], buffer, path, reason) do
    [head | upsert_deferred_conflict(rest, buffer, path, reason)]
  end
end
