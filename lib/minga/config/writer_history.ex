defmodule Minga.Config.WriterHistory do
  @moduledoc """
  Supervisor-owned ETS ledger of per-key edit and clear versions for `Minga.Config.Writer`.

  Tracks a unique monotonic `history_epoch` plus per-scope option version numbers and loaded disk snapshots so `Writer` restarts preserve key ordering without leaking edits across restarts when history is unavailable.
  """

  @table :minga_config_writer_history

  @type ledger :: atom() | :ets.tid() | nil
  @type scope :: term()
  @type option_name :: atom()

  @doc "Initializes the default supervisor-owned history table idempotently."
  @spec init() :: :ok
  def init do
    if :ets.whereis(@table) == :undefined do
      try do
        table =
          :ets.new(@table, [
            :named_table,
            :set,
            :public,
            read_concurrency: true,
            write_concurrency: true
          ])

        :ets.insert_new(
          table,
          {{:epoch, :current}, System.unique_integer([:monotonic, :positive])}
        )
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Returns the default named ETS history ledger."
  @spec default_ledger() :: atom()
  def default_ledger, do: @table

  @doc "Creates an isolated unnamed ETS history ledger owned by the calling process."
  @spec create_ledger() :: :ets.tid()
  def create_ledger do
    table = :ets.new(@table, [:set, :public, read_concurrency: true, write_concurrency: true])
    :ets.insert(table, {{:epoch, :current}, System.unique_integer([:monotonic, :positive])})
    table
  end

  @doc "Deletes an isolated ETS history ledger when no longer needed."
  @spec delete_ledger(ledger()) :: :ok
  def delete_ledger(nil), do: :ok
  def delete_ledger(:none), do: :ok

  def delete_ledger(ledger) do
    if table_alive?(ledger), do: :ets.delete(ledger)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Returns `{:ok, epoch}` when `ledger` is alive, or `:unavailable`."
  @spec current_epoch(ledger()) :: {:ok, pos_integer()} | :unavailable
  def current_epoch(ledger) do
    if table_alive?(ledger) do
      case :ets.lookup(ledger, {:epoch, :current}) do
        [{{:epoch, :current}, epoch}] when is_integer(epoch) -> {:ok, epoch}
        _other -> :unavailable
      end
    else
      :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  @doc "Returns the current epoch integer when `ledger` is alive, or `nil`."
  @spec epoch_or_nil(ledger()) :: pos_integer() | nil
  def epoch_or_nil(ledger) do
    case current_epoch(ledger) do
      {:ok, epoch} -> epoch
      :unavailable -> nil
    end
  end

  @doc "Records monotonic `seq` for each option key in `scope`."
  @spec record_versions(ledger(), scope(), [option_name()], pos_integer()) :: :ok
  def record_versions(ledger, scope, keys, seq) when is_list(keys) and is_integer(seq) do
    if table_alive?(ledger) do
      try do
        Enum.each(keys, fn key ->
          prev = lookup_version(ledger, scope, key)
          :ets.insert(ledger, {{:version, scope, key}, max(prev, seq)})
        end)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Returns the highest recorded version for `key` in `scope`, or `0`."
  @spec key_version(ledger(), scope(), option_name()) :: non_neg_integer()
  def key_version(ledger, scope, key) do
    if table_alive?(ledger), do: lookup_version(ledger, scope, key), else: 0
  rescue
    ArgumentError -> 0
  end

  @doc "Records the latest disk snapshot `{target_path, values}` for `scope`."
  @spec record_snapshot(ledger(), scope(), String.t(), %{option_name() => term()}) :: :ok
  def record_snapshot(ledger, scope, target_path, values)
      when is_binary(target_path) and is_map(values) do
    if table_alive?(ledger) do
      try do
        :ets.insert(ledger, {{:loaded_snapshot, scope}, {target_path, values}})
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Records `{target_path, values}` for `scope` only if `scope` currently has no snapshot or already tracks `target_path`."
  @spec record_snapshot_if_target(ledger(), scope(), String.t(), %{option_name() => term()}) ::
          :ok
  def record_snapshot_if_target(ledger, scope, target_path, values)
      when is_binary(target_path) and is_map(values) do
    if table_alive?(ledger) do
      try do
        case :ets.lookup(ledger, {:loaded_snapshot, scope}) do
          [] ->
            :ets.insert(ledger, {{:loaded_snapshot, scope}, {target_path, values}})

          [{{:loaded_snapshot, ^scope}, {^target_path, _prev}}] ->
            :ets.insert(ledger, {{:loaded_snapshot, scope}, {target_path, values}})

          _other_target ->
            :ok
        end
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Reconciles startup disk state against the prior snapshot on the same target path and bumps changed or removed keys."
  @spec reconcile_startup_snapshot(
          ledger(),
          scope(),
          String.t(),
          %{option_name() => term()},
          pos_integer()
        ) :: :ok
  def reconcile_startup_snapshot(ledger, scope, target_path, values, init_seq)
      when is_binary(target_path) and is_map(values) and is_integer(init_seq) do
    if table_alive?(ledger) do
      try do
        maybe_bump_same_target_diff(ledger, scope, target_path, values, init_seq)
        :ets.insert(ledger, {{:loaded_snapshot, scope}, {target_path, values}})
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @spec maybe_bump_same_target_diff(
          atom() | :ets.tid(),
          scope(),
          String.t(),
          %{option_name() => term()},
          pos_integer()
        ) :: :ok
  defp maybe_bump_same_target_diff(ledger, scope, target_path, values, init_seq) do
    case :ets.lookup(ledger, {:loaded_snapshot, scope}) do
      [{{:loaded_snapshot, ^scope}, {^target_path, prev_values}}] when is_map(prev_values) ->
        changed_keys = diff_snapshot_keys(prev_values, values)
        if changed_keys != [], do: record_versions(ledger, scope, changed_keys, init_seq)
        :ok

      _other ->
        :ok
    end
  end

  @spec diff_snapshot_keys(%{option_name() => term()}, %{option_name() => term()}) ::
          [option_name()]
  defp diff_snapshot_keys(prev_values, values) do
    prev_keys = Map.keys(prev_values)
    curr_keys = Map.keys(values)

    (prev_keys ++ curr_keys)
    |> Enum.uniq()
    |> Enum.filter(fn key -> Map.fetch(prev_values, key) != Map.fetch(values, key) end)
  end

  @spec lookup_version(atom() | :ets.tid(), scope(), option_name()) :: non_neg_integer()
  defp lookup_version(ledger, scope, key) do
    case :ets.lookup(ledger, {:version, scope, key}) do
      [{{:version, ^scope, ^key}, seq}] when is_integer(seq) -> seq
      _other -> 0
    end
  end

  @spec table_alive?(ledger()) :: boolean()
  defp table_alive?(nil), do: false
  defp table_alive?(:none), do: false
  defp table_alive?(name) when is_atom(name), do: :ets.whereis(name) != :undefined
  defp table_alive?(tid), do: :ets.info(tid, :id) != :undefined
end
