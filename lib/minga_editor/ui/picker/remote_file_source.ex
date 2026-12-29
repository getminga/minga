defmodule MingaEditor.UI.Picker.RemoteFileSource do
  @moduledoc "Picker source for opening files from a remote Minga server."

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.Item.Status
  alias Minga.Language
  alias MingaEditor.Commands.RemoteFiles
  alias Minga.Language.Devicon
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  @impl true
  @spec title() :: String.t()
  def title, do: "Remote files"

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{phase: :ready, items: items}}}), do: items

  def candidates(%Context{picker_ui: %{context: %{phase: phase, items: items}}}) do
    status =
      if phase == :pending,
        do: Status.new(:checking, "Refreshing"),
        else: Status.new(:neutral, "Last known")

    Enum.map(items, &%{&1 | id: {:retained, &1.id}, status: status})
  end

  def candidates(_), do: []

  @impl true
  @spec empty(Empty.request()) :: Empty.t()
  def empty(%{context: %{row: row, phase: phase}, total: total}) do
    message =
      case {phase, total} do
        {:pending, _} -> "Checking #{row.name}…"
        {:ready, 0} -> "No files on #{row.name}"
        {:unavailable, _} -> "#{row.name} is unavailable"
        _ -> "No matching files"
      end

    %Empty{title: message, rows: [], typing?: true}
  end

  @impl true
  @spec selection_disposition(Item.t(), term()) ::
          MingaEditor.UI.Picker.Source.selection_disposition()
  def selection_disposition(%Item{id: {:remote_file, row, id, _}}, %{
        row: row,
        id: id,
        phase: :ready
      }),
      do: :accept

  def selection_disposition(_, _), do: {:reject, "Refresh remote files before opening"}

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(
        %Item{id: {:remote_file, row, id, path}, status: nil},
        %{remote: %{file_listing: %{row: row, id: id, phase: :ready}}} = state
      ),
      do: RemoteFiles.open_offered_file(state, row, path)

  def on_select(_, state),
    do:
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "Refresh remote files before opening"
      )

  @spec items(
          Minga.Distribution.ConnectionManager.destination(),
          String.t(),
          [String.t()],
          reference()
        ) :: [Item.t()]
  def items(row, root, paths, id \\ make_ref()),
    do: Enum.map(paths, &format_candidate(row, root, &1, id))

  defp format_candidate(%{name: server_name} = row, root, path, id) do
    filename = Path.basename(path)
    rel_dir = path |> Path.relative_to(root) |> Path.dirname()
    ft = Language.detect_filetype(filename)
    {icon, color} = Devicon.icon_and_color(ft)

    %Item{
      id: {:remote_file, row, id, path},
      label: "#{icon} #{filename}",
      description: "[#{server_name}] #{rel_dir}",
      icon_color: color
    }
  end
end
