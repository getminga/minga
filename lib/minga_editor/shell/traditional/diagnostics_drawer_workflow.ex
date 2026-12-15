defmodule MingaEditor.Shell.Traditional.DiagnosticsDrawerWorkflow do
  @moduledoc "Captures a buffer's diagnostics and applies drawer actions to the exact offered window and publication."

  alias Minga.Buffer
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.LSP.SyncServer
  alias MingaEditor.Commands.Lsp, as: LspCommands
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.{DiagnosticsDrawer, NoticeWorkflow}
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.{Window, WindowFocus}

  @type action ::
          :close | {:visit, DiagnosticsDrawer.row_id()} | {:remedy, DiagnosticsDrawer.remedy()}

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

  @doc "Applies a mouse action only to the visible offer it names."
  @spec click(EditorState.t(), DiagnosticsDrawer.offer_id(), action()) :: EditorState.t()
  def click(state, offer, action) do
    with :diagnostics <- MingaEditor.FocusOwner.derive(state).surface,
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

  @spec diagnostic_rows(pid(), [Diagnostic.t()]) :: [Minga.RenderModel.UI.DiagnosticsDrawer.row()]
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
  defp visit(state, {{window, generation}, buffer, version, uri, revision}, position, snapshot) do
    with %Window{accessibility_generation: ^generation} <-
           Map.get(state.workspace.windows.map, window),
         {:ok, prepared} <- WindowFocus.prepare_buffer_focus_result(state, window, buffer),
         ^uri <- buffer_uri(buffer),
         ^revision <- Diagnostics.revision(uri),
         {:ok, _point} <- move_to_diagnostic(buffer, version, snapshot, position) do
      next = prepared |> WindowFocus.prepared_buffer_focus_state() |> close()
      next = %{next | workspace: SessionState.mark_authoritative_scroll(next.workspace)}
      WindowFocus.commit_prepared_buffer_focus(prepared, next)
    else
      _stale -> NoticeWorkflow.publish(state, "These diagnostics changed. Open the list again.")
    end
  catch
    :exit, _unavailable ->
      NoticeWorkflow.publish(state, "This diagnostic's buffer is no longer available.")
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
