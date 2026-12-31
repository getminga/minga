defmodule Minga.Project.WorkspaceSnapshot do
  @moduledoc """
  Atomic cached state for one active directory workspace.

  The root authorizes recursive project behavior, files are always relative to
  that root, and `rebuilding?` describes discovery for that same root.
  Operational worker, monitor, and timer state remains owned by `Minga.Project`.
  """

  alias Minga.Project.Root

  @enforce_keys [:root, :activation_id, :files, :rebuilding?]
  defstruct [
    :root,
    :activation_id,
    :files,
    :rebuilding?,
    file_set: MapSet.new(),
    folder_set: MapSet.new(),
    inventory_error: nil
  ]

  @typedoc "A monotonic identity assigned to one explicit workspace activation."
  @type activation_id :: pos_integer()

  @typedoc "A coherent directory workspace and its cached inventory state."
  @type t :: %__MODULE__{
          root: Root.t(),
          activation_id: activation_id(),
          files: [String.t()],
          file_set: MapSet.t(String.t()),
          folder_set: MapSet.t(String.t()),
          rebuilding?: boolean(),
          inventory_error: String.t() | nil
        }

  @doc "Installs a directory root with a fresh activation identity and an empty inventory."
  @spec activate(Root.t()) :: t()
  def activate(%Root{kind: :directory} = root) do
    %__MODULE__{
      root: root,
      activation_id: System.unique_integer([:monotonic, :positive]),
      files: [],
      file_set: MapSet.new(),
      folder_set: MapSet.new(),
      rebuilding?: false
    }
  end

  @doc "Clears cached inventory before discovery starts."
  @spec invalidate(t()) :: t()
  def invalidate(%__MODULE__{} = snapshot) do
    %{snapshot | files: [], file_set: MapSet.new(), folder_set: MapSet.new(), rebuilding?: false}
  end

  @doc "Marks discovery as running for this workspace."
  @spec begin_rebuild(t()) :: t()
  def begin_rebuild(%__MODULE__{} = snapshot) do
    %{snapshot | rebuilding?: true, inventory_error: nil}
  end

  @doc "Installs one completed workspace-relative inventory atomically."
  @spec complete_rebuild(t(), [String.t()]) :: t()
  def complete_rebuild(%__MODULE__{} = snapshot, files) when is_list(files) do
    file_set = MapSet.new(files, &normalize_path/1)

    folder_set =
      Enum.reduce(file_set, MapSet.new(), fn path, acc ->
        Enum.reduce(ancestor_folders(path), acc, &MapSet.put(&2, &1))
      end)

    %{
      snapshot
      | files: files,
        file_set: file_set,
        folder_set: folder_set,
        rebuilding?: false,
        inventory_error: nil
    }
  end

  @doc "Returns true when `path` is present in this snapshot's cached inventory."
  @spec known_file?(t() | nil, String.t()) :: boolean()
  def known_file?(nil, _path), do: false

  def known_file?(%__MODULE__{file_set: file_set}, path) when is_binary(path) do
    MapSet.member?(file_set, normalize_path(path))
  end

  @doc "Returns true when `path` is an ancestor folder of any file in this snapshot's cached inventory."
  @spec known_folder?(t() | nil, String.t()) :: boolean()
  def known_folder?(nil, _path), do: false

  def known_folder?(%__MODULE__{folder_set: folder_set}, path) when is_binary(path) do
    normalized = path |> normalize_path() |> String.trim_trailing("/")
    normalized != "" and MapSet.member?(folder_set, normalized <> "/")
  end

  @spec ancestor_folders(String.t()) :: [String.t()]
  defp ancestor_folders(path) do
    path
    |> Path.split()
    |> Enum.drop(-1)
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.map(&(&1 <> "/"))
  end

  @spec normalize_path(String.t()) :: String.t()
  defp normalize_path("./" <> rest), do: normalize_path(rest)
  defp normalize_path(path), do: path

  @doc "Records a failed discovery while retaining the last installed inventory."
  @spec fail_rebuild(t(), String.t()) :: t()
  def fail_rebuild(%__MODULE__{} = snapshot, message) when is_binary(message) do
    %{snapshot | rebuilding?: false, inventory_error: message}
  end

  @doc "Marks discovery as stopped while retaining the current cached inventory."
  @spec stop_rebuild(t()) :: t()
  def stop_rebuild(%__MODULE__{} = snapshot) do
    %{snapshot | rebuilding?: false}
  end
end
