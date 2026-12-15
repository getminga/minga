defmodule MingaAgent.Memory do
  @moduledoc """
  Persistent user memory file for cross-session preferences and learnings.

  Reads from and writes to `~/.config/minga/MEMORY.md`. The file is
  automatically loaded into the agent's system prompt on every session,
  after AGENTS.md instructions and before skills.

  The memory file is plain Markdown, user-editable outside the editor.
  Entries are appended with timestamps so the user can see when each
  learning was recorded.
  """

  @memory_filename "MEMORY.md"
  @max_tokens 4000

  @typedoc "A memory entry with timestamp."
  @type entry :: %{
          text: String.t(),
          timestamp: String.t()
        }

  @typedoc "Disk state of the shared MEMORY.md file."
  @type snapshot :: {:present, String.t()} | :absent

  @typedoc "Change recorded by staging a snapshot so rollback can verify write ownership."
  @type restore_change :: :unchanged | {:mutated, snapshot(), snapshot()}

  @doc """
  Returns the full path to the memory file.

  Accepts an optional `config_dir` override for testing. When nil (the
  default), uses `$XDG_CONFIG_HOME` or `~/.config`.
  """
  @spec path(String.t() | nil) :: String.t()
  def path(config_dir \\ nil) do
    base =
      config_dir ||
        System.get_env("XDG_CONFIG_HOME") ||
        Path.join(System.user_home!(), ".config")

    Path.join([base, "minga", @memory_filename])
  end

  @doc """
  Reads the memory file and returns its content, or nil if it doesn't exist.
  """
  @spec read(String.t() | nil) :: String.t() | nil
  def read(config_dir \\ nil) do
    case File.read(path(config_dir)) do
      {:ok, ""} -> nil
      {:ok, content} -> content
      {:error, _} -> nil
    end
  end

  @doc """
  Appends a line to the memory file with a timestamp.

  Creates the file and parent directories if they don't exist.
  """
  @spec append(String.t(), String.t() | nil) :: :ok | {:error, term()}
  def append(text, config_dir \\ nil) when is_binary(text) do
    file_path = path(config_dir)

    with_memory_file_lock(file_path, fn ->
      dir = Path.dirname(file_path)

      with :ok <- File.mkdir_p(dir) do
        timestamp = Calendar.strftime(DateTime.utc_now(), "%Y-%m-%d %H:%M UTC")
        line = "- [#{timestamp}] #{String.trim(text)}\n"

        File.write(file_path, line, [:append])
      end
    end)
  end

  @doc """
  Returns the memory content formatted for inclusion in the system prompt.

  Returns nil if no memory exists or the file is empty. Includes a warning
  when the memory file is approaching the token budget.
  """
  @spec for_prompt(String.t() | nil) :: String.t() | nil
  def for_prompt(config_dir \\ nil) do
    case read(config_dir) do
      nil ->
        nil

      content ->
        # Rough token estimate: ~4 chars per token. Can be off by 2x for
        # code-heavy content, but good enough for a size warning.
        estimated_tokens = div(String.length(content), 4)

        warning =
          if estimated_tokens > @max_tokens * 0.8 do
            "\n\n⚠️ Memory file is #{estimated_tokens}/#{@max_tokens} estimated tokens. Consider trimming old entries."
          else
            ""
          end

        "## User Memory\n\n" <>
          "The following are persistent learnings and preferences from previous sessions:\n\n" <>
          content <> warning
    end
  end

  @doc """
  Shows the current memory file content with stats.
  """
  @spec summary(String.t() | nil) :: String.t()
  def summary(config_dir \\ nil) do
    case read(config_dir) do
      nil ->
        "No memory file found at #{path(config_dir)}\n" <>
          "Use /memory add <text> to start building your memory."

      content ->
        lines = String.split(content, "\n", trim: true)
        estimated_tokens = div(String.length(content), 4)

        "Memory file: #{path(config_dir)}\n" <>
          "  Entries: #{Enum.count(lines)}\n" <>
          "  Estimated tokens: #{estimated_tokens}/#{@max_tokens}\n\n" <>
          content
    end
  end

  @doc """
  Clears the memory file.
  """
  @spec clear(String.t() | nil) :: :ok | {:error, term()}
  def clear(config_dir \\ nil) do
    file_path = path(config_dir)

    with_memory_file_lock(file_path, fn ->
      remove_memory_file(file_path)
    end)
  end

  @doc """
  Stages a target memory snapshot under the per-file lock, recording prior disk ownership.
  """
  @spec stage_snapshot(String.t() | nil, String.t() | nil, keyword()) ::
          {:ok, restore_change()} | {:error, term()}
  def stage_snapshot(config_dir, target_memory, opts \\ []) do
    file_path = path(config_dir)

    with_memory_file_lock(file_path, fn ->
      do_stage_snapshot(file_path, target_memory, opts)
    end)
  end

  @doc """
  Rolls back a previously staged snapshot only if the memory file still matches what staging wrote.
  """
  @spec rollback_snapshot(String.t() | nil, restore_change(), keyword()) :: :ok | {:error, term()}
  def rollback_snapshot(config_dir, change, opts \\ [])

  def rollback_snapshot(_config_dir, :unchanged, _opts), do: :ok

  def rollback_snapshot(config_dir, {:mutated, previous_snapshot, staged_snapshot}, opts) do
    file_path = path(config_dir)

    with_memory_file_lock(file_path, fn ->
      do_rollback_snapshot(file_path, previous_snapshot, staged_snapshot, opts)
    end)
  end

  @spec with_memory_file_lock(String.t(), (-> result)) ::
          result | {:error, :memory_file_lock_aborted}
        when result: var
  defp with_memory_file_lock(file_path, operation) do
    case :global.trans(
           {{__MODULE__, Path.expand(file_path)}, self()},
           operation,
           [node()],
           :infinity
         ) do
      :aborted -> {:error, :memory_file_lock_aborted}
      result -> result
    end
  end

  @spec do_stage_snapshot(String.t(), String.t() | nil, keyword()) ::
          {:ok, restore_change()} | {:error, term()}
  defp do_stage_snapshot(file_path, target_memory, opts) do
    case read_snapshot_file(file_path) do
      {:ok, previous_snapshot} ->
        :ok = run_after_read_hook(opts, previous_snapshot)
        apply_stage_snapshot(file_path, previous_snapshot, target_memory)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec apply_stage_snapshot(String.t(), snapshot(), String.t() | nil) ::
          {:ok, restore_change()} | {:error, term()}
  defp apply_stage_snapshot(file_path, previous_snapshot, target_memory) do
    case compare_snapshot(previous_snapshot, target_memory) do
      :unchanged ->
        {:ok, :unchanged}

      :changed ->
        with :ok <- write_target_snapshot(file_path, target_memory) do
          {:ok, {:mutated, previous_snapshot, staged_snapshot(target_memory)}}
        end
    end
  end

  @spec do_rollback_snapshot(String.t(), snapshot(), snapshot(), keyword()) ::
          :ok | {:error, term()}
  defp do_rollback_snapshot(file_path, previous_snapshot, staged_snapshot, opts) do
    case read_snapshot_file(file_path) do
      {:ok, current_snapshot} ->
        :ok = run_after_read_hook(opts, current_snapshot)
        restore_if_owned(file_path, previous_snapshot, staged_snapshot, current_snapshot)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec restore_if_owned(String.t(), snapshot(), snapshot(), snapshot()) :: :ok | {:error, term()}
  defp restore_if_owned(file_path, previous_snapshot, staged_snapshot, current_snapshot) do
    if current_snapshot == staged_snapshot do
      write_previous_snapshot(file_path, previous_snapshot)
    else
      {:error, :memory_rollback_conflict}
    end
  end

  @spec read_snapshot_file(String.t()) :: {:ok, snapshot()} | {:error, term()}
  defp read_snapshot_file(file_path) do
    case File.read(file_path) do
      {:ok, content} -> {:ok, {:present, content}}
      {:error, :enoent} -> {:ok, :absent}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec run_after_read_hook(keyword(), snapshot()) :: :ok
  defp run_after_read_hook(opts, snapshot) do
    case Keyword.get(opts, :after_read) do
      hook when is_function(hook, 1) ->
        _ignored = hook.(snapshot)
        :ok

      hook when is_function(hook, 0) ->
        _ignored = hook.()
        :ok

      nil ->
        :ok
    end
  end

  @spec compare_snapshot(snapshot(), String.t() | nil) :: :unchanged | :changed
  defp compare_snapshot(:absent, nil), do: :unchanged
  defp compare_snapshot({:present, ""}, nil), do: :unchanged

  defp compare_snapshot({:present, content}, content) when is_binary(content),
    do: :unchanged

  defp compare_snapshot(_previous, _target), do: :changed

  @spec staged_snapshot(String.t() | nil) :: snapshot()
  defp staged_snapshot(nil), do: :absent
  defp staged_snapshot(content) when is_binary(content), do: {:present, content}

  @spec write_target_snapshot(String.t(), String.t() | nil) :: :ok | {:error, term()}
  defp write_target_snapshot(file_path, nil), do: remove_memory_file(file_path)

  defp write_target_snapshot(file_path, content) when is_binary(content),
    do: write_snapshot_atomically(file_path, content)

  @spec write_previous_snapshot(String.t(), snapshot()) :: :ok | {:error, term()}
  defp write_previous_snapshot(file_path, :absent), do: remove_memory_file(file_path)

  defp write_previous_snapshot(file_path, {:present, content}),
    do: write_snapshot_atomically(file_path, content)

  @spec remove_memory_file(String.t()) :: :ok | {:error, term()}
  defp remove_memory_file(file_path) do
    case File.rm(file_path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec write_snapshot_atomically(String.t(), String.t()) :: :ok | {:error, term()}
  defp write_snapshot_atomically(file_path, content) do
    temporary_path =
      "#{file_path}.restore.#{System.unique_integer([:positive, :monotonic])}.tmp"

    with :ok <- File.mkdir_p(Path.dirname(file_path)),
         :ok <- File.write(temporary_path, content),
         :ok <- File.rename(temporary_path, file_path) do
      :ok
    else
      {:error, reason} ->
        File.rm(temporary_path)
        {:error, reason}
    end
  end
end
