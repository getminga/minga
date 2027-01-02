defmodule MingaEditor.Shell.Traditional.ModelineInspection do
  @moduledoc "Opens complete modeline facts and their captured actions in the focused hover document."

  alias Minga.Buffer
  alias Minga.RenderModel.UI.StatusBar.Segment
  alias MingaEditor.FocusOwner
  alias MingaEditor.FocusTree
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.HoverPopup
  alias MingaEditor.Input.AgentHelp
  alias MingaEditor.Input.SessionDetails
  alias MingaEditor.Layout
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.Shell.Traditional.Modeline
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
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
  @type target :: occurrence() | {:notice, NoticeWorkflow.inspection()}

  @doc "Inspects the focused modeline without changing the selected buffer or editing mode."
  @spec open(State.t()) :: State.t()
  def open(state), do: open_rows(state, [])

  @doc "Opens both overflowed modeline facts and the notice offered by the painted More control."
  @spec open_with_notice(State.t(), String.t()) :: State.t()
  def open_with_notice(
        %{shell_runtime: %{state: %{modal: :none, whichkey: %{node: nil}}}} = state,
        target
      ) do
    case NoticeWorkflow.capture_presented(state, target) do
      {:ok, captured, state} ->
        row =
          {"Notice and next steps: " <> captured.message, :text, {:modeline, {:notice, captured}}}

        open_rows(state, [row])

      :stale ->
        state
    end
  end

  def open_with_notice(state, _target), do: state

  @spec open_rows(State.t(), [HoverPopup.modeline_row()]) :: State.t()
  defp open_rows(state, notice_rows) do
    source = HoverPopupWorkflow.dismiss(state)
    {segments, pending} = facts(source)
    {row, col} = FocusTree.cursor_screen_pos(source, Layout.get(source))

    rows =
      [{"Modeline", :header, nil}, {"Tab selects · Enter activates", :text, nil}] ++
        notice_rows ++ Enum.map(occurrences(segments), &segment_row/1) ++ pending_rows(pending)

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
  @spec activate(State.t(), HoverPopup.t(), target()) :: State.t()
  def activate(
        %{shell_runtime: %{state: %{modal: :none, whichkey: %{node: nil}, hover_popup: popup}}} =
          state,
        %HoverPopup{focused: true, modeline_origin: captured} = popup,
        target
      )
      when captured != nil do
    if FocusOwner.derive(state).surface == :hover_popup and not AgentHelp.active?(state) and
         not SessionDetails.active?(state) do
      source = HoverPopupWorkflow.dismiss(state)

      if source_live?(source, captured, target) do
        activate_target(state, source, target)
      else
        state
      end
    else
      state
    end
  end

  def activate(state, _popup, _occurrence), do: state

  @spec source_live?(State.t(), origin(), target()) :: boolean()
  defp source_live?(source, captured, target) do
    origin(source) == captured and
      case target do
        %{segment: %{target: target}} = occurrence when target != nil ->
          occurrence_live?(source, occurrence)

        {:notice, _inspection} ->
          true

        _ ->
          false
      end
  catch
    :exit, _gone -> false
  end

  @spec activate_target(State.t(), State.t(), target()) :: State.t()
  defp activate_target(_state, source, %{segment: %{target: target}}),
    do: GuiActionHandler.execute_modeline_target(source, target)

  defp activate_target(state, source, {:notice, captured}) do
    case NoticeWorkflow.open_inspection(source, captured) do
      :stale -> state
      {:ok, opened} -> opened
    end
  end

  @spec facts(State.t()) :: {[Segment.t()], String.t()}
  defp facts(state) do
    %Data{common: %{status: status}} = data = Data.from_state(state)

    %{left: left, right: right} =
      data
      |> Data.to_modeline_data()
      |> Modeline.ungrouped_gui_segments(state.appearance.theme)

    segments = left ++ right

    actions =
      case Enum.find(segments, &(&1.id == :change)) do
        %Segment{
          target: {:next_minga_change, window, buffer, version, sequence, revision, point} = next
        } =
            change
        when state.workspace.editing.mode == :normal ->
          for {id, label, command, action} <- [
                {:review_keep, "Keep", :keep_minga_change, :keep},
                {:review_reject, "Reject", :reject_minga_change, :reject},
                {:review_next, "Next", :next_minga_change, :next},
                {:review_diff, "Show Diff in the Act menu", :act_menu, :act}
              ] do
            %Segment{
              id: id,
              text: label,
              label: label,
              fg: change.fg,
              bg: change.bg,
              key: MingaEditor.Shell.Traditional.InFileReview.source_key(state, command),
              target:
                if(action == :next,
                  do: next,
                  else:
                    {:in_file_review, action, window, buffer, version, sequence, revision, point}
                )
            }
          end

        _other ->
          []
      end

    {before, after_change} = Enum.split_while(segments, &(&1.id != :change))

    segments =
      case after_change do
        [change | rest] -> before ++ [change | actions] ++ rest
        [] -> segments
      end

    {segments, status.pending_keys}
  end

  @doc "Captures the current source context for an exact inspected action."
  @spec origin(State.t()) :: origin()
  def origin(state) do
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
