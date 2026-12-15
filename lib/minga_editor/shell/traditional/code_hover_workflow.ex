defmodule MingaEditor.Shell.Traditional.CodeHoverWorkflow do
  @moduledoc "Opens one source-bound hover and admits documentation only to that same offer."

  alias Minga.Buffer
  alias Minga.Buffer.CursorContext
  alias Minga.Buffer.InspectionSnapshot
  alias Minga.Core.Face
  alias Minga.Core.PositionEncoding, as: ExactPosition
  alias Minga.Diagnostics
  alias Minga.Events.BufferChangedEvent
  alias Minga.LSP.{HoverContent, PositionEncoding, SyncServer}
  alias Minga.LSP.Client.Metadata
  alias Minga.Log
  alias MingaEditor.{FocusTree, HoverPopup, Layout, Viewport, Window}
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
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Mouse
  alias MingaEditor.State.Tab
  alias MingaEditor.UI.Theme

  @typedoc "Pane identity and committed view captured when pointer dwell begins."
  @type dwell_view :: {Tab.id() | nil, Window.id(), pid(), Viewport.t()}

  @doc "Captures the pane view the pointer actually occupied when its dwell started."
  @spec dwell_view(State.t(), integer(), integer(), TextEvent.t() | nil) :: dwell_view() | nil
  def dwell_view(state, _row, _col, %TextEvent{window_id: window}), do: pane_view(state, window)

  def dwell_view(state, row, col, nil) do
    case HitTest.resolve_text(state, row, col) do
      {:buffer, %{window_id: window}} -> pane_view(state, window)
      _outside -> nil
    end
  end

  @doc "Tests a dwell's captured pane without retargeting its original text observation."
  @spec dwell_current?(State.t(), dwell_view()) :: boolean()
  def dwell_current?(state, {tab, window, buffer, viewport}),
    do: view_current?(state, tab, window, buffer, viewport)

  @spec pane_view(State.t(), Window.id()) :: dwell_view() | nil
  defp pane_view(state, window) do
    case Map.get(state.workspace.windows.map, window) do
      %Window{content: {:buffer, buffer}, viewport: viewport} ->
        {active_tab(state), window, buffer, viewport}

      _other ->
        nil
    end
  end

  @spec open_cursor(State.t()) :: State.t()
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
        cursor = Buffer.cursor_context(buffer)
        anchor = FocusTree.cursor_screen_pos(state, Layout.get(state))

        source = %{
          trigger: :cursor,
          tab: active_tab(state),
          window: window,
          viewport: viewport,
          buffer: buffer,
          version: cursor.version,
          sequence: cursor.sequence,
          position: CursorContext.position(cursor),
          anchor: anchor,
          path: cursor.file_path
        }

        open_at(state, source, cursor.line_text)

      _no_buffer ->
        NoticeWorkflow.publish(state, "No active buffer")
    end
  catch
    :exit, _gone -> NoticeWorkflow.publish(state, "No hover information")
  end

  def open_cursor(state), do: state

  @spec open_pointer(State.t()) :: State.t()
  def open_pointer(
        %{shell_runtime: %{state: %{hover_popup: %HoverPopup{focused: true}}}} = state
      ),
      do: state

  def open_pointer(
        %{
          shell_runtime: %{
            state: %ShellState{modal: :none, act_menu: nil, whichkey: %{node: nil}}
          }
        } =
          state
      ) do
    case pointer_source(state) do
      %{buffer: buffer, position: {line, col}} = source ->
        {path, current_version, current_seq} = Buffer.file_sync_revision(buffer)
        line_text = List.first(Buffer.lines(buffer, line, 1), "")

        if {path, current_version, current_seq} == {source.path, source.version, source.sequence} and
             visible_character?(line_text, col),
           do: open_at(state, source, line_text),
           else: state

      nil ->
        state
    end
  catch
    :exit, _gone -> state
  end

  def open_pointer(state), do: state

  @spec finish(State.t(), reference(), pid(), {:ok, term()} | {:error, term()}) :: State.t()
  def finish(%{shell_runtime: %{state: %ShellState{} = shell}} = state, ref, client, result) do
    case ShellState.awaiting_hover(shell, ref) do
      %HoverPopup{pending_code: {^ref, sections}, code_source: source} = popup ->
        if source_current?(state, source) do
          result = admit_provider_result(source.buffer, client, result)

          popup = HoverPopup.highlight_code(popup, server_range(result, source, client))
          finish_current(state, popup, source.trigger, sections, result)
        else
          HoverPopupWorkflow.dismiss(state)
        end

      nil ->
        state
    end
  end

  def finish(state, _ref, _client, _result), do: state

  @doc "Dismisses a code hover when an edit advances its source buffer past the displayed sequence."
  @spec source_edited(State.t(), BufferChangedEvent.t()) ::
          {:dismissed, State.t()} | :unchanged
  def source_edited(
        %{
          shell_runtime: %{
            state: %ShellState{
              hover_popup: %HoverPopup{
                code_source: %{buffer: buffer, sequence: shown_sequence}
              }
            }
          }
        } = state,
        %BufferChangedEvent{buffer: buffer, sequence: sequence}
      )
      when is_integer(sequence) and sequence > shown_sequence do
    {:dismissed, HoverPopupWorkflow.dismiss(state)}
  end

  def source_edited(_state, _event), do: :unchanged

  @doc "Dismisses a code hover when its pane view or keyboard source position changes."
  @spec reconcile_source(State.t()) :: State.t()
  def reconcile_source(
        %{
          shell_runtime: %{state: %ShellState{hover_popup: %HoverPopup{code_source: source}}}
        } = state
      )
      when is_map(source) do
    if source_viewport_current?(state, source) and cursor_origin_current?(state, source),
      do: state,
      else: HoverPopupWorkflow.dismiss(state)
  end

  def reconcile_source(state), do: state

  @doc "Checks whether a code hover's captured source can still be acted on."
  @spec source_live?(State.t(), HoverPopup.code_source() | nil) :: boolean()
  def source_live?(_state, nil), do: true

  def source_live?(state, %{sequence: sequence} = source) do
    if source_viewport_current?(state, source) do
      cursor = Buffer.cursor_context(source.buffer)

      cursor.version == source.version and cursor.file_path == source.path and
        cursor.sequence == sequence and
        cursor_matches?(state, source, CursorContext.position(cursor)) and
        review_offer_current?(source)
    else
      false
    end
  catch
    :exit, _gone -> false
  end

  def source_live?(_state, _source), do: false

  @spec review_offer_current?(HoverPopup.code_source()) :: boolean()
  defp review_offer_current?(%{
         buffer: buffer,
         version: version,
         sequence: sequence,
         review_offer: target
       })
       when target != nil and is_integer(sequence),
       do: Buffer.review_offer_current(buffer, {version, sequence}, target) == :ok

  defp review_offer_current?(%{review_offer: target}) when target != nil, do: false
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

  @spec open_at(State.t(), HoverPopup.code_source(), String.t()) :: State.t()
  defp open_at(state, source, line_text) do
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

    case request_docs(source, uri, line_text) do
      {:ok, ref, client, worker} ->
        popup =
          source.trigger
          |> pending_lines(local_lines)
          |> code_popup(source, action)
          |> HoverPopup.highlight_code(range)
          |> HoverPopup.await_code(ref, sections)

        lsp =
          state.lsp
          |> LSPState.track_hover_request(ref, client, source.buffer)
          |> LSPState.track_async_worker(ref, worker)

        %{state | lsp: lsp}
        |> present_pending(popup)

      :unavailable when local_lines == [] ->
        no_content(state, source.trigger, "No hover information")

      :unavailable ->
        popup = local_lines |> code_popup(source, action) |> HoverPopup.highlight_code(range)
        HoverPopupWorkflow.show(state, popup)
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

  @spec server_range({:ok, term()} | {:error, term()}, HoverPopup.code_source(), pid()) ::
          HoverPopup.code_range() | nil
  defp server_range(
         {:ok, %{"range" => %{"start" => first, "end" => last}}},
         source,
         client
       ) do
    with {:ok, encoding} <- ready_client_encoding(client),
         {:ok, start} <- exact_endpoint(source, first, encoding),
         {:ok, stop} <- exact_endpoint(source, last, encoding) do
      if start <= source.position and source.position < stop, do: {start, stop}
    else
      _error -> nil
    end
  end

  defp server_range(_result, _source, _client), do: nil

  @spec exact_endpoint(HoverPopup.code_source(), term(), PositionEncoding.encoding()) ::
          {:ok, Buffer.position()} | :error
  defp exact_endpoint(
         %{buffer: buffer, version: version, sequence: sequence, position: position},
         %{"line" => line, "character" => col},
         encoding
       )
       when is_integer(line) and line >= 0 and is_integer(col) and col >= 0 do
    with %InspectionSnapshot{
           version: ^version,
           sequence: ^sequence,
           line_count: count,
           viewport_lines: [text]
         }
         when line < count <- Buffer.inspection_snapshot(buffer, line, 1, position),
         {:ok, byte} <- ExactPosition.exact_byte_column(text, col, encoding) do
      {:ok, {line, byte}}
    else
      _invalid -> :error
    end
  end

  defp exact_endpoint(_source, _endpoint, _encoding), do: :error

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
    {word, role} = diagnostic_severity(severity)
    label = {"▌ #{word}", {:syntax, Face.new(fg: Theme.role_color(theme, role), bold: true)}}

    if is_binary(source) and String.trim(source) != "" do
      [label, {" · #{source}", {:syntax, Face.new(fg: Theme.role_color(theme, :text_muted))}}]
    else
      [label]
    end
  end

  @spec diagnostic_severity(Diagnostics.Diagnostic.severity()) ::
          {String.t(), Minga.Design.Tokens.color_role()}
  defp diagnostic_severity(:error), do: {"Error", :failure}
  defp diagnostic_severity(:warning), do: {"Warning", :warning}
  defp diagnostic_severity(:info), do: {"Info", :info}
  defp diagnostic_severity(:hint), do: {"Hint", :info}

  @spec source_diagnostics(String.t(), HoverPopup.code_source(), String.t()) :: [
          Diagnostics.Diagnostic.t()
        ]
  defp source_diagnostics(uri, %{trigger: :cursor, position: {line, _col}}, _line_text),
    do: Diagnostics.on_line(uri, line)

  defp source_diagnostics(uri, %{trigger: :pointer, position: position}, line_text),
    do: Diagnostics.at(uri, position, line_text)

  @spec request_docs(HoverPopup.code_source(), String.t() | nil, String.t()) ::
          {:ok, reference(), pid(), pid()} | :unavailable
  defp request_docs(_source, nil, _line_text), do: :unavailable

  defp request_docs(source, uri, line_text) do
    case SyncServer.clients_for_buffer(source.buffer) do
      [client | _] ->
        case ready_client_encoding(client) do
          {:ok, encoding} ->
            snapshot = {source.path, source.version, source.sequence}
            position = PositionEncoding.to_lsp(source.position, line_text, encoding)
            params = %{"textDocument" => %{"uri" => uri}, "position" => position}

            {ref, worker} =
              SyncServer.request_document_async(
                source.buffer,
                client,
                snapshot,
                "textDocument/hover",
                params
              )

            {:ok, ref, client, worker}

          {:error, _reason} ->
            :unavailable
        end

      [] ->
        :unavailable
    end
  catch
    :exit, reason ->
      Log.debug(:lsp, "Could not request hover: #{inspect(reason)}")
      :unavailable
  end

  @spec ready_client_encoding(pid()) :: {:ok, PositionEncoding.encoding()} | {:error, atom()}
  defp ready_client_encoding(client) when is_pid(client) do
    if Process.alive?(client) do
      case Metadata.get(client) do
        %Metadata{encoding: encoding} -> {:ok, encoding}
        nil -> {:error, :client_not_ready}
      end
    else
      {:error, :client_unavailable}
    end
  end

  @spec source_current?(State.t(), HoverPopup.code_source()) :: boolean()
  defp source_current?(state, source) do
    source_live?(state, source) and same_position?(state, source)
  catch
    :exit, _gone -> false
  end

  @spec admit_provider_result(pid(), pid(), {:ok, term()} | {:error, term()}) ::
          {:ok, term()} | {:error, term()}
  defp admit_provider_result(buffer, client, result) do
    if match?([^client | _], SyncServer.clients_for_buffer(buffer)),
      do: result,
      else: {:error, :hover_provider_changed}
  catch
    :exit, _gone -> {:error, :hover_provider_changed}
  end

  @spec same_position?(State.t(), HoverPopup.code_source()) :: boolean()
  defp same_position?(state, %{trigger: :cursor, anchor: anchor}),
    do: FocusTree.cursor_screen_pos(state, Layout.get(state)) == anchor

  defp same_position?(state, %{trigger: :pointer} = source) do
    %{
      window: window,
      buffer: buffer,
      version: version,
      sequence: sequence,
      position: position,
      anchor: anchor
    } = source

    case pointer_source(state) do
      %{
        window: ^window,
        buffer: ^buffer,
        version: ^version,
        sequence: ^sequence,
        position: ^position,
        anchor: ^anchor
      } = current ->
        Map.get(current, :presentation) == Map.get(source, :presentation) and
          Map.get(current, :terminal_caret_row) == Map.get(source, :terminal_caret_row)

      _moved ->
        false
    end
  end

  @spec pointer_source(State.t()) :: HoverPopup.code_source() | nil
  defp pointer_source(state) do
    case Mouse.hover_sample(state.workspace.mouse) do
      %TextEvent{} = event ->
        presented_pointer_source(state, event, state.render.text_interaction_reader)

      {row, col} ->
        legacy_pointer_source(state, row, col)

      nil ->
        nil
    end
  end

  @spec presented_pointer_source(State.t(), TextEvent.t(), Reader.t() | nil) ::
          HoverPopup.code_source() | nil
  defp presented_pointer_source(_state, _event, nil), do: nil

  defp presented_pointer_source(state, event, reader) do
    with {:ok, %TextTarget{source_sequence: seq} = target} when is_integer(seq) <-
           Reader.resolve_character(reader, event),
         %Window{content: {:buffer, buffer}, viewport: viewport} when buffer == target.buffer <-
           Map.get(state.workspace.windows.map, target.window_id),
         {path, current_version, ^seq} when current_version == target.source_version <-
           Buffer.file_sync_revision(buffer) do
      %{
        trigger: :pointer,
        tab: active_tab(state),
        window: target.window_id,
        viewport: viewport,
        buffer: buffer,
        version: target.source_version,
        sequence: seq,
        position: TextTarget.position(target),
        anchor: event.anchor,
        terminal_caret_row: event.terminal_caret_row,
        path: path,
        presentation: event.presentation_id
      }
    else
      _ -> nil
    end
  end

  @spec legacy_pointer_source(State.t(), integer(), integer()) :: HoverPopup.code_source() | nil
  defp legacy_pointer_source(state, row, col) do
    with {:buffer, target} <- HitTest.resolve_text(state, row, col),
         %Window{viewport: viewport} <- Map.get(state.workspace.windows.map, target.window_id) do
      {path, version, sequence} = Buffer.file_sync_revision(target.buffer)

      %{
        trigger: :pointer,
        tab: active_tab(state),
        window: target.window_id,
        viewport: viewport,
        buffer: target.buffer,
        version: version,
        sequence: sequence,
        position: {target.line, target.col},
        anchor: {row, col},
        path: path
      }
    else
      _ -> nil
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
