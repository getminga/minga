defmodule Minga.Buffer.Persistence.Backing do
  @moduledoc "Evidence of the local file actually loaded or committed by a buffer."

  alias Minga.Buffer.FileMutation
  alias Minga.Core.FileIdentity
  alias Minga.Project.Root
  alias Minga.Project.WriteTarget

  @type stamp :: FileMutation.backing_stamp()
  @type snapshot :: {String.t(), stamp()}
  @type commit :: {snapshot() | nil, snapshot()}
  @type t :: FileMutation.backing_evidence()

  @doc "Checks the original route and, for an approval, its exact backing stamp."
  @spec check_target(FileMutation.target() | nil, String.t() | nil, FileMutation.target_phase()) ::
          :ok | {:error, term()}
  def check_target(nil, _path, _phase), do: :ok

  def check_target({{_, backing} = original, resolve, expected}, path, phase)
      when is_binary(path) do
    case resolve.(path, phase) do
      {:ok, ^original} ->
        if expected == nil or stamp(backing) == {:ok, expected},
          do: :ok,
          else: {:error, :write_target_changed}

      {:error, :ambiguous_file_owner} = error ->
        error

      _changed ->
        {:error, :write_target_changed}
    end
  end

  def check_target(_target, nil, _phase), do: {:error, :write_target_changed}

  @doc "Captures the resolved name and stamp, including the named absence of an unsaved file."
  @spec observe(String.t()) :: {:ok, snapshot()} | {:error, term()}
  def observe(path) do
    with {:ok, resolved} <- Root.canonical_path(path, allow_missing: true),
         {:ok, stamp} <- stamp(resolved) do
      {:ok, {resolved, stamp}}
    end
  end

  @doc "Reads the stamp of an already resolved name."
  @spec stamp(String.t()) :: {:ok, stamp()} | {:error, term()}
  def stamp(path) do
    case WriteTarget.file_stamp(path) do
      {:error, :enoent} -> {:ok, :absent}
      result -> result
    end
  end

  @doc "Reads the stamp of the actual opened file, not the pathname that selected it."
  @spec descriptor_stamp(IO.device()) :: {:ok, WriteTarget.stamp()} | {:error, term()}
  def descriptor_stamp(device) do
    case :file.read_file_info(device, time: :posix) do
      {:ok, info} ->
        case File.Stat.from_record(info) do
          %File.Stat{type: :regular} = stat -> {:ok, WriteTarget.regular_stamp(stat)}
          %File.Stat{} -> {:error, :not_a_regular_file}
        end

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Starts a new backing lineage from a load; loads cannot advance a parked approval."
  @spec loaded(snapshot() | nil) :: t() | nil
  def loaded(nil), do: nil
  def loaded(snapshot), do: {snapshot, make_ref()}

  @doc "Acknowledges the observed backing without carrying an approval across an external replacement."
  @spec acknowledged(t() | nil, snapshot() | nil) :: t() | nil
  def acknowledged({snapshot, _lineage} = backing, snapshot), do: backing
  def acknowledged(_backing, snapshot), do: loaded(snapshot)

  @doc "Carries a backing lineage forward only across a proven commit from its exact prior stamp."
  @spec committed(t() | nil, commit() | nil) :: t() | nil
  def committed({{path, _} = before, lineage}, {before, {path, _} = written}),
    do: {written, lineage}

  def committed(_backing, nil), do: nil
  def committed(_backing, {_before, written}), do: loaded(written)

  @doc "After an editor rename, keeps backing evidence only if the new name is the same inode."
  @spec relocated(t() | nil, String.t()) :: t() | nil
  def relocated(nil, _path), do: nil

  def relocated({{_old, :absent}, _lineage}, _path), do: nil

  def relocated({{_old, prior}, _lineage}, path) do
    case observe(path) do
      {:ok, {_path, stamp} = snapshot} ->
        if installed?(prior, stamp), do: loaded(snapshot)

      {:error, _reason} ->
        nil
    end
  end

  @doc "A load's identity, unchanged by verified writes to the same backing path."
  @spec generation(t() | nil) :: reference() | nil
  def generation({_snapshot, lineage}), do: lineage
  def generation(nil), do: nil

  @doc "The filesystem object proved by this backing, independent of its spelling."
  @spec identity(t() | nil) :: FileIdentity.t() | nil
  def identity({{_path, {major, minor, inode, _, _, _}}, _lineage}),
    do: {major, minor, inode, :regular}

  def identity(_unproven), do: nil

  @doc "Identifies the lineage of the exact backing approved at admission."
  @spec lineage(t() | nil, snapshot()) :: reference() | nil
  def lineage({snapshot, lineage}, snapshot), do: lineage
  def lineage(_backing, _snapshot), do: nil

  @doc "Returns the current stamp only if the loaded backing is still in the admitted lineage."
  @spec resume(t() | nil, String.t(), reference()) ::
          {:ok, stamp()} | {:error, :write_target_changed}
  def resume({{path, stamp}, lineage}, path, lineage), do: {:ok, stamp}
  def resume(_backing, _path, _lineage), do: {:error, :write_target_changed}

  @doc "Checks that an atomic commit installed the staged inode, allowing rename/link to change ctime."
  @spec installed?(WriteTarget.stamp(), stamp()) :: boolean()
  def installed?(
        {major, minor, inode, _staged_ctime, mtime, size},
        {major, minor, inode, _installed_ctime, mtime, size}
      ),
      do: true

  def installed?(_staged, _installed), do: false
end
