defmodule MingaAgent.ToolApproval.MoveBinding do
  @moduledoc """
  Pins a `move_to_project` approval's resolved destination, creation status, and filesystem identity.

  Captured when the approval card is prepared so execution rejects any change to the resolved destination or whether it will be created before filesystem changes or provider reconfiguration occur.
  """

  alias Minga.Core.FileIdentity
  alias MingaAgent.WorkingFolder

  @typep ancestor_pin :: {String.t(), FileIdentity.t()} | nil

  @enforce_keys [:raw_path, :target, :canonical_path, :create?]
  defstruct [:raw_path, :target, :canonical_path, :create?, :identity, :ancestor]

  @type t :: %__MODULE__{
          raw_path: String.t(),
          target: WorkingFolder.move_target(),
          canonical_path: String.t(),
          create?: boolean(),
          identity: FileIdentity.t() | nil,
          ancestor: ancestor_pin()
        }

  @doc """
  Resolves `raw_path` and pins its canonical destination, creation status, and directory identity.
  """
  @spec pin(String.t()) ::
          {:ok, t()} | {:error, WorkingFolder.move_target_error() | :move_target_changed}
  def pin(raw_path) when is_binary(raw_path) do
    with {:ok, target} <- WorkingFolder.validate_move_target(raw_path) do
      pin_target(raw_path, target)
    end
  end

  @doc """
  Verifies that `raw_path` still resolves to the same destination, creation status, and physical state.
  """
  @spec validate(t()) :: :ok | {:error, :move_target_changed}
  def validate(%__MODULE__{
        raw_path: raw_path,
        target: target,
        canonical_path: canonical,
        create?: create?,
        identity: identity,
        ancestor: ancestor
      }) do
    case WorkingFolder.validate_move_target(raw_path) do
      {:ok, ^target} ->
        validate_filesystem_state(canonical, create?, identity, ancestor)

      _changed_or_error ->
        {:error, :move_target_changed}
    end
  end

  @doc """
  Verifies a bound move immediately before reconfiguring a session to `new_folder`.

  Existing targets must still match `validate/1`. Targets approved for creation must now exist as a directory matching `created_identity` while resolving from `raw_path` to the same canonical destination and keeping the pinned ancestor intact.
  """
  @spec validate_for_folder_change(t(), WorkingFolder.t(), FileIdentity.t() | nil) ::
          :ok | {:error, :move_target_changed}
  def validate_for_folder_change(
        %__MODULE__{canonical_path: canonical, create?: false} = binding,
        new_folder,
        nil
      ) do
    if WorkingFolder.root(new_folder) == canonical do
      validate(binding)
    else
      {:error, :move_target_changed}
    end
  end

  def validate_for_folder_change(%__MODULE__{create?: false}, _new_folder, _created_identity),
    do: {:error, :move_target_changed}

  def validate_for_folder_change(
        %__MODULE__{
          raw_path: raw_path,
          canonical_path: canonical,
          create?: true,
          ancestor: ancestor
        },
        new_folder,
        created_identity
      )
      when is_tuple(created_identity) do
    with :ok <- check_folder_root(new_folder, canonical),
         {:ok, {:existing, ^canonical}} <- WorkingFolder.validate_move_target(raw_path),
         :ok <- validate_ancestor(ancestor),
         :ok <- check_created_identity(canonical, created_identity) do
      :ok
    else
      _changed -> {:error, :move_target_changed}
    end
  end

  def validate_for_folder_change(%__MODULE__{create?: true}, _new_folder, _created_identity),
    do: {:error, :move_target_changed}

  @spec check_folder_root(WorkingFolder.t(), String.t()) :: :ok | {:error, :move_target_changed}
  defp check_folder_root(new_folder, canonical) do
    if WorkingFolder.root(new_folder) == canonical, do: :ok, else: {:error, :move_target_changed}
  end

  @spec check_created_identity(String.t(), FileIdentity.t()) ::
          :ok | {:error, :move_target_changed}
  defp check_created_identity(canonical, created_identity) do
    case File.lstat(canonical) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        if FileIdentity.from_stat(stat) == created_identity,
          do: :ok,
          else: {:error, :move_target_changed}

      _changed ->
        {:error, :move_target_changed}
    end
  end

  @spec pin_target(String.t(), WorkingFolder.move_target()) ::
          {:ok, t()} | {:error, WorkingFolder.move_target_error() | :move_target_changed}
  defp pin_target(raw_path, {:existing, canonical} = target) do
    case File.lstat(canonical) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        {:ok,
         %__MODULE__{
           raw_path: raw_path,
           target: target,
           canonical_path: canonical,
           create?: false,
           identity: FileIdentity.from_stat(stat),
           ancestor: nil
         }}

      _changed_or_symlink ->
        {:error, :move_target_changed}
    end
  end

  defp pin_target(raw_path, {:create, canonical} = target) do
    with {:error, :enoent} <- File.lstat(canonical),
         {:ok, ancestor} <- deepest_existing_ancestor(canonical) do
      {:ok,
       %__MODULE__{
         raw_path: raw_path,
         target: target,
         canonical_path: canonical,
         create?: true,
         identity: nil,
         ancestor: ancestor
       }}
    else
      {:ok, _exists_or_dangling_symlink} ->
        {:error, {:not_a_directory, canonical}}

      {:error, {:not_a_directory, _dir}} = error ->
        error

      {:error, _other} ->
        {:error, {:not_a_directory, canonical}}
    end
  end

  # shortcut: BEAM lacks dirfd/RENAME_NOREPLACE, check-then-rename and FileIdentity have a small local race window
  @spec validate_filesystem_state(
          String.t(),
          boolean(),
          FileIdentity.t() | nil,
          ancestor_pin()
        ) :: :ok | {:error, :move_target_changed}
  defp validate_filesystem_state(canonical, false, identity, _ancestor) do
    case File.lstat(canonical) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        if FileIdentity.from_stat(stat) == identity, do: :ok, else: {:error, :move_target_changed}

      _changed ->
        {:error, :move_target_changed}
    end
  end

  defp validate_filesystem_state(canonical, true, _identity, ancestor) do
    with {:error, :enoent} <- File.lstat(canonical),
         :ok <- validate_ancestor(ancestor) do
      :ok
    else
      _changed -> {:error, :move_target_changed}
    end
  end

  @spec deepest_existing_ancestor(String.t()) ::
          {:ok, ancestor_pin()} | {:error, {:not_a_directory, String.t()}}
  defp deepest_existing_ancestor(path) do
    path |> Path.dirname() |> find_existing_ancestor()
  end

  @spec find_existing_ancestor(String.t()) ::
          {:ok, ancestor_pin()} | {:error, {:not_a_directory, String.t()}}
  defp find_existing_ancestor(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        {:ok, {dir, FileIdentity.from_stat(stat)}}

      {:error, :enoent} ->
        parent = Path.dirname(dir)

        if parent == dir,
          do: {:error, {:not_a_directory, dir}},
          else: find_existing_ancestor(parent)

      _other ->
        {:error, {:not_a_directory, dir}}
    end
  end

  @spec validate_ancestor(ancestor_pin()) :: :ok | {:error, :move_target_changed}
  defp validate_ancestor(nil), do: {:error, :move_target_changed}

  defp validate_ancestor({dir, expected_id}) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        if FileIdentity.from_stat(stat) == expected_id,
          do: :ok,
          else: {:error, :move_target_changed}

      _changed ->
        {:error, :move_target_changed}
    end
  end
end
