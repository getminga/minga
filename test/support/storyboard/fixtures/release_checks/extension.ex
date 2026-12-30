defmodule StoryboardReleaseChecks do
  @moduledoc "Publishes Release checks to exercise extension sidebar focus and row selection."

  use Minga.Extension.Editor

  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Session.State, as: Workspace

  @name :release_checks_storyboard
  @source {:extension, @name}
  @id "release_checks"
  @initial %{selected: "build:package", sorted?: false}
  @rows [
    %{id: "test:unit", text: "Unit tests", subtitle: "Verification suite", meta: "42 passed"},
    %{id: "build:package", text: "Package build", subtitle: "Release candidate", meta: "Ready"},
    %{
      id: "release:artifacts",
      text: "Release artifacts",
      subtitle: "Archives and checksums",
      meta: "3 files"
    }
  ]
  @row_ids Enum.map(@rows, & &1.id)

  @typep presentation :: %{selected: String.t(), sorted?: boolean()}

  @impl true
  @spec name() :: atom()
  def name, do: @name

  @impl true
  @spec description() :: String.t()
  def description, do: "Shows release verification checks"

  @impl true
  @spec version() :: String.t()
  def version, do: "1.0.0"

  @impl true
  @spec init(keyword()) :: {:ok, map()} | {:error, term()}
  def init(_config) do
    with :ok <-
           Sidebar.register(@source, %{
             id: @id,
             display_name: "Release checks",
             description: "Release candidate",
             preferred_width: 36,
             action_handler: {__MODULE__, :handle_action}
           }),
         :ok <- publish(@initial) do
      {:ok, %{}}
    end
  end

  @spec handle_action(EditorAPI.state(), String.t(), map()) :: EditorAPI.state()
  def handle_action(state, "activate", _context) do
    :ok = Sidebar.focus(@source, @id)
    state
  end

  def handle_action(state, action, _context) when action in ["close", "toggle"] do
    :ok = Sidebar.set_focused(@source, @id, false)
    :ok = Sidebar.set_visible(@source, @id, false)
    state
  end

  def handle_action(state, "visit", %{item_id: id}) when id in @row_ids do
    state
    |> update(%{presentation(state) | selected: id})
    |> EditorAPI.notice("Visited #{id}")
  end

  def handle_action(state, "sort_checks", _context),
    do: update(state, %{presentation(state) | sorted?: true})

  def handle_action(state, "key", %{codepoint: key, modifiers: 0}) when key in [?j, ?k] do
    current = presentation(state)
    rows = ordered_rows(current)
    index = Enum.find_index(rows, &(&1.id == current.selected))
    step = if key == ?j, do: 1, else: -1
    selected = Enum.at(rows, min(max(index + step, 0), length(rows) - 1)).id

    state
    |> update(%{current | selected: selected})
    |> EditorAPI.notice("Selected #{selected}")
  end

  def handle_action(state, "key", %{codepoint: ?r, modifiers: 0}),
    do: handle_action(state, "sort_checks", %{})

  def handle_action(state, "key", %{codepoint: ?q, modifiers: 0}),
    do: handle_action(state, "close", %{})

  def handle_action(state, _action, _context), do: state

  @spec presentation(EditorAPI.state()) :: presentation()
  defp presentation(state),
    do: Workspace.get_feature_state(state.workspace, @source, :presentation, @initial)

  @spec update(EditorAPI.state(), presentation()) :: EditorAPI.state()
  defp update(state, presentation) do
    :ok = publish(presentation)

    %{
      state
      | workspace:
          Workspace.put_feature_state(state.workspace, @source, :presentation, presentation)
    }
  end

  @spec publish(presentation()) :: :ok | {:error, term()}
  defp publish(presentation) do
    Sidebar.publish_snapshot(@source, @id, %{
      rows: [
        %{id: "checks", text: "Verification", section_header?: true} | ordered_rows(presentation)
      ],
      selected_id: presentation.selected,
      active_id: "test:unit",
      message: "3 checks",
      controls: [%{action_id: "sort_checks", label: "Sort checks", key: "r"}]
    })
  end

  @spec ordered_rows(presentation()) :: [map()]
  defp ordered_rows(%{sorted?: true}), do: Enum.sort_by(@rows, & &1.text)
  defp ordered_rows(%{sorted?: false}), do: @rows
end
