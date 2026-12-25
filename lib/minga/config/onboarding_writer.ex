defmodule Minga.Config.OnboardingWriter do
  @moduledoc """
  Pure generator and atomic writer for the `Servus.` onboarding config block in `config.exs` (#6085).

  Resolves the default target path through `Minga.Config.Loader` (honoring `$XDG_CONFIG_HOME`, never hardcoding `~/.config`). When updating an existing `config.exs`, replaces only the lines between the `# BEGIN minga onboarding` and `# END minga onboarding` markers; if those markers are absent, appends the managed block cleanly so hand-written bindings, hooks, and expressions are left untouched. Never writes secrets into `config.exs`.
  """

  import Bitwise, only: [band: 2]

  alias Minga.Config.Loader
  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.Core.FileIdentity
  alias Minga.Frontend.Protocol.Encoding
  alias Minga.Project.WriteTarget
  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.RenderModel.UI.Onboarding.Token

  @managed_keys [:editing_model, :theme, :font_family, :font_size, :font_ligatures]
  @begin_marker "# BEGIN minga onboarding (managed by :setup)"
  @end_marker "# END minga onboarding"
  @max_save_error_bytes 4096
  @max_detail_bytes 512
  @max_display_path_bytes 240

  @type managed_key :: :editing_model | :theme | :font_family | :font_size | :font_ligatures
  @type options_map :: %{optional(managed_key()) => term()}
  @type snapshot_entry :: %{
          required(:target_path) => String.t(),
          required(:symlink?) => boolean(),
          required(:bytes) => binary(),
          required(:stat) => File.Stat.t(),
          required(:identity) => FileIdentity.t(),
          optional(:stamp) => WriteTarget.stamp(),
          optional(:content_hash) => binary()
        }
  @type snapshot ::
          {:existing, snapshot_entry()}
          | {:existing, binary()}
          | {:missing_target, String.t()}
          | :missing
  @type write_receipt :: %{
          requested_path: String.t(),
          target_path: String.t(),
          symlink?: boolean(),
          stamp: WriteTarget.stamp(),
          content_hash: binary()
        }
  @type intended_revision :: %{
          requested_path: String.t(),
          target_path: String.t(),
          symlink?: boolean(),
          bytes: binary(),
          content_hash: binary()
        }

  @doc "Returns the option keys managed by the onboarding wizard."
  @spec managed_keys() :: [managed_key()]
  def managed_keys, do: @managed_keys

  @doc "Returns the resolved `config.exs` path from `Minga.Config.Loader` (honoring `$XDG_CONFIG_HOME`)."
  @spec config_path() :: String.t()
  def config_path do
    case Process.whereis(Loader) do
      nil -> Path.join(Minga.UserPaths.config_dir!(), "config.exs")
      _pid -> Loader.config_path()
    end
  end

  @doc "Formats a path for display by collapsing the user's home directory to `~`."
  @spec display_path(String.t()) :: String.t()
  def display_path(path) when is_binary(path) do
    Minga.Project.collapse_home(path)
  end

  @doc "Generates a fresh formatted `config.exs` containing `use Minga.Config` and the bounded managed block."
  @spec generate_fresh(options_map()) :: String.t()
  def generate_fresh(options) when is_map(options) do
    "use Minga.Config\n\n" <> managed_block(options) <> "\n"
  end

  @doc "Generates the minimal default `config.exs` written on first-run skip so subsequent launches never loop back into onboarding."
  @spec generate_minimal_default() :: String.t()
  def generate_minimal_default do
    "use Minga.Config\n"
  end

  @doc """
  Merges wizard-managed directives into an existing `config.exs` without disturbing hand-written code.

  If the existing content already contains both `# BEGIN minga onboarding` and `# END minga onboarding` markers, only the bounded section between them is replaced. Otherwise, the managed block is appended after the existing content.
  """
  @spec merge_existing(String.t(), options_map()) :: String.t()
  def merge_existing(existing, options) when is_binary(existing) and is_map(options) do
    block = managed_block(options)

    case replace_bounded_block(existing, block) do
      {:ok, updated} -> updated
      :not_found -> append_block(existing, block)
    end
  end

  @doc "Captures `path` target identity, permissions, and exact bytes so a failed follow-up write can roll back."
  @spec snapshot(String.t()) :: {:ok, snapshot()} | {:error, term()}
  def snapshot(path) when is_binary(path) do
    with {:ok, _target_info, snap} <- snapshot_with_target(path) do
      {:ok, snap}
    end
  end

  @doc "Captures both the inspected target metadata and the rollback snapshot for `path`."
  @spec snapshot_with_target(String.t()) ::
          {:ok, Writer.target_info(), snapshot()} | {:error, term()}
  def snapshot_with_target(path) when is_binary(path) do
    with {:ok, target_info} <- Writer.inspect_target(path),
         :ok <- Writer.ensure_writable_parent(target_info),
         {:ok, snap} <- read_snapshot(target_info) do
      {:ok, target_info, snap}
    end
  end

  @spec read_snapshot(Writer.target_info()) :: {:ok, snapshot()} | {:error, term()}
  defp read_snapshot(%{exists?: false, symlink?: false}), do: {:ok, :missing}

  defp read_snapshot(%{exists?: false, symlink?: true, target_path: target_path}),
    do: {:ok, {:missing_target, target_path}}

  defp read_snapshot(%{
         exists?: true,
         target_path: target_path,
         symlink?: symlink?,
         stat: stat
       }) do
    stamp = WriteTarget.regular_stamp(stat)

    with {:ok, bytes} <- File.read(target_path),
         {:ok, ^stamp} <- WriteTarget.file_stamp(target_path) do
      {:ok,
       {:existing,
        %{
          target_path: target_path,
          symlink?: symlink?,
          bytes: bytes,
          stat: stat,
          identity: FileIdentity.from_stat(stat),
          stamp: stamp,
          content_hash: :crypto.hash(:sha256, bytes)
        }}}
    else
      {:ok, _changed_stamp} -> {:error, :write_target_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Restores `path` to a previously captured snapshot after re-verifying target identity, revision, and permissions."
  @spec restore(String.t(), snapshot(), keyword()) :: :ok | {:error, term()}
  def restore(path, snapshot, opts \\ [])

  def restore(path, :missing, opts) when is_binary(path) and is_list(opts) do
    with {:ok, target_info} <- Writer.inspect_target(path),
         :ok <- verify_restore_missing(target_info, Keyword.get(opts, :expected_receipt)),
         :ok <- Writer.ensure_writable_parent(target_info) do
      remove_created(target_info.target_path)
    end
  end

  def restore(path, {:missing_target, expected_target_path}, opts)
      when is_binary(path) and is_binary(expected_target_path) and is_list(opts) do
    with {:ok, target_info} <- Writer.inspect_target(path),
         :ok <-
           verify_restore_missing_target(
             target_info,
             expected_target_path,
             Keyword.get(opts, :expected_receipt)
           ),
         :ok <- Writer.ensure_writable_parent(target_info) do
      remove_created(expected_target_path)
    end
  end

  def restore(
        path,
        {:existing,
         %{
           target_path: expected_target_path,
           symlink?: expected_symlink?,
           bytes: bytes,
           stat: original_stat
         }},
        opts
      )
      when is_binary(path) and is_binary(expected_target_path) and is_binary(bytes) and
             is_list(opts) do
    receipt = Keyword.get(opts, :expected_receipt)
    restore_opts = Keyword.take(opts, [:commit_observer, :before_commit, :restore_fn])

    with {:ok, current} <- Writer.inspect_target(path),
         :ok <-
           verify_restore_existing(
             current,
             expected_target_path,
             expected_symlink?,
             receipt
           ) do
      restore_preserving_with_receipt(current, bytes, original_stat, receipt, restore_opts)
    end
  end

  def restore(path, {:existing, bytes}, _opts) when is_binary(path) and is_binary(bytes) do
    atomic_write(path, bytes)
  end

  @doc "Verifies whether `config_path` matches the original `snapshot` (including target, symlink, bytes, and mode) after an unconfirmed rollback."
  @spec verify_restored_config(
          String.t(),
          snapshot(),
          write_receipt() | nil,
          :committed | Writer.unconfirmed_outcome()
        ) :: :restored | :not_restored | :ambiguous
  def verify_restored_config(
        config_path,
        {:existing,
         %{
           target_path: expected_target,
           symlink?: expected_symlink?,
           bytes: original_bytes,
           stat: %File.Stat{mode: original_mode}
         }},
        receipt,
        outcome_kind
      )
      when is_binary(config_path) and is_binary(original_bytes) and
             outcome_kind in [:committed, :noproc, :helper_terminated, :worker_lost] do
    case Writer.inspect_target(config_path) do
      {:ok,
       %{
         exists?: true,
         target_path: ^expected_target,
         symlink?: ^expected_symlink?,
         stat: %File.Stat{mode: current_mode} = stat
       }} ->
        if band(current_mode, 0o7777) == band(original_mode, 0o7777) do
          classify_restored_file(expected_target, stat, original_bytes, receipt, outcome_kind)
        else
          :ambiguous
        end

      _mismatch_or_error ->
        :ambiguous
    end
  end

  def verify_restored_config(
        config_path,
        :missing,
        receipt,
        outcome_kind
      )
      when is_binary(config_path) and
             outcome_kind in [:committed, :noproc, :helper_terminated, :worker_lost] do
    case Writer.inspect_target(config_path) do
      {:ok, %{exists?: false, symlink?: false}} ->
        :restored

      {:ok, %{exists?: true, symlink?: false} = current} ->
        classify_present_when_expected_missing(current, receipt, outcome_kind)

      _mismatch_or_error ->
        :ambiguous
    end
  end

  def verify_restored_config(
        config_path,
        {:missing_target, expected_target},
        receipt,
        outcome_kind
      )
      when is_binary(config_path) and is_binary(expected_target) and
             outcome_kind in [:committed, :noproc, :helper_terminated, :worker_lost] do
    case Writer.inspect_target(config_path) do
      {:ok, %{exists?: false, symlink?: true, target_path: ^expected_target}} ->
        :restored

      {:ok, %{exists?: true, symlink?: true, target_path: ^expected_target} = current} ->
        classify_present_when_expected_missing(current, receipt, outcome_kind)

      _mismatch_or_error ->
        :ambiguous
    end
  end

  def verify_restored_config(_config_path, _snapshot, _receipt, _outcome_kind), do: :ambiguous

  @spec classify_present_when_expected_missing(
          Writer.target_info(),
          write_receipt() | nil,
          :committed | Writer.unconfirmed_outcome()
        ) :: :not_restored | :ambiguous
  defp classify_present_when_expected_missing(current, receipt, outcome_kind)
       when outcome_kind in [:noproc, :helper_terminated] do
    expected_target = current.target_path
    expected_symlink? = current.symlink?

    with %{target_path: ^expected_target, symlink?: ^expected_symlink?} <- receipt,
         current_stamp = WriteTarget.regular_stamp(current.stat),
         {:ok, current_bytes} <- File.read(expected_target),
         {:ok, ^current_stamp} <- WriteTarget.file_stamp(expected_target) do
      if matches_receipt_revision?(current_stamp, current_bytes, receipt),
        do: :not_restored,
        else: :ambiguous
    else
      _changed_or_error -> :ambiguous
    end
  end

  defp classify_present_when_expected_missing(_current, _receipt, _outcome_kind), do: :ambiguous

  @spec classify_restored_file(
          String.t(),
          File.Stat.t(),
          binary(),
          write_receipt() | nil,
          :committed | Writer.unconfirmed_outcome()
        ) :: :restored | :not_restored | :ambiguous
  defp classify_restored_file(target_path, stat, original_bytes, receipt, outcome_kind) do
    current_stamp = WriteTarget.regular_stamp(stat)

    with {:ok, current_bytes} <- File.read(target_path),
         {:ok, ^current_stamp} <- WriteTarget.file_stamp(target_path) do
      decide_restored_file(current_stamp, current_bytes, original_bytes, receipt, outcome_kind)
    else
      _changed_or_error -> :ambiguous
    end
  end

  @spec decide_restored_file(
          WriteTarget.stamp(),
          binary(),
          binary(),
          write_receipt() | nil,
          :committed | Writer.unconfirmed_outcome()
        ) :: :restored | :not_restored | :ambiguous
  defp decide_restored_file(current_stamp, current_bytes, original_bytes, receipt, outcome_kind) do
    stamp_advanced? =
      case receipt do
        %{stamp: receipt_stamp} when is_tuple(receipt_stamp) -> current_stamp != receipt_stamp
        _other -> true
      end

    cond do
      current_bytes == original_bytes and
          (stamp_advanced? or outcome_kind in [:committed, :noproc, :helper_terminated]) ->
        :restored

      matches_receipt_revision?(current_stamp, current_bytes, receipt) and
          outcome_kind in [:noproc, :helper_terminated] ->
        :not_restored

      true ->
        :ambiguous
    end
  end

  @spec matches_receipt_revision?(WriteTarget.stamp(), binary(), write_receipt() | nil) ::
          boolean()
  defp matches_receipt_revision?(
         current_stamp,
         current_bytes,
         %{stamp: receipt_stamp, content_hash: receipt_hash}
       )
       when is_tuple(receipt_stamp) and is_binary(receipt_hash) do
    current_stamp == receipt_stamp and :crypto.hash(:sha256, current_bytes) == receipt_hash
  end

  defp matches_receipt_revision?(_current_stamp, _current_bytes, _receipt), do: false

  @spec restore_preserving_with_receipt(
          Writer.target_info(),
          binary(),
          File.Stat.t(),
          write_receipt() | nil,
          keyword()
        ) :: :ok | {:error, term()}
  defp restore_preserving_with_receipt(current, bytes, original_stat, nil, restore_opts) do
    {restore_fn, write_opts} = pop_restore_fn(restore_opts)
    restore_fn.(current, bytes, original_stat, write_opts)
  end

  defp restore_preserving_with_receipt(
         current,
         bytes,
         original_stat,
         %{stamp: stamp, content_hash: content_hash},
         restore_opts
       ) do
    {restore_fn, passthrough_opts} = pop_restore_fn(restore_opts)

    write_opts =
      Keyword.merge(passthrough_opts,
        expected_stamp: stamp,
        expected_content_hash: content_hash
      )

    case restore_fn.(current, bytes, original_stat, write_opts) do
      {:error, :write_target_changed} -> {:error, :rollback_conflict}
      other -> other
    end
  end

  @spec pop_restore_fn(keyword()) ::
          {(Writer.target_info(), binary(), File.Stat.t() | nil, keyword() ->
              :ok | {:error, term()}), keyword()}
  defp pop_restore_fn(opts) do
    {restore_fn, write_opts} = Keyword.pop(opts, :restore_fn, &Writer.write_target_preserving/4)
    {restore_fn, Keyword.take(write_opts, [:commit_observer, :before_commit])}
  end

  @spec verify_restore_missing(Writer.target_info(), write_receipt() | nil) ::
          :ok | {:error, term()}
  defp verify_restore_missing(%{symlink?: false, exists?: false}, nil), do: :ok

  defp verify_restore_missing(%{symlink?: false, exists?: true}, nil), do: :ok

  defp verify_restore_missing(%{symlink?: false, exists?: true} = current, receipt) do
    if current.target_path == receipt.target_path and not receipt.symlink? do
      verify_receipt_revision(current.target_path, receipt)
    else
      {:error, :rollback_conflict}
    end
  end

  defp verify_restore_missing(_current, %{}), do: {:error, :rollback_conflict}
  defp verify_restore_missing(_current, nil), do: {:error, :write_target_changed}

  @spec verify_restore_missing_target(Writer.target_info(), String.t(), write_receipt() | nil) ::
          :ok | {:error, term()}
  defp verify_restore_missing_target(
         %{symlink?: true, target_path: target_path, exists?: false},
         target_path,
         nil
       ),
       do: :ok

  defp verify_restore_missing_target(
         %{symlink?: true, target_path: target_path, exists?: true},
         target_path,
         nil
       ),
       do: :ok

  defp verify_restore_missing_target(
         %{symlink?: true, target_path: target_path, exists?: true},
         target_path,
         %{target_path: target_path, symlink?: true} = receipt
       ) do
    verify_receipt_revision(target_path, receipt)
  end

  defp verify_restore_missing_target(_current, _target_path, %{}),
    do: {:error, :rollback_conflict}

  defp verify_restore_missing_target(_current, _target_path, nil),
    do: {:error, :write_target_changed}

  @spec verify_restore_existing(
          Writer.target_info(),
          String.t(),
          boolean(),
          write_receipt() | nil
        ) ::
          :ok | {:error, term()}
  defp verify_restore_existing(
         %{exists?: true, target_path: target_path, symlink?: symlink?},
         target_path,
         symlink?,
         nil
       ),
       do: :ok

  defp verify_restore_existing(
         %{exists?: true, target_path: target_path, symlink?: symlink?},
         target_path,
         symlink?,
         %{target_path: target_path, symlink?: symlink?} = receipt
       ) do
    verify_receipt_revision(target_path, receipt)
  end

  defp verify_restore_existing(_current, _target_path, _symlink?, %{}),
    do: {:error, :rollback_conflict}

  defp verify_restore_existing(_current, _target_path, _symlink?, nil),
    do: {:error, :write_target_changed}

  @spec verify_receipt_revision(String.t(), write_receipt()) ::
          :ok | {:error, :rollback_conflict}
  defp verify_receipt_revision(target_path, %{stamp: expected_stamp, content_hash: expected_hash}) do
    with {:ok, ^expected_stamp} <- WriteTarget.file_stamp(target_path),
         {:ok, bytes} <- File.read(target_path) do
      if :crypto.hash(:sha256, bytes) == expected_hash do
        :ok
      else
        {:error, :rollback_conflict}
      end
    else
      _changed -> {:error, :rollback_conflict}
    end
  end

  @spec remove_created(String.t()) :: :ok | {:error, term()}
  defp remove_created(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Writes onboarding configuration atomically to `config.exs`.

  Options:
  - `:path` — explicit target path (defaults to `config_path/0`, honoring `$XDG_CONFIG_HOME`)
  - `:mode` — `:managed` (default) writes/merges managed `set` directives; `:minimal` writes a clean minimal default `use Minga.Config` only when creating a new file
  - `:expected_snapshot` — optional snapshot from `snapshot/1` to verify the resolved target and identity did not change before writing
  """
  @spec write(options_map(), keyword()) :: :ok | {:error, term()}
  def write(options \\ %{}, opts \\ []) when is_map(options) and is_list(opts) do
    with {:ok, _receipt} <- write_with_receipt(options, opts) do
      :ok
    end
  end

  @doc "Writes onboarding configuration and returns a revision receipt for rollback verification."
  @spec write_with_receipt(options_map(), keyword()) ::
          {:ok, write_receipt() | nil} | {:error, term()}
  def write_with_receipt(options \\ %{}, opts \\ []) when is_map(options) and is_list(opts) do
    case write_with_outcome(options, opts) do
      {:ok, receipt} -> {:ok, receipt}
      {:error, {:post_commit_stamp_error, reason, _intended}} -> {:error, reason}
      {:error, {:write_outcome_unconfirmed, _intended}} -> {:error, :write_outcome_unconfirmed}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Writes onboarding configuration while retaining the intended revision when confirmation or post-write stamp fails."
  @spec write_with_outcome(options_map(), keyword()) ::
          {:ok, write_receipt() | nil}
          | {:error, {:post_commit_stamp_error, term(), intended_revision()}}
          | {:error, {:write_outcome_unconfirmed, intended_revision()}}
          | {:error, term()}
  def write_with_outcome(options \\ %{}, opts \\ []) when is_map(options) and is_list(opts) do
    path = Keyword.get_lazy(opts, :path, &config_path/0)
    mode = Keyword.get(opts, :mode, :managed)
    expected_snapshot = Keyword.get(opts, :expected_snapshot)

    with {:ok, target_info} <- Writer.inspect_target(path),
         :ok <- verify_expected_snapshot(target_info, expected_snapshot) do
      write_to_target(target_info, mode, options, expected_snapshot, opts)
    end
  end

  @doc "Reconciles `config_path` on disk against `snapshot` and `intended` after an unconfirmed or stampless config commit."
  @spec verify_written_config(
          String.t(),
          snapshot(),
          intended_revision(),
          :committed | Writer.unconfirmed_outcome()
        ) :: {:committed, write_receipt()} | :not_committed | :ambiguous
  def verify_written_config(
        config_path,
        snapshot,
        %{target_path: expected_target, symlink?: expected_symlink?, bytes: intended_bytes} =
          intended,
        outcome_kind
      )
      when is_binary(config_path) and is_binary(intended_bytes) and
             outcome_kind in [:committed, :noproc, :helper_terminated, :worker_lost] do
    case Writer.inspect_target(config_path) do
      {:ok, %{target_path: ^expected_target, symlink?: ^expected_symlink?} = current} ->
        classify_config_target(current, snapshot, intended, intended_bytes, outcome_kind)

      {:ok, _mismatched_target} ->
        :ambiguous

      {:error, _reason} ->
        :ambiguous
    end
  end

  @spec classify_config_target(
          Writer.target_info(),
          snapshot(),
          intended_revision(),
          binary(),
          :committed | Writer.unconfirmed_outcome()
        ) :: {:committed, write_receipt()} | :not_committed | :ambiguous
  defp classify_config_target(
         %{exists?: false} = current,
         snapshot,
         _intended,
         _intended_bytes,
         outcome_kind
       )
       when outcome_kind in [:noproc, :helper_terminated] do
    if missing_snapshot_matches?(current, snapshot), do: :not_committed, else: :ambiguous
  end

  defp classify_config_target(
         %{exists?: false},
         _snapshot,
         _intended,
         _intended_bytes,
         _outcome_kind
       ),
       do: :ambiguous

  defp classify_config_target(
         %{exists?: true, target_path: target_path, stat: %File.Stat{mode: current_mode} = stat} =
           current,
         snapshot,
         intended,
         intended_bytes,
         outcome_kind
       ) do
    if config_mode_matches?(current_mode, snapshot) do
      current_stamp = WriteTarget.regular_stamp(stat)

      with {:ok, current_bytes} <- File.read(target_path),
           {:ok, ^current_stamp} <- WriteTarget.file_stamp(target_path) do
        decide_existing_config_target(
          current,
          current_stamp,
          current_bytes,
          snapshot,
          intended,
          intended_bytes,
          outcome_kind
        )
      else
        _changed_or_error -> :ambiguous
      end
    else
      :ambiguous
    end
  end

  @spec config_mode_matches?(non_neg_integer(), snapshot()) :: boolean()
  defp config_mode_matches?(current_mode, snapshot) do
    case expected_config_mode(snapshot) do
      nil -> true
      expected_mode -> band(current_mode, 0o7777) == expected_mode
    end
  end

  @spec expected_config_mode(snapshot()) :: non_neg_integer() | nil
  defp expected_config_mode({:existing, %{stat: %File.Stat{mode: mode}}}),
    do: band(mode, 0o7777)

  defp expected_config_mode(:missing), do: 0o600
  defp expected_config_mode({:missing_target, _target_path}), do: 0o600
  defp expected_config_mode(_legacy), do: nil

  @spec missing_snapshot_matches?(Writer.target_info(), snapshot()) :: boolean()
  defp missing_snapshot_matches?(%{symlink?: false}, :missing), do: true

  defp missing_snapshot_matches?(
         %{symlink?: true, target_path: target_path},
         {:missing_target, target_path}
       ),
       do: true

  defp missing_snapshot_matches?(_current, _snapshot), do: false

  @spec decide_existing_config_target(
          Writer.target_info(),
          WriteTarget.stamp(),
          binary(),
          snapshot(),
          intended_revision(),
          binary(),
          :committed | Writer.unconfirmed_outcome()
        ) :: {:committed, write_receipt()} | :not_committed | :ambiguous
  defp decide_existing_config_target(
         current,
         current_stamp,
         current_bytes,
         snapshot,
         intended,
         intended_bytes,
         outcome_kind
       ) do
    cond do
      committed_intended_config?(current_stamp, current_bytes, snapshot, intended_bytes) ->
        {:committed,
         %{
           requested_path: intended.requested_path,
           target_path: current.target_path,
           symlink?: current.symlink?,
           stamp: current_stamp,
           content_hash: intended.content_hash
         }}

      snapshot_unchanged?(current_stamp, current_bytes, snapshot) and
          outcome_kind in [:noproc, :helper_terminated] ->
        :not_committed

      true ->
        :ambiguous
    end
  end

  @spec committed_intended_config?(WriteTarget.stamp(), binary(), snapshot(), binary()) ::
          boolean()
  defp committed_intended_config?(current_stamp, current_bytes, snapshot, intended_bytes) do
    stamp_advanced? =
      case snapshot do
        {:existing, %{stamp: pre_stamp}} -> current_stamp != pre_stamp
        _missing -> true
      end

    stamp_advanced? and current_bytes == intended_bytes
  end

  @spec snapshot_unchanged?(WriteTarget.stamp(), binary(), snapshot()) :: boolean()
  defp snapshot_unchanged?(
         current_stamp,
         current_bytes,
         {:existing, %{stamp: pre_stamp, content_hash: pre_hash}}
       ) do
    current_stamp == pre_stamp and :crypto.hash(:sha256, current_bytes) == pre_hash
  end

  defp snapshot_unchanged?(_current_stamp, _current_bytes, _snapshot), do: false

  @spec verify_expected_snapshot(Writer.target_info(), snapshot() | nil) ::
          :ok | {:error, :write_target_changed}
  defp verify_expected_snapshot(_target_info, nil), do: :ok

  defp verify_expected_snapshot(%{exists?: false, symlink?: false}, :missing), do: :ok

  defp verify_expected_snapshot(
         %{exists?: false, symlink?: true, target_path: target_path},
         {:missing_target, target_path}
       ),
       do: :ok

  defp verify_expected_snapshot(
         %{
           exists?: true,
           target_path: target_path,
           symlink?: symlink?,
           stat: %File.Stat{} = stat
         },
         {:existing, %{target_path: target_path, symlink?: symlink?, identity: identity} = entry}
       ) do
    if FileIdentity.from_stat(stat) == identity and
         snapshot_revision_matches?(target_path, stat, entry),
       do: :ok,
       else: {:error, :write_target_changed}
  end

  defp verify_expected_snapshot(_target_info, _expected_snapshot),
    do: {:error, :write_target_changed}

  @spec snapshot_revision_matches?(String.t(), File.Stat.t(), snapshot_entry()) :: boolean()
  defp snapshot_revision_matches?(target_path, stat, %{stamp: stamp, content_hash: hash}) do
    WriteTarget.regular_stamp(stat) == stamp and
      case File.read(target_path) do
        {:ok, bytes} -> :crypto.hash(:sha256, bytes) == hash
        {:error, _reason} -> false
      end
  end

  defp snapshot_revision_matches?(_target_path, _stat, _entry), do: true

  @spec write_to_target(
          Writer.target_info(),
          :managed | :minimal,
          options_map(),
          snapshot() | nil,
          keyword()
        ) ::
          {:ok, write_receipt() | nil} | {:error, term()}
  defp write_to_target(%{exists?: true}, :minimal, _options, _expected_snapshot, _opts),
    do: {:ok, nil}

  defp write_to_target(
         %{exists?: false} = target_info,
         :minimal,
         _options,
         _expected_snapshot,
         opts
       ) do
    commit_and_build_receipt(
      target_info,
      generate_minimal_default(),
      Keyword.take(opts, [:before_commit, :commit_observer]),
      Keyword.take(opts, [:write_fn, :stamp_fn])
    )
  end

  defp write_to_target(
         %{exists?: false} = target_info,
         :managed,
         options,
         _expected_snapshot,
         opts
       ) do
    commit_and_build_receipt(
      target_info,
      generate_fresh(options),
      Keyword.take(opts, [:before_commit, :commit_observer]),
      Keyword.take(opts, [:write_fn, :stamp_fn])
    )
  end

  defp write_to_target(
         %{exists?: true} = target_info,
         :managed,
         options,
         {:existing, %{bytes: existing, stamp: stamp, content_hash: hash}},
         opts
       ) do
    write_opts =
      Keyword.merge(
        Keyword.take(opts, [:before_commit, :commit_observer]),
        expected_stamp: stamp,
        expected_content_hash: hash
      )

    commit_and_build_receipt(
      target_info,
      merge_existing(existing, options),
      write_opts,
      Keyword.take(opts, [:write_fn, :stamp_fn])
    )
  end

  defp write_to_target(
         %{exists?: true, target_path: target_path, stat: stat} = target_info,
         :managed,
         options,
         _expected_snapshot,
         opts
       ) do
    stamp = WriteTarget.regular_stamp(stat)

    case File.read(target_path) do
      {:ok, existing} ->
        write_opts =
          Keyword.merge(
            Keyword.take(opts, [:before_commit, :commit_observer]),
            expected_stamp: stamp,
            expected_content_hash: :crypto.hash(:sha256, existing)
          )

        commit_and_build_receipt(
          target_info,
          merge_existing(existing, options),
          write_opts,
          Keyword.take(opts, [:write_fn, :stamp_fn])
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec commit_and_build_receipt(Writer.target_info(), binary(), keyword(), keyword()) ::
          {:ok, write_receipt()}
          | {:error, {:post_commit_stamp_error, term(), intended_revision()}}
          | {:error, {:write_outcome_unconfirmed, intended_revision()}}
          | {:error, term()}
  defp commit_and_build_receipt(
         %{requested_path: requested_path, target_path: target_path, symlink?: symlink?} =
           target_info,
         bytes,
         write_opts,
         hooks
       ) do
    intended = %{
      requested_path: requested_path,
      target_path: target_path,
      symlink?: symlink?,
      bytes: bytes,
      content_hash: :crypto.hash(:sha256, bytes)
    }

    write_fn = Keyword.get(hooks, :write_fn, &Writer.write_target_preserving/4)
    stamp_fn = Keyword.get(hooks, :stamp_fn, &WriteTarget.file_stamp/1)

    case write_fn.(target_info, bytes, nil, write_opts) do
      :ok ->
        case stamp_fn.(target_path) do
          {:ok, stamp} ->
            {:ok,
             %{
               requested_path: requested_path,
               target_path: target_path,
               symlink?: symlink?,
               stamp: stamp,
               content_hash: intended.content_hash
             }}

          {:error, reason} ->
            {:error, {:post_commit_stamp_error, reason, intended}}
        end

      {:error, :write_outcome_unconfirmed} ->
        {:error, {:write_outcome_unconfirmed, intended}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Builds semantic `ConfigPreviewLine` entries reflecting the active wizard step and draft options."
  @spec preview_lines(options_map(), :keys | :appearance) :: [ConfigPreviewLine.t()]
  def preview_lines(options, active_step) when is_map(options) do
    entries = preview_entries(options, active_step)

    [
      %ConfigPreviewLine{
        line_number: 1,
        is_active_step?: false,
        twist_kind: :none,
        tokens: [
          %Token{text: "use", tone: :syntax_keyword},
          %Token{text: " Minga.Config", tone: :syntax_module}
        ]
      }
      | entries
        |> Enum.with_index(2)
        |> Enum.map(fn {{step, tokens}, line_number} ->
          %ConfigPreviewLine{
            line_number: line_number,
            is_active_step?: step == active_step,
            twist_kind: :none,
            tokens: tokens
          }
        end)
    ]
  end

  @doc "Formats preview lines into plain Elixir source text for clipboard copy."
  @spec preview_text(options_map()) :: String.t()
  def preview_text(options) when is_map(options) do
    generate_fresh(options)
  end

  @doc "Returns a short human-readable message for a config write failure, bounded for the wire protocol."
  @spec format_error(String.t(), term()) :: String.t()
  def format_error(path, reason) when is_binary(path) do
    cap_wire_error("Could not write #{bounded_display_path(path)}: #{error_detail(reason)}")
  end

  @doc "Returns an actionable message with recovery steps when clearing GUI settings fails and config rollback also fails, bounded for the wire protocol."
  @spec format_rollback_error(String.t(), snapshot(), term(), String.t(), term()) :: String.t()
  def format_rollback_error(
        config_path,
        snapshot,
        rollback_reason,
        gui_settings_path,
        clear_reason
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)
    config_display = bounded_display_path(config_path)
    clear_msg = error_detail(clear_reason)
    rollback_msg = error_detail(rollback_reason)

    recovery =
      rollback_recovery_message(snapshot, rollback_reason, config_display, gui_display)

    cap_wire_error(
      "Could not write #{gui_display}: #{clear_msg}, and rollback of #{config_display} failed (#{rollback_msg}). #{recovery}"
    )
  end

  @spec rollback_recovery_message(snapshot(), term(), String.t(), String.t()) :: String.t()
  defp rollback_recovery_message(snapshot, rollback_reason, config_display, gui_display)
       when rollback_reason in [:rollback_conflict, :write_target_changed] do
    case snapshot do
      :missing ->
        "Recovery: #{config_display} contains newer changes that were preserved; review and keep or merge those changes manually. #{gui_display} was not updated."

      {:missing_target, target_path} ->
        "Recovery: #{bounded_display_path(target_path)} (linked from #{config_display}) contains newer changes that were preserved; review and keep or merge those changes manually. #{gui_display} was not updated."

      {:existing, %{symlink?: true, target_path: target_path}} ->
        "Recovery: #{bounded_display_path(target_path)} (linked from #{config_display}) contains newer changes that were preserved; review and keep those changes (only adjust the # BEGIN minga onboarding block if needed). #{gui_display} still holds your previous settings."

      {:existing, _info} ->
        "Recovery: #{config_display} contains newer changes that were preserved; review and keep those changes (only adjust the # BEGIN minga onboarding block if needed). #{gui_display} still holds your previous settings."
    end
  end

  defp rollback_recovery_message(snapshot, _rollback_reason, config_display, gui_display) do
    case snapshot do
      :missing ->
        "Recovery: remove #{config_display} or edit it manually; #{gui_display} was not updated."

      {:missing_target, target_path} ->
        "Recovery: remove #{bounded_display_path(target_path)} (linked from #{config_display}) or edit it manually; #{gui_display} was not updated."

      {:existing, %{symlink?: true, target_path: target_path}} ->
        "Recovery: review or revert the # BEGIN minga onboarding block in #{bounded_display_path(target_path)} (linked from #{config_display}); #{gui_display} still holds your previous settings."

      {:existing, _info} ->
        "Recovery: review or revert the # BEGIN minga onboarding block in #{config_display}; #{gui_display} still holds your previous settings."
    end
  end

  @doc "Returns an actionable message when clearing GUI settings fails and config rollback status could not be confirmed, bounded for the wire protocol."
  @spec format_unconfirmed_rollback_error(String.t(), snapshot(), String.t(), term()) ::
          String.t()
  def format_unconfirmed_rollback_error(
        config_path,
        snapshot,
        gui_settings_path,
        clear_reason
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)
    config_display = bounded_display_path(config_path)
    clear_msg = error_detail(clear_reason)

    target_note =
      case snapshot do
        {:existing, %{symlink?: true, target_path: target_path}} ->
          "#{bounded_display_path(target_path)} (linked from #{config_display})"

        {:missing_target, target_path} ->
          "#{bounded_display_path(target_path)} (linked from #{config_display})"

        _other ->
          config_display
      end

    cap_wire_error(
      "Could not write #{gui_display}: #{clear_msg}, and rollback status of #{config_display} could not be confirmed. Recovery: verify #{target_note} before restarting; #{gui_display} still holds your previous settings."
    )
  end

  @doc "Returns an actionable message when config.exs outcome is unconfirmed or a concurrent edit collided during the config write."
  @spec format_ambiguous_config_error(String.t(), String.t(), term()) :: String.t()
  def format_ambiguous_config_error(config_path, gui_settings_path, reason)
      when is_binary(config_path) and is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    gui_display = bounded_display_path(gui_settings_path)
    detail = error_detail(reason)

    cap_wire_error(
      "Could not confirm #{config_display} (#{detail}); #{gui_display} was not updated. Recovery: review #{config_display} and preserve any newer changes before re-running :setup."
    )
  end

  @doc "Returns an actionable message when the GUI settings writer exited with an unverified overlay state while config was updated."
  @spec format_ambiguous_settings_error(String.t(), String.t(), term()) :: String.t()
  def format_ambiguous_settings_error(config_path, gui_settings_path, reason)
      when is_binary(config_path) and is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)
    config_display = bounded_display_path(config_path)
    detail = error_detail(reason)

    cap_wire_error(
      "Wrote #{config_display}, but could not confirm #{gui_display} (#{detail}). Recovery: check #{gui_display} and remove any duplicate onboarding keys before restarting."
    )
  end

  @spec bounded_display_path(String.t(), pos_integer()) :: String.t()
  defp bounded_display_path(path, max_bytes \\ @max_display_path_bytes) do
    display = path |> display_path() |> sanitize_utf8()

    if byte_size(display) <= max_bytes do
      display
    else
      limit = max(max_bytes - 3, 1)
      window_bytes = min(byte_size(display), limit + 4)
      start = byte_size(display) - window_bytes
      tail_slice = binary_part(display, start, window_bytes) |> drop_utf8_continuation_bytes()
      "..." <> drop_leading_graphemes_to_fit(tail_slice, limit)
    end
  end

  @spec drop_utf8_continuation_bytes(binary()) :: String.t()
  defp drop_utf8_continuation_bytes(<<0b10::2, _::6, rest::binary>>),
    do: drop_utf8_continuation_bytes(rest)

  defp drop_utf8_continuation_bytes(text), do: text

  @spec drop_leading_graphemes_to_fit(String.t(), pos_integer()) :: String.t()
  defp drop_leading_graphemes_to_fit(text, max_bytes) do
    if byte_size(text) <= max_bytes do
      text
    else
      case String.next_grapheme(text) do
        {_grapheme, rest} -> drop_leading_graphemes_to_fit(rest, max_bytes)
        nil -> ""
      end
    end
  end

  @spec sanitize_utf8(binary()) :: String.t()
  defp sanitize_utf8(text) when is_binary(text) do
    if String.valid?(text), do: text, else: ascii_fallback(text)
  end

  @spec ascii_fallback(binary()) :: String.t()
  defp ascii_fallback(text) do
    text
    |> String.chunk(:valid)
    |> Enum.map_join("", fn chunk -> if String.valid?(chunk), do: chunk, else: "?" end)
  end

  @spec cap_wire_error(String.t()) :: String.t()
  defp cap_wire_error(message) do
    Encoding.utf8_prefix_bytes(message, @max_save_error_bytes)
  end

  @spec error_detail(term()) :: String.t()
  defp error_detail(:eacces), do: "permission denied"
  defp error_detail(:eperm), do: "operation not permitted"
  defp error_detail(:enospc), do: "no space left on device"
  defp error_detail(:erofs), do: "read-only filesystem"
  defp error_detail(:eisdir), do: "path is a directory"
  defp error_detail(:enotdir), do: "parent path is not a directory"
  defp error_detail(:eloop), do: "too many levels of symbolic links"
  defp error_detail(:not_regular_file), do: "target is not a regular file"
  defp error_detail(:hard_link_unsupported), do: "target has multiple hard links"
  defp error_detail(:write_target_changed), do: "target changed during write"

  defp error_detail(:unsupported_overlay),
    do: "settings overlay contains hand-written or unsupported directives"

  defp error_detail(:rollback_conflict),
    do: "config file was modified externally while saving; newer changes were preserved"

  defp error_detail(:shared_config_target),
    do: "config.exs and gui_settings.exs resolve to the same target file"

  defp error_detail(:unsupported_acl), do: "target has unsupported access control lists"

  defp error_detail(:unsafe_staging),
    do: "target directory permissions do not allow safe atomic staging"

  defp error_detail(:write_outcome_unconfirmed), do: "write outcome could not be confirmed"
  defp error_detail({:atomic_save_unavailable, _reason}), do: "atomic save helper is unavailable"
  defp error_detail(:noproc), do: "settings writer process is not running"
  defp error_detail({:writer_exited, :noproc}), do: "settings writer process is not running"

  defp error_detail({:writer_exited, reason}) do
    "settings writer exited (#{error_detail(reason)})"
  end

  defp error_detail({:path_mismatch, actual_path}) when is_binary(actual_path) do
    Encoding.utf8_prefix_bytes(
      "settings writer path (#{display_path(actual_path)}) does not match wizard settings path",
      @max_detail_bytes
    )
  end

  defp error_detail(reason) when is_atom(reason),
    do: reason |> :file.format_error() |> List.to_string()

  defp error_detail(reason) do
    reason
    |> inspect(limit: 20, printable_limit: 256)
    |> Encoding.utf8_prefix_bytes(@max_detail_bytes)
  end

  @spec managed_block(options_map()) :: String.t()
  defp managed_block(options) do
    lines =
      @managed_keys
      |> Enum.filter(&Map.has_key?(options, &1))
      |> Enum.map(fn key ->
        "set :#{key}, #{Writer.format_value(Map.fetch!(options, key))}"
      end)

    Enum.join([@begin_marker | lines] ++ [@end_marker], "\n")
  end

  @spec replace_bounded_block(String.t(), String.t()) :: {:ok, String.t()} | :not_found
  defp replace_bounded_block(existing, block) do
    regex = ~r/^# BEGIN minga onboarding(?: \([^\n]*\))?\r?\n.*?^# END minga onboarding/ms

    if Regex.match?(regex, existing) do
      {:ok, Regex.replace(regex, existing, fn _ -> block end, global: false)}
    else
      :not_found
    end
  end

  @spec append_block(String.t(), String.t()) :: String.t()
  defp append_block("", block), do: block <> "\n"

  defp append_block(existing, block) do
    trimmed = String.trim_trailing(existing, "\n")
    trimmed <> "\n\n" <> block <> "\n"
  end

  @spec atomic_write(String.t(), binary()) :: :ok | {:error, term()}
  defp atomic_write(path, bytes) do
    with {:ok, target_info} <- Writer.inspect_target(path) do
      Writer.write_target_preserving(target_info, bytes)
    end
  end

  @spec preview_entries(options_map(), :keys | :appearance) :: [
          {:keys | :appearance, [Token.t()]}
        ]
  defp preview_entries(options, active_step) do
    @managed_keys
    |> Enum.filter(&Map.has_key?(options, &1))
    |> Enum.map(fn key ->
      step = if key == :editing_model, do: :keys, else: :appearance
      {step, directive_tokens(key, Map.fetch!(options, key), step == active_step)}
    end)
  end

  @spec directive_tokens(managed_key(), term(), boolean()) :: [Token.t()]
  defp directive_tokens(key, value, _active?) do
    [
      %Token{text: "set", tone: :syntax_keyword},
      %Token{text: " :#{key}", tone: :syntax_constant},
      %Token{text: ", ", tone: :syntax_punctuation},
      %Token{text: format_value_str(value), tone: value_tone(value)}
    ]
  end

  @spec value_tone(term()) :: Token.tone()
  defp value_tone(value) when is_binary(value), do: :syntax_string
  defp value_tone(value) when is_integer(value) or is_float(value), do: :syntax_number
  defp value_tone(_value), do: :syntax_constant

  @spec format_value_str(term()) :: String.t()
  defp format_value_str(value), do: Writer.format_value(value)

  @doc "Validates a managed option value using `Minga.Config.Options.validate_option/2`."
  @spec valid_option?(managed_key(), term()) :: boolean()
  def valid_option?(key, value) when key in @managed_keys do
    Options.validate_option(key, value) == :ok
  end
end
