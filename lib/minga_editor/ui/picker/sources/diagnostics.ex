defmodule MingaEditor.UI.Picker.Sources.Diagnostics do
  @moduledoc """
  Picker source for listing buffer diagnostics.

  Shows diagnostics for the current buffer with their severity, location and message. Each location belongs to the buffer that supplied it.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.LocationSource
  alias MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.LSP.SyncServer

  @unavailable "Diagnostic location is no longer available"

  @impl true
  @spec title() :: String.t()
  def title, do: "Diagnostics"

  @impl true
  @spec row_layout() :: Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: Source.label_style()
  def label_style, do: :proportional

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "jump"

  @impl true
  @spec opens_in_window?() :: boolean()
  def opens_in_window?, do: true

  @doc "Opens the diagnostics list for the active buffer, even when it has nothing to report."
  @spec open(MingaEditor.State.t()) :: MingaEditor.State.t()
  def open(state),
    do: MingaEditor.PickerUI.open(state, __MODULE__, %{buffer: state.workspace.buffers.active})

  @doc """
  With nothing to report, says so and whether a language server checks the file, then offers to restart it or install one, and to show what ran.
  """
  @impl true
  @spec empty(Empty.request()) :: Empty.t()
  def empty(%{query: query, total: total} = request) do
    checked? = checked?(request)

    %Empty{
      typing?: total > 0,
      title: empty_title(String.trim(query)),
      why:
        if(checked?,
          do: "Its language server reports nothing.",
          else: "No language server checks this file."
        ),
      rows: [first_step(checked?), Empty.command_row(:lsp_info, "Show what ran")]
    }
  end

  @spec empty_title(String.t()) :: String.t()
  defp empty_title(""), do: "No problems in this file."
  defp empty_title(query), do: "No problem matches #{Empty.quoted(query)}."

  @spec checked?(Empty.request()) :: boolean()
  defp checked?(%{context: %{buffer: buf}}) when is_pid(buf),
    do: SyncServer.clients_for_buffer(buf) != []

  defp checked?(_request), do: false

  @spec first_step(boolean()) :: Item.t()
  defp first_step(true), do: Empty.command_row(:lsp_restart, "Check again")
  defp first_step(false), do: Empty.command_row(:tool_manage, "Install a language server")

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{buffers: %{active: buf}}) when is_pid(buf) do
    buf
    |> Buffer.file_path()
    |> candidates_for_path(buf)
  end

  def candidates(_state), do: []

  @spec candidates_for_path(String.t() | nil, pid()) :: [Item.t()]
  defp candidates_for_path(nil, _buf), do: []

  defp candidates_for_path(path, buf) do
    path
    |> SyncServer.path_to_uri()
    |> Diagnostics.for_uri()
    |> format_candidates(buf)
  end

  @spec format_candidates([Diagnostic.t()], pid()) :: [Item.t()]
  defp format_candidates(diagnostics, buf) do
    needed =
      for %Diagnostic{encoding: encoding, range: %{start_line: line}} <- diagnostics,
          encoding != :utf8,
          into: MapSet.new(),
          do: line

    lines =
      if MapSet.size(needed) == 0, do: %{}, else: Buffer.lines_at(buf, MapSet.to_list(needed))

    Enum.map(diagnostics, &format_candidate(&1, lines, buf))
  end

  @spec format_candidate(Diagnostic.t(), %{non_neg_integer() => String.t()}, pid()) :: Item.t()
  defp format_candidate(diag, lines, buf) do
    {line, byte_col} = Diagnostic.start_position(diag, Map.get(lines, diag.range.start_line, ""))
    display_line = line + 1
    display_col = byte_col + 1
    location = "#{display_line}:#{display_col}"
    source = if is_binary(diag.source) and diag.source != "", do: diag.source
    description = if source, do: "#{location} · #{source}", else: location

    search_text =
      [location, source, severity_search_words(diag.severity)]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" ")

    %Item{
      id: {buf, line, byte_col},
      label: diag.message,
      description: description,
      status: severity_status(diag.severity),
      search_text: search_text
    }
  end

  @impl true
  @spec selection_disposition(Item.t(), term()) ::
          MingaEditor.UI.Picker.Source.selection_disposition()
  def selection_disposition(%Item{id: {buffer, _line, _col}}, _context) do
    if Process.alive?(buffer), do: :accept, else: {:reject, @unavailable}
  end

  def selection_disposition(%Item{id: {:next_step, _}}, _context), do: :accept

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:next_step, _step}} = item, state), do: Empty.run_command(item, state)

  def on_select(%Item{id: {buf, line, col}}, %{workspace: %{buffers: %{active: buf}}} = state) do
    :ok = Buffer.move_to(buf, {line, col})
    %{state | workspace: MingaEditor.Session.State.mark_authoritative_scroll(state.workspace)}
  catch
    :exit, {reason, {GenServer, :call, [^buf | _]}} when reason in [:normal, :noproc] ->
      unavailable(state)
  end

  def on_select(%Item{id: {_buf, _line, _col}}, state), do: unavailable(state)

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(%Item{id: {buf, _line, _col}}) when is_pid(buf),
    do: LocationSource.location_actions()

  def actions(_item), do: []

  @impl true
  @spec on_action(term(), Item.t(), term()) :: term()
  def on_action(:open, item, state), do: on_select(item, state)

  def on_action(:open_split, item, state) do
    state
    |> Source.split_vertical_focused()
    |> then(&on_select(item, &1))
  end

  def on_action(:copy_location, %Item{id: {buf, line, _col}}, state) when is_pid(buf) do
    path =
      try do
        Buffer.file_path(buf) || Buffer.buffer_name(buf)
      catch
        :exit, _ -> nil
      end

    LocationSource.copy_location(state, path, line + 1)
  end

  def on_action(_action, _item, state), do: state

  @impl true
  @spec action_disposition(term(), Item.t()) :: Source.action_disposition()
  def action_disposition(action, item), do: LocationSource.action_disposition(action, item)

  @spec unavailable(MingaEditor.State.t()) :: MingaEditor.State.t()
  defp unavailable(state),
    do: MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, @unavailable)

  @spec severity_status(Diagnostic.severity()) :: Status.t()
  defp severity_status(:error), do: Status.new(:error, "error")
  defp severity_status(:warning), do: Status.new(:warn, "warn")
  defp severity_status(:info), do: Status.new(:neutral, "info")
  defp severity_status(:hint), do: Status.new(:neutral, "hint")

  @spec severity_search_words(Diagnostic.severity()) :: String.t()
  defp severity_search_words(:error), do: "error"
  defp severity_search_words(:warning), do: "warning warn"
  defp severity_search_words(:info), do: "info"
  defp severity_search_words(:hint), do: "hint"
end
