defmodule MingaEditor.Shell.Traditional.DiagnosticsDrawerWorkflow do
  @moduledoc "Captures a buffer's diagnostics and applies drawer actions to the exact offered window and publication."

  alias Minga.Buffer
  alias Minga.Clipboard
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.LSP.Client.Metadata, as: LSPMetadata
  alias Minga.LSP.SyncServer
  alias MingaEditor.Commands.InlineAsk
  alias MingaEditor.Commands.Lsp, as: LspCommands
  alias MingaEditor.FocusOwner
  alias MingaEditor.Layout
  alias MingaEditor.LspActions
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime

  alias MingaEditor.Shell.Traditional.{
    ActMenu,
    ActMenuWorkflow,
    DiagnosticsDrawer,
    GroupedDrawer,
    NoticeWorkflow
  }

  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Picker.{LocationSource, Source}
  alias MingaEditor.{Window, WindowFocus}

  @type action ::
          :close
          | {:visit, DiagnosticsDrawer.row_id()}
          | {:act_menu, DiagnosticsDrawer.row_id()}
          | {:remedy, DiagnosticsDrawer.remedy()}

  @type act_action ::
          :open | :open_in_split | :fix | :ask | :copy_message | :copy_location

  @doc "Whether the diagnostics drawer has the keyboard."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state),
    do:
      Drawers.focused?(TraditionalState.drawers(shell), :diagnostics) and
        MingaEditor.Layout.GUI.diagnostics_available?(state)

  def focused?(%EditorState{}), do: false

  @doc "Opens diagnostics for the focused buffer, or the selected source in native Review."
  @spec open(EditorState.t()) :: EditorState.t()
  def open(%EditorState{} = state) do
    case diagnostic_window(state) do
      %Window{content: {:buffer, _}} = window -> open(state, window)
      _other -> state
    end
  end

  @doc "Opens diagnostics for an exact, already resolved source pane."
  @spec open(EditorState.t(), Window.t()) :: EditorState.t()
  def open(
        %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state,
        %Window{content: {:buffer, _}} = window
      ) do
    case capture(window, nil) do
      {:offered, drawer} ->
        install(state, TraditionalState.open_diagnostics_drawer(shell, drawer))

      :unavailable ->
        state |> close() |> NoticeWorkflow.publish("This buffer is no longer available.")
    end
  end

  def open(%EditorState{} = state, %Window{}), do: state

  @spec diagnostic_window(EditorState.t()) :: Window.t() | nil
  defp diagnostic_window(state) do
    review =
      if MingaEditor.Frontend.gui?(state.frontend.capabilities),
        do: TaskReviewWorkflow.modeline_review(state)

    case review do
      {_, :review, {source, buffer, _, _, _, _}} ->
        case Map.get(state.workspace.windows.map, source) do
          %Window{content: {:buffer, ^buffer}} = pane -> pane
          _ -> nil
        end

      {_, :review, nil} ->
        nil

      _other ->
        SessionState.active_window_struct(state.workspace)
    end
  end

  @doc "Refreshes a retained offer when its publication or empty-state explanation changes."
  @spec refresh(EditorState.t(), Diagnostics.uri()) :: {:updated, EditorState.t()} | :unchanged
  def refresh(
        %EditorState{
          shell_runtime: %Runtime{state: %TraditionalState{diagnostics_drawer: drawer} = shell}
        } =
          state,
        uri
      )
      when drawer != nil do
    with {{window, generation}, buffer, _version, ^uri, _revision} <-
           DiagnosticsDrawer.source(drawer),
         %Window{accessibility_generation: ^generation, content: {:buffer, ^buffer}} = pane <-
           Map.get(state.workspace.windows.map, window) do
      case capture(pane, drawer) do
        {:offered, next} ->
          {:updated, install(state, TraditionalState.replace_diagnostics_offer(shell, next))}

        :unavailable ->
          {:updated, close(state)}

        :unchanged ->
          :unchanged
      end
    else
      _not_current -> :unchanged
    end
  end

  def refresh(%EditorState{}, _uri), do: :unchanged

  @doc "Closes the drawer and restores the drawer it covered."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state) do
    offer = OutputDrawerWorkflow.offer_on_uncover(shell, :diagnostics)
    install(state, TraditionalState.close_diagnostics_drawer(shell, offer))
  end

  @doc "Moves the visible diagnostics selection by one row."
  @spec move(EditorState.t(), :next | :previous) :: EditorState.t()
  def move(
        %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state,
        direction
      ) do
    install(state, TraditionalState.move_diagnostic_selection(shell, direction))
  end

  @doc "Visits a row by offered identity. A stale offer or changed source never moves another buffer's cursor."
  @spec activate(EditorState.t(), DiagnosticsDrawer.offer_id(), DiagnosticsDrawer.row_id()) ::
          EditorState.t()
  def activate(
        %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state,
        offer_id,
        row_id
      ) do
    with drawer when drawer != nil <- TraditionalState.diagnostics_drawer(shell),
         {:ok, source, position} <- DiagnosticsDrawer.target(drawer, offer_id, row_id) do
      visit(state, source, position, DiagnosticsDrawer.snapshot(drawer))
    else
      _stale -> state
    end
  end

  @doc "The start of a two-key drawer binding (`g.`) the drawer is waiting to finish, or nil."
  @spec awaited_key(EditorState.t()) :: Minga.Keymap.Bindings.node_t() | nil
  def awaited_key(%EditorState{} = state), do: GroupedDrawer.awaited_key(state)

  @doc "Remembers the start of a two-key drawer binding, or clears it with nil."
  @spec await_key(EditorState.t(), Minga.Keymap.Bindings.node_t() | nil) :: EditorState.t()
  def await_key(%EditorState{} = state, prefix), do: GroupedDrawer.await_key(state, prefix)

  @doc "Applies a mouse action only to the visible offer it names."
  @spec click(EditorState.t(), DiagnosticsDrawer.offer_id(), action()) :: EditorState.t()
  def click(state, offer, {:act_menu, row}) do
    with :none <- FocusOwner.exclusive_modal(state),
         drawer when drawer != nil <- current(state),
         {^offer, _rows} <- DiagnosticsDrawer.publication(drawer) do
      open_act_menu(state, {:row, offer, row})
    else
      _stale -> state
    end
  end

  def click(state, offer, action) do
    with :diagnostics <- FocusOwner.derive(state).surface,
         drawer when drawer != nil <- current(state),
         {^offer, _rows} <- DiagnosticsDrawer.publication(drawer) do
      case action do
        :close -> close(state)
        {:visit, row} -> activate(state, offer, row)
        {:remedy, command} -> run_remedy(state, drawer, command)
      end
    else
      _stale -> state
    end
  end

  @doc "Opens the Act Menu for the selected diagnostic row or a specific offered row."
  @spec open_act_menu(
          EditorState.t(),
          :selected | {:row, DiagnosticsDrawer.offer_id(), DiagnosticsDrawer.row_id()}
        ) :: EditorState.t()
  def open_act_menu(%EditorState{} = state, target) do
    with :none <- FocusOwner.exclusive_modal(state),
         drawer when drawer != nil <- current(state),
         {offer_id, row_id} when is_integer(row_id) <- resolve_act_row(drawer, target),
         {:ok, {{_window, _gen}, buffer, _version, uri, _revision},
          {^row_id, {line, _col}, severity, _message, _producer}} <-
           DiagnosticsDrawer.row(drawer, offer_id, row_id) do
      path = if is_binary(uri), do: SyncServer.uri_to_path(uri)

      title =
        if is_binary(path),
          do: "#{Path.basename(path)}:#{line + 1}",
          else: "Diagnostic at line #{line + 1}"

      role = if severity == :error, do: :failure, else: :neutral
      lead = [{"This diagnostic", "↩", "Open", "↩", "", false, {:diagnostics_drawer, :open}}]

      fix_row =
        if code_action_available?(state, buffer, uri),
          do: [{"This diagnostic", "f", "Fix…", "", "", false, {:diagnostics_drawer, :fix}}],
          else: []

      location_row =
        if is_binary(path),
          do: [
            {"This diagnostic", "l", "Copy file:line", "", "", false,
             {:diagnostics_drawer, :copy_location}}
          ],
          else: []

      rows =
        [
          {"This diagnostic", "s", "Open in split", "", "", false,
           {:diagnostics_drawer, :open_in_split}}
        ] ++
          fix_row ++
          [
            {"This diagnostic", "a", "Ask Minga to fix", "", "", false,
             {:diagnostics_drawer, :ask}},
            {"This diagnostic", "y", "Copy message", "", "", false,
             {:diagnostics_drawer, :copy_message}}
          ] ++ location_row

      menu = ActMenu.new(title, role, nil, {:diagnostics_drawer, offer_id, row_id}, lead, rows)
      ActMenuWorkflow.replace(state, menu)
    else
      _empty_or_stale -> state
    end
  end

  @doc "Returns true when the Diagnostics drawer still shows the exact offered row."
  @spec act_source_current?(
          EditorState.t(),
          DiagnosticsDrawer.offer_id(),
          DiagnosticsDrawer.row_id()
        ) :: boolean()
  def act_source_current?(%EditorState{} = state, offer_id, row_id) do
    case current(state) do
      nil -> false
      drawer -> match?({:ok, _source, _row}, DiagnosticsDrawer.row(drawer, offer_id, row_id))
    end
  end

  @doc "Executes a chosen action from a Diagnostics drawer Act Menu."
  @spec run_act_menu_action(
          EditorState.t(),
          DiagnosticsDrawer.offer_id(),
          DiagnosticsDrawer.row_id(),
          act_action()
        ) :: EditorState.t()
  def run_act_menu_action(%EditorState{} = state, offer_id, row_id, action) do
    with drawer when drawer != nil <- current(state),
         {:ok, source, {^row_id, position, severity, message, _producer}} <-
           DiagnosticsDrawer.row(drawer, offer_id, row_id) do
      snapshot = DiagnosticsDrawer.snapshot(drawer)
      dispatch_act_action(state, source, snapshot, position, severity, message, action)
    else
      _stale -> NoticeWorkflow.publish(state, "The target changed. Open the act menu again.")
    end
  end

  @doc "Opens the selected diagnostic or runs the selected next step."
  @spec activate_selected(EditorState.t()) :: EditorState.t()
  def activate_selected(state) do
    case current(state) do
      nil ->
        state

      drawer ->
        {offer, _rows} = DiagnosticsDrawer.publication(drawer)

        case DiagnosticsDrawer.selected(drawer) do
          nil ->
            {_title, _why, choices, selected} = DiagnosticsDrawer.recovery(drawer)
            {command, _label} = Enum.at(choices, selected)
            run_remedy(state, drawer, command)

          row ->
            activate(state, offer, row)
        end
    end
  end

  @doc "Restarts the language server only when the empty drawer offers that action."
  @spec restart_server(EditorState.t()) :: EditorState.t()
  def restart_server(state) do
    case current(state) do
      nil -> state
      drawer -> run_remedy(state, drawer, :lsp_restart)
    end
  end

  @spec run_remedy(EditorState.t(), DiagnosticsDrawer.t(), DiagnosticsDrawer.remedy()) ::
          EditorState.t()
  defp run_remedy(state, drawer, command) do
    source = DiagnosticsDrawer.source(drawer)
    snapshot = DiagnosticsDrawer.snapshot(drawer)

    with {_title, _why, choices, _selected} <- DiagnosticsDrawer.recovery(drawer),
         {^command, _label} <- List.keyfind(choices, command, 0),
         {:ok, buffer} <- remedy_source(state.workspace, source, snapshot) do
      case command do
        :lsp_restart -> LspCommands.restart_buffer_clients(state, buffer)
        :lsp_info -> LspCommands.info_buffer_clients(close(state), buffer)
        :tool_manage -> MingaEditor.Commands.execute(close(state), :tool_manage)
      end
    else
      :unavailable ->
        state
        |> close()
        |> NoticeWorkflow.publish("This diagnostic's buffer is no longer available.")

      _stale ->
        state
    end
  end

  @spec remedy_source(
          SessionState.t(),
          DiagnosticsDrawer.source(),
          Minga.Buffer.TextSnapshot.identity() | nil
        ) :: {:ok, pid()} | :stale | :unavailable
  defp remedy_source(workspace, {{window, generation}, buffer, version, uri, revision}, snapshot) do
    with %Window{id: ^window, accessibility_generation: ^generation, content: {:buffer, ^buffer}} <-
           Map.get(workspace.windows.map, window),
         ^uri <- buffer_uri(buffer),
         ^revision <- publication_revision(uri),
         :ok <- check_buffer_revision(buffer, version, snapshot) do
      {:ok, buffer}
    else
      _stale -> :stale
    end
  catch
    :exit, {_, {GenServer, :call, [^buffer | _]}} -> :unavailable
  end

  @spec current(EditorState.t()) :: DiagnosticsDrawer.t() | nil
  defp current(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.diagnostics_drawer(shell)

  defp current(%EditorState{}), do: nil

  @spec publication_revision(Diagnostics.uri() | nil) :: Diagnostics.revision()
  defp publication_revision(nil), do: 0
  defp publication_revision(uri), do: Diagnostics.revision(uri)

  @spec capture(Window.t(), DiagnosticsDrawer.t() | nil) ::
          {:offered, DiagnosticsDrawer.t()} | :unavailable | :unchanged
  defp capture(
         %Window{id: id, accessibility_generation: generation, content: {:buffer, buffer}},
         prior
       ) do
    uri = buffer_uri(buffer)
    {revision, diagnostics, sources} = if uri, do: Diagnostics.report(uri), else: {0, [], []}
    check = check_status(buffer, uri, sources)

    cond do
      prior != nil and not source_uri?(prior, uri) ->
        :unavailable

      prior != nil and DiagnosticsDrawer.current?(prior, uri, revision, check) ->
        :unchanged

      true ->
        {_path, version, _seq} = snapshot = Buffer.file_sync_revision(buffer)
        rows = diagnostic_rows(buffer, diagnostics)

        drawer =
          DiagnosticsDrawer.new(
            identity(),
            {{id, generation}, buffer, version, uri, revision},
            rows,
            check
          )
          |> DiagnosticsDrawer.with_snapshot(snapshot)

        {:offered, drawer}
    end
  catch
    :exit, {_, {GenServer, :call, [^buffer | _]}} -> :unavailable
  end

  @spec check_status(pid(), Diagnostics.uri() | nil, [Diagnostics.source()]) ::
          DiagnosticsDrawer.check()
  defp check_status(buffer, uri, sources) do
    clients = Enum.filter(SyncServer.clients_for_buffer(buffer), &Process.alive?/1)
    names = for {name, pid} <- sources, pid in clients, do: name

    cond do
      clients == [] ->
        :no_server

      uri != nil and length(names) == length(clients) ->
        {:reported, uri |> SyncServer.uri_to_path() |> Path.basename(), Enum.sort(names)}

      true ->
        :awaiting_report
    end
  end

  @spec source_uri?(DiagnosticsDrawer.t(), Diagnostics.uri() | nil) :: boolean()
  defp source_uri?(drawer, uri),
    do: match?({_, _, _, ^uri, _}, DiagnosticsDrawer.source(drawer))

  @spec diagnostic_rows(pid(), [Diagnostic.t()]) :: [DiagnosticsDrawer.row()]
  defp diagnostic_rows(buffer, diagnostics) do
    needed =
      for %Diagnostic{encoding: encoding, range: %{start_line: line}} <- diagnostics,
          encoding != :utf8,
          into: MapSet.new(),
          do: line

    lines =
      if MapSet.size(needed) == 0, do: %{}, else: Buffer.lines_at(buffer, MapSet.to_list(needed))

    Enum.map(diagnostics, fn diagnostic ->
      line = Map.get(lines, diagnostic.range.start_line, "")
      position = Diagnostic.start_position(diagnostic, line)
      {identity(), position, diagnostic.severity, diagnostic.message, diagnostic.source}
    end)
  end

  @spec visit(
          EditorState.t(),
          DiagnosticsDrawer.source(),
          Diagnostic.position(),
          Minga.Buffer.TextSnapshot.identity() | nil
        ) :: EditorState.t()
  defp visit(state, source, position, snapshot) do
    {_status, next} = visit_result(state, source, position, snapshot)
    next
  end

  @spec visit_result(
          EditorState.t(),
          DiagnosticsDrawer.source(),
          Diagnostic.position(),
          Minga.Buffer.TextSnapshot.identity() | nil
        ) :: {:ok | :error, EditorState.t()}
  defp visit_result(
         state,
         {{window, generation}, buffer, version, uri, revision},
         position,
         snapshot
       ) do
    with %Window{accessibility_generation: ^generation} <-
           Map.get(state.workspace.windows.map, window),
         {:ok, prepared} <- WindowFocus.prepare_buffer_focus_result(state, window, buffer),
         ^uri <- buffer_uri(buffer),
         ^revision <- Diagnostics.revision(uri),
         {:ok, _point} <- move_to_diagnostic(buffer, version, snapshot, position) do
      next = prepared |> WindowFocus.prepared_buffer_focus_state() |> close()
      next = %{next | workspace: SessionState.mark_authoritative_scroll(next.workspace)}
      {:ok, WindowFocus.commit_prepared_buffer_focus(prepared, next)}
    else
      _stale ->
        {:error, NoticeWorkflow.publish(state, "These diagnostics changed. Open the list again.")}
    end
  catch
    :exit, _unavailable ->
      {:error, NoticeWorkflow.publish(state, "This diagnostic's buffer is no longer available.")}
  end

  @spec resolve_act_row(
          DiagnosticsDrawer.t(),
          :selected | {:row, DiagnosticsDrawer.offer_id(), DiagnosticsDrawer.row_id()}
        ) :: {DiagnosticsDrawer.offer_id(), DiagnosticsDrawer.row_id()} | nil
  defp resolve_act_row(drawer, :selected) do
    {offer_id, _rows} = DiagnosticsDrawer.publication(drawer)

    case DiagnosticsDrawer.selected(drawer) do
      row_id when is_integer(row_id) -> {offer_id, row_id}
      nil -> nil
    end
  end

  defp resolve_act_row(_drawer, {:row, offer_id, row_id}), do: {offer_id, row_id}

  @spec code_action_available?(EditorState.t(), pid(), Diagnostics.uri() | nil) :: boolean()
  defp code_action_available?(_state, _buffer, nil), do: false

  defp code_action_available?(state, buffer, _uri) do
    buffer
    |> SyncServer.clients_for_buffer(state.lsp.sync_table)
    |> Enum.any?(&client_supports_code_actions?/1)
  end

  @spec client_supports_code_actions?(pid()) :: boolean()
  defp client_supports_code_actions?(client) do
    case LSPMetadata.get(client) do
      %LSPMetadata{capabilities: %{"codeActionProvider" => provider}} ->
        provider == true or is_map(provider)

      _missing_or_unsupported ->
        false
    end
  end

  @spec dispatch_act_action(
          EditorState.t(),
          DiagnosticsDrawer.source(),
          Minga.Buffer.TextSnapshot.identity() | nil,
          Diagnostic.position(),
          Diagnostic.severity(),
          String.t(),
          act_action()
        ) :: EditorState.t()
  defp dispatch_act_action(state, source, snapshot, position, _severity, _message, :open),
    do: visit(state, source, position, snapshot)

  defp dispatch_act_action(
         state,
         source,
         snapshot,
         position,
         _severity,
         _message,
         :open_in_split
       ),
       do: visit_in_split(state, source, position, snapshot)

  defp dispatch_act_action(state, source, snapshot, position, _severity, _message, :fix) do
    case visit_result(state, source, position, snapshot) do
      {:ok, visited} -> LspActions.code_action(visited)
      {:error, noticed} -> noticed
    end
  end

  defp dispatch_act_action(
         state,
         {_, buffer, _, uri, _} = source,
         snapshot,
         {line, _col} = position,
         severity,
         message,
         :ask
       ) do
    case visit_result(state, source, position, snapshot) do
      {:ok, visited} ->
        path = if is_binary(uri), do: SyncServer.uri_to_path(uri)
        line_text = safe_line_text(buffer, line)
        context = diagnostic_ask_context(path, line, severity, message, line_text)
        InlineAsk.open_with_context(visited, buffer, line, {line, line}, context)

      {:error, noticed} ->
        noticed
    end
  end

  defp dispatch_act_action(
         state,
         _source,
         _snapshot,
         _position,
         _severity,
         message,
         :copy_message
       ) do
    Clipboard.write_async(message)
    NoticeWorkflow.publish(state, "Copied diagnostic message")
  end

  defp dispatch_act_action(
         state,
         {_, _buffer, _, uri, _},
         _snapshot,
         {line, _col},
         _severity,
         _message,
         :copy_location
       )
       when is_binary(uri) do
    LocationSource.copy_location(state, SyncServer.uri_to_path(uri), line + 1)
  end

  defp dispatch_act_action(state, _source, _snapshot, _position, _severity, _message, _action),
    do: state

  @spec visit_in_split(
          EditorState.t(),
          DiagnosticsDrawer.source(),
          Diagnostic.position(),
          Minga.Buffer.TextSnapshot.identity() | nil
        ) :: EditorState.t()
  defp visit_in_split(
         state,
         {{window, generation}, buffer, version, uri, revision},
         position,
         snapshot
       ) do
    with %Window{accessibility_generation: ^generation} <-
           Map.get(state.workspace.windows.map, window),
         ^uri <- buffer_uri(buffer),
         ^revision <- Diagnostics.revision(uri),
         :ok <- check_buffer_revision(buffer, version, snapshot) do
      split_state = Source.split_vertical_focused(state)
      new_window_id = split_state.workspace.windows.active
      new_window = Map.fetch!(split_state.workspace.windows.map, new_window_id)

      attached =
        new_window
        |> Window.show_buffer(buffer)
        |> MingaEditor.WindowSync.attach_window()

      windows = Windows.replace_window(split_state.workspace.windows, new_window_id, attached)
      focused = WindowFocus.focus_surviving_window(split_state, windows, new_window_id)

      case move_to_diagnostic(buffer, version, snapshot, position) do
        {:ok, point} ->
          updated_window =
            focused.workspace.windows.map
            |> Map.fetch!(new_window_id)
            |> Window.set_cursor(point)

          updated_windows =
            Windows.replace_window(focused.workspace.windows, new_window_id, updated_window)

          next =
            focused
            |> WindowFocus.focus_surviving_window(updated_windows, new_window_id)
            |> close()
            |> Layout.invalidate()

          %{next | workspace: SessionState.mark_authoritative_scroll(next.workspace)}

        {:error, _stale} ->
          NoticeWorkflow.publish(state, "These diagnostics changed. Open the list again.")
      end
    else
      _stale ->
        NoticeWorkflow.publish(state, "These diagnostics changed. Open the list again.")
    end
  catch
    :exit, _unavailable ->
      NoticeWorkflow.publish(state, "This diagnostic's buffer is no longer available.")
  end

  @spec safe_line_text(pid(), non_neg_integer()) :: String.t()
  defp safe_line_text(buffer, line) do
    Buffer.content_on_lines(buffer, line, line)
  catch
    :exit, _gone -> ""
  end

  @spec diagnostic_ask_context(
          String.t() | nil,
          non_neg_integer(),
          Diagnostic.severity(),
          String.t(),
          String.t()
        ) :: String.t()
  defp diagnostic_ask_context(path, line, severity, message, line_text) do
    where = if is_binary(path), do: "#{Path.basename(path)}:#{line + 1}", else: "line #{line + 1}"
    header = "Fix this #{severity} diagnostic at #{where}: #{message}"
    if line_text == "", do: header, else: header <> "\n\n" <> line_text
  end

  @spec check_buffer_revision(
          pid(),
          non_neg_integer(),
          Minga.Buffer.TextSnapshot.identity() | nil
        ) :: :ok | :stale
  defp check_buffer_revision(buffer, _version, {_, _, _} = snapshot) do
    if Buffer.file_sync_revision(buffer) == snapshot, do: :ok, else: :stale
  end

  defp check_buffer_revision(buffer, version, nil) do
    if match?({_, ^version, _}, Buffer.file_sync_revision(buffer)), do: :ok, else: :stale
  end

  @spec move_to_diagnostic(
          pid(),
          non_neg_integer(),
          Minga.Buffer.TextSnapshot.identity() | nil,
          Diagnostic.position()
        ) :: {:ok, Diagnostic.position()} | {:error, :stale | :position_out_of_range}
  defp move_to_diagnostic(buffer, _version, {_, _, _} = snapshot, position),
    do: Buffer.move_to_if_snapshot(buffer, snapshot, position)

  defp move_to_diagnostic(buffer, version, nil, position) do
    case Buffer.file_sync_revision(buffer) do
      {_, ^version, _} = snapshot -> Buffer.move_to_if_snapshot(buffer, snapshot, position)
      _stale -> {:error, :stale}
    end
  end

  @spec buffer_uri(pid()) :: Diagnostics.uri() | nil
  defp buffer_uri(buffer) do
    case Buffer.file_path(buffer) do
      nil -> nil
      path -> SyncServer.path_to_uri(path)
    end
  end

  @spec identity() :: pos_integer()
  defp identity, do: System.unique_integer([:positive, :monotonic])

  @spec install(EditorState.t(), TraditionalState.t()) :: EditorState.t()
  defp install(state, shell),
    do: %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell)}
end
