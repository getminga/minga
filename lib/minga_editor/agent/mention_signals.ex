defmodule MingaEditor.Agent.MentionSignals do
  @moduledoc """
  Gathers the signals `MingaEditor.Agent.MentionRanking` ranks `@` mentions by, from editor state, once when the completion opens.

  - Open buffers: the buffer in front first, then the others by how recently they were opened in this project (`Minga.Project.recent_files/1`).
  - This conversation: files its user messages mentioned and files its tool calls edited, newest first in transcript order.
  - Uncommitted changes and Find file's frecency, from `MingaEditor.UI.Picker.ProjectFileSignals`.

  Every path is project-relative; anything outside the project root is dropped.
  """

  alias Minga.Buffer
  alias MingaAgent.FileMention
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.MentionRanking.Signals
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.UI.Picker.ProjectFileSignals

  @doc """
  Returns `{root, files}` for the invoking conversation's active file catalog without hitting disk.

  When the conversation belongs to a different project root than `project_server` (or is a scratch
  conversation with no `project_root`), returns `{conv_root, []}` so another project's files never leak.
  """
  @spec catalog(EditorState.t()) :: {String.t() | nil, [String.t()]}
  def catalog(%EditorState{} = state) do
    snapshot = safe_snapshot(state.interaction.project_server)
    conv_root = active_conversation_root(state)

    case {conv_root, snapshot} do
      {:scratch, _snapshot} ->
        {nil, []}

      {nil, %Minga.Project.WorkspaceSnapshot{root: %{path: root}, files: files}} ->
        {root, files}

      {root, %Minga.Project.WorkspaceSnapshot{root: %{path: snap_root}, files: files}}
      when is_binary(root) ->
        if same_root?(root, snap_root), do: {snap_root, files}, else: {root, []}

      {root, _no_snapshot} when is_binary(root) ->
        {root, []}

      _none ->
        {nil, []}
    end
  end

  @doc """
  Computes `%{normalized_path => :valid | :invalid}` for the plain-text `@` mentions in `full_text`
  against the invoking conversation's cached `WorkspaceSnapshot` without rebuilding the catalog or
  touching disk. Returns `%{}` immediately when `full_text` contains no `@`.
  """
  @spec mention_statuses(EditorState.t(), String.t()) :: %{
          optional(String.t()) => :valid | :invalid
        }
  def mention_statuses(%EditorState{} = state, full_text) when is_binary(full_text) do
    if :binary.match(full_text, "@") == :nomatch do
      %{}
    else
      build_mention_statuses(state, full_text)
    end
  end

  @spec build_mention_statuses(EditorState.t(), String.t()) :: %{
          optional(String.t()) => :valid | :invalid
        }
  defp build_mention_statuses(state, full_text) do
    case FileMention.extract_mentions(full_text, include_unclosed: true) do
      [] ->
        %{}

      mentions ->
        snapshot = active_conversation_snapshot(state)
        Map.new(mentions, &mention_status_entry(snapshot, &1))
    end
  end

  @spec mention_status_entry(Minga.Project.WorkspaceSnapshot.t() | nil, FileMention.mention()) ::
          {String.t(), :valid | :invalid}
  defp mention_status_entry(snapshot, %{path: path}) do
    norm = normalize_file(path)

    status =
      if Minga.Project.WorkspaceSnapshot.known_file?(snapshot, norm) or
           Minga.Project.WorkspaceSnapshot.known_folder?(snapshot, norm) do
        :valid
      else
        :invalid
      end

    {norm, status}
  end

  @doc "Returns the invoking conversation's normalized project file set and root."
  @spec catalog_set(EditorState.t()) :: {String.t() | nil, MapSet.t(String.t())}
  def catalog_set(%EditorState{} = state) do
    case active_conversation_snapshot(state) do
      %Minga.Project.WorkspaceSnapshot{root: %{path: root}, file_set: file_set} ->
        {root, file_set}

      nil ->
        {nil, MapSet.new()}
    end
  end

  @spec active_conversation_snapshot(EditorState.t()) ::
          Minga.Project.WorkspaceSnapshot.t() | nil
  defp active_conversation_snapshot(%EditorState{} = state) do
    snapshot = safe_snapshot(state.interaction.project_server)
    conv_root = active_conversation_root(state)

    case {conv_root, snapshot} do
      {:scratch, _snapshot} ->
        nil

      {nil, %Minga.Project.WorkspaceSnapshot{} = snap} ->
        snap

      {root, %Minga.Project.WorkspaceSnapshot{root: %{path: snap_root}} = snap}
      when is_binary(root) ->
        if same_root?(root, snap_root), do: snap, else: nil

      _none ->
        nil
    end
  end

  @spec safe_snapshot(GenServer.server()) :: Minga.Project.WorkspaceSnapshot.t() | nil
  defp safe_snapshot(project) do
    Minga.Project.snapshot(project)
  catch
    :exit, _ -> nil
  end

  @spec active_conversation_root(EditorState.t()) :: String.t() | :scratch | nil
  defp active_conversation_root(%EditorState{workspace: %{windows: windows}} = state) do
    conv_id =
      case Map.get(windows.map, windows.active) do
        %{content: {:agent_chat, id}} when is_binary(id) ->
          id

        _other ->
          state.last_conversation
      end

    case conv_id && Conversations.fetch(state, conv_id) do
      {:ok, %Conversation{} = conv} -> conversation_root(conv)
      _no_conversation -> nil
    end
  end

  @spec conversation_root(Conversation.t()) :: String.t() | :scratch | nil
  defp conversation_root(%Conversation{working_folder: {:scratch, _dir}}), do: :scratch
  defp conversation_root(%Conversation{working_folder: {:unavailable, _reason}}), do: :scratch

  defp conversation_root(%Conversation{
         working_folder: {kind, raw},
         launch_folder: {{kind, raw}, {:ok, canonical, _identity}}
       })
       when kind in [:project, :folder] and is_binary(canonical),
       do: canonical

  defp conversation_root(%Conversation{working_folder: {kind, root}})
       when kind in [:project, :folder] and is_binary(root),
       do: root

  defp conversation_root(%Conversation{project_root: root}) when is_binary(root), do: root
  defp conversation_root(%Conversation{}), do: nil

  # Compare pre-resolved root identities without hitting the filesystem during typing.
  @spec same_root?(String.t(), String.t()) :: boolean()
  defp same_root?(same, same), do: true
  defp same_root?(a, b), do: Path.expand(a) == Path.expand(b)

  @spec normalize_file(String.t()) :: String.t()
  defp normalize_file("./" <> path), do: normalize_file(path)
  defp normalize_file(path), do: path

  @doc "Gathers the signals for a completion in the project rooted at `root`."
  @spec gather(EditorState.t(), String.t()) :: Signals.t()
  def gather(%EditorState{} = state, root) when is_binary(root) do
    project = state.interaction.project_server
    timeline = state.workspace.agent_ui.edit_timeline
    edited = timeline.file_order |> Enum.flat_map(&relative(&1, root)) |> MapSet.new()

    %Signals{
      open: open_files(state, root, project),
      touched: conversation_files(state.workspace.agent_ui.panel.transcript, timeline, root),
      edited: edited,
      changed: root |> ProjectFileSignals.git_status() |> Map.keys() |> MapSet.new(),
      frecency: ProjectFileSignals.frecency(project)
    }
  end

  @doc """
  Returns `path` relative to `root` in a one-element list, or `[]` when it lies outside the root.

  A relative path is taken as already project-relative.
  """
  @spec relative(String.t(), String.t()) :: [String.t()]
  def relative(path, root) do
    case Path.type(path) do
      :absolute -> path |> contained(root) |> canonical_fallback(path, root)
      _relative -> [path]
    end
  end

  # A buffer may name the project through a symlink (`/var` for `/private/var`).
  @spec canonical_fallback([String.t()], String.t(), String.t()) :: [String.t()]
  defp canonical_fallback([], path, root) do
    case Minga.Project.Root.canonical_path(path) do
      {:ok, canonical} when canonical != path -> contained(canonical, root)
      _same_or_missing -> []
    end
  end

  defp canonical_fallback(found, _path, _root), do: found

  @spec contained(String.t(), String.t()) :: [String.t()]
  defp contained(path, root), do: in_root(Path.relative_to(path, root), path)

  @spec in_root(String.t(), String.t()) :: [String.t()]
  defp in_root(same, same), do: []
  defp in_root(".." <> _rest, _path), do: []
  defp in_root(relative, _path), do: [relative]

  @spec open_files(EditorState.t(), String.t(), GenServer.server()) :: [String.t()]
  defp open_files(state, root, project) do
    in_front = Enum.flat_map(front_buffers(state), &file_in(&1, root))
    recent = recent_positions(project)

    others =
      state
      |> BufferRegistry.buffer_inventory()
      |> Enum.flat_map(&file_in(&1, root))
      |> Enum.sort_by(&Map.get(recent, &1, map_size(recent)))

    Enum.uniq(in_front ++ others)
  end

  # The files in front of you: the active buffer, then the buffers the visible
  # windows show (beside a conversation the active buffer is often none).
  @spec front_buffers(EditorState.t()) :: [pid()]
  defp front_buffers(state) do
    windows = state.workspace.windows
    active = Map.get(windows.map, windows.active)

    shown =
      [active | Map.values(windows.map)]
      |> Enum.flat_map(fn
        %{content: {:buffer, pid}} when is_pid(pid) -> [pid]
        _other -> []
      end)

    Enum.uniq([state.workspace.buffers.active | shown])
  end

  @spec file_in(pid() | nil, String.t()) :: [String.t()]
  defp file_in(pid, root) when is_pid(pid),
    do: pid |> buffer_path() |> Enum.flat_map(&relative(&1, root))

  defp file_in(_no_buffer, _root), do: []

  @spec buffer_path(pid()) :: [String.t()]
  defp buffer_path(pid) do
    case Buffer.file_path(pid) do
      path when is_binary(path) -> [path]
      _scratch -> []
    end
  catch
    :exit, _ -> []
  end

  @spec recent_positions(GenServer.server()) :: %{String.t() => non_neg_integer()}
  defp recent_positions(project) do
    project |> Minga.Project.recent_files() |> Enum.with_index() |> Map.new()
  catch
    :exit, _ -> %{}
  end

  # Newest first: user mentions and the files the conversation's tool calls edited.
  @spec conversation_files(TranscriptProjection.t(), EditTimeline.t(), String.t()) :: [
          String.t()
        ]
  defp conversation_files(transcript, timeline, root) do
    edits = edits_by_tool_call(timeline)

    transcript
    |> TranscriptProjection.presentation()
    |> Enum.reverse()
    |> Enum.flat_map(fn {_id, message, _rendered} -> message_files(message, edits) end)
    |> Enum.concat(Enum.reverse(timeline.file_order))
    |> Enum.flat_map(&relative(&1, root))
    |> Enum.map(&String.trim_trailing(&1, "/"))
    |> Enum.uniq()
  end

  @spec edits_by_tool_call(EditTimeline.t()) :: %{String.t() => [String.t()]}
  defp edits_by_tool_call(timeline) do
    for path <- timeline.file_order,
        entry <- EditTimeline.entries_for(timeline, path),
        reduce: %{} do
      acc -> Map.update(acc, entry.tool_call_id, [path], &[path | &1])
    end
  end

  @spec message_files(term(), %{String.t() => [String.t()]}) :: [String.t()]
  defp message_files({:user, text}, _edits) when is_binary(text),
    do: text |> FileMention.extract_mentions() |> Enum.map(& &1.path) |> Enum.reverse()

  defp message_files({:tool_call, %{id: id}}, edits), do: Map.get(edits, id, [])
  defp message_files(_message, _edits), do: []
end
