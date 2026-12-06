defmodule MingaEditor.Shell.Traditional.ModelineInspection do
  @moduledoc "Opens complete modeline facts and their captured actions in the focused hover document."

  alias Minga.Buffer
  alias Minga.RenderModel.UI.StatusBar.Segment
  alias MingaEditor.FocusOwner
  alias MingaEditor.FocusTree
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.HoverPopup
  alias MingaEditor.Input.AgentHelp
  alias MingaEditor.Layout
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.Tab
  alias MingaEditor.StatusBar.Data
  alias MingaEditor.Window

  @type origin :: %{
          tab: Tab.id() | nil,
          window: {Window.id(), Window.Content.t()} | nil,
          focus: Minga.RenderModel.UI.FocusOwner.t(),
          buffer: pid() | nil,
          cursor: Buffer.position() | nil,
          editing: tuple()
        }
  @type occurrence :: %{segment: Segment.t(), ordinal: non_neg_integer()}

  @doc "Inspects the focused modeline without changing the selected buffer or editing mode."
  @spec open(State.t()) :: State.t()
  def open(state) do
    source = HoverPopupWorkflow.dismiss(state)
    {segments, pending} = facts(source)
    {row, col} = FocusTree.cursor_screen_pos(source, Layout.get(source))

    rows =
      [{"Modeline", :header, nil}, {"Tab selects · Enter activates", :text, nil}] ++
        Enum.map(occurrences(segments), &segment_row/1) ++ pending_rows(pending)

    popup = HoverPopup.from_modeline_rows(rows, origin(source), row, col)

    popup =
      if state.frontend.capabilities.frontend_type == :tui do
        HoverPopup.fit_terminal(popup, state.frontend.terminal_viewport.cols)
      else
        popup
      end

    HoverPopupWorkflow.show(state, popup)
  end

  @doc "Admits an inspected action against the original focused surface and occurrence, then executes only the captured typed target."
  @spec activate(State.t(), HoverPopup.t(), occurrence()) :: State.t()
  def activate(
        %{shell_runtime: %{state: %{modal: :none, whichkey: %{node: nil}, hover_popup: popup}}} =
          state,
        %HoverPopup{focused: true, modeline_origin: captured} = popup,
        %{segment: %{target: target}} = occurrence
      )
      when captured != nil and target != nil do
    if FocusOwner.derive(state).surface == :hover_popup and not AgentHelp.active?(state) do
      source = HoverPopupWorkflow.dismiss(state)

      if source_live?(source, captured, occurrence) do
        GuiActionHandler.execute_modeline_target(source, target)
      else
        state
      end
    else
      state
    end
  end

  def activate(state, _popup, _occurrence), do: state

  @spec source_live?(State.t(), origin(), occurrence()) :: boolean()
  defp source_live?(source, captured, occurrence) do
    origin(source) == captured and occurrence_live?(source, occurrence)
  catch
    :exit, _gone -> false
  end

  @spec facts(State.t()) :: {[Segment.t()], String.t()}
  defp facts(state) do
    %{common: %{status: status}} =
      state |> Data.from_state() |> Data.with_modeline_segments(state.appearance.theme)

    %{left: left, right: right} = status.modeline_segments
    {left ++ right, status.pending_keys}
  end

  @spec origin(State.t()) :: origin()
  defp origin(state) do
    tab =
      case Runtime.active_tab(state.shell_runtime) do
        %Tab{id: id} -> id
        nil -> nil
      end

    window =
      case SessionState.active_window_struct(state.workspace) do
        %Window{id: id, content: content} -> {id, content}
        nil -> nil
      end

    buffer = state.workspace.buffers.active
    cursor = if is_pid(buffer), do: Buffer.cursor(buffer)
    %{mode: mode, mode_state: mode_state} = state.workspace.editing

    %{
      tab: tab,
      window: window,
      focus: FocusOwner.derive(state),
      buffer: buffer,
      cursor: cursor,
      editing:
        {state.interaction.editing_model, mode, Map.get(mode_state, :visual_anchor),
         Map.get(mode_state, :visual_type)}
    }
  end

  @spec identity(Segment.t()) :: tuple()
  defp identity(segment),
    do: {segment.id, segment.text, segment.label, segment.key, segment.target}

  @spec occurrences([Segment.t()]) :: [occurrence()]
  defp occurrences(segments) do
    {rows, _counts} =
      Enum.map_reduce(segments, %{}, fn segment, counts ->
        identity = identity(segment)
        ordinal = Map.get(counts, identity, 0)
        {%{segment: segment, ordinal: ordinal}, Map.put(counts, identity, ordinal + 1)}
      end)

    rows
  end

  @spec occurrence_live?(State.t(), occurrence()) :: boolean()
  defp occurrence_live?(state, %{segment: captured, ordinal: ordinal}) do
    {segments, _pending} = facts(state)
    identity = identity(captured)
    Enum.count(segments, &(identity(&1) == identity)) > ordinal
  end

  @spec segment_row(occurrence()) :: HoverPopup.modeline_row()
  defp segment_row(
         %{segment: %Segment{label: label, text: text, key: key, target: target}} = occurrence
       ) do
    label = if label == "", do: text, else: label
    description = if key == "", do: label, else: label <> " · " <> key

    description =
      if String.trim(description) == "" and is_atom(target) and target != nil,
        do: Atom.to_string(target),
        else: description

    destination = if target != nil, do: {:modeline, occurrence}
    {description, :text, destination}
  end

  @spec pending_rows(String.t()) :: [HoverPopup.modeline_row()]
  defp pending_rows(""), do: []
  defp pending_rows(keys), do: [{"Pending keys: " <> keys, :text, nil}]
end
