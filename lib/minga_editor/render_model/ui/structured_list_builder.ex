defmodule MingaEditor.RenderModel.UI.StructuredListBuilder do
  @moduledoc "Projects Diagnostics and Quickfix drawers into the shared `Minga.RenderModel.UI.StructuredList` semantic model."

  alias Minga.RenderModel.UI.{EmptyList, StructuredList}
  alias Minga.RenderModel.UI.EmptyList.Action
  alias Minga.RenderModel.UI.StructuredList.{Hint, Row}
  alias MingaEditor.Quickfix
  alias MingaEditor.Shell.Traditional.DiagnosticsDrawer, as: DiagnosticsOffer
  alias MingaEditor.Shell.Traditional.QuickfixDrawer

  # Surface flags (`docs/protocol_schema.toml`, `gui_structured_list`).
  @flag_requires_focus_for_hit_testing 0x01
  @flag_selection_only_when_focused 0x02
  @flag_show_current_arrow 0x04

  # Row flags (`docs/protocol_schema.toml`, `structured_list_row`).
  @row_title_accent 0x01
  @row_title_truncate_head 0x02
  @row_tinted 0x04
  @row_edge_mark 0x08

  @diagnostics_close %Hint{
    key: "q",
    label: "close",
    action_id: "close",
    accessibility_label: "Close Diagnostics"
  }
  @diagnostics_focused_hints [
    %Hint{key: "j/k", label: "move"},
    %Hint{key: "↩", label: "open"},
    @diagnostics_close
  ]

  @quickfix_hints [
    %Hint{key: "↩", label: "jump"},
    %Hint{key: "]q [q", label: "next / prev"},
    %Hint{key: "q", label: "close", action_id: "close", accessibility_label: "Close Quickfix"}
  ]

  @doc "Builds the Diagnostics structured list, or its hidden state when no offer is on screen."
  @spec build_diagnostics(DiagnosticsOffer.t() | nil, boolean()) :: StructuredList.t()
  def build_diagnostics(nil, _focused?), do: StructuredList.hidden(:diagnostics)

  def build_diagnostics(drawer, focused?) do
    {offer, rows} = DiagnosticsOffer.publication(drawer)

    %StructuredList{
      surface_id: :diagnostics,
      placement: :drawer,
      offer: offer,
      focused?: focused?,
      flags: @flag_requires_focus_for_hit_testing,
      selected_id: DiagnosticsOffer.selected(drawer) || 0,
      current_id: 0,
      title: "Diagnostics",
      hints: if(focused?, do: @diagnostics_focused_hints, else: [@diagnostics_close]),
      empty: diagnostics_empty(DiagnosticsOffer.recovery(drawer)),
      rows: diagnostic_rows(rows)
    }
  end

  @doc "Builds the Quickfix structured list, or its hidden state when it is not showing."
  @spec build_quickfix(QuickfixDrawer.t() | nil, Quickfix.t(), boolean()) :: StructuredList.t()
  def build_quickfix(nil, _list, _focused?), do: StructuredList.hidden(:quickfix)
  def build_quickfix(_drawer, %Quickfix{id: 0}, _focused?), do: StructuredList.hidden(:quickfix)

  def build_quickfix(drawer, %Quickfix{} = list, focused?) do
    %StructuredList{
      surface_id: :quickfix,
      placement: :drawer,
      offer: list.id,
      focused?: focused?,
      flags: Bitwise.bor(@flag_selection_only_when_focused, @flag_show_current_arrow),
      selected_id: row_id(QuickfixDrawer.selected(drawer, list)) || 0,
      current_id: row_id(list.current) || 0,
      title: quickfix_title(list),
      hints: @quickfix_hints,
      empty: nil,
      rows: quickfix_rows(Quickfix.labels(list))
    }
  end

  @spec diagnostic_rows(tuple()) :: [Row.t()]
  defp diagnostic_rows(entries), do: diagnostic_rows(entries, tuple_size(entries) - 1, [])

  @spec diagnostic_rows(tuple(), integer(), [Row.t()]) :: [Row.t()]
  defp diagnostic_rows(_entries, -1, acc), do: acc

  defp diagnostic_rows(entries, index, acc) do
    {id, {line, col}, severity, message, producer} = elem(entries, index)

    flags =
      if severity in [:error, :warning] do
        Bitwise.bor(@row_tinted, @row_edge_mark)
      else
        0
      end

    row = %Row{
      id: id,
      glyph: severity,
      tone: severity,
      flags: flags,
      title: message,
      subtitle: "",
      badge: producer || "",
      meta: "#{line + 1}:#{col + 1}"
    }

    diagnostic_rows(entries, index - 1, [row | acc])
  end

  @spec diagnostics_empty(DiagnosticsOffer.recovery() | nil) :: EmptyList.t() | nil
  defp diagnostics_empty(nil), do: nil

  defp diagnostics_empty({title, why, choices, selected}) do
    actions =
      Enum.map(choices, fn {command, label} ->
        key = if command == :lsp_restart, do: "r", else: ""
        %Action{id: Atom.to_string(command), label: label, key: key}
      end)

    %EmptyList{title: title, why: why, actions: actions, selected: selected}
  end

  @spec quickfix_title(Quickfix.t()) :: String.t()
  defp quickfix_title(%Quickfix{origin: ""} = list), do: "Quickfix #{Quickfix.size(list)}"

  defp quickfix_title(%Quickfix{origin: origin} = list),
    do: "Quickfix #{Quickfix.size(list)} · from #{origin}"

  @spec quickfix_rows(tuple()) :: [Row.t()]
  defp quickfix_rows(entries) do
    flags = Bitwise.bor(@row_title_accent, @row_title_truncate_head)

    entries
    |> Tuple.to_list()
    |> Enum.with_index(1)
    |> Enum.map(fn {{location, text}, id} ->
      %Row{
        id: id,
        glyph: :none,
        tone: :accent,
        flags: flags,
        title: location,
        subtitle: text,
        badge: "",
        meta: ""
      }
    end)
  end

  @spec row_id(non_neg_integer() | nil) :: pos_integer() | nil
  defp row_id(nil), do: nil
  defp row_id(index), do: index + 1
end
