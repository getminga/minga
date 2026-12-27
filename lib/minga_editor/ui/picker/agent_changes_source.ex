defmodule MingaEditor.UI.Picker.AgentChangesSource do
  @moduledoc "Browses all attributed files in the current Agent conversation."
  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Clipboard
  alias MingaAgent.Tools.OutputLimit
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Commands.EditTimeline, as: TimelineCommands
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.{Context, Item, Source}

  @doc "Opens a searchable list bound to the displayed conversation and Changes generation."
  @spec open(EditorState.t()) :: EditorState.t()
  def open(state) do
    timeline = state.workspace.agent_ui.edit_timeline

    with {:ok, id, %{target: target}} <- ConnectionAction.origin(state),
         [_ | _] = files <- EditTimeline.file_summaries(timeline) do
      PickerUI.open(state, __MODULE__, %{
        files: files,
        origin: {id, target, timeline.generation}
      })
    else
      [] ->
        NoticeWorkflow.publish(state, "No attributed file changes in this conversation.")

      {:error, _reason} ->
        NoticeWorkflow.publish(state, "Open an Agent session to browse its changes.")
    end
  end

  @impl true
  @spec title() :: String.t()
  def title, do: "Agent changed files"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "review"

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{files: files, origin: origin}}}) do
    base = shared_directory(files)

    Enum.map(files, fn %{path: path, entry_count: count} ->
      %Item{
        id: path,
        label: path_label(Path.relative_to(path, base)),
        search_text: path,
        description: "Edits: #{count}",
        meta: %{origin: origin}
      }
    end)
  end

  @spec shared_directory([%{required(:path) => String.t(), optional(atom()) => term()}]) ::
          String.t()
  defp shared_directory([]), do: "."

  defp shared_directory(files) do
    {first, last} = Enum.min_max_by(files, & &1.path)
    first_directory = first.path |> Path.dirname() |> Path.split()
    last_directory = last.path |> Path.dirname() |> Path.split()
    shared_directory(first_directory, last_directory, [])
  end

  @spec shared_directory([String.t()], [String.t()], [String.t()]) :: String.t()
  defp shared_directory([part | left], [part | right], shared),
    do: shared_directory(left, right, [part | shared])

  defp shared_directory(_left, _right, []), do: "."
  defp shared_directory(_left, _right, shared), do: shared |> Enum.reverse() |> Path.join()

  @spec path_label(String.t()) :: String.t()
  defp path_label(path) when byte_size(path) <= 180, do: path

  defp path_label(path) do
    # A 100-row offer must fit a 16-bit section even at two highlight bytes per label byte.
    parent = OutputLimit.truncate_utf8(Path.dirname(path), 74, "…")
    name = OutputLimit.truncate_utf8(Path.basename(path), 92, "…")
    suffix = :crypto.hash(:sha256, path) |> binary_part(0, 4) |> Base.encode16(case: :lower)
    "#{parent}/#{name} [#{suffix}]"
  end

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(%Item{id: path, meta: %{origin: {id, target, generation}}}, state)
      when is_binary(path) do
    timeline = state.workspace.agent_ui.edit_timeline

    with {:ok, ^id, %{target: ^target}} <- ConnectionAction.origin(state),
         ^generation <- timeline.generation,
         :ok <- current_file(timeline, path) do
      TimelineCommands.review_file(state, path)
    else
      _stale ->
        NoticeWorkflow.publish(
          state,
          "The Changes list changed. Open it again to review this file."
        )
    end
  end

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(%Item{id: path}) when is_binary(path) do
    [
      {"Review changes", :review},
      {"Open file", :open},
      {"Open in split", :open_split},
      {"Copy path", :copy_path}
    ]
  end

  def actions(_item), do: []

  @impl true
  @spec on_action(term(), Item.t(), EditorState.t()) :: EditorState.t()
  def on_action(:review, item, state), do: on_select(item, state)

  def on_action(:open, %Item{id: path}, state) when is_binary(path) do
    case BufferRegistry.open_or_activate_path(state, path) do
      {:ok, opened, _pid, _status} -> opened
      {:error, _reason} -> NoticeWorkflow.publish(state, "Could not open #{path}")
    end
  end

  def on_action(:open_split, %Item{id: path}, state) when is_binary(path) do
    state
    |> Source.split_vertical_focused()
    |> BufferRegistry.open_path_in_focused_window(path)
  end

  def on_action(:copy_path, %Item{id: path}, state) when is_binary(path) do
    Clipboard.write_async(path)
    NoticeWorkflow.publish(state, "Copied #{path}")
  end

  def on_action(_action, _item, state), do: state

  @impl true
  @spec action_disposition(term(), Item.t()) :: Source.action_disposition()
  def action_disposition(:copy_path, _item), do: :stay_open
  def action_disposition(_action, _item), do: :close

  @spec current_file(EditTimeline.t(), String.t()) :: :ok | :stale
  defp current_file(timeline, path) do
    if EditTimeline.changed_file?(timeline, path), do: :ok, else: :stale
  end
end
