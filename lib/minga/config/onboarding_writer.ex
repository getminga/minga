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
  @begin_marker_regex ~r/^# BEGIN minga onboarding(?: \([^\n]*\))?$/
  @end_marker "# END minga onboarding"
  @end_marker_regex ~r/^# END minga onboarding(?:(?![A-Za-z0-9_]).*)?$/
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
          mode: non_neg_integer(),
          stamp: WriteTarget.stamp(),
          content_hash: binary(),
          staged_identity: FileIdentity.t() | nil
        }
  @type intended_revision :: %{
          requested_path: String.t(),
          target_path: String.t(),
          symlink?: boolean(),
          bytes: binary(),
          content_hash: binary(),
          staged_identity: FileIdentity.t() | nil
        }
  @type pair_config_comp ::
          :not_written
          | {:restored, String.t()}
          | {:not_restored, String.t(), snapshot(), term()}
          | {:ambiguous, String.t(), snapshot(), term()}
  @type pair_gui_comp ::
          :not_written
          | :unconfirmed_commit
          | {:committed_unverified, String.t()}
          | {:restored, String.t()}
          | {:restored_edits_lost, String.t(), term(), [Writer.option_name()]}
          | {:not_restored, String.t(), term()}
          | {:ambiguous, String.t(), term()}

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
    case merge_existing_source(existing, options) do
      {:ok, updated} -> updated
      {:error, _reason} -> append_block(existing, managed_block(options))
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
    receipt = Keyword.get(opts, :expected_receipt)
    before_commit = Keyword.get(opts, :before_commit)

    with {:ok, target_info} <- Writer.inspect_target(path),
         :ok <- Writer.ensure_writable_parent(target_info),
         :ok <- verify_restore_missing(target_info, receipt),
         :ok <- run_before_remove(before_commit) do
      remove_verified_created(path, target_info.target_path, false, receipt)
    end
  end

  def restore(path, {:missing_target, expected_target_path}, opts)
      when is_binary(path) and is_binary(expected_target_path) and is_list(opts) do
    receipt = Keyword.get(opts, :expected_receipt)
    before_commit = Keyword.get(opts, :before_commit)

    with {:ok, target_info} <- Writer.inspect_target(path),
         :ok <- Writer.ensure_writable_parent(target_info),
         :ok <- verify_restore_missing_target(target_info, expected_target_path, receipt),
         :ok <- run_before_remove(before_commit) do
      remove_verified_created(path, expected_target_path, true, receipt)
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

  @doc "Derives the direct-target `{target_path, target_snapshot, target_receipt}` tuple for rolling back the original target even if the requested symlink was retargeted."
  @spec original_target_rollback_spec(snapshot(), write_receipt() | nil) ::
          {String.t(), snapshot(), write_receipt() | nil}
  def original_target_rollback_spec(
        {:existing, %{target_path: target_path} = entry},
        %{target_path: target_path} = receipt
      ) do
    {target_path, {:existing, %{entry | symlink?: false}},
     %{receipt | requested_path: target_path, symlink?: false}}
  end

  def original_target_rollback_spec(
        {:missing_target, target_path},
        %{target_path: target_path} = receipt
      ) do
    {target_path, :missing, %{receipt | requested_path: target_path, symlink?: false}}
  end

  def original_target_rollback_spec(snapshot, %{target_path: target_path} = receipt) do
    {target_path, snapshot, %{receipt | requested_path: target_path, symlink?: false}}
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
  defp classify_present_when_expected_missing(
         %{stat: %File.Stat{mode: current_mode} = stat} = current,
         receipt,
         outcome_kind
       )
       when outcome_kind in [:noproc, :helper_terminated] and band(current_mode, 0o7777) == 0o600 do
    expected_target = current.target_path
    expected_symlink? = current.symlink?

    with %{target_path: ^expected_target, symlink?: ^expected_symlink?} <- receipt,
         current_stamp = WriteTarget.regular_stamp(stat),
         {:ok, current_bytes} <- File.read(expected_target),
         {:ok, ^current_stamp} <- WriteTarget.file_stamp(expected_target) do
      if matches_receipt_revision?(current_stamp, current_bytes, 0o600, receipt),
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
    current_mode = band(stat.mode, 0o7777)

    with {:ok, current_bytes} <- File.read(target_path),
         {:ok, ^current_stamp} <- WriteTarget.file_stamp(target_path) do
      decide_restored_file(
        current_stamp,
        current_bytes,
        current_mode,
        original_bytes,
        receipt,
        outcome_kind
      )
    else
      _changed_or_error -> :ambiguous
    end
  end

  @spec decide_restored_file(
          WriteTarget.stamp(),
          binary(),
          non_neg_integer(),
          binary(),
          write_receipt() | nil,
          :committed | Writer.unconfirmed_outcome()
        ) :: :restored | :not_restored | :ambiguous
  defp decide_restored_file(
         current_stamp,
         current_bytes,
         current_mode,
         original_bytes,
         receipt,
         outcome_kind
       ) do
    stamp_advanced? =
      case receipt do
        %{stamp: receipt_stamp} when is_tuple(receipt_stamp) -> current_stamp != receipt_stamp
        _other -> true
      end

    cond do
      current_bytes == original_bytes and
          (stamp_advanced? or outcome_kind in [:committed, :noproc, :helper_terminated]) ->
        :restored

      matches_receipt_revision?(current_stamp, current_bytes, current_mode, receipt) and
          outcome_kind in [:noproc, :helper_terminated] ->
        :not_restored

      true ->
        :ambiguous
    end
  end

  @spec matches_receipt_revision?(
          WriteTarget.stamp(),
          binary(),
          non_neg_integer(),
          write_receipt() | nil
        ) ::
          boolean()
  defp matches_receipt_revision?(
         current_stamp,
         current_bytes,
         current_mode,
         %{mode: receipt_mode, stamp: receipt_stamp, content_hash: receipt_hash}
       )
       when is_integer(receipt_mode) and is_tuple(receipt_stamp) and is_binary(receipt_hash) do
    current_mode == receipt_mode and
      current_stamp == receipt_stamp and
      :crypto.hash(:sha256, current_bytes) == receipt_hash
  end

  defp matches_receipt_revision?(_current_stamp, _current_bytes, _current_mode, _receipt),
    do: false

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
         %{mode: mode, stamp: stamp, content_hash: content_hash},
         restore_opts
       ) do
    {restore_fn, passthrough_opts} = pop_restore_fn(restore_opts)

    write_opts =
      Keyword.merge(passthrough_opts,
        expected_mode: mode,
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

  @doc "Verifies that `config_path` still matches a previously committed `write_receipt`."
  @spec verify_written_receipt(String.t(), write_receipt() | nil) ::
          :ok | {:error, term()}
  def verify_written_receipt(_config_path, nil), do: :ok

  def verify_written_receipt(
        config_path,
        %{
          target_path: expected_target,
          symlink?: expected_symlink?,
          mode: expected_mode,
          stamp: expected_stamp,
          content_hash: expected_hash
        } = receipt
      )
      when is_binary(config_path) do
    expected_identity = Map.get(receipt, :staged_identity)

    with {:ok,
          %{
            exists?: true,
            target_path: ^expected_target,
            symlink?: ^expected_symlink?,
            stat: %File.Stat{mode: current_mode} = stat
          }} <- Writer.inspect_target(config_path),
         {:ok, ^expected_stamp} <- WriteTarget.file_stamp(expected_target),
         {:ok, bytes} <- File.read(expected_target) do
      identity_ok? =
        is_nil(expected_identity) or FileIdentity.from_stat(stat) == expected_identity

      if identity_ok? and
           band(current_mode, 0o7777) == expected_mode and
           :crypto.hash(:sha256, bytes) == expected_hash do
        :ok
      else
        {:error, :write_target_changed}
      end
    else
      {:ok, _mismatched} -> {:error, :write_target_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec verify_receipt_revision(String.t(), write_receipt()) ::
          :ok | {:error, :rollback_conflict}
  defp verify_receipt_revision(
         target_path,
         %{mode: expected_mode, stamp: expected_stamp, content_hash: expected_hash} = receipt
       ) do
    expected_identity = Map.get(receipt, :staged_identity)

    with {:ok, %File.Stat{type: :regular, mode: current_mode} = stat} <-
           File.lstat(target_path, time: :posix),
         {:ok, ^expected_stamp} <- WriteTarget.file_stamp(target_path),
         {:ok, bytes} <- File.read(target_path) do
      identity_ok? =
        is_nil(expected_identity) or FileIdentity.from_stat(stat) == expected_identity

      if identity_ok? and
           band(current_mode, 0o7777) == expected_mode and
           :crypto.hash(:sha256, bytes) == expected_hash do
        :ok
      else
        {:error, :rollback_conflict}
      end
    else
      _changed -> {:error, :rollback_conflict}
    end
  end

  @spec run_before_remove((-> term()) | nil) :: :ok | {:error, term()}
  defp run_before_remove(fun) when is_function(fun, 0) do
    case fun.() do
      {:error, _reason} = error -> error
      _other -> :ok
    end
  end

  defp run_before_remove(_other), do: :ok

  @spec remove_verified_created(String.t(), String.t(), boolean(), write_receipt() | nil) ::
          :ok | {:error, term()}
  defp remove_verified_created(path, expected_target_path, expected_symlink?, nil) do
    case Writer.inspect_target(path) do
      {:ok, %{exists?: false, target_path: ^expected_target_path, symlink?: ^expected_symlink?}} ->
        :ok

      {:ok, %{exists?: true, target_path: ^expected_target_path, symlink?: ^expected_symlink?}} ->
        remove_created(expected_target_path)

      {:ok, _changed} ->
        {:error, :write_target_changed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp remove_verified_created(path, expected_target_path, expected_symlink?, receipt) do
    with {:ok, %{exists?: true, target_path: ^expected_target_path, symlink?: ^expected_symlink?}} <-
           Writer.inspect_target(path),
         :ok <- verify_receipt_revision(expected_target_path, receipt) do
      remove_created_checked(expected_target_path)
    else
      {:ok, _changed} -> {:error, :rollback_conflict}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec remove_created_checked(String.t()) :: :ok | {:error, term()}
  defp remove_created_checked(path) do
    case File.rm(path) do
      result when result in [:ok, {:error, :enoent}] ->
        case File.lstat(path) do
          {:error, :enoent} -> :ok
          {:ok, _stat} -> {:error, :rollback_conflict}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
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

  @doc "Reconciles `intended.target_path` directly against `snapshot` using `intended.staged_identity` when the active link moved."
  @spec verify_committed_config_target(snapshot(), intended_revision()) ::
          {:ok, write_receipt()} | :error
  def verify_committed_config_target(
        snapshot,
        %{target_path: target_path, staged_identity: {_, _, _, _}} = intended
      )
      when is_binary(target_path) do
    direct_snapshot = original_target_snapshot(snapshot, target_path)
    direct_intended = %{intended | requested_path: target_path, symlink?: false}

    case verify_written_config(target_path, direct_snapshot, direct_intended, :committed) do
      {:committed, receipt} -> {:ok, receipt}
      _other -> :error
    end
  end

  def verify_committed_config_target(_snapshot, _intended), do: :error

  @spec original_target_snapshot(snapshot(), String.t()) :: snapshot()
  defp original_target_snapshot({:existing, %{target_path: target_path} = entry}, target_path) do
    {:existing, %{entry | symlink?: false}}
  end

  defp original_target_snapshot({:missing_target, target_path}, target_path), do: :missing
  defp original_target_snapshot(snapshot, _target_path), do: snapshot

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
    {staged_ok?, receipt_identity} =
      config_staged_identity_matches?(
        current.stat,
        Map.get(intended, :staged_identity),
        outcome_kind
      )

    cond do
      staged_ok? and
          committed_intended_config?(current_stamp, current_bytes, snapshot, intended_bytes) ->
        {:committed,
         %{
           requested_path: intended.requested_path,
           target_path: current.target_path,
           symlink?: current.symlink?,
           mode: band(current.stat.mode, 0o7777),
           stamp: current_stamp,
           content_hash: intended.content_hash,
           staged_identity: receipt_identity
         }}

      snapshot_unchanged?(current_stamp, current_bytes, snapshot) and
          outcome_kind in [:noproc, :helper_terminated] ->
        :not_committed

      true ->
        :ambiguous
    end
  end

  @spec config_staged_identity_matches?(
          File.Stat.t(),
          FileIdentity.t() | nil,
          :committed | Writer.unconfirmed_outcome()
        ) :: {boolean(), FileIdentity.t() | nil}
  defp config_staged_identity_matches?(stat, {_, _, _, _} = expected_identity, _outcome_kind) do
    {FileIdentity.from_stat(stat) == expected_identity, expected_identity}
  end

  defp config_staged_identity_matches?(_stat, nil, :committed), do: {true, nil}
  defp config_staged_identity_matches?(_stat, nil, _outcome_kind), do: {false, nil}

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
  defp snapshot_revision_matches?(
         target_path,
         stat,
         %{stat: %File.Stat{mode: expected_mode}, stamp: stamp, content_hash: hash}
       ) do
    band(stat.mode, 0o7777) == band(expected_mode, 0o7777) and
      WriteTarget.regular_stamp(stat) == stamp and
      case File.read(target_path) do
        {:ok, bytes} -> :crypto.hash(:sha256, bytes) == hash
        {:error, _reason} -> false
      end
  end

  defp snapshot_revision_matches?(_target_path, stat, %{stat: %File.Stat{mode: expected_mode}}) do
    band(stat.mode, 0o7777) == band(expected_mode, 0o7777)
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
         {:existing,
          %{bytes: existing, stat: %File.Stat{mode: mode}, stamp: stamp, content_hash: hash}},
         opts
       ) do
    write_opts =
      Keyword.merge(
        Keyword.take(opts, [:before_commit, :commit_observer]),
        expected_mode: band(mode, 0o7777),
        expected_stamp: stamp,
        expected_content_hash: hash
      )

    with {:ok, merged} <- merge_existing_source(existing, options) do
      commit_and_build_receipt(
        target_info,
        merged,
        write_opts,
        Keyword.take(opts, [:write_fn, :stamp_fn])
      )
    end
  end

  defp write_to_target(
         %{exists?: true, target_path: target_path, stat: %File.Stat{mode: mode} = stat} =
           target_info,
         :managed,
         options,
         _expected_snapshot,
         opts
       ) do
    stamp = WriteTarget.regular_stamp(stat)

    with {:ok, existing} <- File.read(target_path),
         {:ok, merged} <- merge_existing_source(existing, options) do
      write_opts =
        Keyword.merge(
          Keyword.take(opts, [:before_commit, :commit_observer]),
          expected_mode: band(mode, 0o7777),
          expected_stamp: stamp,
          expected_content_hash: :crypto.hash(:sha256, existing)
        )

      commit_and_build_receipt(
        target_info,
        merged,
        write_opts,
        Keyword.take(opts, [:write_fn, :stamp_fn])
      )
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
    staged_ref = make_ref()
    intended_hash = :crypto.hash(:sha256, bytes)

    intended = %{
      requested_path: requested_path,
      target_path: target_path,
      symlink?: symlink?,
      bytes: bytes,
      content_hash: intended_hash,
      staged_identity: nil
    }

    write_fn = Keyword.get(hooks, :write_fn, &Writer.write_target_preserving/4)
    stamp_fn = Keyword.get(hooks, :stamp_fn, &WriteTarget.file_stamp/1)

    receipt_mode =
      case target_info do
        %{exists?: true, stat: %File.Stat{mode: mode}} -> band(mode, 0o7777)
        %{exists?: false} -> 0o600
      end

    result =
      write_fn.(
        target_info,
        bytes,
        nil,
        Keyword.put(write_opts, :staged_identity_ref, staged_ref)
      )

    staged_identity = take_writer_staged_identity(staged_ref)
    intended = %{intended | staged_identity: staged_identity}

    case result do
      :ok ->
        build_committed_config_receipt(
          target_path,
          stamp_fn,
          receipt_mode,
          intended
        )

      {:error, :write_outcome_unconfirmed} ->
        {:error, {:write_outcome_unconfirmed, intended}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec build_committed_config_receipt(
          String.t(),
          (String.t() -> {:ok, WriteTarget.stamp()} | {:error, term()}),
          non_neg_integer(),
          intended_revision()
        ) ::
          {:ok, write_receipt()}
          | {:error, {:post_commit_stamp_error, term(), intended_revision()}}
  defp build_committed_config_receipt(target_path, stamp_fn, receipt_mode, intended) do
    case stamp_fn.(target_path) do
      {:ok, stamp} ->
        verify_post_commit_config_target(target_path, stamp, receipt_mode, intended)

      {:error, reason} ->
        {:error, {:post_commit_stamp_error, reason, intended}}
    end
  end

  @spec verify_post_commit_config_target(
          String.t(),
          WriteTarget.stamp(),
          non_neg_integer(),
          intended_revision()
        ) ::
          {:ok, write_receipt()}
          | {:error, {:post_commit_stamp_error, term(), intended_revision()}}
  defp verify_post_commit_config_target(
         target_path,
         stamp,
         receipt_mode,
         %{staged_identity: {_, _, _, _} = staged_identity, content_hash: expected_hash} =
           intended
       ) do
    with {:ok, %File.Stat{type: :regular, mode: mode} = stat} <-
           File.lstat(target_path, time: :posix),
         {:ok, bytes} <- File.read(target_path) do
      if FileIdentity.from_stat(stat) == staged_identity and
           band(mode, 0o7777) == receipt_mode and
           WriteTarget.regular_stamp(stat) == stamp and
           :crypto.hash(:sha256, bytes) == expected_hash do
        {:ok,
         %{
           requested_path: intended.requested_path,
           target_path: target_path,
           symlink?: intended.symlink?,
           mode: receipt_mode,
           stamp: stamp,
           content_hash: expected_hash,
           staged_identity: staged_identity
         }}
      else
        {:error, {:post_commit_stamp_error, :write_target_changed, intended}}
      end
    else
      _mismatch ->
        {:error, {:post_commit_stamp_error, :write_target_changed, intended}}
    end
  end

  defp verify_post_commit_config_target(target_path, stamp, receipt_mode, intended) do
    {:ok,
     %{
       requested_path: intended.requested_path,
       target_path: target_path,
       symlink?: intended.symlink?,
       mode: receipt_mode,
       stamp: stamp,
       content_hash: intended.content_hash,
       staged_identity: nil
     }}
  end

  @spec take_writer_staged_identity(reference()) :: FileIdentity.t() | nil
  defp take_writer_staged_identity(staged_ref) do
    receive do
      {:writer_staged_identity, ^staged_ref, {_, _, _, _} = identity} -> identity
    after
      0 -> nil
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

  @doc "Returns an actionable message when a GUI clear is proven not committed and the original config was restored."
  @spec format_clear_not_committed_error(String.t(), String.t(), String.t(), boolean()) ::
          String.t()
  def format_clear_not_committed_error(
        config_path,
        original_config_target,
        gui_settings_path,
        config_retargeted?
      )
      when is_binary(config_path) and is_binary(original_config_target) and
             is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)

    config_note =
      if config_retargeted? do
        "original target #{bounded_display_path(original_config_target)} while keeping #{bounded_display_path(config_path)} and #{gui_display} untouched"
      else
        "#{bounded_display_path(original_config_target)} while keeping #{gui_display} untouched"
      end

    cap_wire_error("#{gui_display} clear did not commit; restored #{config_note}.")
  end

  @doc "Returns an actionable message when a retargeted GUI clear is proven not committed and the original config was restored."
  @spec format_retargeted_clear_not_committed_error(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          boolean()
        ) :: String.t()
  def format_retargeted_clear_not_committed_error(
        config_path,
        original_config_target,
        gui_settings_path,
        original_gui_target,
        config_retargeted?
      )
      when is_binary(config_path) and is_binary(original_config_target) and
             is_binary(gui_settings_path) and is_binary(original_gui_target) do
    gui_display = bounded_display_path(gui_settings_path)
    gui_target_display = bounded_display_path(original_gui_target)

    config_note =
      if config_retargeted? do
        "original target #{bounded_display_path(original_config_target)} while keeping #{bounded_display_path(config_path)} and #{gui_display} untouched"
      else
        "#{bounded_display_path(original_config_target)} while keeping #{gui_display} untouched"
      end

    cap_wire_error(
      "#{gui_display} clear did not commit to #{gui_target_display} (target link changed); restored #{config_note}."
    )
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

  @doc "Returns an actionable message when rollback stopped without confirming the file contents, preserving newer files."
  @spec format_ambiguous_rollback_error(String.t(), snapshot(), term(), String.t(), term()) ::
          String.t()
  def format_ambiguous_rollback_error(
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

    target_note =
      case snapshot do
        {:existing, %{symlink?: true, target_path: target_path}} ->
          "#{bounded_display_path(target_path)} (linked from #{config_display})"

        {:missing_target, target_path} ->
          "#{bounded_display_path(target_path)} (linked from #{config_display})"

        _other ->
          config_display
      end

    gui_note =
      case snapshot do
        :missing -> "#{gui_display} was not updated."
        {:missing_target, _target_path} -> "#{gui_display} was not updated."
        _existing -> "#{gui_display} still holds your previous settings."
      end

    cap_wire_error(
      "Could not write #{gui_display}: #{clear_msg}, and rollback of #{config_display} stopped (#{rollback_msg}) without verifying its contents. Recovery: inspect #{target_note} and preserve any newer contents manually; #{gui_note}"
    )
  end

  @doc "Returns an actionable message when config.exs changed before GUI clear and the original config target was cleanly reverted."
  @spec format_retargeted_config_restored_error(String.t(), String.t(), String.t(), term()) ::
          String.t()
  def format_retargeted_config_restored_error(
        config_path,
        original_target_path,
        gui_settings_path,
        reason
      )
      when is_binary(config_path) and is_binary(original_target_path) and
             is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    target_display = bounded_display_path(original_target_path)
    gui_display = bounded_display_path(gui_settings_path)
    detail = error_detail(reason)

    cap_wire_error(
      "#{config_display} changed before setup finished (#{detail}); restored original target #{target_display} while keeping #{config_display} and #{gui_display} untouched. Recovery: review #{config_display} before re-running :setup."
    )
  end

  @doc "Returns an actionable message when clearing GUI settings failed and an owned config target was reverted after its symlink changed."
  @spec format_retargeted_config_restored_after_clear_error(
          String.t(),
          String.t(),
          String.t(),
          term()
        ) :: String.t()
  def format_retargeted_config_restored_after_clear_error(
        config_path,
        original_target_path,
        gui_settings_path,
        clear_reason
      )
      when is_binary(config_path) and is_binary(original_target_path) and
             is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    target_display = bounded_display_path(original_target_path)
    gui_display = bounded_display_path(gui_settings_path)
    clear_msg = error_detail(clear_reason)

    cap_wire_error(
      "Could not write #{gui_display}: #{clear_msg}; restored original target #{target_display} while keeping #{config_display} untouched. Recovery: review #{config_display} before re-running :setup."
    )
  end

  @doc "Returns an actionable message when config.exs changed before GUI clear and reverting the original target failed or could not be confirmed."
  @spec format_retargeted_config_unrestored_error(
          String.t(),
          String.t(),
          snapshot(),
          term(),
          String.t(),
          term(),
          :not_restored | :ambiguous
        ) :: String.t()
  def format_retargeted_config_unrestored_error(
        config_path,
        original_target_path,
        target_snapshot,
        rollback_reason,
        gui_settings_path,
        pair_reason,
        status_kind
      )
      when is_binary(config_path) and is_binary(original_target_path) and
             is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    target_display = bounded_display_path(original_target_path)
    gui_display = bounded_display_path(gui_settings_path)
    pair_detail = error_detail(pair_reason)
    rollback_detail = error_detail(rollback_reason)

    recovery =
      retargeted_recovery_message(
        target_display,
        target_snapshot,
        rollback_reason,
        gui_display,
        status_kind
      )

    cap_wire_error(
      "#{config_display} changed before setup finished (#{pair_detail}), and reverting original target #{target_display} failed (#{rollback_detail}); #{gui_display} was not updated. #{recovery}"
    )
  end

  @spec retargeted_recovery_message(
          String.t(),
          snapshot(),
          term(),
          String.t(),
          :not_restored | :ambiguous
        ) :: String.t()
  defp retargeted_recovery_message(
         target_display,
         _target_snapshot,
         rollback_reason,
         gui_display,
         _status_kind
       )
       when rollback_reason in [:rollback_conflict, :write_target_changed] do
    "Recovery: original target #{target_display} contains newer changes that were preserved; review and keep or merge those changes manually. #{gui_display} still holds your previous settings."
  end

  defp retargeted_recovery_message(
         target_display,
         :missing,
         _rollback_reason,
         gui_display,
         :not_restored
       ) do
    "Recovery: remove original target #{target_display} or edit it manually; #{gui_display} still holds your previous settings."
  end

  defp retargeted_recovery_message(
         target_display,
         _target_snapshot,
         _rollback_reason,
         gui_display,
         :not_restored
       ) do
    "Recovery: review or revert the # BEGIN minga onboarding block in original target #{target_display}; #{gui_display} still holds your previous settings."
  end

  defp retargeted_recovery_message(
         target_display,
         _target_snapshot,
         _rollback_reason,
         gui_display,
         :ambiguous
       ) do
    "Recovery: inspect original target #{target_display} and preserve any newer contents manually; #{gui_display} still holds your previous settings."
  end

  @doc "Returns an actionable message describing how a diverged config/settings pair was compensated."
  @spec format_pair_compensation_error(
          String.t(),
          String.t(),
          {:ok | {:error, term()}, :ok | {:error, term()}},
          pair_config_comp(),
          pair_gui_comp()
        ) :: String.t()
  def format_pair_compensation_error(
        config_path,
        gui_settings_path,
        statuses,
        config_comp,
        gui_comp
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    gui_display = bounded_display_path(gui_settings_path)

    header = pair_divergence_header(config_display, gui_display, statuses)
    actions = pair_compensation_actions(gui_display, config_comp, gui_comp)

    recovery =
      pair_compensation_recovery(config_display, gui_display, statuses, config_comp, gui_comp)

    [header, actions, recovery]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
    |> cap_wire_error()
  end

  @spec pair_divergence_header(
          String.t(),
          String.t(),
          {:ok | {:error, term()}, :ok | {:error, term()}}
        ) :: String.t()
  defp pair_divergence_header(config_display, _gui_display, {{:error, reason}, :ok}) do
    "#{config_display} changed before setup finished (#{error_detail(reason)})."
  end

  defp pair_divergence_header(_config_display, gui_display, {:ok, {:error, reason}}) do
    "#{gui_display} changed before setup finished (#{error_detail(reason)})."
  end

  defp pair_divergence_header(config_display, gui_display, {{:error, reason}, {:error, reason}}) do
    "#{config_display} and #{gui_display} changed before setup finished (#{error_detail(reason)})."
  end

  defp pair_divergence_header(
         config_display,
         gui_display,
         {{:error, config_reason}, {:error, gui_reason}}
       ) do
    "#{config_display} (#{error_detail(config_reason)}) and #{gui_display} (#{error_detail(gui_reason)}) changed before setup finished."
  end

  @spec pair_compensation_actions(String.t(), pair_config_comp(), pair_gui_comp()) :: String.t()
  defp pair_compensation_actions(gui_display, config_comp, gui_comp) do
    restored =
      [comp_restored_path(config_comp), comp_restored_path(gui_comp)]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&bounded_display_path/1)

    restored_sentence =
      case restored do
        [] -> nil
        paths -> "Setup restored #{Enum.join(paths, " and ")}."
      end

    failures =
      [
        describe_unrestored_comp(config_comp, gui_display),
        describe_unrestored_comp(gui_comp, gui_display)
      ]
      |> Enum.reject(&is_nil/1)

    [restored_sentence | failures]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  @spec comp_restored_path(pair_config_comp() | pair_gui_comp()) :: String.t() | nil
  defp comp_restored_path({:restored, target_path}), do: target_path
  defp comp_restored_path({:restored_edits_lost, target_path, _reason, _keys}), do: target_path
  defp comp_restored_path(_other), do: nil

  @spec describe_unrestored_comp(pair_config_comp() | pair_gui_comp(), String.t()) ::
          String.t() | nil
  defp describe_unrestored_comp({:not_restored, target, _snap, reason}, gui_display) do
    describe_unrestored_comp({:not_restored, target, reason}, gui_display)
  end

  defp describe_unrestored_comp({:ambiguous, target, _snap, reason}, gui_display) do
    describe_unrestored_comp({:ambiguous, target, reason}, gui_display)
  end

  defp describe_unrestored_comp({:not_restored, target, reason}, _gui_display)
       when reason in [:rollback_conflict, :write_target_changed] do
    "#{bounded_display_path(target)} kept newer changes."
  end

  defp describe_unrestored_comp({:ambiguous, target, reason}, _gui_display)
       when reason in [:rollback_conflict, :write_target_changed] do
    "#{bounded_display_path(target)} kept newer changes."
  end

  defp describe_unrestored_comp({:not_restored, target, reason}, _gui_display) do
    "Reverting #{bounded_display_path(target)} failed (#{error_detail(reason)})."
  end

  defp describe_unrestored_comp({:ambiguous, target, reason}, _gui_display) do
    "#{bounded_display_path(target)} could not be confirmed (#{error_detail(reason)})."
  end

  defp describe_unrestored_comp({:committed_unverified, target}, _gui_display) do
    "#{bounded_display_path(target)} clear committed before verification failed."
  end

  defp describe_unrestored_comp(
         {:restored_edits_lost, _target, reason, keys},
         gui_display
       ) do
    keys_text = keys |> Enum.sort() |> Enum.map_join(", ", &":#{&1}")

    "Pending changes to #{keys_text} in #{gui_display} could not be re-queued (#{error_detail(reason)})."
  end

  defp describe_unrestored_comp(:unconfirmed_commit, gui_display) do
    "#{gui_display} clear could not be confirmed."
  end

  defp describe_unrestored_comp(_other, _gui_display), do: nil

  @spec pair_compensation_recovery(
          String.t(),
          String.t(),
          {:ok | {:error, term()}, :ok | {:error, term()}},
          pair_config_comp(),
          pair_gui_comp()
        ) :: String.t()
  defp pair_compensation_recovery(
         _config_display,
         _gui_display,
         _statuses,
         {:not_restored, target, :missing, reason},
         gui_comp
       )
       when reason not in [:rollback_conflict, :write_target_changed] and
              (gui_comp == :not_written or
                 (is_tuple(gui_comp) and tuple_size(gui_comp) == 2 and
                    elem(gui_comp, 0) == :restored)) do
    "Recovery: remove #{bounded_display_path(target)} or revert it manually before re-running :setup."
  end

  defp pair_compensation_recovery(
         config_display,
         gui_display,
         {config_status, gui_status},
         config_comp,
         gui_comp
       ) do
    active_paths =
      [
        if(config_status != :ok, do: config_display),
        if(gui_status != :ok, do: gui_display)
      ]
      |> Enum.reject(&is_nil/1)

    target_paths =
      [comp_unrestored_target(config_comp), comp_unrestored_target(gui_comp)]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&bounded_display_path/1)

    inspect_paths =
      (target_paths ++ active_paths)
      |> Enum.uniq()
      |> case do
        [] -> [config_display, gui_display]
        paths -> paths
      end

    "Recovery: inspect #{Enum.join(inspect_paths, " and ")} and preserve any newer changes before re-running :setup."
  end

  @spec comp_unrestored_target(pair_config_comp() | pair_gui_comp()) :: String.t() | nil
  defp comp_unrestored_target({:not_restored, target, _snap, _reason}), do: target
  defp comp_unrestored_target({:ambiguous, target, _snap, _reason}), do: target
  defp comp_unrestored_target({:committed_unverified, target}), do: target
  defp comp_unrestored_target({:restored_edits_lost, target, _reason, _keys}), do: target
  defp comp_unrestored_target({:not_restored, target, _reason}), do: target
  defp comp_unrestored_target({:ambiguous, target, _reason}), do: target
  defp comp_unrestored_target(_other), do: nil

  @doc "Returns an actionable message when config.exs changed after GUI clear authorization and gui_settings.exs was conditionally restored."
  @spec format_pair_restored_error(String.t(), String.t(), term()) :: String.t()
  def format_pair_restored_error(config_path, gui_settings_path, reason)
      when is_binary(config_path) and is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    gui_display = bounded_display_path(gui_settings_path)
    detail = error_detail(reason)

    cap_wire_error(
      "#{config_display} changed before setup finished (#{detail}); restored #{gui_display}. Recovery: review #{config_display} and preserve any newer changes before re-running :setup."
    )
  end

  @doc "Returns an actionable message when gui_settings.exs was cleared but config.exs changed before setup finished."
  @spec format_pair_mismatch_error(String.t(), String.t(), term()) :: String.t()
  def format_pair_mismatch_error(config_path, gui_settings_path, reason)
      when is_binary(config_path) and is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    gui_display = bounded_display_path(gui_settings_path)
    detail = error_detail(reason)

    cap_wire_error(
      "Cleared #{gui_display}, but #{config_display} changed before setup finished (#{detail}). Recovery: inspect #{config_display} and #{gui_display} to restore or re-apply your settings before running :setup again."
    )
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
  @spec format_ambiguous_config_error(String.t(), String.t(), term(), String.t() | nil) ::
          String.t()
  def format_ambiguous_config_error(
        config_path,
        gui_settings_path,
        reason,
        original_target_path \\ nil
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    gui_display = bounded_display_path(gui_settings_path)
    detail = error_detail(reason)

    if is_binary(original_target_path) and original_target_path != config_path do
      target_display = bounded_display_path(original_target_path)

      cap_wire_error(
        "Could not confirm #{config_display} (#{detail}); #{gui_display} was not updated. Recovery: inspect original target #{target_display} and #{config_display} and preserve any newer changes before re-running :setup."
      )
    else
      cap_wire_error(
        "Could not confirm #{config_display} (#{detail}); #{gui_display} was not updated. Recovery: review #{config_display} and preserve any newer changes before re-running :setup."
      )
    end
  end

  @doc "Returns an actionable message when the GUI settings writer exited with an unverified overlay state after writing config."
  @spec format_ambiguous_settings_error(
          String.t(),
          String.t(),
          term(),
          String.t() | nil,
          {:ok | {:error, term()}, write_receipt() | nil} | nil
        ) :: String.t()
  def format_ambiguous_settings_error(
        config_path,
        gui_settings_path,
        reason,
        original_gui_target \\ nil,
        config_info \\ nil
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)
    config_display = bounded_display_path(config_path)
    detail = error_detail(reason)
    config_clause = ambiguous_settings_config_clause(config_path, config_display, config_info)

    if is_binary(original_gui_target) and original_gui_target != gui_settings_path do
      gui_target_display = bounded_display_path(original_gui_target)

      cap_wire_error(
        "#{config_clause}, but could not confirm whether #{gui_target_display} or #{gui_display} was cleared (#{detail}). Recovery: inspect both #{gui_target_display} and #{gui_display} (plus #{config_display}), preserve any newer edits, and remove duplicate onboarding keys before re-running :setup."
      )
    else
      cap_wire_error(
        "#{config_clause}, but could not confirm #{gui_display} (#{detail}). Recovery: inspect #{gui_display} (plus #{config_display}), preserve any newer edits, and remove duplicate onboarding keys before re-running :setup."
      )
    end
  end

  @spec ambiguous_settings_config_clause(
          String.t(),
          String.t(),
          {:ok | {:error, term()}, write_receipt() | nil} | nil
        ) :: String.t()
  defp ambiguous_settings_config_clause(_config_path, config_display, {:ok, nil}) do
    "Left #{config_display} unchanged"
  end

  defp ambiguous_settings_config_clause(
         config_path,
         config_display,
         {:ok, %{target_path: target_path}}
       )
       when is_binary(target_path) and target_path != config_path do
    "Confirmed write to #{bounded_display_path(target_path)} (via #{config_display})"
  end

  defp ambiguous_settings_config_clause(
         config_path,
         config_display,
         {{:error, cfg_reason}, %{target_path: target_path}}
       )
       when is_binary(target_path) do
    target_note =
      if target_path != config_path,
        do: "#{bounded_display_path(target_path)} (via #{config_display})",
        else: config_display

    "Wrote #{target_note}, though #{config_display} later changed (#{error_detail(cfg_reason)})"
  end

  defp ambiguous_settings_config_clause(_config_path, config_display, _config_info) do
    "Confirmed write to #{config_display}"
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

  @doc "Appends a note listing uncommitted pre-clear settings that could not be replayed after rollback."
  @spec append_lost_pending_edits_note(
          String.t(),
          String.t(),
          term(),
          [Writer.option_name()]
        ) :: String.t()
  def append_lost_pending_edits_note(message, gui_settings_path, :history_unavailable, [])
      when is_binary(message) and is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)

    note =
      " Could not verify whether pending Settings changes in #{gui_display} were lost during writer restart (#{error_detail(:history_unavailable)}); inspect #{gui_display} and re-apply any recent Settings changes."

    available = max(@max_save_error_bytes - byte_size(note), 128)
    bounded_base = Encoding.utf8_prefix_bytes(message, available)
    cap_wire_error(bounded_base <> note)
  end

  def append_lost_pending_edits_note(message, gui_settings_path, reason, lost_keys)
      when is_binary(message) and is_binary(gui_settings_path) and is_list(lost_keys) do
    if lost_keys == [] do
      message
    else
      gui_display = bounded_display_path(gui_settings_path)
      keys_text = lost_keys |> Enum.sort() |> Enum.map_join(", ", &":#{&1}")

      note =
        " Pending changes to #{keys_text} in #{gui_display} could not be preserved (#{error_detail(reason)}); re-apply them manually."

      available = max(@max_save_error_bytes - byte_size(note), 128)
      bounded_base = Encoding.utf8_prefix_bytes(message, available)
      cap_wire_error(bounded_base <> note)
    end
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
  defp error_detail(:invalid_utf8), do: "file is not valid UTF-8"
  defp error_detail(:invalid_syntax), do: "existing file has a syntax error"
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
  defp error_detail(:history_unavailable), do: "edit history across writer restart is unavailable"
  defp error_detail(:unverified_restore), do: "restored settings file could not be verified"
  defp error_detail({:sync_failed, reason, _keys}), do: error_detail(reason)
  defp error_detail(:clear_not_committed), do: "clear did not commit"

  defp error_detail({:retargeted_not_committed, original_gui_target})
       when is_binary(original_gui_target) do
    "active link changed while clear did not commit to #{bounded_display_path(original_gui_target)}"
  end

  defp error_detail({:atomic_save_unavailable, _reason}), do: "atomic save helper is unavailable"
  defp error_detail(:noproc), do: "settings writer process is not running"

  defp error_detail(:writer_restarted),
    do: "settings writer restarted before clearing gui_settings.exs"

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
        "Elixir.Minga.Config.set(:#{key}, #{Writer.format_value(Map.fetch!(options, key))})"
      end)

    Enum.join([@begin_marker | lines] ++ [@end_marker], "\n")
  end

  @spec merge_existing_source(binary(), options_map()) ::
          {:ok, String.t()} | {:error, :invalid_utf8 | :invalid_syntax}
  defp merge_existing_source(existing, options) do
    if String.valid?(existing) do
      parser_opts = [
        columns: true,
        token_metadata: true,
        literal_encoder: fn _literal, meta -> {:ok, {:__literal__, meta, []}} end
      ]

      with {:ok, ast, comments} <- Code.string_to_quoted_with_comments(existing, parser_opts),
           {:ok, token_spans} <- paired_token_spans(existing) do
        top_comments = top_level_comments(comments, ast, token_spans)
        {:ok, merge_parsed_existing(existing, top_comments, managed_block(options))}
      else
        {:error, _reason} -> {:error, :invalid_syntax}
      end
    else
      {:error, :invalid_utf8}
    end
  end

  @spec top_level_comments([map()], Macro.t(), [{pos_integer(), pos_integer()}]) :: [map()]
  defp top_level_comments(comments, ast, token_spans) do
    ast_spans =
      ast
      |> top_level_expressions()
      |> Enum.map(&expression_line_span/1)
      |> Enum.reject(&is_nil/1)

    spans = ast_spans ++ token_spans

    Enum.reject(comments, fn %{line: line} ->
      Enum.any?(spans, fn {min_line, max_line} -> line >= min_line and line <= max_line end)
    end)
  end

  @spec paired_token_spans(String.t()) ::
          {:ok, [{pos_integer(), pos_integer()}]} | {:error, :unbalanced_tokens}
  defp paired_token_spans(existing) do
    case :elixir_tokenizer.tokenize(String.to_charlist(existing), 1, 1,
           existing_atoms_only: false
         ) do
      {:ok, _line, _col, _warnings, rev_tokens, _terminators} ->
        collect_paired_token_spans(Enum.reverse(rev_tokens))

      {:error, _reason, _line, _col, _tokens} ->
        {:error, :unbalanced_tokens}
    end
  end

  @spec collect_paired_token_spans([tuple()]) ::
          {:ok, [{pos_integer(), pos_integer()}]} | {:error, :unbalanced_tokens}
  defp collect_paired_token_spans(tokens) do
    tokens
    |> Enum.reduce_while({[], []}, fn
      {opener, {line, _col, _}}, {spans, stack}
      when opener in [:"(", :"[", :"{", :"<<", :do, :fn] ->
        {:cont, {spans, [line | stack]}}

      {closer, {line, _col, _}}, {spans, [open_line | rest]}
      when closer in [:")", :"]", :"}", :">>", :end] ->
        next_spans = if rest == [], do: [{open_line, line} | spans], else: spans
        {:cont, {next_spans, rest}}

      {closer, _meta}, _acc when closer in [:")", :"]", :"}", :">>", :end] ->
        {:halt, :error}

      _other, acc ->
        {:cont, acc}
    end)
    |> case do
      {spans, []} -> {:ok, spans}
      _unbalanced -> {:error, :unbalanced_tokens}
    end
  end

  @spec top_level_expressions(Macro.t()) :: [Macro.t()]
  defp top_level_expressions({:__block__, _meta, []}), do: []
  defp top_level_expressions({:__block__, [], [_, _ | _] = exprs}), do: exprs
  defp top_level_expressions(expr), do: [expr]

  @spec expression_line_span(Macro.t()) :: {pos_integer(), pos_integer()} | nil
  defp expression_line_span(expr) do
    case collect_ast_lines(expr, []) do
      [] -> nil
      lines -> {Enum.min(lines), Enum.max(lines)}
    end
  end

  @spec collect_ast_lines(term(), [pos_integer()]) :: [pos_integer()]
  defp collect_ast_lines({form, meta, args}, acc) when is_list(meta) do
    acc = collect_meta_lines(meta, acc)
    acc = collect_ast_lines(form, acc)
    collect_ast_lines(args, acc)
  end

  defp collect_ast_lines({left, right}, acc) do
    acc = collect_ast_lines(left, acc)
    collect_ast_lines(right, acc)
  end

  defp collect_ast_lines(list, acc) when is_list(list) do
    Enum.reduce(list, acc, &collect_ast_lines/2)
  end

  defp collect_ast_lines(_other, acc), do: acc

  @spec collect_meta_lines(list(), [pos_integer()]) :: [pos_integer()]
  defp collect_meta_lines(meta, acc) do
    Enum.reduce(meta, acc, fn
      {:end_of_expression, _val}, lines -> lines
      {:line, line}, lines when is_integer(line) and line > 0 -> [line | lines]
      {_key, nested}, lines when is_list(nested) -> collect_meta_lines(nested, lines)
      _other, lines -> lines
    end)
  end

  @spec merge_parsed_existing(String.t(), [map()], String.t()) :: String.t()
  defp merge_parsed_existing(existing, comments, block) do
    case replace_delimited_lines(existing, comments, block) do
      {:ok, updated} -> updated
      :not_found -> append_block(existing, block)
    end
  end

  @spec replace_delimited_lines(String.t(), [map()], String.t()) ::
          {:ok, String.t()} | :not_found
  defp replace_delimited_lines(existing, comments, block) do
    case find_comment_block(comments) do
      {:ok, begin_line, end_line, end_text} ->
        annotation = String.replace_prefix(end_text, @end_marker, "")
        newlines = :binary.matches(existing, "\n")
        start_offset = line_start_offset(newlines, begin_line)
        end_offset = line_end_offset(existing, newlines, end_line)
        prefix = binary_part(existing, 0, start_offset)
        suffix = binary_part(existing, end_offset, byte_size(existing) - end_offset)
        {:ok, prefix <> block <> annotation <> suffix}

      :not_found ->
        :not_found
    end
  end

  @spec find_comment_block([map()]) ::
          {:ok, pos_integer(), pos_integer(), String.t()} | :not_found
  defp find_comment_block(comments) do
    comments
    |> Enum.flat_map(&classify_delimiter_comment/1)
    |> Enum.reduce_while(nil, fn
      {:begin, line}, _current_begin ->
        {:cont, line}

      {:end, _end_line, _end_text}, nil ->
        {:cont, nil}

      {:end, end_line, end_text}, begin_line ->
        {:halt, {:ok, begin_line, end_line, end_text}}
    end)
    |> case do
      {:ok, _begin_line, _end_line, _end_text} = found -> found
      _unclosed -> :not_found
    end
  end

  @spec classify_delimiter_comment(map()) ::
          [{:begin, pos_integer()} | {:end, pos_integer(), String.t()}]
  defp classify_delimiter_comment(%{line: line, column: 1, text: text}) do
    trimmed = trim_trailing_horizontal(text)

    cond do
      Regex.match?(@begin_marker_regex, trimmed) -> [{:begin, line}]
      Regex.match?(@end_marker_regex, trimmed) -> [{:end, line, trimmed}]
      true -> []
    end
  end

  defp classify_delimiter_comment(_comment), do: []

  @spec trim_trailing_horizontal(String.t()) :: String.t()
  defp trim_trailing_horizontal(text), do: String.replace(text, ~r/[ \t]+$/, "")

  @spec line_start_offset([{non_neg_integer(), pos_integer()}], pos_integer()) ::
          non_neg_integer()
  defp line_start_offset(_newlines, 1), do: 0

  defp line_start_offset(newlines, line) do
    {pos, 1} = Enum.at(newlines, line - 2)
    pos + 1
  end

  @spec line_end_offset(String.t(), [{non_neg_integer(), pos_integer()}], pos_integer()) ::
          non_neg_integer()
  defp line_end_offset(existing, newlines, line) do
    case Enum.at(newlines, line - 1) do
      {pos, 1} when pos > 0 ->
        if :binary.at(existing, pos - 1) == ?\r, do: pos - 1, else: pos

      {pos, 1} ->
        pos

      nil ->
        byte_size(existing)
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
