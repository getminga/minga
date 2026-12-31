defmodule MingaEditor.UI.Picker.AgentChangesSource do
  @moduledoc "Browses all attributed files in the current Agent conversation."
  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Clipboard
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Tools.OutputLimit
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.SessionChanges
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.EditTimeline, as: TimelineCommands
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.UI.Picker.{Context, Item, Source}
  alias MingaEditor.UI.Picker.Item.Status

  @doc "Opens a searchable list bound to the displayed conversation and Changes generation."
  @spec open(EditorState.t()) :: EditorState.t()
  def open(state) do
    timeline = state.workspace.agent_ui.edit_timeline

    with {:ok, id, %{target: target}} <- changes_origin(state),
         %{entries: [_ | _] = entries} <- SessionChanges.from_editor_state(state) do
      PickerUI.open(state, __MODULE__, %{
        files: entries,
        origin: {id, target, timeline.generation}
      })
    else
      %{entries: []} ->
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
  def confirm_word, do: "open"

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{files: files, origin: origin}}}) do
    if Enum.any?(files, &(not Map.has_key?(&1, :display_path))) do
      base = shared_directory(files)
      Enum.map(files, &build_candidate(&1, origin, base))
    else
      Enum.map(files, &build_candidate(&1, origin, "."))
    end
  end

  @spec build_candidate(map(), term(), String.t()) :: Item.t()
  defp build_candidate(
         %{
           path: raw_path,
           expanded_path: expanded_path,
           display_path: display_path,
           meta: meta_text,
           status_label: status_label,
           tone: tone,
           reviewable?: reviewable?,
           group: group
         },
         origin,
         _base
       ) do
    %Item{
      id: expanded_path,
      label: path_label(display_path),
      search_text: expanded_path,
      description: meta_text,
      status: picker_status(tone, status_label),
      group: group,
      meta: %{origin: origin, raw_path: raw_path, reviewable?: reviewable?}
    }
  end

  defp build_candidate(%{path: path, entry_count: count}, origin, base) do
    %Item{
      id: path,
      label: path_label(Path.relative_to(path, base)),
      search_text: path,
      description: "Edits: #{count}",
      meta: %{origin: origin, raw_path: path, reviewable?: true}
    }
  end

  @spec picker_status(SessionChanges.tone(), String.t()) :: Status.t()
  defp picker_status(:accent, label), do: Status.new(:warn, label)
  defp picker_status(:success, label), do: Status.new(:ready, label)
  defp picker_status(:error, label), do: Status.new(:error, label)
  defp picker_status(:muted, label), do: Status.new(:neutral, label)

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
  def on_select(%Item{id: path, meta: %{origin: {id, target, generation}} = meta}, state)
      when is_binary(path) do
    timeline = state.workspace.agent_ui.edit_timeline
    timeline_path = Map.get(meta, :raw_path, path)

    with {:ok, ^id, %{target: ^target}} <- changes_origin(state),
         ^generation <- timeline.generation,
         :ok <- current_file(timeline, timeline_path) do
      TimelineCommands.open_or_review_file(state, timeline_path)
    else
      _stale ->
        NoticeWorkflow.publish(
          state,
          "The Changes list changed. Open it again to review this file."
        )
    end
  end

  # Works whether Agent Chat, `*minga-review*`, or a code pane owns focus.
  @spec changes_origin(EditorState.t()) ::
          {:ok, Conversation.id(), ConnectionSnapshot.t()} | {:error, :connection_unavailable}
  defp changes_origin(%EditorState{} = state) do
    case ConnectionAction.origin(state) do
      {:ok, id, snapshot} ->
        {:ok, id, snapshot}

      {:error, :connection_unavailable} ->
        connected_origin(state)
    end
  end

  @spec connected_origin(EditorState.t()) ::
          {:ok, Conversation.id(), ConnectionSnapshot.t()} | {:error, :connection_unavailable}
  defp connected_origin(%EditorState{workspace: %{agent_ui: agent_ui}} = state) do
    with %ConnectionSnapshot{target: %{session: session, session_id: id} = target} = snapshot
         when is_binary(id) <- agent_ui.connection,
         ^id <- UIState.task_id(agent_ui),
         :ok <- verify_conversation_target(state, id, session, target) do
      {:ok, id, snapshot}
    else
      _unavailable -> {:error, :connection_unavailable}
    end
  end

  @spec verify_conversation_target(EditorState.t(), Conversation.id(), pid() | nil, term()) ::
          :ok | :error
  defp verify_conversation_target(state, id, session, target) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^session, ui: %{connection: %{target: ^target}}}} -> :ok
      :error -> :ok
      _mismatch -> :error
    end
  end

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(%Item{id: path, meta: %{reviewable?: false}}) when is_binary(path) do
    [
      {"Open file", :open},
      {"Open in split", :open_split},
      {"Copy path", :copy_path}
    ]
  end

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
