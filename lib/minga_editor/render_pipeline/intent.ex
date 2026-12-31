defmodule MingaEditor.RenderPipeline.Intent do
  @moduledoc """
  Cache-free Editor-to-Renderer frame intent.

  Pipeline and workspace fields use explicit allowlisted boundary structs; windows use `WindowIntent`. No `Input`, editor `Window`, renderer cache, resident store, font registry, or acknowledgement state crosses the boundary. The retained Agent transcript travels beside the packed intent as a `MingaEditor.Renderer.TranscriptUpdate`; after admission the renderer installs its local resident root into `workspace.agent_transcript`.
  """

  alias MingaEditor.HighlightSync
  alias MingaEditor.RenderModel.UI.SubagentPeekBuilder
  alias MingaEditor.RenderPipeline.FrameIntent
  alias MingaEditor.RenderPipeline.WindowIntent
  alias MingaEditor.RenderPipeline.WorkspaceIntent
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Search
  alias MingaEditor.UI.Highlight
  alias MingaEditor.Window
  alias MingaEditor.Window.RenderCache

  @enforce_keys [:frame, :workspace, :windows, :window_layout, :buffer_versions, :revision]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          frame: FrameIntent.t(),
          workspace: WorkspaceIntent.t(),
          windows: %{optional(MingaEditor.Window.id()) => WindowIntent.t()},
          window_layout: %{tree: term(), active: pos_integer(), next_id: pos_integer()},
          buffer_versions: %{optional(pid()) => non_neg_integer()},
          revision: non_neg_integer()
        }

  @doc "Compares complete render inputs without the Editor receipt correlation revision."
  @spec same_material?(t(), t()) :: boolean()
  def same_material?(%__MODULE__{} = left, %__MODULE__{} = right) do
    left.buffer_versions === right.buffer_versions and
      left.window_layout === right.window_layout and
      FrameIntent.same_material?(left.frame, right.frame) and
      left.windows === right.windows and
      left.workspace === right.workspace
  end

  @spec from_editor_state(EditorState.t(), non_neg_integer(), integer() | nil) :: t()
  def from_editor_state(%EditorState{} = state, revision \\ 0, now_ms \\ nil) do
    windows = state.workspace.windows
    active_buffer = state.workspace.buffers.active

    search =
      Search.render_snapshot(state.workspace.search, active_buffer, active_cursor(active_buffer))

    workspace =
      state.workspace
      |> WorkspaceIntent.from_workspace(search, state.buffer_lifecycle.file_identities)
      |> WorkspaceIntent.with_subagent_peek(SubagentPeekBuilder.capture(state))
      |> WorkspaceIntent.with_conversation_file_catalog(conversation_file_catalog(state))

    %__MODULE__{
      frame: FrameIntent.from_editor_state(state, workspace.file_identities, now_ms),
      workspace: workspace,
      windows:
        Map.new(windows.map, fn {id, window} ->
          {id, WindowIntent.from_window(window, HighlightSync.fold_ranges(state, window))}
        end),
      window_layout: %{tree: windows.tree, active: windows.active, next_id: windows.next_id},
      buffer_versions: buffer_versions(windows.map),
      revision: revision
    }
  end

  # Only read the conversation's file catalog when an agent chat is displayed and its draft mentions `@`.
  @spec conversation_file_catalog(EditorState.t()) ::
          {String.t() | nil, MapSet.t(String.t())} | nil
  defp conversation_file_catalog(
         %EditorState{workspace: %{windows: windows, agent_ui: ui}} = state
       ) do
    if agent_chat_displayed?(windows) and composer_has_at_sign?(ui) do
      MingaEditor.Agent.MentionSignals.catalog_set(state)
    end
  end

  @spec agent_chat_displayed?(MingaEditor.State.Windows.t()) :: boolean()
  defp agent_chat_displayed?(windows) do
    Enum.any?(
      Map.values(windows.map),
      &match?(%{content: {:agent_chat, id}} when is_binary(id), &1)
    )
  end

  @spec composer_has_at_sign?(MingaEditor.Agent.UIState.t()) :: boolean()
  defp composer_has_at_sign?(%{panel: %{mention_completion: comp}}) when comp != nil, do: true

  defp composer_has_at_sign?(%{panel: %{prompt_buffer: buf}}) when is_pid(buf) do
    buf
    |> Minga.Buffer.content()
    |> :binary.match("@")
    |> Kernel.!=(:nomatch)
  catch
    :exit, _ -> false
  end

  defp composer_has_at_sign?(_ui), do: false

  @spec active_cursor(pid() | nil) :: Minga.Editing.Search.position()
  defp active_cursor(buffer) when is_pid(buffer) do
    Minga.Buffer.cursor(buffer)
  catch
    :exit, _reason -> {0, 0}
  end

  defp active_cursor(_buffer), do: {0, 0}

  @doc "Replaces bulk highlight data when packing or restoring a renderer submission."
  @spec with_highlight_payload(t(), %{pid() => Highlight.t()}, map()) :: t()
  def with_highlight_payload(%__MODULE__{} = intent, highlights, semantic_tokens),
    do: %{
      intent
      | frame: FrameIntent.with_highlight_payload(intent.frame, highlights, semantic_tokens)
    }

  @typedoc "The highlight each displayed buffer paints from, or `nil` when it has nothing to paint with."
  @type displayed_highlights :: %{pid() => Highlight.t() | nil}

  @doc """
  Returns the highlight each buffer a window shows paints from: its parser highlight with its semantic token layer attached (`MingaEditor.UI.Highlight.with_semantic/2`).

  Attaching is one field, so nothing is cached between frames. A buffer with semantic tokens and no parser highlight paints them on the frame's theme. A buffer with neither capture names nor tokens gets `nil`.
  """
  @spec displayed_highlights(t()) :: displayed_highlights()
  def displayed_highlights(%__MODULE__{frame: frame, windows: windows}) do
    for {_id, %{content: {:buffer, buffer}}} <- windows, into: %{} do
      {buffer, displayed_highlight(frame, buffer)}
    end
  end

  @spec displayed_highlight(FrameIntent.t(), pid()) :: Highlight.t() | nil
  defp displayed_highlight(frame, buffer) do
    case {Map.fetch(frame.highlighting.highlights, buffer),
          Map.get(frame.semantic_tokens, buffer)} do
      {{:ok, highlight}, nil} ->
        if Highlight.capture_names(highlight) == {},
          do: nil,
          else: Highlight.with_semantic(highlight, nil)

      {{:ok, highlight}, semantic} ->
        Highlight.with_semantic(highlight, semantic)

      {:error, nil} ->
        nil

      {:error, semantic} ->
        frame.theme |> Highlight.from_theme() |> Highlight.with_semantic(semantic)
    end
  end

  @doc "Replaces the transcript phase when packing, admitting or retrying a renderer submission."
  @spec with_agent_transcript(t(), WorkspaceIntent.agent_transcript()) :: t()
  def with_agent_transcript(%__MODULE__{} = intent, transcript),
    do: %{intent | workspace: WorkspaceIntent.with_agent_transcript(intent.workspace, transcript)}

  @doc "Returns the renderer-local transcript root admitted for this intent, if any."
  @spec agent_transcript(t()) :: WorkspaceIntent.agent_transcript()
  def agent_transcript(%__MODULE__{workspace: %WorkspaceIntent{agent_transcript: transcript}}),
    do: transcript

  @doc "Replaces the child transcript phase without changing the parent root."
  @spec with_peek_transcript(t(), WorkspaceIntent.agent_transcript()) :: t()
  def with_peek_transcript(%__MODULE__{} = intent, transcript),
    do: %{intent | workspace: WorkspaceIntent.with_peek_transcript(intent.workspace, transcript)}

  @doc "Marks semantic frame state for a recovery keyframe without adding cache state."
  @spec force_keyframe(t()) :: t()
  def force_keyframe(%__MODULE__{} = intent),
    do: %{intent | frame: FrameIntent.force_keyframe(intent.frame)}

  @doc "Returns the canonical semantic intent with recovery-only flags stripped."
  @spec semantic_identity(t()) :: t()
  def semantic_identity(%__MODULE__{} = intent),
    do: %{intent | frame: FrameIntent.semantic_identity(intent.frame)}

  @doc "Updates only the Editor receipt correlation revision."
  @spec with_revision(t(), non_neg_integer()) :: t()
  def with_revision(%__MODULE__{} = intent, revision)
      when is_integer(revision) and revision >= 0,
      do: %{intent | revision: revision}

  @doc "Copies receipt and input-echo bookkeeping from a materially identical intent."
  @spec refresh_bookkeeping(t(), t()) :: t()
  def refresh_bookkeeping(%__MODULE__{} = target, %__MODULE__{} = incoming) do
    %{
      target
      | revision: incoming.revision,
        frame: FrameIntent.refresh_bookkeeping(target.frame, incoming.frame)
    }
  end

  @doc "Routes the immutable intent to another frontend without changing editor viewport ownership."
  @spec for_frontend(t(), GenServer.server(), keyword()) :: t()
  def for_frontend(%__MODULE__{} = intent, manager, opts),
    do: %{intent | frame: FrameIntent.for_frontend(intent.frame, manager, opts)}

  @spec buffer_versions(%{optional(Window.id()) => Window.t()}) :: %{
          optional(pid()) => non_neg_integer()
        }
  defp buffer_versions(windows) do
    Enum.reduce(windows, %{}, fn
      {_id,
       %Window{
         content: {:buffer, buffer},
         render_cache: %RenderCache{buffer_version: observed_version}
       }},
      acc
      when is_pid(buffer) and is_integer(observed_version) and observed_version >= 0 ->
        Map.update(acc, buffer, observed_version, &max(&1, observed_version))

      {_id, %Window{content: {:buffer, buffer}}}, acc when is_pid(buffer) ->
        Map.put_new(acc, buffer, 0)

      _, acc ->
        acc
    end)
  end
end
