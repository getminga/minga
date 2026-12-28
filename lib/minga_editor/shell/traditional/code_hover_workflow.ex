defmodule MingaEditor.Shell.Traditional.CodeHoverWorkflow do
  @moduledoc "Opens one source-bound hover and admits documentation only to that same offer."

  alias Minga.Buffer
  alias Minga.Buffer.CursorContext
  alias Minga.Buffer.Document
  alias Minga.Buffer.Position
  alias Minga.Buffer.TextSnapshot
  alias Minga.Core.Face
  alias Minga.Diagnostics
  alias Minga.LSP.Client.Metadata
  alias Minga.LSP.{HoverContent, PositionEncoding, SyncServer, TextEdit}
  alias Minga.Log
  alias MingaEditor.{FocusTree, HoverPopup, Layout, LspActions, Viewport, Window}
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.HoverPopup.Builder
  alias MingaEditor.Mouse.HitTest
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.{HoverPopupWorkflow, NoticeWorkflow}
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State
  alias MingaEditor.State.Mouse
  alias MingaEditor.State.Tab
  alias MingaEditor.UI.Theme

  @doc "Captures the exact text target and pane view when pointer dwell starts."
  @spec pointer_observation(State.t(), integer(), integer(), TextEvent.t() | nil) ::
          HoverPopup.code_source() | nil
  def pointer_observation(state, _row, _col, %TextEvent{} = event),
    do: presented_pointer_source(state, event, state.render.text_interaction_reader)

  def pointer_observation(state, row, col, nil),
    do: legacy_pointer_source(state, row, col)

  @spec open_cursor(State.t()) :: State.t()
  def open_cursor(
        %{workspace: %{keymap_scope: :agent, agent_ui: %{panel: %{input_focused: true}}}} = state
      ),
      do: MingaEditor.Agent.InlineObjects.preview(state)

  def open_cursor(%{workspace: %{buffers: %{active: nil}}} = state),
    do: NoticeWorkflow.publish(state, "No active buffer")

  def open_cursor(
        %{
          shell_runtime: %{
            state: %ShellState{modal: :none, act_menu: nil, whichkey: %{node: nil}}
          }
        } =
          state
      ) do
    case SessionState.active_window_struct(state.workspace) do
      %Window{id: window, content: {:buffer, buffer}, viewport: viewport} ->
        {{path, version, sequence}, position, editor_line_text, text, offset} =
          Buffer.hover_observation(buffer)

        anchor = FocusTree.cursor_screen_pos(state, Layout.get(state))

        source = %{
          trigger: :cursor,
          tab: active_tab(state),
          window: window,
          viewport: viewport,
          buffer: buffer,
          version: version,
          sequence: sequence,
          position: position,
          anchor: anchor,
          path: path
        }

        open_at(state, source, editor_line_text, text, offset)

      _no_buffer ->
        NoticeWorkflow.publish(state, "No active buffer")
    end
  catch
    :exit, _gone -> NoticeWorkflow.publish(state, "No hover information")
  end

  def open_cursor(state), do: state

  @doc "Opens hover only at the captured pointer observation, never at a newly hit-tested cell."
  @spec open_pointer(State.t(), HoverPopup.code_source() | nil) :: State.t()
  def open_pointer(
        %{shell_runtime: %{state: %{hover_popup: %HoverPopup{focused: true}}}} = state,
        _source
      ),
      do: state

  def open_pointer(
        %{
          shell_runtime: %{
            state: %ShellState{modal: :none, act_menu: nil, whichkey: %{node: nil}}
          }
        } = state,
        %{} = source
      ) do
    if source_viewport_current?(state, source) and same_position?(state, source),
      do: open_observed_pointer(state, source),
      else: state
  catch
    :exit, _gone -> state
  end

  def open_pointer(state, _source), do: state

  @spec open_observed_pointer(State.t(), HoverPopup.code_source()) :: State.t()
  defp open_observed_pointer(state, %{buffer: buffer, position: {_, col} = position} = source) do
    identity = source_identity(source)

    case Buffer.hover_observation(buffer, position) do
      {^identity, ^position, line, text, offset} ->
        if visible_character?(line, col),
          do: open_at(state, source, line, text, offset),
          else: state

      _stale ->
        state
    end
  end

  @spec finish(
          State.t(),
          reference(),
          pid(),
          PositionEncoding.encoding(),
          {:ok, term()} | {:error, term()}
        ) :: State.t()
  def finish(
        %{shell_runtime: %{state: %ShellState{} = shell}} = state,
        ref,
        client,
        encoding,
        result
      ) do
    case ShellState.awaiting_hover(shell, ref) do
      %HoverPopup{pending_code: {^ref, sections}, code_source: source} = popup ->
        if source_current?(state, source) do
          result = admit_provider_result(state.lsp.sync_table, source.buffer, client, result)

          popup = HoverPopup.highlight_code(popup, server_range(result, source, encoding))
          finish_current(state, popup, source.trigger, sections, result)
        else
          HoverPopupWorkflow.dismiss(state)
        end

      nil ->
        state
    end
  end

  def finish(state, _ref, _client, _encoding, _result), do: state

  @doc "Dismisses a code hover when its source advances, including undo or redo."
  @spec source_edited(State.t(), pid(), Minga.Buffer.ChangeLog.sequence()) ::
          {:dismissed, State.t()} | :unchanged
  def source_edited(
        %{shell_runtime: %{state: %ShellState{} = shell}} = state,
        buffer,
        sequence
      ) do
    case shell.hover_popup || shell.pending_hover do
      %HoverPopup{code_source: %{buffer: ^buffer, sequence: shown}} when sequence > shown ->
        {:dismissed, HoverPopupWorkflow.dismiss(state)}

      _other ->
        :unchanged
    end
  end

  def source_edited(_state, _buffer, _sequence), do: :unchanged

  @doc "Dismisses a code hover when its pane view or keyboard source position changes."
  @spec reconcile_source(State.t()) :: State.t()
  def reconcile_source(
        %{
          shell_runtime: %{state: %ShellState{} = shell}
        } = state
      ) do
    case shell.hover_popup || shell.pending_hover do
      %HoverPopup{code_source: source} when is_map(source) ->
        if source_viewport_current?(state, source) and cursor_origin_current?(state, source),
          do: state,
          else: HoverPopupWorkflow.dismiss(state)

      _other ->
        state
    end
  end

  def reconcile_source(state), do: state

  @doc "Checks whether a code hover's captured source can still be acted on."
  @spec source_live?(State.t(), HoverPopup.code_source() | nil) :: boolean()
  def source_live?(_state, nil), do: true

  def source_live?(state, source) do
    if source_viewport_current?(state, source) do
      cursor = Buffer.cursor_context(source.buffer)

      CursorContext.identity(cursor) == source_identity(source) and
        cursor_matches?(state, source, CursorContext.position(cursor)) and
        review_offer_current?(source)
    else
      false
    end
  catch
    :exit, _gone -> false
  end

  @spec review_offer_current?(HoverPopup.code_source()) :: boolean()
  defp review_offer_current?(%{
         buffer: buffer,
         version: version,
         sequence: sequence,
         review_offer: target
       })
       when target != nil,
       do: Buffer.review_offer_current(buffer, {version, sequence}, target) == :ok

  defp review_offer_current?(_source), do: true

  @spec cursor_origin_current?(State.t(), HoverPopup.code_source()) :: boolean()
  defp cursor_origin_current?(_state, %{trigger: :pointer}), do: true

  defp cursor_origin_current?(state, %{trigger: :cursor} = source) do
    cursor_matches?(state, source, Buffer.cursor(source.buffer))
  catch
    :exit, _gone -> false
  end

  @spec cursor_matches?(State.t(), HoverPopup.code_source(), Buffer.position()) :: boolean()
  defp cursor_matches?(_state, %{trigger: :pointer}, _position), do: true

  defp cursor_matches?(state, %{trigger: :cursor, window: window, position: position}, position),
    do: state.workspace.windows.active == window

  defp cursor_matches?(_state, _source, _position), do: false

  @spec source_viewport_current?(State.t(), HoverPopup.code_source()) :: boolean()
  defp source_viewport_current?(state, source) do
    view_current?(state, source.tab, source.window, source.buffer, source.viewport)
  end

  @spec view_current?(State.t(), Tab.id() | nil, Window.id(), pid(), Viewport.t()) :: boolean()
  defp view_current?(state, tab, window, buffer, viewport) do
    case Map.get(state.workspace.windows.map, window) do
      %Window{content: {:buffer, ^buffer}, viewport: current} ->
        tab == active_tab(state) and same_visible_view?(viewport, current)

      _other ->
        false
    end
  end

  # A new limit from the renderer is not a change in what is visible.
  @spec same_visible_view?(Viewport.t(), Viewport.t()) :: boolean()
  defp same_visible_view?(before, after_view) do
    before.top == after_view.top and before.left == after_view.left and
      before.visual_row_offset == after_view.visual_row_offset and
      before.mixed_row_anchor == after_view.mixed_row_anchor and before.rows == after_view.rows and
      before.cols == after_view.cols and before.reserved == after_view.reserved
  end

  @spec open_at(
          State.t(),
          HoverPopup.code_source(),
          String.t(),
          {binary(), binary()},
          non_neg_integer()
        ) ::
          State.t()
  defp open_at(state, source, line_text, text, offset) do
    uri = source.path && SyncServer.path_to_uri(source.path)
    diagnostics = diagnostic_lines(uri, source, line_text, state.appearance.theme)
    at_caret? = caret_at_source?(state, source)
    {attribution, action, source} = attribution(state, source, at_caret?)

    actions_key =
      if at_caret?,
        do: MingaEditor.Shell.Traditional.InFileReview.source_key(state, :act_menu),
        else: ""

    source = Map.put(source, :actions_key, actions_key)

    sections = {diagnostics, attribution}
    local_lines = Builder.local_code(sections)
    range = source_character(source.position, line_text)

    case request_docs(state.lsp, source, uri, text, offset) do
      {:ok, ref, worker, client, encoding} ->
        popup =
          source.trigger
          |> pending_lines(local_lines)
          |> code_popup(source, action)
          |> HoverPopup.highlight_code(range)
          |> HoverPopup.await_code(ref, sections)

        state
        |> LspActions.track_document_attempt(ref, worker, {:hover, client, encoding})
        |> present_pending(popup)

      :unavailable when local_lines == [] ->
        no_content(state, source.trigger, "No hover information")

      :unavailable ->
        popup = local_lines |> code_popup(source, action) |> HoverPopup.highlight_code(range)

        state
        |> LspActions.cancel_document_attempt(:hover)
        |> HoverPopupWorkflow.show(popup)
    end
  end

  # The keyboard asked for a hover, so it shows progress. The pointer only offers one,
  # so it shows nothing until there is content.
  @spec pending_lines(:cursor | :pointer, [MingaAgent.Markdown.parsed_line()]) ::
          [MingaAgent.Markdown.parsed_line()]
  defp pending_lines(:cursor, []), do: [{[{"Loading hover…", :plain}], :text}]
  defp pending_lines(_trigger, local_lines), do: local_lines

  @spec present_pending(State.t(), HoverPopup.t()) :: State.t()
  defp present_pending(state, %HoverPopup{content_lines: []} = popup),
    do: HoverPopupWorkflow.await(state, popup)

  defp present_pending(state, popup), do: HoverPopupWorkflow.show(state, popup)

  @spec visible_character?(binary(), non_neg_integer()) :: boolean()
  defp visible_character?(text, col) when col < byte_size(text) do
    case String.next_grapheme(binary_part(text, col, byte_size(text) - col)) do
      {grapheme, _rest} -> String.trim(grapheme) != ""
      nil -> false
    end
  end

  defp visible_character?(_text, _col), do: false

  @spec source_character(Buffer.position(), binary()) :: HoverPopup.code_range() | nil
  defp source_character({row, col} = start, text) when col < byte_size(text) do
    case String.next_grapheme(binary_part(text, col, byte_size(text) - col)) do
      {grapheme, _} -> {start, {row, col + byte_size(grapheme)}}
      nil -> nil
    end
  end

  defp source_character(_position, _text), do: nil

  @spec server_range(
          {:ok, term()} | {:error, term()},
          HoverPopup.code_source(),
          PositionEncoding.encoding()
        ) ::
          HoverPopup.code_range() | nil
  defp server_range(
         {:ok, %{"range" => %{"start" => first, "end" => last}}},
         %{buffer: buffer} = source,
         encoding
       ) do
    snapshot = Buffer.text_snapshot(buffer)

    if TextSnapshot.identity(snapshot) == source_identity(source) do
      decode_hover_range(snapshot.content, source.position, first, last, encoding)
    end
  catch
    :exit, _gone -> nil
  end

  defp server_range(_result, _source, _encoding), do: nil

  @spec decode_hover_range(
          String.t(),
          Buffer.position(),
          term(),
          term(),
          PositionEncoding.encoding()
        ) :: HoverPopup.code_range() | nil
  defp decode_hover_range(content, position, first, last, encoding) do
    indexed = TextEdit.index_lines(content)
    doc = Document.new(content)

    with {:ok, start} <- exact_endpoint(doc, indexed, first, encoding),
         {:ok, stop} <- exact_endpoint(doc, indexed, last, encoding) do
      if start <= position and position < stop, do: {start, stop}
    else
      :error -> nil
    end
  end

  @spec exact_endpoint(Document.t(), tuple(), term(), PositionEncoding.encoding()) ::
          {:ok, Buffer.position()} | :error
  defp exact_endpoint(doc, indexed, %{"line" => line, "character" => col}, encoding)
       when is_integer(line) and line >= 0 and is_integer(col) and col >= 0 do
    case TextEdit.exact_external_offset(indexed, line, col, encoding) do
      {:ok, offset, _byte_col} -> {:ok, Position.from_point(doc, offset)}
      :error -> :error
    end
  end

  defp exact_endpoint(_doc, _indexed, _endpoint, _encoding), do: :error

  @spec code_popup(
          [MingaAgent.Markdown.parsed_line()],
          HoverPopup.code_source(),
          HoverPopup.open_action() | nil
        ) ::
          HoverPopup.t()
  defp code_popup(lines, %{anchor: {row, col}} = source, action) do
    popup = lines |> HoverPopup.from_parsed_lines(row, col) |> HoverPopup.bind_code(source)
    if action, do: HoverPopup.with_open_action(popup, action), else: popup
  end

  @spec attribution(State.t(), HoverPopup.code_source(), boolean()) ::
          {[MingaAgent.Markdown.parsed_line()], HoverPopup.open_action() | nil,
           HoverPopup.code_source()}
  defp attribution(state, source, at_caret?) do
    case Buffer.hover_attribution_at(source.buffer, source.position, source.version) do
      {nil, nil} ->
        {[], nil, Map.put(source, :review_offer, nil)}

      {writer, nil} ->
        {[author, status], action} = writer_lines(state, writer)
        unknown = {[{"Change extent and position unknown", :plain}], :text}
        {[author, status, unknown], action, Map.put(source, :review_offer, nil)}

      {writer, {target, scope, extent, ordinals, kind}} ->
        {lines, action} = writer_lines(state, writer)

        lines =
          lines ++
            offer_lines(state, writer, scope, extent, ordinals, kind) ++
            if(at_caret?, do: review_key_lines(state), else: [])

        {lines, action, Map.put(source, :review_offer, target)}

      nil ->
        {[], nil, source}
    end
  end

  @spec caret_at_source?(State.t(), HoverPopup.code_source()) :: boolean()
  defp caret_at_source?(state, %{window: window, buffer: buffer, position: position}) do
    case SessionState.active_window_struct(state.workspace) do
      %Window{id: ^window, content: {:buffer, ^buffer}} ->
        Buffer.cursor(buffer) == position

      _other ->
        false
    end
  end

  @spec review_key_lines(State.t()) :: [MingaAgent.Markdown.parsed_line()]
  defp review_key_lines(state) do
    hints =
      for {command, label} <- [
            {:keep_minga_change, "keep"},
            {:reject_minga_change, "reject"},
            {:next_minga_change, "next"},
            {:dot_repeat, "repeat"}
          ],
          key = MingaEditor.Shell.Traditional.InFileReview.source_key(state, command),
          key != "" do
        "#{key} #{label}"
      end

    if hints == [], do: [], else: [{[{Enum.join(hints, " · "), :plain}], :text}]
  end

  @spec writer_lines(State.t(), Minga.Buffer.Provenance.attribution() | nil) ::
          {[MingaAgent.Markdown.parsed_line()], HoverPopup.open_action() | nil}
  defp writer_lines(_state, {{:minga, :untasked}, nil, at, review}) when is_integer(at),
    do: {attribution_lines("Minga · no task", review, at), nil}

  defp writer_lines(_state, {{:minga, _review_owner}, nil, nil, review}),
    do: {attribution_lines("Minga · writing task unknown", review, nil), nil}

  defp writer_lines(state, {{:minga, task_id}, key, at, review}) do
    name = task_name(state, {:minga, task_id})
    step = if key, do: Minga.Buffer.Author.step(key)
    {attribution_lines("Minga · #{name}", review, at), {:open_session, task_id, step}}
  end

  defp writer_lines(_state, nil), do: {[], nil}

  @spec task_name(State.t(), Minga.Buffer.UndoHistory.review_scope()) :: String.t()
  defp task_name(_state, {:minga, :untasked}), do: "no agent"
  defp task_name(_state, :multiple_tasks), do: "multiple agents"

  defp task_name(state, {:minga, id}),
    do: Tasks.title_for(state.agent_connection.tasks, id) || "Agent #{id}"

  @spec offer_lines(
          State.t(),
          Minga.Buffer.Provenance.attribution() | nil,
          Minga.Buffer.UndoHistory.review_scope(),
          Minga.Buffer.ReviewRibbon.extent(),
          {[pos_integer()], pos_integer()} | nil,
          :text | :gap
        ) :: [MingaAgent.Markdown.parsed_line()]
  defp offer_lines(state, writer, scope, extent, ordinals, kind) do
    facts = Enum.reject([ordinal_label(ordinals), extent_label(extent)], &is_nil/1)
    detail = {[{Enum.join(facts, " · "), :plain}], :text}

    case {writer, kind} do
      {{^scope, _, at, :unreviewed}, :text} when is_integer(at) ->
        [detail]

      {nil, _kind} ->
        [author, status] =
          attribution_lines("Minga · Review agent: #{task_name(state, scope)}", :unreviewed, nil)

        [author, status, detail]

      {_writer, :gap} ->
        [heading, status] =
          attribution_lines("Deletion offer · #{task_name(state, scope)}", :unreviewed, nil)

        [heading, status, detail]

      _ ->
        [{[{"Unreviewed offer · #{task_name(state, scope)}", :plain}], :text}, detail]
    end
  end

  @spec ordinal_label({[pos_integer()], pos_integer()} | nil) :: String.t() | nil
  defp ordinal_label({[ordinal], total}), do: "Change #{ordinal} of #{total} in file"

  defp ordinal_label({ordinals, total}),
    do: "Changes #{Enum.join(ordinals, ", ")} of #{total} in file"

  defp ordinal_label(nil), do: nil

  @spec extent_label(Minga.Buffer.ReviewRibbon.extent()) :: String.t()
  defp extent_label({:lines, 1}), do: "1 line written"
  defp extent_label({:lines, lines}), do: "#{lines} lines written"
  defp extent_label({:removed_bytes, 1}), do: "1 byte removed"
  defp extent_label({:removed_bytes, bytes}), do: "#{bytes} bytes removed"
  defp extent_label(:none), do: "Extent unknown"

  @spec attribution_lines(String.t(), :unreviewed | :kept | :recorded, integer() | nil) ::
          [MingaAgent.Markdown.parsed_line()]
  defp attribution_lines(author, review, at) do
    [
      {[{author, :bold}], :text},
      {[{"#{review_label(review)} · #{edit_age(at)}", :plain}], :text}
    ]
  end

  @spec review_label(:unreviewed | :kept | :recorded) :: String.t()
  defp review_label(:unreviewed), do: "Unreviewed"
  defp review_label(:kept), do: "Kept"
  defp review_label(:recorded), do: "Review state unknown"

  @spec edit_age(integer() | nil) :: String.t()
  defp edit_age(nil), do: "Edit time unknown"

  defp edit_age(at) do
    seconds = div(max(System.system_time(:millisecond) - at, 0), 1_000)

    cond do
      seconds < 60 -> "just now"
      seconds < 3_600 -> "#{div(seconds, 60)}m ago"
      seconds < 86_400 -> "#{div(seconds, 3_600)}h ago"
      true -> "#{div(seconds, 86_400)}d ago"
    end
  end

  # `K` reports the cursor line's diagnostic, as before; the pointer reports only one whose range it is over.
  @spec diagnostic_lines(String.t() | nil, HoverPopup.code_source(), String.t(), Theme.t()) :: [
          MingaAgent.Markdown.parsed_line()
        ]
  defp diagnostic_lines(nil, _source, _line_text, _theme), do: []

  defp diagnostic_lines(uri, source, line_text, theme) do
    case source_diagnostics(uri, source, line_text) do
      [diagnostic | _] ->
        heading = diagnostic_heading(diagnostic, theme)

        message =
          Enum.map(String.split(diagnostic.message, "\n"), fn text ->
            {[{text, :plain}], :text}
          end)

        [{heading, :text} | message]

      [] ->
        []
    end
  end

  @spec diagnostic_heading(Diagnostics.Diagnostic.t(), Theme.t()) :: [
          MingaAgent.Markdown.segment()
        ]
  defp diagnostic_heading(%{severity: severity, source: source}, theme) do
    {word, role, name} = diagnostic_severity(severity)

    label =
      {"▌ #{word}",
       {:syntax, Face.from_style(name, fg: Theme.role_color(theme, role), bold: true)}}

    if is_binary(source) and String.trim(source) != "" do
      [
        label,
        {" · #{source}",
         {:syntax, Face.from_style("muted", fg: Theme.role_color(theme, :text_muted))}}
      ]
    else
      [label]
    end
  end

  @spec diagnostic_severity(Diagnostics.Diagnostic.severity()) ::
          {String.t(), Minga.Design.Tokens.color_role(), String.t()}
  defp diagnostic_severity(:error), do: {"Error", :failure, "diagnostic.error"}
  defp diagnostic_severity(:warning), do: {"Warning", :warning, "diagnostic.warning"}
  defp diagnostic_severity(:info), do: {"Info", :info, "diagnostic.info"}
  defp diagnostic_severity(:hint), do: {"Hint", :info, "diagnostic.hint"}

  @spec source_diagnostics(String.t(), HoverPopup.code_source(), String.t()) :: [
          Diagnostics.Diagnostic.t()
        ]
  defp source_diagnostics(uri, %{trigger: :cursor, position: {line, _col}}, _line_text),
    do: Diagnostics.on_line(uri, line)

  defp source_diagnostics(uri, %{trigger: :pointer, position: position}, line_text),
    do: Diagnostics.at(uri, position, line_text)

  @spec request_docs(
          MingaEditor.State.LSP.t(),
          HoverPopup.code_source(),
          String.t() | nil,
          {binary(), binary()},
          non_neg_integer()
        ) ::
          {:ok, reference(), pid(), pid(), PositionEncoding.encoding()} | :unavailable
  defp request_docs(_sync, _source, nil, _text, _offset), do: :unavailable

  defp request_docs(sync, source, uri, text, offset) do
    with [client | _] <- SyncServer.clients_for_buffer(source.buffer, sync.sync_table),
         %Metadata{encoding: encoding} <- Metadata.get(client) do
      [position] = TextEdit.positions_at(text, [offset], encoding)
      params = %{"textDocument" => %{"uri" => uri}, "position" => position}

      {ref, worker} =
        SyncServer.request_document_async(
          source.buffer,
          client,
          source_identity(source),
          "textDocument/hover",
          params,
          sync.sync_server
        )

      {:ok, ref, worker, client, encoding}
    else
      _unavailable -> :unavailable
    end
  catch
    :exit, reason ->
      Log.debug(:lsp, "Could not request hover: #{inspect(reason)}")
      :unavailable
  end

  @spec source_identity(HoverPopup.code_source()) :: Minga.Buffer.TextSnapshot.identity()
  defp source_identity(source), do: {source.path, source.version, source.sequence}

  @spec source_current?(State.t(), HoverPopup.code_source()) :: boolean()
  defp source_current?(state, source) do
    source_live?(state, source) and same_position?(state, source)
  catch
    :exit, _gone -> false
  end

  @spec admit_provider_result(atom(), pid(), pid(), {:ok, term()} | {:error, term()}) ::
          {:ok, term()} | {:error, term()}
  defp admit_provider_result(table, buffer, client, result) do
    if match?([^client | _], SyncServer.clients_for_buffer(buffer, table)),
      do: result,
      else: {:error, :hover_provider_changed}
  catch
    :exit, _gone -> {:error, :hover_provider_changed}
  end

  @spec same_position?(State.t(), HoverPopup.code_source()) :: boolean()
  defp same_position?(state, %{trigger: :cursor, anchor: anchor}),
    do: FocusTree.cursor_screen_pos(state, Layout.get(state)) == anchor

  defp same_position?(state, %{trigger: :pointer, native_hit: original} = source) do
    case Mouse.hover_sample(state.workspace.mouse) do
      %TextEvent{window_id: window, presentation_id: presentation, anchor: anchor} = sample ->
        reader = state.render.text_interaction_reader

        anchor == source.anchor and TextEvent.same_hit?(sample, original) and reader != nil and
          Reader.source_revision(reader, window, presentation) ==
            {:ok, {source.buffer, source.version, source.sequence}}

      _moved ->
        false
    end
  end

  defp same_position?(state, %{trigger: :pointer, anchor: anchor}),
    do: Mouse.hover_sample(state.workspace.mouse) == anchor

  @spec presented_pointer_source(State.t(), TextEvent.t(), Reader.t() | nil) ::
          HoverPopup.code_source() | nil
  defp presented_pointer_source(_state, _event, nil), do: nil

  defp presented_pointer_source(state, event, reader) do
    with {:ok, %TextTarget{} = target} <- Reader.resolve_character(reader, event),
         %Window{content: {:buffer, buffer}, viewport: viewport} when buffer == target.buffer <-
           Map.get(state.workspace.windows.map, target.window_id),
         {path, version, sequence} <- Buffer.file_sync_revision(buffer),
         %{source_version: ^version, source_sequence: ^sequence} <- target do
      %{
        trigger: :pointer,
        tab: active_tab(state),
        window: target.window_id,
        viewport: viewport,
        buffer: buffer,
        version: target.source_version,
        sequence: target.source_sequence,
        position: TextTarget.position(target),
        anchor: event.anchor,
        terminal_caret_row: event.terminal_caret_row,
        path: path,
        native_hit: event
      }
    else
      _ -> nil
    end
  end

  @spec legacy_pointer_source(State.t(), integer(), integer()) :: HoverPopup.code_source() | nil
  defp legacy_pointer_source(state, row, col) do
    case HitTest.resolve_text(state, row, col) do
      {:buffer, %{snapshot: {path, version, sequence}} = target} ->
        %{
          trigger: :pointer,
          tab: active_tab(state),
          window: target.window_id,
          viewport: target.viewport,
          buffer: target.buffer,
          version: version,
          sequence: sequence,
          position: {target.line, target.col},
          anchor: {row, col},
          path: path
        }

      _other ->
        nil
    end
  end

  @spec active_tab(State.t()) :: Tab.id() | nil
  defp active_tab(state) do
    case Runtime.active_tab(state.shell_runtime) do
      %Tab{id: id} -> id
      nil -> nil
    end
  end

  @spec finish_current(
          State.t(),
          HoverPopup.t(),
          :cursor | :pointer,
          HoverPopup.code_sections(),
          {:ok, term()} | {:error, term()}
        ) :: State.t()
  defp finish_current(state, popup, trigger, sections, {:ok, %{"contents" => contents}}) do
    docs = HoverContent.markdown(contents)

    if docs == "" do
      finish_local(state, popup, trigger, sections, "No hover information")
    else
      {full, compact} = Builder.code_document(sections, docs, state.appearance.theme)
      HoverPopupWorkflow.show(state, HoverPopup.resolve_code(popup, full, compact))
    end
  end

  defp finish_current(state, popup, trigger, sections, {:error, error}) do
    Log.debug(:lsp, "Hover request failed: #{inspect(error)}")
    finish_local(state, popup, trigger, sections, "Hover request failed")
  end

  defp finish_current(state, popup, trigger, sections, {:ok, _unavailable}) do
    finish_local(state, popup, trigger, sections, "No hover information")
  end

  @spec finish_local(
          State.t(),
          HoverPopup.t(),
          :cursor | :pointer,
          HoverPopup.code_sections(),
          String.t()
        ) :: State.t()
  defp finish_local(state, _popup, trigger, {[], []}, message),
    do: no_content(state, trigger, message)

  defp finish_local(state, popup, _trigger, _sections, _message) do
    HoverPopupWorkflow.show(state, HoverPopup.resolve_code(popup, popup.content_lines))
  end

  @spec no_content(State.t(), :cursor | :pointer, String.t()) :: State.t()
  defp no_content(state, :cursor, message),
    do: state |> HoverPopupWorkflow.dismiss() |> NoticeWorkflow.publish(message)

  defp no_content(state, :pointer, _message), do: HoverPopupWorkflow.dismiss(state)
end
