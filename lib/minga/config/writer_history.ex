defmodule Minga.Config.WriterHistory do
  @moduledoc """
  Supervisor-owned ETS ledger of per-key edit and clear versions for `Minga.Config.Writer`.

  Tracks a unique monotonic `history_epoch` plus per-scope option version numbers and loaded disk snapshots so `Writer` restarts preserve key ordering without leaking edits across restarts when history is unavailable.
  """

  @table :minga_config_writer_history

  @type ledger :: atom() | :ets.tid() | nil
  @type scope :: term()
  @type option_name :: atom()
  @type pending_clear :: %{
          target_path: String.t(),
          expected_values: %{option_name() => term()},
          names: [option_name()],
          clear_seq: pos_integer(),
          staged_identity: term() | nil,
          content_hash: binary() | nil
        }
  @typep snapshot_entry :: {String.t(), %{option_name() => term()}} | nil
  @typep snapshot_state :: %{
           loaded: snapshot_entry(),
           pending_restore: snapshot_entry(),
           pending_clear: pending_clear() | nil
         }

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

  @doc "Records monotonic `seq` for explicit in-app persist updates in `scope`."
  @spec record_persist_versions(ledger(), scope(), [option_name()], pos_integer()) :: :ok
  def record_persist_versions(ledger, scope, keys, seq)
      when is_list(keys) and is_integer(seq) do
    if table_alive?(ledger) do
      try do
        Enum.each(keys, fn key ->
          prev = lookup_persist_version(ledger, scope, key)
          :ets.insert(ledger, {{:persist_version, scope, key}, max(prev, seq)})
        end)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Returns the highest recorded explicit persist version for `key` in `scope`, or `0`."
  @spec persist_version(ledger(), scope(), option_name()) :: non_neg_integer()
  def persist_version(ledger, scope, key) do
    if table_alive?(ledger), do: lookup_persist_version(ledger, scope, key), else: 0
  rescue
    ArgumentError -> 0
  end

  @doc "Records accepted unpersisted option values for `scope` at monotonic `seq`."
  @spec record_queued_edits(ledger(), scope(), %{option_name() => term()}, pos_integer()) :: :ok
  def record_queued_edits(ledger, scope, values, seq)
      when is_map(values) and is_integer(seq) do
    if table_alive?(ledger) do
      try do
        Enum.each(values, fn {key, value} ->
          upsert_queued_entry(ledger, {:queued_edit, scope, key}, value, seq)
        end)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Returns accepted unpersisted `%{key => {value, seq}}` entries for `scope`."
  @spec queued_edits(ledger(), scope()) :: %{option_name() => {term(), pos_integer()}}
  def queued_edits(ledger, scope) do
    if table_alive?(ledger) do
      ledger
      |> :ets.match_object({{:queued_edit, scope, :_}, :_, :_})
      |> Map.new(fn {{:queued_edit, ^scope, key}, value, seq} -> {key, {value, seq}} end)
    else
      %{}
    end
  rescue
    ArgumentError -> %{}
  end

  @doc "Retires accepted queued edit entries for `keys` in `scope` whose sequence is `<= seq`."
  @spec retire_queued_edits(ledger(), scope(), [option_name()], pos_integer()) :: :ok
  def retire_queued_edits(ledger, scope, keys, seq) when is_list(keys) and is_integer(seq) do
    if table_alive?(ledger) and keys != [] do
      try do
        Enum.each(keys, fn key ->
          :ets.select_delete(ledger, [
            {{{:queued_edit, scope, key}, :_, :"$1"}, [{:"=<", :"$1", seq}], [true]}
          ])
        end)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Atomically retires accepted queued edit entries for each `{key, max_seq}` where `entry_seq <= max_seq`."
  @spec retire_queued_edit_versions(ledger(), scope(), %{option_name() => non_neg_integer()}) ::
          :ok
  def retire_queued_edit_versions(ledger, scope, key_seqs) when is_map(key_seqs) do
    if table_alive?(ledger) and map_size(key_seqs) > 0 do
      try do
        Enum.each(key_seqs, fn {key, max_seq} ->
          retire_single_queued_version(ledger, scope, key, max_seq)
        end)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Records accepted unpersisted pending options for `options_server` in `scope` at monotonic `seq`."
  @spec record_queued_pending_options(
          ledger(),
          scope(),
          term(),
          %{option_name() => term()},
          pos_integer()
        ) :: :ok
  def record_queued_pending_options(ledger, scope, options_server, values, seq)
      when is_map(values) and is_integer(seq) do
    if table_alive?(ledger) do
      try do
        Enum.each(values, fn {key, value} ->
          upsert_queued_entry(ledger, {:queued_pending, scope, options_server, key}, value, seq)
        end)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Returns accepted unpersisted `%{options_server => %{key => {value, seq}}}` entries for `scope`."
  @spec queued_pending_options(ledger(), scope()) ::
          %{term() => %{option_name() => {term(), pos_integer()}}}
  def queued_pending_options(ledger, scope) do
    if table_alive?(ledger) do
      ledger
      |> :ets.match_object({{:queued_pending, scope, :_, :_}, :_, :_})
      |> Enum.reduce(%{}, fn {{:queued_pending, ^scope, server, key}, value, seq}, acc ->
        Map.update(acc, server, %{key => {value, seq}}, &Map.put(&1, key, {value, seq}))
      end)
    else
      %{}
    end
  rescue
    ArgumentError -> %{}
  end

  @doc "Retires accepted pending option entries for `keys` in `scope` whose sequence is `<= seq`."
  @spec retire_queued_pending_options(ledger(), scope(), [option_name()], pos_integer()) :: :ok
  def retire_queued_pending_options(ledger, scope, keys, seq)
      when is_list(keys) and is_integer(seq) do
    if table_alive?(ledger) and keys != [] do
      try do
        Enum.each(keys, fn key ->
          :ets.select_delete(ledger, [
            {{{:queued_pending, scope, :_, key}, :_, :"$1"}, [{:"=<", :"$1", seq}], [true]}
          ])
        end)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Records the latest disk snapshot `{target_path, values}` for `scope`."
  @spec record_snapshot(ledger(), scope(), String.t(), %{option_name() => term()}) :: :ok
  def record_snapshot(ledger, scope, target_path, values)
      when is_binary(target_path) and is_map(values) do
    if table_alive?(ledger) do
      try do
        current = lookup_snapshot_state(ledger, scope)

        write_snapshot_state(ledger, scope, %{
          current
          | loaded: {target_path, values},
            pending_clear: clear_matching_pending_clear(current.pending_clear, target_path)
        })
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Returns the latest recorded `{target_path, values}` snapshot for `scope`, or `nil`."
  @spec lookup_snapshot(ledger(), scope()) :: {String.t(), %{option_name() => term()}} | nil
  def lookup_snapshot(ledger, scope) do
    if table_alive?(ledger) do
      lookup_snapshot_state(ledger, scope).loaded
    else
      nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Records an authorized clear intent before native commit so a post-commit restart recognizes the clear."
  @spec record_pending_clear(ledger(), scope(), pending_clear()) :: :ok
  def record_pending_clear(ledger, scope, pending_clear) when is_map(pending_clear) do
    if table_alive?(ledger) do
      try do
        current = lookup_snapshot_state(ledger, scope)
        write_snapshot_state(ledger, scope, %{current | pending_clear: pending_clear})
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Clears any pending clear expectation for `scope`."
  @spec clear_pending_clear(ledger(), scope()) :: :ok
  def clear_pending_clear(ledger, scope) do
    if table_alive?(ledger) do
      try do
        current = lookup_snapshot_state(ledger, scope)
        write_snapshot_state(ledger, scope, %{current | pending_clear: nil})
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Atomically installs the cleared snapshot and retires `pending_clear` for `scope`."
  @spec finish_cleared_snapshot(ledger(), scope(), String.t(), %{option_name() => term()}) :: :ok
  def finish_cleared_snapshot(ledger, scope, target_path, values)
      when is_binary(target_path) and is_map(values) do
    if table_alive?(ledger) do
      try do
        current = lookup_snapshot_state(ledger, scope)

        write_snapshot_state(ledger, scope, %{
          current
          | loaded: {target_path, values},
            pending_clear: nil
        })
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Records an authoritative pending disk rollback expectation for `scope` before invoking native restore."
  @spec record_pending_restore(ledger(), scope(), String.t(), %{option_name() => term()}) :: :ok
  def record_pending_restore(ledger, scope, target_path, expected_values)
      when is_binary(target_path) and is_map(expected_values) do
    if table_alive?(ledger) do
      try do
        current = lookup_snapshot_state(ledger, scope)

        write_snapshot_state(ledger, scope, %{
          current
          | pending_restore: {target_path, expected_values}
        })
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Clears any pending disk rollback expectation for `scope`."
  @spec clear_pending_restore(ledger(), scope()) :: :ok
  def clear_pending_restore(ledger, scope) do
    if table_alive?(ledger) do
      try do
        current = lookup_snapshot_state(ledger, scope)
        write_snapshot_state(ledger, scope, %{current | pending_restore: nil})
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
        current = lookup_snapshot_state(ledger, scope)

        case current.loaded do
          nil ->
            write_snapshot_state(ledger, scope, %{current | loaded: {target_path, values}})

          {^target_path, _prev} ->
            write_snapshot_state(ledger, scope, %{current | loaded: {target_path, values}})

          _other_target ->
            :ok
        end
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Atomically installs the restored snapshot and retires the pending rollback expectation."
  @spec finish_restored_snapshot(
          ledger(),
          scope(),
          String.t(),
          %{option_name() => term()},
          boolean()
        ) ::
          :ok
  def finish_restored_snapshot(ledger, scope, target_path, values, record_snapshot?)
      when is_binary(target_path) and is_map(values) and is_boolean(record_snapshot?) do
    if table_alive?(ledger) do
      try do
        current = lookup_snapshot_state(ledger, scope)

        next_loaded =
          if record_snapshot?,
            do: select_target_snapshot(current.loaded, target_path, values),
            else: current.loaded

        write_snapshot_state(ledger, scope, %{
          current
          | loaded: next_loaded,
            pending_restore: nil,
            pending_clear: clear_matching_pending_clear(current.pending_clear, target_path)
        })
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Reconciles startup disk state against the prior snapshot, pending rollback, or pending clear on the same target path and bumps changed or removed keys."
  @spec reconcile_startup_snapshot(
          ledger(),
          scope(),
          String.t(),
          %{option_name() => term()},
          pos_integer(),
          keyword()
        ) :: :ok
  def reconcile_startup_snapshot(ledger, scope, target_path, values, init_seq, opts \\ [])
      when is_binary(target_path) and is_map(values) and is_integer(init_seq) and is_list(opts) do
    if table_alive?(ledger) do
      try do
        current = lookup_snapshot_state(ledger, scope)

        next_state =
          reconcile_with_snapshot_state(
            ledger,
            scope,
            current,
            target_path,
            values,
            init_seq,
            opts
          )

        write_snapshot_state(ledger, scope, next_state)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @spec reconcile_with_snapshot_state(
          atom() | :ets.tid(),
          scope(),
          snapshot_state(),
          String.t(),
          %{option_name() => term()},
          pos_integer(),
          keyword()
        ) :: snapshot_state()
  defp reconcile_with_snapshot_state(
         ledger,
         scope,
         %{pending_restore: {target_path, expected_values}, loaded: loaded} = current,
         target_path,
         values,
         init_seq,
         _opts
       )
       when is_map(expected_values) do
    bump_against_pending_restore(
      ledger,
      scope,
      target_path,
      values,
      expected_values,
      loaded,
      init_seq
    )

    %{
      current
      | loaded: {target_path, values},
        pending_restore: nil,
        pending_clear: clear_matching_pending_clear(current.pending_clear, target_path)
    }
  end

  defp reconcile_with_snapshot_state(
         ledger,
         scope,
         %{pending_clear: pending_clear} = current,
         target_path,
         values,
         init_seq,
         opts
       ) do
    if matches_pending_clear?(pending_clear, target_path, values, opts) do
      record_versions(ledger, scope, pending_clear.names, pending_clear.clear_seq)
      %{current | loaded: {target_path, values}, pending_clear: nil}
    else
      maybe_bump_same_target_diff(ledger, scope, target_path, values, current.loaded, init_seq)

      %{
        current
        | loaded: {target_path, values},
          pending_clear: clear_matching_pending_clear(pending_clear, target_path)
      }
    end
  end

  @spec matches_pending_clear?(
          pending_clear() | nil,
          String.t(),
          %{option_name() => term()},
          keyword()
        ) ::
          boolean()
  defp matches_pending_clear?(
         %{
           target_path: target_path,
           expected_values: values,
           staged_identity: staged_identity,
           content_hash: expected_hash
         },
         target_path,
         values,
         opts
       ) do
    disk_identity = Keyword.get(opts, :disk_identity)
    disk_hash = Keyword.get(opts, :content_hash)
    identity_ok? = is_nil(staged_identity) or disk_identity == staged_identity
    hash_ok? = is_nil(expected_hash) or is_nil(disk_hash) or disk_hash == expected_hash
    identity_ok? and hash_ok?
  end

  defp matches_pending_clear?(_pending_clear, _target_path, _values, _opts), do: false

  @spec select_target_snapshot(snapshot_entry(), String.t(), %{option_name() => term()}) ::
          snapshot_entry()
  defp select_target_snapshot(nil, target_path, values), do: {target_path, values}

  defp select_target_snapshot({target_path, _prev}, target_path, values),
    do: {target_path, values}

  defp select_target_snapshot(other_target, _target_path, _values), do: other_target

  @spec clear_matching_pending_clear(pending_clear() | nil, String.t()) :: pending_clear() | nil
  defp clear_matching_pending_clear(%{target_path: target_path}, target_path), do: nil
  defp clear_matching_pending_clear(other, _target_path), do: other

  @spec lookup_snapshot_state(atom() | :ets.tid(), scope()) :: snapshot_state()
  defp lookup_snapshot_state(ledger, scope) do
    case :ets.lookup(ledger, {:snapshot_state, scope}) do
      [{{:snapshot_state, ^scope}, %{loaded: _, pending_restore: _, pending_clear: _} = state}] ->
        state

      _other ->
        %{loaded: nil, pending_restore: nil, pending_clear: nil}
    end
  end

  @spec write_snapshot_state(atom() | :ets.tid(), scope(), snapshot_state()) :: :ok
  defp write_snapshot_state(ledger, scope, state) do
    :ets.insert(ledger, {{:snapshot_state, scope}, state})
    :ok
  end

  @spec bump_against_pending_restore(
          atom() | :ets.tid(),
          scope(),
          String.t(),
          %{option_name() => term()},
          %{option_name() => term()},
          snapshot_entry(),
          pos_integer()
        ) :: :ok
  defp bump_against_pending_restore(
         _ledger,
         _scope,
         _target_path,
         values,
         values,
         _loaded,
         _init_seq
       ),
       do: :ok

  defp bump_against_pending_restore(
         ledger,
         scope,
         target_path,
         values,
         expected_values,
         loaded,
         init_seq
       ) do
    unchanged_from_prev? = match?({^target_path, ^values}, loaded)

    unless unchanged_from_prev? do
      changed_keys = diff_snapshot_keys(expected_values, values)
      if changed_keys != [], do: record_versions(ledger, scope, changed_keys, init_seq)
    end

    :ok
  end

  @spec maybe_bump_same_target_diff(
          atom() | :ets.tid(),
          scope(),
          String.t(),
          %{option_name() => term()},
          snapshot_entry(),
          pos_integer()
        ) :: :ok
  defp maybe_bump_same_target_diff(ledger, scope, target_path, values, loaded, init_seq) do
    case loaded do
      {^target_path, prev_values} when is_map(prev_values) ->
        changed_keys = diff_snapshot_keys(prev_values, values)
        if changed_keys != [], do: record_versions(ledger, scope, changed_keys, init_seq)
        :ok

      {other_target, _prev_values} when is_binary(other_target) ->
        imported_keys = Map.keys(values)
        if imported_keys != [], do: record_versions(ledger, scope, imported_keys, init_seq)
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

  @spec upsert_queued_entry(atom() | :ets.tid(), tuple(), term(), pos_integer()) :: :ok
  defp upsert_queued_entry(ledger, ets_key, value, seq) do
    case :ets.lookup(ledger, ets_key) do
      [{^ets_key, _prev_val, prev_seq}] when is_integer(prev_seq) and prev_seq > seq -> :ok
      _other -> :ets.insert(ledger, {ets_key, value, seq})
    end

    :ok
  end

  @spec retire_single_queued_version(atom() | :ets.tid(), scope(), option_name(), term()) :: :ok
  defp retire_single_queued_version(ledger, scope, key, max_seq)
       when is_integer(max_seq) and max_seq > 0 do
    :ets.select_delete(ledger, [
      {{{:queued_edit, scope, key}, :_, :"$1"}, [{:"=<", :"$1", max_seq}], [true]}
    ])

    :ok
  end

  defp retire_single_queued_version(_ledger, _scope, _key, _max_seq), do: :ok

  @spec lookup_version(atom() | :ets.tid(), scope(), option_name()) :: non_neg_integer()
  defp lookup_version(ledger, scope, key) do
    case :ets.lookup(ledger, {:version, scope, key}) do
      [{{:version, ^scope, ^key}, seq}] when is_integer(seq) -> seq
      _other -> 0
    end
  end

  @spec lookup_persist_version(atom() | :ets.tid(), scope(), option_name()) ::
          non_neg_integer()
  defp lookup_persist_version(ledger, scope, key) do
    case :ets.lookup(ledger, {:persist_version, scope, key}) do
      [{{:persist_version, ^scope, ^key}, seq}] when is_integer(seq) -> seq
      _other -> 0
    end
  end

  @spec table_alive?(ledger()) :: boolean()
  defp table_alive?(nil), do: false
  defp table_alive?(:none), do: false
  defp table_alive?(name) when is_atom(name), do: :ets.whereis(name) != :undefined
  defp table_alive?(tid), do: :ets.info(tid, :id) != :undefined
end
