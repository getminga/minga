defmodule MingaEditor.Control.Inspect do
  @moduledoc """
  Frontend-agnostic bounded semantic inspection for live editor state.

  Produces revision-scoped, paginated snapshots of tabs, panes, viewports,
  cursors, active pickers, and presentation observations without serializing
  unbounded buffer content.
  """

  alias Minga.Buffer
  alias Minga.Buffer.CursorContext
  alias Minga.Buffer.InspectionSnapshot
  alias Minga.Core.PositionEncoding
  alias Minga.Frontend.Protocol.Encoding
  alias MingaEditor.Control
  alias MingaEditor.NativeIPC.NativePresentationObservation
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Picker
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.Viewport
  alias MingaEditor.Window

  @max_tabs 8
  @max_panes 8
  @max_viewport_lines 8
  @max_line_bytes 256
  @default_choice_page 25
  @max_choice_page 25

  @type inspect_error ::
          :invalid_inspect_request
          | :invalid_continuation
          | :stale_continuation
          | :inspection_changed

  @type continuation_cursor ::
          :first
          | {:tabs, non_neg_integer()}
          | {:panes, pos_integer(), non_neg_integer()}
          | {:picker, non_neg_integer()}

  @doc "Returns the bounded pagination and truncation limits enforced by inspection."
  @spec limits() :: map()
  def limits do
    %{
      maximum_tabs: @max_tabs,
      maximum_panes: @max_panes,
      maximum_viewport_lines_per_pane: @max_viewport_lines,
      maximum_line_bytes: @max_line_bytes,
      default_picker_choice_page: @default_choice_page,
      maximum_picker_choice_page: @max_choice_page
    }
  end

  @doc "Returns a revision-scoped bounded inspection of authoritative BEAM editor state and presentation evidence."
  @spec inspect(EditorState.t(), String.t(), String.t() | nil, pos_integer()) ::
          {:ok, map()} | {:error, inspect_error()}
  def inspect(state, scope_id, continuation \\ nil, choice_limit \\ @default_choice_page)

  def inspect(%EditorState{} = state, scope_id, continuation, choice_limit)
      when is_binary(scope_id) and (is_nil(continuation) or is_binary(continuation)) and
             is_integer(choice_limit) and choice_limit > 0 do
    inspect_consistent(state, scope_id, continuation, choice_limit, 2)
  end

  def inspect(%EditorState{}, _scope_id, _continuation, _choice_limit),
    do: {:error, :invalid_inspect_request}

  @spec inspect_consistent(
          EditorState.t(),
          String.t(),
          String.t() | nil,
          pos_integer(),
          non_neg_integer()
        ) ::
          {:ok, map()}
          | {:error, :invalid_continuation | :stale_continuation | :inspection_changed}
  defp inspect_consistent(state, scope_id, continuation, choice_limit, retries) do
    tab_bar = Control.tab_bar(state)
    revision = inspection_revision(state, scope_id, tab_bar)

    with {:ok, cursor} <- continuation_cursor(continuation, revision) do
      limit = min(max(choice_limit, 1), @max_choice_page)

      {tabs, pane_count, tabs_truncated?, panes_truncated?, continuations} =
        inspect_tabs(state, scope_id, tab_bar, revision, cursor)

      picker = inspect_picker(state, scope_id, revision, picker_offset(cursor), limit)

      inspection = %{
        "revision" => Integer.to_string(revision),
        "freshness" => %{
          "scope" => "core_instance",
          "continuation_revision" => Integer.to_string(revision)
        },
        "authoritative" => %{
          "active_tab_id" => Control.active_tab_id(tab_bar),
          "active_pane_id" => state.workspace.windows.active,
          "tabs" => tabs,
          "picker" => picker
        },
        "presented" => presented_state(state),
        "continuations" => Map.put(continuations, "picker_choices", picker_continuation(picker)),
        "truncation" => %{
          "tabs" => tabs_truncated?,
          "panes" => panes_truncated?,
          "pane_count" => pane_count,
          "picker_choices" => picker_truncated?(picker)
        }
      }

      finish_consistent_inspection(
        inspection,
        state,
        scope_id,
        tab_bar,
        revision,
        continuation,
        choice_limit,
        retries
      )
    end
  end

  @spec inspect_tabs(
          EditorState.t(),
          String.t(),
          TabBar.t() | nil,
          non_neg_integer(),
          continuation_cursor()
        ) :: {[map()], non_neg_integer(), boolean(), boolean(), map()}
  defp inspect_tabs(_state, _scope_id, nil, _revision, _cursor),
    do: {[], 0, false, false, %{"tabs" => nil, "panes" => %{}}}

  defp inspect_tabs(state, scope_id, %TabBar{} = tab_bar, revision, cursor) do
    active_id = Control.active_tab_id(tab_bar)
    {visible_tabs, tab_offset} = visible_tabs(tab_bar.tabs, cursor)

    {tabs, pane_count, panes_truncated?, pane_continuations} =
      Enum.reduce(visible_tabs, {[], 0, false, %{}}, fn
        tab, {tabs, count, truncated?, continuations} ->
          remaining = max(@max_panes - count, 0)
          windows = Control.windows_for_tab(state, tab, active_id)
          pane_offset = pane_offset(cursor, tab.id)

          {pane_maps, total_panes} =
            inspect_panes(
              scope_id,
              tab.id,
              windows,
              pane_offset,
              remaining,
              tab.id == active_id
            )

          next_pane_offset = pane_offset + length(pane_maps)
          pane_truncated? = next_pane_offset < total_panes

          pane_continuation =
            if pane_truncated?,
              do: encode_continuation(revision, :panes, tab.id, next_pane_offset),
              else: nil

          tab_map = %{
            "id" => tab.id,
            "target_token" => encode_token(Control.tab_token(scope_id, tab.id)),
            "kind" => Atom.to_string(tab.kind),
            "label" => bounded_string(tab.label),
            "active" => tab.id == active_id,
            "active_pane_id" => active_pane_id(windows),
            "panes" => pane_maps,
            "panes_truncated" => pane_truncated?,
            "pane_continuation" => pane_continuation
          }

          continuations = Map.put(continuations, Integer.to_string(tab.id), pane_continuation)

          {
            [tab_map | tabs],
            count + length(pane_maps),
            truncated? or pane_truncated?,
            continuations
          }
      end)

    {tabs_truncated?, tab_continuation} =
      tab_continuation(cursor, tab_bar.tabs, tab_offset, length(visible_tabs), revision)

    {
      Enum.reverse(tabs),
      pane_count,
      tabs_truncated?,
      panes_truncated?,
      %{"tabs" => tab_continuation, "panes" => pane_continuations}
    }
  end

  @spec inspect_panes(
          String.t(),
          Tab.id(),
          Windows.t() | nil,
          non_neg_integer(),
          non_neg_integer(),
          boolean()
        ) ::
          {[map()], non_neg_integer()}
  defp inspect_panes(_scope_id, _tab_id, nil, _offset, _limit, _tab_active?), do: {[], 0}

  defp inspect_panes(scope_id, tab_id, %Windows{} = windows, offset, limit, tab_active?) do
    entries = windows.map |> Enum.sort_by(&elem(&1, 0))

    maps =
      entries
      |> Enum.slice(offset, limit)
      |> Enum.map(fn {_id, window} ->
        inspect_pane(scope_id, tab_id, windows.active, window, tab_active?)
      end)

    {maps, length(entries)}
  end

  @spec visible_tabs([Tab.t()], continuation_cursor()) :: {[Tab.t()], non_neg_integer()}
  defp visible_tabs(tabs, {:panes, tab_id, _offset}) do
    {Enum.filter(tabs, &(&1.id == tab_id)), 0}
  end

  defp visible_tabs(tabs, {:tabs, offset}),
    do: {Enum.slice(tabs, offset, @max_tabs), offset}

  defp visible_tabs(tabs, _cursor), do: {Enum.take(tabs, @max_tabs), 0}

  @spec pane_offset(continuation_cursor(), Tab.id()) :: non_neg_integer()
  defp pane_offset({:panes, tab_id, offset}, tab_id), do: offset
  defp pane_offset(_cursor, _tab_id), do: 0

  @spec tab_continuation(
          continuation_cursor(),
          [Tab.t()],
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {boolean(), String.t() | nil}
  defp tab_continuation({:panes, _tab_id, _pane_offset}, _tabs, _tab_offset, _count, _revision),
    do: {false, nil}

  defp tab_continuation(_cursor, tabs, offset, count, revision) do
    next_offset = offset + count
    truncated? = next_offset < length(tabs)
    continuation = if truncated?, do: encode_continuation(revision, :tabs, 0, next_offset)
    {truncated?, continuation}
  end

  @spec inspect_pane(String.t(), Tab.id(), pos_integer(), Window.t(), boolean()) :: map()
  defp inspect_pane(scope_id, tab_id, active_pane_id, %Window{} = window, tab_active?) do
    active? = window.id == active_pane_id
    {buffer, viewport} = inspect_window(scope_id, window, tab_active? and active?)

    %{
      "id" => window.id,
      "target_token" => encode_token(Control.pane_token(scope_id, tab_id, window)),
      "active" => active?,
      "viewport" => viewport,
      "buffer" => buffer
    }
  end

  @spec inspect_window(String.t(), Window.t(), boolean()) :: {map(), map()}
  defp inspect_window(
         scope_id,
         %Window{content: {:buffer, buffer}, viewport: viewport} = window,
         active?
       ) do
    line_limit = min(max(viewport.rows - viewport.reserved, 1), @max_viewport_lines)
    cursor_source = if active?, do: :live, else: window.cursor
    snapshot = Buffer.inspection_snapshot(buffer, viewport.top, line_limit, cursor_source)

    if MingaEditor.LiveDefinitionWorkflow.private_buffer?(buffer) do
      {%{"kind" => "buffer", "available" => false}, empty_viewport(viewport)}
    else
      {inspect_buffer(scope_id, buffer, snapshot),
       inspect_buffer_viewport(viewport, snapshot, line_limit)}
    end
  catch
    :exit, _reason ->
      {%{"kind" => "buffer", "available" => false},
       %{"available" => false, "lines" => [], "truncated" => false}}
  end

  defp inspect_window(_scope_id, %Window{content: {kind, _value}, viewport: viewport}, _active?),
    do: {%{"kind" => Atom.to_string(kind)}, empty_viewport(viewport)}

  defp inspect_window(_scope_id, %Window{viewport: viewport}, _active?),
    do: {%{"kind" => "unknown"}, empty_viewport(viewport)}

  @spec inspect_buffer(String.t(), pid(), InspectionSnapshot.t()) :: map()
  defp inspect_buffer(scope_id, buffer, %InspectionSnapshot{} = snapshot) do
    {line, byte_column} = snapshot.cursor
    external = PositionEncoding.to_lsp({line, byte_column}, snapshot.cursor_line_text, :utf16)

    %{
      "kind" => "buffer",
      "id" => encode_token(Control.buffer_target_token(scope_id, buffer, snapshot.sequence)),
      "revision" => snapshot.version,
      "sequence" => snapshot.sequence,
      "name" => bounded_string(snapshot.display_name),
      "path" => snapshot.file_path,
      "line_count" => snapshot.line_count,
      "cursor" => %{"line" => external["line"] + 1, "column" => external["character"]}
    }
  end

  @spec inspect_buffer_viewport(Viewport.t(), InspectionSnapshot.t(), pos_integer()) :: map()
  defp inspect_buffer_viewport(viewport, snapshot, line_limit) do
    lines = snapshot.viewport_lines

    %{
      "start_line" => snapshot.viewport_start + 1,
      "left_column" => viewport.left,
      "lines" => Enum.map(lines, &bounded_line/1),
      "truncated" =>
        length(lines) == line_limit and snapshot.line_count > viewport.top + line_limit
    }
  end

  @spec empty_viewport(Viewport.t()) :: map()
  defp empty_viewport(viewport) do
    %{
      "start_line" => viewport.top + 1,
      "left_column" => viewport.left,
      "lines" => [],
      "truncated" => false
    }
  end

  @spec inspect_picker(
          EditorState.t(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          pos_integer()
        ) :: map() | nil
  defp inspect_picker(state, scope_id, revision, offset, limit) do
    case Control.current_picker(state) do
      {:ok, %Picker{source: MingaEditor.UI.Picker.ReviewCheckSource}} ->
        nil

      {:ok, %Picker{activation_offer: offer, picker: picker}} ->
        surface = Control.picker_surface(state)
        choices = picker_choices(offer, surface)
        page = Enum.slice(choices, offset, limit)
        next_offset = offset + length(page)
        truncated? = next_offset < length(choices)

        %{
          "target_token" =>
            encode_token(Control.picker_token(scope_id, offer.generation, surface)),
          "generation" => offer.generation,
          "title" => if(picker, do: bounded_string(picker.title), else: ""),
          "query" => if(picker, do: bounded_string(picker.query), else: ""),
          "choice_offset" => offset,
          "choices" => page,
          "truncated" => truncated?,
          "continuation" =>
            if(truncated?, do: encode_continuation(revision, :picker, 0, next_offset), else: nil)
        }

      {:error, :picker_not_open} ->
        nil
    end
  end

  @spec picker_offset(continuation_cursor()) :: non_neg_integer()
  defp picker_offset({:picker, offset}), do: offset
  defp picker_offset(_cursor), do: 0

  @spec picker_continuation(map() | nil) :: String.t() | nil
  defp picker_continuation(%{"continuation" => continuation}), do: continuation
  defp picker_continuation(nil), do: nil

  @spec picker_truncated?(map() | nil) :: boolean()
  defp picker_truncated?(%{"truncated" => truncated?}), do: truncated?
  defp picker_truncated?(nil), do: false

  @spec picker_choices(ActivationOffer.t(), Control.picker_surface()) :: [map()]
  defp picker_choices(offer, :items) do
    for {activation_id, _index, item} <- ActivationOffer.offered_items(offer),
        not Item.native_only?(item),
        do: choice_map("item", activation_id, item)
  end

  defp picker_choices(_offer, {:menu, _menu, model, item}) do
    if Item.native_only?(item) do
      []
    else
      Enum.map(model.lead ++ model.rows, fn row ->
        choice_map("action", row.id, item) |> Map.put("action", bounded_string(row.label))
      end)
    end
  end

  @spec choice_map(String.t(), pos_integer(), Item.t()) :: map()
  defp choice_map(kind, activation_id, %Item{} = item) do
    %{
      "kind" => kind,
      "activation_id" => activation_id,
      "label" => bounded_string(item.label),
      "description" => bounded_string(item.description),
      "annotation" =>
        if(is_binary(item.annotation), do: bounded_string(item.annotation), else: nil),
      "active" => item.active
    }
  end

  @spec active_pane_id(Windows.t() | nil) :: pos_integer() | nil
  defp active_pane_id(%Windows{active: id}), do: id
  defp active_pane_id(nil), do: nil

  @spec inspection_revision(EditorState.t(), String.t(), TabBar.t() | nil) :: non_neg_integer()
  defp inspection_revision(state, scope_id, tab_bar) do
    tabs =
      case tab_bar do
        %TabBar{} = value ->
          Enum.map(value.tabs, fn tab ->
            windows = Control.windows_for_tab(state, tab, value.active_id)
            {tab.id, tab.kind, tab.label, window_revision(scope_id, windows)}
          end)

        nil ->
          []
      end

    picker_identity =
      case Control.current_picker(state) do
        {:ok, %Picker{activation_offer: offer}} ->
          Control.picker_token(scope_id, offer.generation, Control.picker_surface(state))

        {:error, :picker_not_open} ->
          nil
      end

    render_revision =
      RenderCorrelation.latest_intent_revision(state.render.render_correlation)

    Control.token(scope_id, :inspection, [
      render_revision,
      Control.active_tab_id(tab_bar),
      tabs,
      picker_identity,
      state.frontend.native_presentation
    ])
  end

  @spec window_revision(String.t(), Windows.t() | nil) :: term()
  defp window_revision(_scope_id, nil), do: []

  defp window_revision(scope_id, %Windows{} = windows) do
    entries =
      windows.map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {id, window} ->
        {id, Control.window_content_identity(scope_id, window), window.viewport, window.cursor,
         content_revision(window)}
      end)

    {windows.active, entries}
  end

  @spec content_revision(Window.t()) ::
          {{non_neg_integer(), Minga.Buffer.ChangeLog.sequence()}, Minga.Buffer.position()} | nil
  defp content_revision(%Window{content: {:buffer, buffer}}) do
    context = Buffer.cursor_context(buffer)
    {{context.version, context.sequence}, CursorContext.position(context)}
  catch
    :exit, _reason -> nil
  end

  defp content_revision(%Window{}), do: nil

  @spec continuation_cursor(String.t() | nil, non_neg_integer()) ::
          {:ok, continuation_cursor()}
          | {:error, :invalid_continuation | :stale_continuation}
  defp continuation_cursor(nil, _revision), do: {:ok, :first}

  defp continuation_cursor(continuation, revision) do
    with {:ok, decoded} <- Base.url_decode64(continuation, padding: false),
         [encoded_revision, scope, encoded_owner, encoded_offset] <- String.split(decoded, ":"),
         {parsed_revision, ""} <- Integer.parse(encoded_revision),
         {owner, ""} when owner >= 0 <- Integer.parse(encoded_owner),
         {offset, ""} when offset >= 0 <- Integer.parse(encoded_offset) do
      if parsed_revision == revision,
        do: decode_continuation_cursor(scope, owner, offset),
        else: {:error, :stale_continuation}
    else
      _failure -> {:error, :invalid_continuation}
    end
  end

  @spec decode_continuation_cursor(String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, continuation_cursor()} | {:error, :invalid_continuation}
  defp decode_continuation_cursor("tabs", _owner, offset), do: {:ok, {:tabs, offset}}

  defp decode_continuation_cursor("panes", owner, offset) when owner > 0,
    do: {:ok, {:panes, owner, offset}}

  defp decode_continuation_cursor("picker", _owner, offset), do: {:ok, {:picker, offset}}
  defp decode_continuation_cursor(_scope, _owner, _offset), do: {:error, :invalid_continuation}

  @spec encode_continuation(
          non_neg_integer(),
          :tabs | :panes | :picker,
          non_neg_integer(),
          non_neg_integer()
        ) :: String.t()
  defp encode_continuation(revision, scope, owner, offset) do
    Base.url_encode64("#{revision}:#{scope}:#{owner}:#{offset}", padding: false)
  end

  @spec finish_consistent_inspection(
          map(),
          EditorState.t(),
          String.t(),
          TabBar.t() | nil,
          non_neg_integer(),
          String.t() | nil,
          pos_integer(),
          non_neg_integer()
        ) :: {:ok, map()} | {:error, :stale_continuation | :inspection_changed}
  defp finish_consistent_inspection(
         inspection,
         state,
         scope_id,
         tab_bar,
         revision,
         continuation,
         choice_limit,
         retries
       ) do
    case inspection_revision(state, scope_id, tab_bar) do
      ^revision ->
        {:ok, inspection}

      _changed when is_binary(continuation) ->
        {:error, :stale_continuation}

      _changed when retries > 0 ->
        inspect_consistent(state, scope_id, nil, choice_limit, retries - 1)

      _changed ->
        {:error, :inspection_changed}
    end
  end

  @spec presented_state(EditorState.t()) :: map()
  defp presented_state(%EditorState{
         frontend: %{native_presentation: %NativePresentationObservation{} = observation}
       }),
       do: NativePresentationObservation.to_map(observation)

  defp presented_state(%EditorState{} = state) do
    correlation = state.render.render_correlation

    %{
      "status" => "committed_not_native_observed",
      "latest_intent_revision" => RenderCorrelation.latest_intent_revision(correlation),
      "last_receipt_revision" => RenderCorrelation.last_receipt_revision(correlation),
      "last_receipt_frame_sequence" => RenderCorrelation.last_receipt_sequence(correlation),
      "native_focus" => "unknown"
    }
  end

  @spec bounded_line(String.t()) :: map()
  defp bounded_line(line) do
    bounded = bounded_string(line)
    %{"text" => bounded, "truncated" => byte_size(bounded) < byte_size(line)}
  end

  @spec bounded_string(String.t()) :: String.t()
  defp bounded_string(value) when byte_size(value) <= @max_line_bytes, do: value
  defp bounded_string(value), do: Encoding.utf8_prefix_bytes(value, @max_line_bytes)

  @spec encode_token(non_neg_integer()) :: String.t()
  defp encode_token(value), do: Integer.to_string(value)
end
