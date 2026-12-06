defmodule MingaEditor.Shell.Traditional.ModelineInspection do
  @moduledoc "Opens the complete modeline facts in the existing focused hover document."

  alias Minga.RenderModel.UI.StatusBar.Segment
  alias MingaEditor.FocusTree
  alias MingaEditor.HoverPopup
  alias MingaEditor.Layout
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.State
  alias MingaEditor.StatusBar.Data

  @doc "Inspects the focused modeline without changing the selected buffer or editing mode."
  @spec open(State.t()) :: State.t()
  def open(state) do
    %{common: %{status: status}} =
      state |> Data.from_state() |> Data.with_modeline_segments(state.appearance.theme)

    %{left: left, right: right} = status.modeline_segments
    {row, col} = FocusTree.cursor_screen_pos(state, Layout.get(state))

    lines =
      [{[{"Modeline", :bold}], :header}] ++
        Enum.flat_map(left ++ right, &segment_lines/1) ++ pending_lines(status.pending_keys)

    popup = HoverPopup.from_parsed_lines(lines, row, col) |> HoverPopup.focus()

    popup =
      if state.frontend.capabilities.frontend_type == :tui do
        HoverPopup.fit_terminal(popup, state.frontend.terminal_viewport.cols)
      else
        popup
      end

    HoverPopupWorkflow.show(state, popup)
  end

  @spec segment_lines(Segment.t()) :: [MingaAgent.Markdown.parsed_line()]
  defp segment_lines(%Segment{label: label, text: text, key: key}) do
    label = if label == "", do: text, else: label
    description = if key == "", do: label, else: label <> " · " <> key
    plain_lines(description)
  end

  @spec pending_lines(String.t()) :: [MingaAgent.Markdown.parsed_line()]
  defp pending_lines(""), do: []
  defp pending_lines(keys), do: plain_lines("Pending keys: " <> keys)

  @spec plain_lines(String.t()) :: [MingaAgent.Markdown.parsed_line()]
  defp plain_lines(text) do
    for line <- String.split(text, "\n"), do: {[{line, :plain}], :text}
  end
end
