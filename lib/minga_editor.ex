defmodule MingaEditor do
  @moduledoc """
  Editor orchestration GenServer.

  Ties together the buffer, port manager, viewport, and modal FSM. Receives
  input events from the Port Manager, routes them through `Minga.Mode.process/3`,
  executes the resulting commands against the buffer, recomputes the visible
  region, and sends render commands back to the Zig renderer.

  The editor starts in **Normal mode** (Vim-style). The status line reflects
  the current mode: `-- NORMAL --`, `-- INSERT --`, etc.
  """

  use GenServer

  alias MingaEditor.Agent.Arrival
  alias MingaEditor.Agent.TranscriptSync
  alias MingaEditor.Agent.SessionFollowUp
  alias MingaEditor.Agent.TurnRequest
  alias MingaEditor.Agent.SubagentPeekComposer
  alias MingaEditor.Agent.SubagentPeekSession
  alias MingaEditor.Agent.SessionStart
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.Events
  alias MingaEditor.Agent.UIState
  alias Minga.Buffer
  alias Minga.Editing.Completion
  alias Minga.Events, as: EventBus
  alias Minga.Git
  alias Minga.Help.Lookup, as: HelpLookup

  alias Minga.Diagnostics.Decorations, as: DiagDecorations
  alias MingaEditor.Commands
  alias MingaEditor.CommandFindingsWorkflow
  alias MingaEditor.CompletionHandling
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.SourceFinalizer
  alias MingaEditor.FileWatcherHelpers
  alias MingaEditor.Help.CommandFacts
  alias MingaEditor.HighlightSync
  alias MingaEditor.KeyDispatch
  alias MingaEditor.Layout
  alias MingaEditor.InlineAsk.Events, as: InlineAskEvents
  alias MingaEditor.InlineEdit.Events, as: InlineEditEvents

  alias MingaEditor.Observatory
  alias MingaEditor.NativeIPC.OperationNativeResult
  alias MingaEditor.NativeIPC.OperationReceipt
  alias MingaEditor.NativeIPC.Identity, as: NativeIPCIdentity
  alias MingaEditor.NativeIPC.Navigation, as: NativeIPCNavigation
  alias MingaEditor.NativeIPC.NavigationCommand
  alias MingaEditor.NativeIPC.NativePresentationObservation
  alias MingaEditor.NativeIPC.Server, as: NativeIPCServer
  alias MingaEditor.UI.Picker.MatchEffect
  alias MingaEditor.PresentationTarget
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Protocol, as: FrontendProtocol
  alias MingaEditor.Control.Navigate, as: ControlNavigate
  alias MingaEditor.Control.Sessions, as: ControlSessions
  alias MingaEditor.MCP.Tools, as: MCPTools
  alias MingaEditor.ResultListWorkflow
  alias MingaEditor.Renderer
  alias MingaEditor.SemanticTokenSync
  alias MingaEditor.Startup
  alias MingaEditor.State.ResourcePressure
  alias MingaEditor.Viewport

  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.MessageLog
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Handlers.GuiActionHandler
  require GuiActionHandler
  alias MingaEditor.Handlers.HighlightHandler
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.Handlers.RenderHandler
  alias MingaEditor.Handlers.SessionHandler
  # WarningLog removed in #825; warnings route through MessageLog with level override
  alias MingaEditor.Window
  alias MingaEditor.Input
  alias Minga.LSP.SyncServer, as: LspSyncServer
  alias Minga.Mode
  alias Minga.Log
  alias Minga.Telemetry.StartupTimer
  # PopupLifecycle alias removed: warnings popup replaced by bottom panel (#825)

  @typedoc """
  Options for starting the editor.

  `:redirect_console` says whether this editor owns the VM's console. An editor that owns it moves log output and `:standard_error` to the log file, so nothing paints over the terminal it draws on. That change is VM-wide. It defaults to true for every backend except `:headless`. An editor that shares its VM, such as one started by a test, passes false.
  """
  @type start_opt ::
          {:name, GenServer.name() | nil}
          | {:backend, MingaEditor.State.backend()}
          | {:redirect_console, boolean()}
          | {:rendering, MingaEditor.State.rendering_policy()}
          | {:port_manager, GenServer.server()}
          | {:parser_manager, GenServer.server()}
          | {:parser_query_timeout, pos_integer()}
          | {:keymap_server, GenServer.server()}
          | {:options_server, GenServer.server() | nil}
          | {:project_server, GenServer.server()}
          | {:events_registry, EventBus.registry()}
          | {:panel_publication, Minga.Extension.Publication.t() | GenServer.server()}
          | {:effect_scheduler, GenServer.server()}
          | {:file_tree_duplicate_backend, MingaEditor.Commands.FileTree.DuplicateBackend.t()}
          | {:file_tree_new_file_backend, MingaEditor.Commands.FileTree.NewFileBackend.t()}
          | {:buffer, pid()}
          | {:width, pos_integer()}
          | {:height, pos_integer()}
          | {:editing_model, :vim | :cua}
          | {:shell, :traditional | module()}
          | {:project_root, String.t() | nil}
          | {:swap_dir, String.t()}
          | {:session_dir, String.t()}
          | {:startup_file, String.t() | nil}
          | {:startup_directory, String.t() | nil}
          | {:home, keyword()}
          | {:suppress_tool_prompts, boolean()}
          | {:agent_arrival_budget_ms, non_neg_integer()}
          | {:agent_task_clock, MingaEditor.State.AgentConnection.task_clock() | nil}
          | {:agent_monotonic_clock, MingaEditor.State.AgentConnection.monotonic_clock() | nil}
          | {:pane_generation_allocator, (-> pos_integer())}
          | {:content_epoch_allocator, (-> pos_integer())}

  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Mouse, as: MouseState

  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow

  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow

  @typedoc "Internal state."
  @type state :: EditorState.t()

  # ── Client API ──────────────────────────────────────────────────────────────

  @doc false
  @spec child_spec([start_opt()]) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {MingaEditor.GenerationSupervisor, :start_editor_generation_link, [opts]},
      restart: :permanent,
      shutdown: :infinity,
      type: :supervisor,
      modules: [MingaEditor.GenerationSupervisor]
    }
  end

  @doc "Starts an Editor owner with an existing generation-owned effect scheduler."
  @spec start_link([start_opt()]) :: GenServer.on_start()
  def start_link(opts \\ []), do: start_owner_link(opts)

  @doc "OTP child start for the Editor owner inside a generation boundary."
  @spec start_owner_link([start_opt()]) :: GenServer.on_start()
  def start_owner_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Opens a file in the editor."
  @spec open_file(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def open_file(server \\ __MODULE__, file_path) when is_binary(file_path) do
    GenServer.call(server, {:open_file, file_path})
  end

  @doc "Opens a native IPC target and applies request-local editor mode."
  @spec open_native(String.t(), boolean(), GenServer.server()) :: :ok | {:error, term()}
  def open_native(path, editor_mode?, server \\ __MODULE__)
      when is_binary(path) and is_boolean(editor_mode?) do
    GenServer.call(server, {:open_native, path, editor_mode?}, 15_000)
  end

  @doc "Opens one native IPC target and starts its correlated presentation receipt."
  @spec open_native_receipt(
          String.t(),
          boolean(),
          OperationReceipt.t(),
          GenServer.server(),
          GenServer.server()
        ) :: :ok | {:error, term()}
  def open_native_receipt(path, editor_mode?, receipt, receipt_server, server \\ __MODULE__)
      when is_binary(path) and is_boolean(editor_mode?) do
    GenServer.call(
      server,
      {:open_native_receipt, path, editor_mode?, receipt, receipt_server},
      15_000
    )
  end

  @doc "Returns one bounded semantic inspection from the serialized Editor owner."
  @spec native_inspect(
          NativeIPCIdentity.t(),
          String.t() | nil,
          pos_integer(),
          GenServer.server()
        ) :: {:ok, map()} | {:error, atom()}
  def native_inspect(identity, continuation, choice_limit, server \\ __MODULE__) do
    GenServer.call(server, {:native_inspect, identity, continuation, choice_limit}, 15_000)
  end

  @doc """
  Reads installed Help in a local editor context without dispatching any action.

  Pass the running editor and either `:active` or `{:window, id}`. For example,
  `MingaEditor.help_lookup("command:format_buffer", {MingaEditor, :active})`.
  Exact API lookups and continuations use the installed reference without inspecting a pane.
  This local Elixir API is not a tool grant.
  """
  @spec help_lookup(String.t(), {GenServer.server(), :active | {:window, Window.id()}}) ::
          {:ok, HelpLookup.answer()} | {:error, :invalid_arguments}
  def help_lookup(query, {server, pane})
      when pane == :active or
             (is_tuple(pane) and tuple_size(pane) == 2 and
                elem(pane, 0) == :window and is_integer(elem(pane, 1))) do
    HelpLookup.call(%{"query" => query}, :host, fn selection ->
      read_help_commands(server, pane, selection)
    end)
  end

  @spec read_help_commands(
          GenServer.server(),
          :active | {:window, Window.id()},
          CommandFacts.selection()
        ) :: {:ok, [HelpLookup.command_fact()]} | {:error, CommandFacts.reason()}
  defp read_help_commands(server, pane, selection) do
    GenServer.call(server, {:read_local_help_commands, pane, selection})
  catch
    :exit, _ -> {:error, :unverified}
  end

  @doc "Applies one exact semantic navigation request and records its receipt."
  @spec native_navigation(
          NativeIPCIdentity.t(),
          NavigationCommand.t(),
          OperationReceipt.t(),
          GenServer.server(),
          GenServer.server()
        ) :: :ok | {:error, term()}
  def native_navigation(identity, command, receipt, receipt_server, server \\ __MODULE__) do
    GenServer.call(
      server,
      {:native_navigation, identity, command, receipt, receipt_server},
      15_000
    )
  end

  @doc "Opens and target-binds a native IPC wait request."
  @spec open_wait(
          String.t(),
          boolean(),
          String.t(),
          pid(),
          GenServer.server(),
          GenServer.server()
        ) :: :ok | {:error, term()}
  def open_wait(
        path,
        editor_mode?,
        request_id,
        waiter,
        server \\ __MODULE__,
        wait_tracker \\ Minga.Frontend.WaitRequests
      )
      when is_binary(path) and is_boolean(editor_mode?) and is_binary(request_id) and
             is_pid(waiter) do
    GenServer.call(
      server,
      {:open_wait, path, editor_mode?, request_id, waiter, wait_tracker},
      15_000
    )
  end

  @doc "Triggers a full re-render of the current state."
  @spec render(GenServer.server()) :: :ok
  def render(server \\ __MODULE__) do
    GenServer.cast(server, :render)
  end

  @doc """
  Ensures a buffer exists for the given file path, opening one if needed.

  Delegates to the Editor GenServer so it can use the editor's options server
  for buffer creation, then registers the buffer in the workspace (buffer list,
  monitoring, log message). The buffer is added in the background without
  switching the active window.

  Layer 2 callers that need workspace registration should use this function.
  Layer 1 callers (agent tools) should use `Buffer.ensure_for_path/1` directly.
  """
  @spec ensure_buffer_for_path(String.t(), GenServer.server()) ::
          {:ok, pid()} | {:error, term()}
  def ensure_buffer_for_path(path, server \\ __MODULE__) do
    case live_editor_server(server) do
      nil -> Buffer.ensure_for_path(path)
      live_server -> ensure_buffer_for_path_via_editor(path, live_server)
    end
  end

  @spec live_editor_server(GenServer.server()) :: pid() | nil
  defp live_editor_server(server) when is_pid(server) do
    if Process.alive?(server), do: server, else: nil
  end

  defp live_editor_server(server), do: GenServer.whereis(server)

  @spec ensure_buffer_for_path_via_editor(String.t(), pid()) :: {:ok, pid()} | {:error, term()}
  defp ensure_buffer_for_path_via_editor(path, live_server) do
    GenServer.call(live_server, {:ensure_buffer_for_path, path})
  catch
    :exit, reason -> handle_ensure_buffer_call_exit(reason, path)
  end

  @spec handle_ensure_buffer_call_exit(term(), String.t()) :: {:ok, pid()} | {:error, term()}
  defp handle_ensure_buffer_call_exit(reason, path) do
    if stale_editor_call_exit?(reason) do
      Buffer.ensure_for_path(path)
    else
      exit(reason)
    end
  end

  @spec stale_editor_call_exit?(term()) :: boolean()
  defp stale_editor_call_exit?({reason, {GenServer, :call, _args}}),
    do: reason in [:noproc, :normal, :shutdown] or match?({:shutdown, _}, reason)

  defp stale_editor_call_exit?(reason), do: reason in [:noproc, :normal, :shutdown]

  @doc "Send an async message to the Editor GenServer. Used by background tasks."
  @spec cast(term(), GenServer.server()) :: :ok
  def cast(msg, server \\ __MODULE__) do
    GenServer.cast(server, msg)
  end

  # ── Server Callbacks ─────────────────────────────────────────────────────────

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    StartupTimer.mark(:editor_init)

    # Tune GC for the Editor process: frequent full sweeps reclaim binary
    # refs from the render loop, and a larger initial heap avoids repeated
    # grow-and-GC cycles during startup.
    Process.flag(:fullsweep_after, 20)
    Process.flag(:min_heap_size, 4096)

    # Home can start repository discovery while building its initial snapshot.
    EventBus.subscribe(
      :git_status_changed,
      Keyword.get(opts, :events_registry, EventBus.default_registry())
    )

    {:ok, panel_host} = open_panel_host(Keyword.get(opts, :panel_publication))
    :ok = Minga.Extension.Publication.attach(panel_host, self())

    state =
      opts
      |> Keyword.put(:panel_publication, panel_host)
      |> Keyword.put(:panel_owner_monitor, Process.monitor(panel_host.owner))
      |> Startup.build_initial_state()
      |> MingaEditor.Extension.PanelOffers.capture()
      |> MingaEditor.Extension.Sidebar.View.capture()

    :ok = attach_effect_scheduler(state.effect_scheduler)
    :ok = SourceFinalizer.ensure_cleanup_registered()

    renderer_pid = renderer_pid_for_backend(state.frontend.backend)

    interaction_reader =
      if is_pid(renderer_pid) do
        MingaEditor.Renderer.Server.text_interaction_reader(renderer_pid)
      end

    if state.frontend.backend != :headless and is_nil(renderer_pid) do
      Log.warning(:editor, "Renderer.Server not found at init; rendering synchronously")
    end

    state = %{
      state
      | render:
          MingaEditor.State.Render.connect_renderer(
            state.render,
            renderer_pid,
            interaction_reader
          )
    }

    # Agent stream coalescer (#2289). Linked to the Editor so it shares the
    # Editor's lifecycle: it subscribes to agent sessions on the Editor's behalf
    # and forwards coalesced {:agent_stream_batch, ...} messages back here,
    # keeping per-delta traffic out of the Editor mailbox.
    {:ok, ingest} = MingaEditor.Agent.Ingest.start_link(editor: self())

    state = %{
      state
      | agent_connection:
          MingaEditor.State.AgentConnection.connect_ingest(state.agent_connection, ingest)
    }

    # Logger redirect and startup messages
    if Keyword.get(opts, :redirect_console, state.frontend.backend != :headless) do
      log_path = Minga.LoggerHandler.install()
      Log.info(:editor, "Editor started")
      Log.info(:editor, "Log file: #{log_path}")
    else
      Log.info(:editor, "Editor started")
    end

    state = Startup.apply_config_options(state)
    events_registry = state.extension_surfaces.events_registry
    EventBus.subscribe(:diagnostics_updated, events_registry)
    EventBus.subscribe(:lsp_status_changed, events_registry)
    EventBus.subscribe(:lsp_visibility_requested, events_registry)
    EventBus.subscribe(:lsp_document_synced, events_registry)
    EventBus.subscribe(:file_watcher_ready, events_registry)
    EventBus.subscribe(:buffer_opened, events_registry)
    EventBus.subscribe(:buffer_path_changed, events_registry)
    EventBus.subscribe(:buffer_closed, events_registry)
    EventBus.subscribe(:buffer_crashed, events_registry)
    EventBus.subscribe(:buffer_filetype_changed, events_registry)
    EventBus.subscribe(:buffer_syntax_changed, events_registry)
    EventBus.subscribe(:buffer_conceals_changed, events_registry)

    # Refresh file tree state when buffers, project files, git, diagnostics, or project roots change.
    EventBus.subscribe(:buffer_saved, events_registry)
    EventBus.subscribe(:buffer_save_conflict, events_registry)
    EventBus.subscribe(:buffer_changed, events_registry)
    EventBus.subscribe(:buffer_review_changed, events_registry)

    # The modeline's unreviewed count and which-key's "Review · N" read the project's review index.
    EventBus.subscribe(:review_index_changed, events_registry)
    # The Sessions sidebar reads saved session metadata from SessionCatalog's ETS snapshot.
    EventBus.subscribe(:session_catalog_changed, events_registry)
    EventBus.subscribe(:file_written, events_registry)
    EventBus.subscribe(:project_rebuilt, events_registry)
    EventBus.subscribe(:project_rebuild_failed, events_registry)
    EventBus.subscribe(:command_done, events_registry)

    # Tool manager progress: show install/update status in the status line.
    EventBus.subscribe(:tool_install_started, events_registry)
    EventBus.subscribe(:tool_install_progress, events_registry)
    EventBus.subscribe(:tool_install_complete, events_registry)
    EventBus.subscribe(:tool_install_failed, events_registry)
    EventBus.subscribe(:tool_uninstall_complete, events_registry)
    EventBus.subscribe(:tool_update_check_complete, events_registry)
    EventBus.subscribe(:tool_missing, events_registry)
    state = subscribe_messages(state, events_registry)

    unless Minga.CLI.minimal_launch?() do
      Enum.each(Minga.Config.Loader.migration_notices(), &Minga.API.message/1)

      if project_config = Minga.Config.project_config_message() do
        Minga.API.message(project_config)
      end
    end

    EventBus.subscribe(:face_overrides_changed, events_registry)
    EventBus.subscribe(:agent_session_stopped, events_registry)
    EventBus.subscribe(:agent_session_restarted, events_registry)
    EventBus.subscribe(:background_subagent_started, events_registry)
    EventBus.subscribe(:node_connected, events_registry)
    EventBus.subscribe(:node_disconnected, events_registry)
    EventBus.subscribe(:node_upgrade_required, events_registry)
    EventBus.subscribe(:load_user_themes, events_registry)
    EventBus.subscribe(:option_changed, events_registry)
    EventBus.subscribe(:extension_updates_available, events_registry)
    EventBus.subscribe(:extension_badges_changed, events_registry)
    EventBus.subscribe(:extension_install_changed, events_registry)
    EventBus.subscribe(:extension_install_output, events_registry)
    state = MingaEditor.ExtensionInstallWorkflow.load(state)
    EventBus.subscribe(:inference_route_status_changed, events_registry)
    EventBus.subscribe(:agent_provider_status_changed, events_registry)
    EventBus.subscribe(:agent_model_discovery_changed, events_registry)
    EventBus.subscribe(:agent_shared_model_discovery_changed, events_registry)

    if state.frontend.backend != :headless do
      Startup.announce_git_extended_opt_in(state.workspace.file_tree.project_root)
    end

    # Monitor all initial buffers so we get :DOWN when they die.
    all_initial_pids =
      state.workspace.buffers.list ++
        Enum.filter(
          [state.workspace.buffers.help],
          &is_pid/1
        )

    state = MingaEditor.Handlers.BufferRegistry.monitor_buffers(state, all_initial_pids)
    state = FileWatcherHelpers.restore_authority(state, FileWatcherHelpers.watcher_pid())

    # Schedule periodic eviction of inactive tree-sitter parse trees.
    if state.frontend.backend != :headless do
      Process.send_after(self(), :evict_parser_trees, HighlightSync.eviction_check_interval_ms())
    end

    state =
      state
      |> Startup.open_startup_file(opts)
      |> Startup.open_startup_directory(opts)
      |> MingaEditor.Remote.HostDrift.sync_initial()

    :ok = Startup.announce_retired_startup_choices()

    StartupTimer.mark(:editor_init_done)
    StartupTimer.schedule_fallback_report()
    {:ok, state}
  end

  # Messages logged before this subscription (startup warnings, or everything before a restart)
  # reach the drawer from the `*Messages*` history, which records the default registry's stream.
  @spec subscribe_messages(state(), EventBus.registry()) :: state()
  defp subscribe_messages(state, events_registry) do
    subscribed_after = :erlang.unique_integer([:monotonic, :positive])
    EventBus.subscribe(:log_message, events_registry)

    if events_registry == EventBus.default_registry(),
      do: MessageLog.backfill(state, Minga.Log.MessagesBuffer.history(), subscribed_after),
      else: state
  end

  @impl true
  @spec terminate(term(), state()) :: :ok
  def terminate(_reason, _state) do
    # Do NOT uninstall the LoggerHandler here. OTP emits crash reports
    # AFTER terminate returns, so uninstalling would restore the default
    # stderr handler and the crash report would corrupt the TUI. The
    # LoggerHandler stays installed across Editor restarts; its ETS buffer
    # captures crash reports and flush_buffer/0 replays them on the next
    # init. Cleanup happens in Application.stop/1 (clean shutdown only).
    :ok
  end

  @impl true
  @spec format_status(map()) :: map()
  def format_status(status) do
    # The OTP debug log may retain an earlier attachment fetch even after its picker closes.
    status = status |> Map.replace(:log, :redacted) |> redact_status_queue()

    cond do
      private_attachment_modal?(Map.get(status, :state)) or
        private_home_images?(Map.get(status, :state)) or
        private_held_image_attaches?(Map.get(status, :state)) or
          private_attachment_message?(Map.get(status, :message)) ->
        status
        |> Map.replace(:state, :redacted)
        |> Map.replace(:message, :attachment_picker)
        |> Map.replace(:reason, :redacted)

      sensitive_onboarding_modal?(Map.get(status, :state)) or
        sensitive_ordered_input?(Map.get(status, :state)) or
          sensitive_onboarding_message?(Map.get(status, :message)) ->
        status
        |> Map.replace(:state, :redacted)
        |> Map.replace(:message, :onboarding_redacted)
        |> Map.replace(:reason, :redacted)

      private_prompt_history?(Map.get(status, :state)) or
          private_prompt_history_message?(Map.get(status, :message)) ->
        status
        |> Map.replace(:state, :redacted)
        |> Map.replace(:message, :redacted)
        |> Map.replace(:reason, :redacted)

      true ->
        status
    end
  end

  @spec redact_status_queue(map()) :: map()
  defp redact_status_queue(%{queue: queue} = status) when is_list(queue) do
    redacted =
      Enum.map(queue, fn msg ->
        if sensitive_onboarding_message?(msg) or private_attachment_message?(msg) or
             private_prompt_history_message?(msg),
           do: :redacted,
           else: msg
      end)

    Map.put(status, :queue, redacted)
  end

  defp redact_status_queue(status), do: status

  @spec sensitive_onboarding_modal?(term()) :: boolean()
  defp sensitive_onboarding_modal?(%EditorState{
         shell_runtime: %{
           state: %{modal: {:onboarding, %MingaEditor.State.Onboarding{gateway_token: token}}}
         }
       }),
       do: MingaAgent.Credentials.Secret.non_empty?(token)

  defp sensitive_onboarding_modal?(_state), do: false

  @spec sensitive_ordered_input?(term()) :: boolean()
  defp sensitive_ordered_input?(%EditorState{interaction: %{ordered_input: ordered}}),
    do: Input.Ordered.contains_sensitive?(ordered)

  defp sensitive_ordered_input?(_state), do: false

  @spec sensitive_onboarding_message?(term()) :: boolean()
  defp sensitive_onboarding_message?(
         {:minga_input, {:gui_action, {:onboarding_api_key_save, _, _}}}
       ),
       do: true

  defp sensitive_onboarding_message?(
         {:minga_input, {:gui_action, {:onboarding_gateway_update, {:set_token, _}}}}
       ),
       do: true

  defp sensitive_onboarding_message?({:minga_input, {:onboarding_api_key_save, _, _}}), do: true

  defp sensitive_onboarding_message?(
         {:minga_input, {:onboarding_gateway_update, {:set_token, _}}}
       ),
       do: true

  defp sensitive_onboarding_message?({:onboarding_finish_saved, _, _, _}), do: true
  defp sensitive_onboarding_message?({:onboarding_finish_result, _, _}), do: true
  defp sensitive_onboarding_message?({:onboarding_finish_result, _, _, _}), do: true
  defp sensitive_onboarding_message?({:onboarding_finish_result, _, _, _, _}), do: true
  defp sensitive_onboarding_message?({:onboarding_oauth_result, _, _}), do: true
  defp sensitive_onboarding_message?({:onboarding_oauth_outcome, _, _}), do: true
  defp sensitive_onboarding_message?({:onboarding_gateway_verify_result, _, _, _}), do: true
  defp sensitive_onboarding_message?(_message), do: false

  @spec private_attachment_modal?(term()) :: boolean()
  defp private_attachment_modal?(%EditorState{
         shell_runtime: %{
           state: %{modal: {:picker, %MingaEditor.State.ModalOverlay.Picker{} = payload}}
         }
       }) do
    MingaEditor.State.Picker.private_attachment?(payload.picker_ui) or
      match?(%{prompt_ui: %{kind: :new_task}}, payload.return_prompt)
  end

  defp private_attachment_modal?(%EditorState{
         shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: %{kind: :new_task}}}}}
       }),
       do: true

  defp private_attachment_modal?(_state), do: false

  @spec private_home_images?(term()) :: boolean()
  defp private_home_images?(%EditorState{workspace: %{launchpad: %{composer_images: [_ | _]}}}),
    do: true

  defp private_home_images?(%EditorState{
         conversations: conversations,
         agent_connection: connection
       }) do
    Enum.any?(conversations, &match?({_, %{pending_home_draft: %{images: [_ | _]}}}, &1)) or
      Enum.any?(
        connection.session_starts,
        &match?({_, %{start_request: %{follow_up: {:home_prompt, %{images: [_ | _]}}}}}, &1)
      ) or
      Enum.any?(
        connection.session_follow_ups,
        &match?({_, %{work: {:home_prompt, %{images: [_ | _]}}}}, &1)
      )
  end

  defp private_home_images?(_state), do: false

  @spec private_held_image_attaches?(term()) :: boolean()
  defp private_held_image_attaches?(%EditorState{
         workspace: %{agent_ui: %{panel: panel}},
         conversations: conversations
       }) do
    private_pending_attach_panel?(panel) or
      Enum.any?(conversations, fn {_, %{ui: %{panel: conv_panel}}} ->
        private_pending_attach_panel?(conv_panel)
      end)
  end

  defp private_held_image_attaches?(_state), do: false

  @spec private_pending_attach_panel?(term()) :: boolean()
  defp private_pending_attach_panel?(%{
         held_image_attaches: held_images,
         held_text_attaches: held_texts,
         image_attaches: images,
         text_attaches: texts
       }),
       do: held_images != [] or held_texts != [] or map_size(images) > 0 or map_size(texts) > 0

  defp private_pending_attach_panel?(_panel), do: false

  @spec private_prompt_history?(term()) :: boolean()
  defp private_prompt_history?(%EditorState{
         workspace: %{agent_ui: %{panel: %{history_preview: preview}}}
       })
       when is_pid(preview),
       do: true

  defp private_prompt_history?(%EditorState{
         conversations: conversations,
         agent_connection: %{turn_requests: requests}
       }) do
    Enum.any?(requests, &match?({_, %TurnRequest{work: {:recall, _, _, _, _}}}, &1)) or
      Enum.any?(
        conversations,
        &match?({_, %{ui: %{panel: %{history_preview: preview}}}} when is_pid(preview), &1)
      )
  end

  defp private_prompt_history?(_state), do: false

  @spec private_prompt_history_message?(term()) :: boolean()
  defp private_prompt_history_message?({:composer_mentions_read, %{selection: _}, _}), do: true
  defp private_prompt_history_message?(_message), do: false

  @spec private_attachment_message?(term()) :: boolean()
  defp private_attachment_message?({:effect_result, _, %Outcome{} = outcome}),
    do: private_attachment_outcome?(outcome)

  defp private_attachment_message?({:effect_lifecycle, %Outcome{} = outcome}),
    do: private_attachment_outcome?(outcome)

  defp private_attachment_message?(
         {:minga_input, {:gui_action, {:drop_files, _, {:home, _}, _}}}
       ),
       do: true

  defp private_attachment_message?({:minga_input, {:gui_action, {:drop_image_data, _, _, _}}}),
    do: true

  defp private_attachment_message?({:drop_image_prepared, _, _}), do: true
  defp private_attachment_message?({:minga_input, {:drop_image_prepared, _, _}}), do: true

  defp private_attachment_message?({[:alias | _], {:image, _}}), do: true
  defp private_attachment_message?({ref, {:image, _}}) when is_reference(ref), do: true

  defp private_attachment_message?({:composer_images_read, _, _}), do: true
  defp private_attachment_message?({:composer_texts_read, _, _}), do: true

  defp private_attachment_message?(_message), do: false

  @spec private_attachment_outcome?(Outcome.t()) :: boolean()
  defp private_attachment_outcome?(%Outcome{
         request: %Request{effect: %MingaEditor.UI.Picker.FetchEffect{} = effect}
       }),
       do: MingaEditor.UI.Picker.FetchEffect.sensitive?(effect)

  defp private_attachment_outcome?(%Outcome{
         request: %Request{effect: %MingaEditor.Effects.HomeImageDrop{}}
       }),
       do: true

  defp private_attachment_outcome?(_outcome), do: false

  @spec attach_effect_scheduler(GenServer.server() | nil) :: :ok
  defp attach_effect_scheduler(nil),
    do: raise(ArgumentError, "an Editor effect scheduler is required")

  defp attach_effect_scheduler(scheduler) do
    :ok = EffectScheduler.attach(scheduler, self())
  end

  @spec renderer_pid_for_backend(EditorState.backend()) :: pid() | nil
  defp renderer_pid_for_backend(:headless), do: nil
  defp renderer_pid_for_backend(_backend), do: GenServer.whereis(MingaEditor.Renderer.Server)

  @impl true
  @spec handle_call(term(), GenServer.from(), state()) :: {:reply, term(), state()}
  def handle_call({:sidebar_focused?, key}, _from, state) do
    state = MingaEditor.Extension.Sidebar.View.capture(state)
    {:reply, MingaEditor.Extension.NativeFocus.selected_rail_key(state) == key, state}
  end

  def handle_call({:read_local_help_commands, pane, selection}, {reader, _tag}, state)
      when node(reader) == node() do
    origin = CommandFacts.capture(state, pane)

    reply =
      with {:ok, snapshot} <- CommandFacts.read(state, origin, :native, selection) do
        {:ok, Enum.map(snapshot.commands, &CommandFacts.public_fact/1)}
      end

    {:reply, reply, state}
  end

  def handle_call({:read_local_help_commands, _pane, _selection}, _from, state),
    do: {:reply, {:error, :no_subject}, state}

  def handle_call(
        {:read_attached_command_help, session, generation, worker, request},
        {worker, _tag},
        state
      ) do
    result = MingaEditor.Agent.CommandHelp.read(state, session, generation, worker, request)
    {:reply, result, state}
  end

  def handle_call(
        {:read_attached_command_help, _session, _generation, _worker, _request},
        _from,
        state
      ),
      do: {:reply, {:error, :no_subject}, state}

  def handle_call(
        {:stage_remote_attachment, request,
         {server, id, session,
          %MingaEditor.Remote.SessionClient.Attachment{pid: endpoint, id: id, session: session}} =
           handle, fenced},
        {worker, _tag},
        state
      )
      when node(worker) == node() and node(endpoint) == node() do
    if Map.get(state.remote.server_status, server) != :disconnected and
         MingaEditor.Agent.ConversationRestore.accepts_identity?(state, {id, server}) do
      case MingaEditor.State.Remote.stage_attach(state.remote, request, handle, fenced) do
        {:ok, remote} -> {:reply, :ok, %{state | remote: remote}}
        :stale -> {:reply, {:error, :stale_attachment}, state}
      end
    else
      {:reply, {:error, :stale_attachment}, state}
    end
  end

  def handle_call({:stage_remote_attachment, _request, _handle, _fenced}, _from, state),
    do: {:reply, {:error, :stale_attachment}, state}

  def handle_call({:open_file, file_path}, _from, state) do
    case BufferRegistry.open_file_by_path_result(state, file_path) do
      {:ok, new_state} ->
        new_state = new_state |> observe_input_focus() |> Renderer.render_or_async()
        {:reply, :ok, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:open_native, path, editor_mode?}, _from, state),
    do: handle_open_native(state, path, editor_mode?)

  def handle_call(
        {:open_native_receipt, path, editor_mode?, receipt, receipt_server},
        _from,
        state
      ),
      do: handle_open_native_receipt(state, path, editor_mode?, receipt, receipt_server)

  def handle_call({:native_inspect, identity, continuation, choice_limit}, _from, state) do
    {:reply, NativeIPCNavigation.inspect(state, identity, continuation, choice_limit), state}
  end

  def handle_call(
        {:native_navigation, identity, command, receipt, receipt_server},
        _from,
        state
      ) do
    {:reply, result, state} =
      handle_native_navigation(state, identity, command, receipt, receipt_server)

    {:reply, result, observe_input_focus(state)}
  end

  def handle_call(:mcp_runtime_info, _from, state) do
    info = %{
      workspace_root: MCPTools.resolve_workspace_root(state),
      platform: state.frontend.capabilities.platform,
      backend: state.frontend.backend
    }

    {:reply, {:ok, info}, state}
  end

  def handle_call({:mcp_get_context, scope_id, continuation, choice_limit}, _from, state) do
    {:reply, MCPTools.build_context(state, scope_id, continuation, choice_limit), state}
  end

  def handle_call({:mcp_discover_operations, scope_id, args, deps}, _from, state) do
    {:reply, MingaEditor.MCP.Operations.discover(state, scope_id, args, deps), state}
  end

  def handle_call({:mcp_invoke_operation, scope_id, args, deps}, {caller, _}, state)
      when node(caller) == node() do
    deps = Map.put(deps, :observe_focus, &observe_input_focus/1)
    {reply, next} = MingaEditor.MCP.Operations.invoke(state, caller, scope_id, args, deps)
    {:reply, reply, next}
  end

  def handle_call({:mcp_invoke_operation, _scope_id, _args, _deps}, _from, state),
    do: {:reply, {:error, :not_available}, state}

  def handle_call({:mcp_authorize_operation, operation_id}, {caller, _}, state)
      when node(caller) == node() do
    case MingaEditor.MCP.Control.authorize_operation(state, operation_id) do
      {:ok, grant, next} -> {:reply, {:ok, grant}, next}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:mcp_authorize_operation, _operation_id}, _from, state),
    do: {:reply, {:error, :not_available}, state}

  def handle_call({:mcp_revoke_operation, operation_id}, {caller, _}, state)
      when node(caller) == node() do
    {:reply, :ok, MingaEditor.MCP.Control.revoke_operation(state, operation_id)}
  end

  def handle_call({:mcp_revoke_operation, _operation_id}, _from, state),
    do: {:reply, {:error, :not_available}, state}

  def handle_call(:mcp_revoke_all_operations, {caller, _}, state)
      when node(caller) == node() do
    {:reply, :ok, MingaEditor.MCP.Control.revoke_all_operations(state)}
  end

  def handle_call(:mcp_revoke_all_operations, _from, state),
    do: {:reply, {:error, :not_available}, state}

  def handle_call({:mcp_start_session, args}, {caller, _}, state) when node(caller) == node() do
    {reply, next} = ControlSessions.start_session(state, caller, args)
    {:reply, reply, next |> schedule_render(16)}
  end

  def handle_call(
        {:mcp_send_prompt, session_id, prompt, submission_id, wait?},
        {caller, _},
        state
      )
      when node(caller) == node() do
    {reply, next} =
      ControlSessions.send_prompt(state, caller, session_id, prompt, submission_id, wait?)

    {:reply, reply, next}
  end

  def handle_call({:mcp_read_turn, turn_handle, wait?}, {caller, _}, state)
      when node(caller) == node() do
    {reply, next} = ControlSessions.read_turn(state, caller, turn_handle, wait?)
    {:reply, reply, next}
  end

  def handle_call({:mcp_cancel_turn, session_id}, {caller, _}, state)
      when node(caller) == node() do
    {reply, next} = ControlSessions.cancel_turn(state, caller, session_id)
    {:reply, reply, next}
  end

  def handle_call({:mcp_clear_session, session_id}, {caller, _}, state)
      when node(caller) == node() do
    {reply, next} = ControlSessions.clear_session(state, caller, session_id)
    {:reply, reply, next}
  end

  def handle_call({:mcp_close_session, session_id}, {caller, _}, state)
      when node(caller) == node() do
    {reply, next} = ControlSessions.close_session(state, session_id)
    {:reply, reply, next |> schedule_render(16)}
  end

  def handle_call({:mcp_list_sessions, owner_filter}, _from, state) do
    {:reply, ControlSessions.list_sessions(state, owner_filter), state}
  end

  # Message bodies only while outside control is active: in plain :read_only or :sessions mode the screen shows
  # chrome, never the composer draft, transcript, notification bodies or queued text.
  def handle_call({:mcp_read_screen, transcript_limit}, _from, state) do
    screen =
      MingaEditor.Control.Screen.read(state,
        transcript_limit: transcript_limit,
        bodies: MingaEditor.MCP.Control.active?(state)
      )

    {:reply, {:ok, screen}, state}
  end

  def handle_call({:mcp_run_command, command, transcript_limit}, {caller, _}, state)
      when node(caller) == node() do
    {reply, next} = MingaEditor.MCP.Control.run_command(state, command, transcript_limit)
    {:reply, reply, observe_input_focus(next)}
  end

  # Only the generation's own MCP server, on this node, may run commands.
  def handle_call({:mcp_run_command, _command, _transcript_limit}, _from, state),
    do: {:reply, {:error, :not_available}, state}

  def handle_call(
        {:mcp_open_location, scope_id, canonical_path, line, column, wait_for, require_presented},
        {caller_pid, _tag},
        state
      ) do
    if require_presented and
         not Capabilities.supports_presented_wait?(state.frontend.capabilities) do
      {:reply, {:error, :unsupported_capability}, state}
    else
      handle_mcp_open_location(
        state,
        caller_pid,
        scope_id,
        canonical_path,
        line,
        column,
        wait_for
      )
    end
  end

  def handle_call(
        {:open_wait, path, editor_mode?, request_id, waiter, wait_tracker},
        _from,
        state
      ),
      do: handle_open_wait(state, path, editor_mode?, request_id, waiter, wait_tracker)

  def handle_call({:ensure_buffer_for_path, path}, _from, state) do
    case Buffer.ensure_for_path(path, state.extension_surfaces.events_registry,
           options_server: state.interaction.options_server
         ) do
      {:ok, pid} ->
        new_state =
          if BufferRegistry.buffer_tracked?(state, pid) do
            state
          else
            BufferRegistry.register_buffer_background(state, pid, Path.expand(path))
          end

        {:reply, {:ok, pid}, new_state}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call(:api_active_buffer, _from, %{workspace: %{buffers: %{active: nil}}} = state) do
    {:reply, {:error, :no_buffer}, state}
  end

  def handle_call(:api_active_buffer, _from, %{workspace: %{buffers: %{active: buf}}} = state) do
    {:reply, {:ok, buf}, state}
  end

  def handle_call(:api_mode, _from, state) do
    {:reply, Minga.Editing.mode(state), state}
  end

  def handle_call(:api_save, _from, %{workspace: %{buffers: %{active: nil}}} = state) do
    {:reply, {:error, :no_buffer}, state}
  end

  def handle_call(:api_save, from, %{workspace: %{buffers: %{active: buf}}} = state) do
    cond do
      InFileReview.rejecting_buffer?(state, buf) ->
        {:reply, {:error, :review_in_progress}, state}

      Buffer.storage(buf) != :local ->
        {:noreply, Commands.BufferManagement.request_remote(state, buf, :save, {:api, from})}

      true ->
        result = Buffer.save(buf)

        if result == :ok do
          Log.info_recorded(:editor, "Saved: #{Commands.Helpers.buffer_display_name(buf)}")
        end

        {:reply, result, Renderer.render_or_async(state)}
    end
  end

  def handle_call({:terminal_attach, key, session, token}, from, state) do
    next = MingaEditor.Agent.ConversationRestore.attach_terminal(state, key, session, token, from)
    {:noreply, next}
  end

  def handle_call(:terminal_detach, from, state) do
    case MingaEditor.Commands.AgentSession.detach_terminal(state, from) do
      {:pending, next} -> {:noreply, next}
      {reply, next} -> {:reply, reply, Renderer.render_or_async(next)}
    end
  end

  def handle_call({:api_execute_command, cmd}, _from, state) do
    if KeyDispatch.ordered_backend_command?(cmd) do
      next =
        state
        |> Input.Ordered.admit({:api_command, cmd}, &dispatch_admitted_input/2)
        |> present_deferred_extension_confirmation()

      {:reply, :ok, next}
    else
      # A backend focus change (including changing the selection or closing
      # a pane) must still take effect while frontend input is suspended.
      state =
        state
        |> dispatch_command(cmd)
        |> MingaEditor.LspActions.reconcile_selection()
        |> MingaEditor.Shell.Traditional.NoticeWorkflow.reconcile_source()
        |> MingaEditor.Commands.Extensions.resume_update_confirmation()
        |> observe_input_focus()
        |> Renderer.render_or_async()

      {:reply, :ok, state}
    end
  end

  def handle_call({:api_set_fold_ranges, ranges}, _from, state) do
    new_state =
      case MingaEditor.Session.State.active_window_struct(state.workspace) do
        nil ->
          state

        %Window{id: id} = window ->
          windows =
            MingaEditor.State.Windows.set_extension_fold_ranges(
              state.workspace.windows,
              id,
              ranges,
              MingaEditor.HighlightSync.parser_fold_ranges(state, window)
            )

          %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
      end

    new_state = Renderer.render_or_async(new_state)
    {:reply, :ok, new_state}
  end

  def handle_call({:cleanup_feature_state, source}, _from, state) do
    state = MingaEditor.FeatureStateWorkflow.drop_source(state, source)
    {:reply, :ok, Renderer.render_or_async(state)}
  end

  @spec handle_open_native(state(), String.t(), boolean()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp handle_open_native(state, path, editor_mode?) do
    if File.dir?(path) do
      new_state = GuiActionHandler.dispatch(state, {:open_file, path})
      new_state = new_state |> apply_native_editor_mode(editor_mode?) |> observe_input_focus()
      {:reply, :ok, Renderer.render_or_async(new_state)}
    else
      case BufferRegistry.open_file_by_path_result(state, path, allow_missing: true) do
        {:ok, new_state} ->
          new_state = new_state |> apply_native_editor_mode(editor_mode?) |> observe_input_focus()
          {:reply, :ok, Renderer.render_or_async(new_state)}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    end
  end

  @spec handle_open_native_receipt(
          state(),
          String.t(),
          boolean(),
          OperationReceipt.t(),
          GenServer.server()
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp handle_open_native_receipt(state, path, editor_mode?, receipt, receipt_server) do
    case BufferRegistry.open_file_by_path_result(state, path, allow_missing: true) do
      {:ok, opened_state} ->
        opened_state =
          opened_state |> apply_native_editor_mode(editor_mode?) |> observe_input_focus()

        apply_open_receipt(opened_state, receipt, receipt_server)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec apply_open_receipt(state(), OperationReceipt.t(), GenServer.server()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp apply_open_receipt(state, receipt, receipt_server) do
    window_id = state.workspace.windows.active

    revision =
      MingaEditor.State.RenderCorrelation.latest_intent_revision(state.render.render_correlation) +
        1

    with {:ok, applied_receipt} <-
           NativeIPCServer.operation_applied(
             receipt_server,
             receipt.operation_id,
             window_id,
             revision
           ),
         :accepted <-
           MingaEditor.Frontend.send_commands(
             state.frontend.port_manager,
             [FrontendProtocol.encode_presentation_operation(applied_receipt)]
           ) do
      {:reply, :ok, Renderer.render_or_async(state)}
    else
      :unwritable ->
        NativeIPCServer.finish_operation(
          receipt_server,
          receipt.operation_id,
          :presentation_failed
        )

        {:reply, :ok, Renderer.render_or_async(state)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec handle_native_navigation(
          state(),
          NativeIPCIdentity.t(),
          NavigationCommand.t(),
          OperationReceipt.t(),
          GenServer.server()
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp handle_native_navigation(state, identity, command, receipt, receipt_server) do
    case NativeIPCNavigation.apply(state, identity, command) do
      {:ok, next, %MatchEffect{} = effect} ->
        case MatchEffect.start(next, effect, {receipt_server, receipt.operation_id}) do
          :ok -> {:reply, :ok, Renderer.render_or_async(next)}
          {:error, reason} -> reject_navigation_receipt(state, receipt, receipt_server, reason)
        end

      {:ok, applied_state, postcondition} ->
        apply_navigation_receipt(applied_state, receipt, receipt_server, postcondition)

      {:error, reason} ->
        reject_navigation_receipt(state, receipt, receipt_server, reason)
    end
  end

  @spec reject_navigation_receipt(state(), OperationReceipt.t(), GenServer.server(), atom()) ::
          {:reply, :ok, state()}
  defp reject_navigation_receipt(state, receipt, receipt_server, reason) do
    :ok =
      NativeIPCServer.finish_operation(
        receipt_server,
        receipt.operation_id,
        :rejected,
        nil,
        nil,
        Atom.to_string(reason)
      )

    {:reply, :ok, state}
  end

  @spec apply_navigation_receipt(
          state(),
          OperationReceipt.t(),
          GenServer.server(),
          :editor_visible_focused | :beam_applied
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp apply_navigation_receipt(state, receipt, receipt_server, :beam_applied) do
    revision =
      MingaEditor.State.RenderCorrelation.latest_intent_revision(state.render.render_correlation) +
        1

    with {:ok, _applied_receipt} <-
           NativeIPCServer.operation_applied(
             receipt_server,
             receipt.operation_id,
             state.workspace.windows.active,
             revision
           ),
         :ok <-
           NativeIPCServer.finish_operation(
             receipt_server,
             receipt.operation_id,
             :applied
           ) do
      {:reply, :ok, Renderer.render_or_async(state)}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp apply_navigation_receipt(state, receipt, receipt_server, :editor_visible_focused) do
    revision =
      MingaEditor.State.RenderCorrelation.latest_intent_revision(state.render.render_correlation) +
        1

    case PresentationTarget.from_editor_state(state) do
      %PresentationTarget{} = target ->
        with {:ok, applied_receipt} <-
               NativeIPCServer.operation_applied(
                 receipt_server,
                 receipt.operation_id,
                 target.window_id,
                 revision,
                 target.token
               ),
             :accepted <-
               MingaEditor.Frontend.send_commands(
                 state.frontend.port_manager,
                 [FrontendProtocol.encode_presentation_operation(applied_receipt)]
               ) do
          {:reply, :ok, Renderer.render_or_async(state)}
        else
          :unwritable ->
            NativeIPCServer.finish_operation(
              receipt_server,
              receipt.operation_id,
              :presentation_failed
            )

            {:reply, :ok, Renderer.render_or_async(state)}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      nil ->
        with {:ok, _applied_receipt} <-
               NativeIPCServer.operation_applied(
                 receipt_server,
                 receipt.operation_id,
                 state.workspace.windows.active,
                 revision
               ),
             :ok <-
               NativeIPCServer.finish_operation(
                 receipt_server,
                 receipt.operation_id,
                 :unavailable,
                 nil,
                 nil,
                 "target has no native editor presentation"
               ) do
          {:reply, :ok, Renderer.render_or_async(state)}
        else
          {:error, reason} -> {:reply, {:error, reason}, state}
        end
    end
  end

  @spec handle_mcp_open_location(
          state(),
          pid(),
          String.t(),
          String.t(),
          pos_integer(),
          non_neg_integer(),
          :applied | :presented
        ) :: {:reply, term(), state()}
  defp handle_mcp_open_location(
         state,
         caller_pid,
         scope_id,
         canonical_path,
         line,
         column,
         wait_for
       ) do
    with {:ok, opened_state, buffer_pid, _status} <-
           BufferRegistry.open_or_activate_path(state, canonical_path, existing_target: :tab),
         {:ok, command} <-
           ControlNavigate.build_goto_command(opened_state, scope_id, buffer_pid, line, column),
         {:ok, navigated_state, _apply_result} <-
           ControlNavigate.apply(opened_state, scope_id, command) do
      finish_mcp_open_location(
        observe_input_focus(navigated_state),
        caller_pid,
        canonical_path,
        buffer_pid,
        column,
        wait_for
      )
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec finish_mcp_open_location(
          state(),
          pid(),
          String.t(),
          pid(),
          non_neg_integer(),
          :applied | :presented
        ) :: {:reply, term(), state()}
  defp finish_mcp_open_location(state, caller_pid, canonical_path, buffer_pid, column, wait_for) do
    {new_line, byte_col} = Buffer.cursor(buffer_pid)
    {version, _sequence} = Buffer.sync_revision(buffer_pid)

    base_result = %{
      "path" => canonical_path,
      "line" => new_line + 1,
      "column" => column,
      "byte_column" => byte_col,
      "buffer_version" => version
    }

    if wait_for == :presented do
      if Capabilities.supports_presented_wait?(state.frontend.capabilities) do
        register_and_wait_presented(state, caller_pid, base_result)
      else
        {:reply, {:ok, Map.put(base_result, "status", "unsupported")},
         Renderer.render_or_async(state)}
      end
    else
      {:reply, {:ok, Map.put(base_result, "status", "applied")}, Renderer.render_or_async(state)}
    end
  catch
    :exit, _reason -> {:reply, {:error, :buffer_unavailable}, state}
  end

  @spec register_and_wait_presented(state(), pid(), map()) :: {:reply, term(), state()}
  defp register_and_wait_presented(state, caller_pid, base_result) do
    case PresentationTarget.from_editor_state(state) do
      %PresentationTarget{} = target ->
        {ref, _revision, next_state} =
          MingaEditor.MCP.Operations.submit_and_register_presentation_wait(
            state,
            caller_pid,
            target.token,
            target.window_id
          )

        {:reply, {:wait_presented, ref, base_result}, next_state}

      nil ->
        {:reply, {:ok, Map.put(base_result, "status", "unsupported")},
         Renderer.render_or_async(state)}
    end
  end

  @spec handle_open_wait(
          state(),
          String.t(),
          boolean(),
          String.t(),
          pid(),
          GenServer.server()
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp handle_open_wait(state, path, editor_mode?, request_id, waiter, wait_tracker)
       when is_binary(path) do
    if File.dir?(path) do
      {:reply, {:error, :target_is_directory}, state}
    else
      open_wait_target(state, path, editor_mode?, request_id, waiter, wait_tracker)
    end
  end

  @spec open_wait_target(
          state(),
          String.t(),
          boolean(),
          String.t(),
          pid(),
          GenServer.server()
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp open_wait_target(state, path, editor_mode?, request_id, waiter, wait_tracker) do
    case BufferRegistry.open_file_by_path_result(state, path, allow_missing: true) do
      {:ok, %{workspace: %{buffers: %{active: buffer}}} = new_state} when is_pid(buffer) ->
        new_state = apply_native_editor_mode(new_state, editor_mode?)
        register_open_wait(state, new_state, buffer, path, request_id, waiter, wait_tracker)

      {:ok, _new_state} ->
        {:reply, {:error, :opened_without_buffer}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec apply_native_editor_mode(state(), boolean()) :: state()
  defp apply_native_editor_mode(%{workspace: %{keymap_scope: :agent}} = state, true),
    do: MingaEditor.Commands.Agent.return_to_editor(state)

  defp apply_native_editor_mode(state, _editor_mode?), do: state

  @spec register_open_wait(
          state(),
          state(),
          pid(),
          String.t(),
          String.t(),
          pid(),
          GenServer.server()
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp register_open_wait(state, new_state, buffer, path, request_id, waiter, wait_tracker) do
    case Minga.Frontend.WaitRequests.register(buffer, path, request_id, waiter, wait_tracker) do
      :ok ->
        new_state = new_state |> observe_input_focus() |> Renderer.render_or_async()
        {:reply, :ok, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  @spec handle_cast(term(), state()) :: {:noreply, state()}
  def handle_cast({:finalize_extension_source_request, source, publication, {caller, ref}}, state) do
    case SourceFinalizer.finalize(state, source, publication) do
      {:ok, new_state} ->
        send(caller, {:extension_source_finalized, ref, :ok})
        {:noreply, Renderer.render_or_async(new_state)}

      {{:error, reason}, new_state} ->
        send(caller, {:extension_source_finalized, ref, {:error, reason}})
        {:noreply, new_state}
    end
  end

  def handle_cast({:unload_extension_source_request, source, context, {caller, ref}}, state) do
    case SourceFinalizer.finalize_unload(state, source, context, {caller, ref}) do
      {:ok, new_state} ->
        {:noreply, new_state}

      {:error, reason, new_state} ->
        send(caller, {:extension_source_finalized, ref, {:error, reason}})
        {:noreply, new_state}
    end
  end

  def handle_cast({:register_background_buffer, pid, abs_path}, state) do
    # Register a buffer that was started by Buffer.ensure_for_path (called
    # from agent tools or Editor.ensure_buffer_for_path). Only register if
    # the buffer isn't already tracked in the workspace.
    already_tracked? = BufferRegistry.buffer_tracked?(state, pid)

    if already_tracked? do
      {:noreply, state}
    else
      state = BufferRegistry.register_buffer_background(state, pid, abs_path)
      {:noreply, state}
    end
  end

  def handle_cast(:render, state) do
    state = Renderer.render_or_async(state)
    {:noreply, state}
  end

  def handle_cast({:mcp_cancel_presentation_wait, ref}, state) when is_reference(ref) do
    {:noreply, EditorState.cancel_presentation_waiter(state, ref)}
  end

  def handle_cast({:mcp_cancel_operation_wait, ref}, state) when is_reference(ref) do
    {:noreply, CommandFindingsWorkflow.cancel_waiter(state, ref)}
  end

  def handle_cast({:mcp_cancel_turn_waiter, ref}, state) when is_reference(ref) do
    {:noreply, ControlSessions.cancel_waiter(state, ref)}
  end

  def handle_cast({:mcp_cancel_start_waiter, ref}, state) when is_reference(ref) do
    {:noreply, ControlSessions.cancel_start_waiter(state, ref)}
  end

  @impl true
  @spec handle_info(term(), state()) :: {:noreply, state()}
  # Only durable input enters the stream. Frame status, presentation leases and
  # service replies still go directly to their handlers while a command waits.
  def handle_info({:minga_input, {:gui_action, action}}, state)
      when GuiActionHandler.is_service_action(action) do
    {:noreply, state |> dispatch_gui_input(action) |> observe_input_focus()}
  end

  def handle_info(
        {:minga_input, {:gui_action, {:surface_action, 7, offer, id, row}} = event},
        %{interaction: %{ordered_input: %{dispatching?: false}}} = state
      ) do
    {:noreply, admit_sidebar_input(state, event, {:simple, offer, id, row})}
  end

  def handle_info(
        {:minga_input,
         {:gui_action, {:surface_action_payload, 7, offer, id, row, aux, payload}} = event},
        %{interaction: %{ordered_input: %{dispatching?: false}}} = state
      ) do
    {:noreply, admit_sidebar_input(state, event, {:payload, offer, id, row, aux, payload})}
  end

  # Focus is an observation at ingress, not an effect in the durable input queue.
  def handle_info({:minga_input, {:extension_focus_enter, surface, offer, pending}}, state),
    do: {:noreply, observe_native_extension_focus(state, surface, :enter, offer, pending)}

  def handle_info({:minga_input, {:gui_action, {:extension_focus, surface, edge, offer}}}, state),
    do: {:noreply, observe_native_extension_focus(state, surface, edge, offer, nil)}

  def handle_info(
        {:minga_input, {:gui_action, {:surface_action, 131, offer, id, row}} = event},
        %{interaction: %{ordered_input: %{dispatching?: false}}} = state
      ) do
    {:noreply, admit_panel_input(state, event, {:simple, offer, id, row})}
  end

  def handle_info(
        {:minga_input,
         {:gui_action, {:surface_action_payload, 131, offer, id, row, aux, bytes}} =
           event},
        %{interaction: %{ordered_input: %{dispatching?: false}}} = state
      ) do
    {:noreply, admit_panel_input(state, event, {:payload, offer, id, row, aux, bytes})}
  end

  def handle_info(
        {:minga_input, event},
        %{interaction: %{ordered_input: %{dispatching?: false}}} = state
      )
      when elem(event, 0) in [
             :key_press,
             :paste_event,
             :gui_action,
             :mouse_event,
             :editor_text_event,
             :scroll_batch,
             :horizontal_pan,
             :input_barrier,
             :resize,
             :application_quit_request,
             :application_quit_decision,
             :drop_image_prepared
           ] do
    {:noreply, enqueue_durable_input(state, event)}
  end

  def handle_info(
        {:minga_input,
         {:gui_action, {:witnessed, witness, {:execute_command, "paste_system_clipboard"}}}},
        state
      ) do
    {:noreply, dispatch_witnessed_clipboard_paste(state, witness)}
  end

  def handle_info(
        {:minga_input, {:gui_action, {:execute_command, "paste_system_clipboard"}}},
        state
      ) do
    {:noreply, dispatch_witnessed_clipboard_paste(state, :legacy)}
  end

  def handle_info({:ordered_input_timeout, {:parser, ref}}, state) do
    case Input.ParserQuery.timeout(state, ref) do
      {:handled, state} -> {:noreply, drain_input(state)}
      :unrelated -> {:noreply, state}
    end
  end

  def handle_info({:ordered_input_timeout, key}, state) do
    {:noreply, state |> Input.Ordered.expire(key) |> drain_input()}
  end

  def handle_info(
        {:minga_input, {:ready, width, height, text_inset, origin}},
        %MingaEditor.State{} = state
      ) do
    StartupTimer.mark(:frontend_ready_received)
    state = Input.CUA.SpaceLeader.clear_held_space(state)

    state =
      if origin == :new_connection do
        state
        |> MingaEditor.Extension.NativeFocus.reset()
        |> MingaEditor.Extension.PanelOffers.frame_applied(nil)
      else
        MingaEditor.Extension.NativeFocus.retire_in_flight(state, :reset)
      end

    # Query capabilities from the frontend (may have been sent in extended ready).
    caps =
      state.frontend.port_manager
      |> Startup.fetch_capabilities()
      |> Capabilities.with_backend(state.frontend.backend)

    Startup.apply_gui_defaults(caps, state.interaction.options_server)

    # The frontend already floored content pixels into rows-that-fit at the
    # current presentation metrics (ADR-0001); the BEAM lays out in the rows it
    # is given and derives nothing from line spacing.
    vp = Viewport.new(height, width)

    new_state = EditorState.accept_frontend_ready(state, vp, caps, text_inset, origin)

    # Readiness invalidates the last foreground report until the frontend reports it again.
    new_state =
      if MingaEditor.State.Frontend.foreground(state.frontend) == :unknown,
        do: new_state,
        else: announce_frontend_foreground(new_state, :unknown)

    Startup.send_font_config(new_state)

    new_state =
      if new_state.session.session_started? do
        new_state
      else
        new_state
        |> MingaEditor.Commands.Onboarding.maybe_open_first_run()
        |> MingaEditor.Shell.Traditional.ProjectTrustWorkflow.maybe_prompt_startup()
      end

    {:noreply, new_state |> Renderer.frontend_ready(origin) |> Startup.ensure_session_started()}
  end

  def handle_info({:home_image_promise_expired, offer, drop_id}, state) do
    case Commands.Launchpad.cancel_composer_image(state, offer, drop_id) do
      ^state ->
        {:noreply, state}

      updated ->
        updated =
          MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
            updated,
            "The dropped image did not arrive. Drop it again."
          )

        {:noreply, schedule_render(updated, 16)}
    end
  end

  def handle_info({:minga_input, {:capabilities_updated, caps}}, state) do
    Log.info(
      :editor,
      "Frontend capabilities updated: #{inspect(caps.frontend_type)}, color: #{inspect(caps.color_depth)}"
    )

    {:noreply,
     %{state | frontend: MingaEditor.State.Frontend.accept_capabilities(state.frontend, caps)}}
  end

  # The frontend moved to the foreground or to the background. The editor keeps the fact for its own "needs you"
  # alert, and tells the rest of Minga once per change: a reader below the editor cannot ask the editor for it.
  def handle_info({:minga_input, {:frontend_foreground, status}}, %MingaEditor.State{} = state) do
    state =
      if status == :background, do: Input.CUA.SpaceLeader.clear_held_space(state), else: state

    case MingaEditor.State.report_frontend_foreground(state, status) do
      {state, :unchanged} -> {:noreply, state}
      {state, status} -> {:noreply, announce_frontend_foreground(state, status)}
    end
  end

  def handle_info({:minga_input, {:terminal_report, report}}, %MingaEditor.State{} = state) do
    log_terminal_report(MingaEditor.State.Frontend.terminal_report(state.frontend), report)
    {:noreply, MingaEditor.State.accept_terminal_report(state, report)}
  end

  def handle_info({:minga_input, {:resize, width, height}}, %MingaEditor.State{} = state),
    do: handle_info({:minga_input, {:resize, width, height, 0}}, state)

  def handle_info(
        {:minga_input, {:resize, width, height, text_inset}},
        %MingaEditor.State{} = state
      ) do
    # `height` is content rows-that-fit and `text_inset` the columns each pane's gutter margins cover, both
    # measured by the frontend at the current presentation metrics (ADR-0001). No pixel arithmetic here.
    vp = Viewport.new(height, width)

    new_state = EditorState.resize_frontend(state, vp, text_inset)
    new_state = resize_all_windows(new_state)
    new_state = CodeHoverWorkflow.reconcile_source(new_state)
    new_state = MingaEditor.Shell.Traditional.HoverPopupWorkflow.reflow_terminal(new_state)
    new_state = Renderer.render_or_async(new_state)
    {:noreply, new_state}
  end

  # ── Key press dispatch ──
  # Key presses dispatch through the active shell's overlay handlers, then
  # surface handlers, via Input.Router. The router runs centralized post-key
  # housekeeping (highlight sync, reparse, completion, render) exactly once.
  def handle_info({:minga_input, {:admitted_extension_key, key, shortcut}}, state),
    do: {:noreply, dispatch_physical_key(state, key, shortcut)}

  def handle_info({:minga_input, key}, state) when elem(key, 0) == :key_press,
    do: {:noreply, dispatch_physical_key(state, key, nil)}

  # An input barrier (#4656) arrives after every event the frontend sent before it. Correlating its sequence and
  # rendering commits a frame that echoes it, which tells the frontend that its earlier input is drained.
  def handle_info({:minga_input, {:input_barrier, seq}}, state) do
    state = %{state | frontend: MingaEditor.State.Frontend.correlate_input(state.frontend, seq)}
    {:noreply, Renderer.render_or_async(state)}
  end

  # ── Payload-bearing paste event (terminal bracketed paste and IME) ──
  def handle_info({:minga_input, {:paste_event, text}}, state),
    do: handle_info({:minga_input, {:paste_event, text, :legacy}}, state)

  def handle_info({:minga_input, {:paste_event, text, witness}}, state) do
    state = Input.CUA.SpaceLeader.clear_held_space(state)
    {:noreply, Input.Router.dispatch_paste(admit_interaction(state), text, witness)}
  end

  # ── File watcher notification ──
  def handle_info({:file_changed_on_disk, path, :bulk}, state) do
    {:noreply, reconcile_file_change(state, path, :bulk)}
  end

  def handle_info({:file_changed_on_disk, path}, state) do
    {:noreply, reconcile_file_change(state, path, :native)}
  end

  def handle_info(
        {:minga_input, {:mouse_event, row, col, button, mods, event_type, click_count}},
        state
      ) do
    state = admit_pointer_interaction(state, event_type)

    state =
      if event_type == :motion, do: state, else: Input.CUA.SpaceLeader.clear_held_space(state)

    snapshot = Input.Router.capture_snapshot(state)

    new_state =
      Input.Router.dispatch_mouse(state, row, col, button, mods, event_type, click_count)

    new_state = Input.Router.post_action_housekeeping(new_state, snapshot)
    {:noreply, new_state}
  end

  def handle_info(
        {:minga_input, {:text_presentation_state, window_id, presentation_id, lifecycle}},
        %{render: %{renderer: renderer}} = state
      )
      when is_pid(renderer) do
    _result =
      MingaEditor.Renderer.Server.text_presentation_state(
        renderer,
        window_id,
        presentation_id,
        lifecycle
      )

    {:noreply, state}
  end

  def handle_info(
        {:minga_input, {:editor_text_event, %MingaEditor.Mouse.TextEvent{} = event}},
        state
      ) do
    target = Input.Target.resolve_text(state, event)
    {:noreply, dispatch_text_event(state, event, target)}
  end

  def handle_info(
        {:minga_input, {:text_presentation_state, _window_id, _presentation_id, _lifecycle}},
        state
      ),
      do: {:noreply, state}

  def handle_info(
        {:minga_input, {:scroll_batch, %MingaEditor.Frontend.Protocol.ScrollBatch{} = batch}},
        state
      ) do
    state = admit_interaction(state)
    snapshot = Input.Router.capture_snapshot(state)
    new_state = MingaEditor.Mouse.handle_scroll_batch(state, batch)
    new_state = Input.Router.post_action_housekeeping(new_state, snapshot)
    {:noreply, new_state}
  end

  def handle_info({:minga_input, {:scroll_batch, window_id, delta, direction}}, state) do
    state = admit_interaction(state)
    snapshot = Input.Router.capture_snapshot(state)
    new_state = MingaEditor.Mouse.handle_scroll_batch(state, window_id, delta, direction)
    new_state = Input.Router.post_action_housekeeping(new_state, snapshot)
    {:noreply, new_state}
  end

  def handle_info({:minga_input, {:horizontal_pan, window_id, delta, input_seq}}, state) do
    state = admit_interaction(state)
    snapshot = Input.Router.capture_snapshot(state)
    state = MingaEditor.Mouse.handle_horizontal_pan(state, window_id, delta, input_seq)
    {:noreply, Input.Router.post_action_housekeeping(state, snapshot)}
  end

  # Legacy in-process fixtures omit generation; treat them as an explicit retry.
  def handle_info({:minga_input, {:request_keyframe, last_good_frame_seq}}, state) do
    handle_info({:minga_input, {:request_keyframe, last_good_frame_seq, 0}}, state)
  end

  def handle_info(
        {:minga_input, {:request_keyframe, last_good_frame_seq, failed_generation}},
        %{render: %{renderer: renderer}, frontend: %{backend: backend}} = state
      )
      when is_pid(renderer) and backend != :headless do
    Minga.Log.warning(
      :render,
      "Frontend requested recovery from frame #{last_good_frame_seq} generation #{failed_generation}"
    )

    MingaEditor.Renderer.Server.request_recovery(
      renderer,
      failed_generation,
      last_good_frame_seq
    )

    {:noreply, state}
  end

  def handle_info({:minga_input, {:request_keyframe, _last_good, _generation}}, state) do
    new_state = %{
      state
      | render:
          MingaEditor.State.Render.accept_correlation(
            state.render,
            MingaEditor.State.RenderCorrelation.request_keyframe(state.render.render_correlation)
          )
    }

    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:extension_panel_frame_applied, binding}, state) do
    next =
      state
      |> MingaEditor.Extension.PanelOffers.frame_applied(binding)
      |> MingaEditor.Extension.NativeFocus.retire_removed_rail()

    {:noreply, next}
  end

  def handle_info({:minga_input, {:frame_applied, generation, seq} = status}, state),
    do: {:noreply, settle_display_status(state, status, {generation, seq})}

  def handle_info({:minga_input, {:frame_rejected, generation, seq, _, _, _} = status}, state),
    do: {:noreply, settle_display_status(state, status, {generation, seq})}

  def handle_info({:minga_input, {:window_ref_miss, generation, seq, _, _} = status}, state),
    do: {:noreply, settle_display_status(state, status, {generation, seq})}

  def handle_info(
        {:minga_input, {:frame_port_admitted, generation, seq}},
        %{render: %{renderer: renderer}} = state
      )
      when is_pid(renderer) do
    MingaEditor.Renderer.Server.frame_port_admitted(renderer, generation, seq)
    {:noreply, state}
  end

  def handle_info({:minga_input, {:frame_port_admitted, _generation, _seq}}, state) do
    {:noreply, state}
  end

  def handle_info(
        {:minga_input, {:frame_write_expired, failed_generation, failed_seq}},
        %{render: %{renderer: renderer}, frontend: %{backend: backend}} = state
      )
      when is_pid(renderer) and backend != :headless do
    MingaEditor.Renderer.Server.expire_unwritten_frame(renderer, failed_generation, failed_seq)
    {:noreply, state}
  end

  def handle_info({:minga_input, {:frame_write_expired, _generation, _seq}}, state) do
    new_state = %{
      state
      | render:
          MingaEditor.State.Render.accept_correlation(
            state.render,
            MingaEditor.State.RenderCorrelation.request_keyframe(state.render.render_correlation)
          )
    }

    {:noreply, Renderer.render_or_async(new_state)}
  end

  # ── Onboarding Step 3 async results (#6172) ─────────────────────────────

  def handle_info({:onboarding_cli_probe, ref, statuses}, state) do
    new_state = Commands.Onboarding.handle_cli_probe(state, ref, statuses)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:onboarding_apple_probe, ref, result}, state) do
    new_state = Commands.Onboarding.handle_apple_probe(state, ref, result)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:onboarding_oauth_result, ref, result}, state) do
    new_state = Commands.Onboarding.handle_oauth_result(state, ref, result)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:onboarding_oauth_outcome, ref, result}, state) do
    new_state = Commands.Onboarding.handle_oauth_result(state, ref, result)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:onboarding_gateway_verify_result, ref, fingerprint, result}, state) do
    new_state =
      Commands.Onboarding.handle_gateway_verify_result(state, ref, fingerprint, result)

    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:task_output_refs_resolved, pid, task_id, resolved}, state) do
    new_state =
      MingaEditor.Shell.Traditional.TasksDrawerWorkflow.apply_output_refs(
        state,
        pid,
        task_id,
        resolved
      )

    if new_state == state do
      {:noreply, state}
    else
      {:noreply, Renderer.render_or_async(new_state)}
    end
  end

  def handle_info({:onboarding_finish_saved, ref, saved_digest, saved_snapshot}, state) do
    new_state = Commands.Onboarding.handle_finish_saved(state, ref, saved_digest, saved_snapshot)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:onboarding_finish_result, ref, outcome, saved_digest, step_meta}, state) do
    new_state =
      Commands.Onboarding.handle_finish_result(state, ref, outcome, [], saved_digest, step_meta)

    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:onboarding_finish_result, ref, outcome, saved_digest}, state) do
    new_state = Commands.Onboarding.handle_finish_result(state, ref, outcome, [], saved_digest)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:onboarding_finish_result, ref, outcome}, state) do
    new_state = Commands.Onboarding.handle_finish_result(state, ref, outcome)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  # ── Onboarding Step 4 async results (#6174) ─────────────────────────────

  def handle_info({:onboarding_mcp_probe, ref, result}, state) do
    new_state = Commands.Onboarding.handle_mcp_probe(state, ref, result)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:remote_manager_down, ref, :process, pid, _reason}, state) do
    {:noreply, state |> Commands.RemoteHosts.owner_down(pid, ref) |> Renderer.render_or_async()}
  end

  def handle_info({:remote_result, ref, tag, result}, state) when tag in [:editor, :buffer] do
    next = MingaEditor.Remote.Operation.complete(state, ref, result)
    {:noreply, Renderer.render_or_async(next)}
  end

  def handle_info({{:remote_failed, tag}, ref, :process, _, _}, state)
      when tag in [:editor, :buffer] do
    reason = if tag == :buffer, do: :buffer_closed, else: :remote_unavailable
    handle_info({:remote_result, ref, tag, {:error, reason}}, state)
  end

  def handle_info({:remote_hosts, tag, result}, state) do
    new_state = Commands.RemoteHosts.receive_result(state, tag, result)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:onboarding_remote_bootstrap_result, host_id, result}, state) do
    new_state = Commands.Onboarding.handle_remote_bootstrap_result(state, host_id, result)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  # ── Onboarding Step 5 async results (#6177) ─────────────────────────────

  def handle_info({:onboarding_cli_installer_probe, ref, status, installer_opts}, state) do
    new_state =
      Commands.Onboarding.handle_cli_installer_probe(state, ref, status, installer_opts)

    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:onboarding_sandbox_probe, ref, result, fail_closed?}, state) do
    new_state = Commands.Onboarding.handle_sandbox_probe(state, ref, result, fail_closed?)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  # ── GUI action events (semantic commands from SwiftUI chrome) ────────────

  def handle_info({:minga_input, {:application_quit_request, request_id}}, state) do
    state = admit_interaction(state)
    new_state = Commands.BufferManagement.handle_application_quit_request(state, request_id)
    # The quit prompt may now show.
    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info(
        {:minga_input, {:operation_native_result, %OperationNativeResult{} = result}},
        state
      ) do
    case NativeIPCServer.finish_native_operation(result) do
      :ok ->
        :ok

      {:error, reason} ->
        Log.error(
          :port,
          "Rejected native operation result operation=#{result.operation_id} target=#{result.target_token} revision=#{result.evidence.application_revision}: #{inspect(reason)}"
        )
    end

    {:noreply, state}
  catch
    :exit, reason ->
      Log.error(
        :port,
        "Native receipt store exited while recording operation=#{result.operation_id} target=#{result.target_token}: #{Exception.format_exit(reason)}"
      )

      {:noreply, state}
  end

  def handle_info(
        {:minga_input,
         {:native_presentation_observation, %NativePresentationObservation{} = observation}},
        state
      ) do
    frontend =
      MingaEditor.State.Frontend.observe_native_presentation(state.frontend, observation)

    {matched_waiters, superseded_waiters, state} =
      EditorState.settle_presentation_waiters(%{state | frontend: frontend}, observation)

    obs_map = NativePresentationObservation.to_map(observation)

    for {ref, pid} <- matched_waiters do
      send(pid, {:mcp_presented, ref, obs_map})
    end

    for {ref, pid} <- superseded_waiters do
      send(pid, {:mcp_presentation_timeout, ref})
    end

    {:noreply, state}
  end

  def handle_info(
        {:minga_input, {:application_quit_decision, request_id, decision}},
        state
      ) do
    state = admit_interaction(state)

    new_state =
      state
      |> Commands.BufferManagement.handle_application_quit_decision(request_id, decision)
      |> MingaEditor.Commands.Extensions.resume_update_confirmation()

    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info(
        {:retry_application_quit_response, request_id, outcome, dirty_count, buffer_name, detail},
        state
      ) do
    new_state =
      state
      |> Commands.BufferManagement.retry_application_quit_response(
        request_id,
        outcome,
        dirty_count,
        buffer_name,
        detail
      )
      |> MingaEditor.Commands.Extensions.resume_update_confirmation()

    if new_state.session.pending_quit != state.session.pending_quit or
         new_state.workspace.editing.mode != state.workspace.editing.mode or
         new_state.shell_runtime != state.shell_runtime do
      {:noreply, Renderer.render_or_async(new_state)}
    else
      {:noreply, new_state}
    end
  end

  def handle_info({:minga_input, {:gui_action, action}}, state),
    do: {:noreply, dispatch_gui_input(state, action)}

  def handle_info({:minga_input, {:drop_image_prepared, ref, prepared_payload}}, state),
    do: {:noreply, MingaEditor.Agent.ImageAttach.data_prepared(state, ref, prepared_payload)}

  def handle_info({:whichkey_reveal, generation}, state) do
    new_state = MingaEditor.Shell.Traditional.WhichKeyWorkflow.reveal(state, generation)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info({:notice_timeout, notice_id}, state) do
    new_state = MingaEditor.Shell.Traditional.NoticeWorkflow.timeout(state, notice_id)
    {:noreply, Renderer.render_or_async(new_state)}
  end

  # ── TUI SPC leader timeout ──────────────────────────────────────────────

  def handle_info({:space_leader_timeout, generation}, state) do
    new_state = MingaEditor.Input.CUA.TUISpaceLeader.handle_timeout(state, generation)
    {:noreply, new_state}
  end

  # A tick only *spawns* the collection Task and returns immediately, so the
  # blocking SystemObserver calls in Observatory.Collector.collect/1 never run on the
  # Editor mailbox. The next tick is scheduled when the result lands (see the
  # :observatory_data_result clause), not here, so a collection that takes
  # longer than the 1s interval is effectively skipped, never queued.
  def handle_info({:observatory_tick, token}, state) do
    case SidebarWorkflow.expire_observatory_refresh(state, token) do
      {:collect, new_state} ->
        spawn_observatory_collection(token)
        {:noreply, new_state}

      {:stale, new_state} ->
        {:noreply, new_state}
    end
  end

  def handle_info(:observatory_tick, state) do
    {:noreply, state}
  end

  # Async observatory data computed by the Task spawned on the matching tick.
  # Apply it cheaply (no blocking work here) and only now schedule the next
  # tick, which guarantees ticks are skipped-not-queued under slow collection.
  # A result carrying a stale token (panel closed, or a newer tick already
  # superseded this one) is dropped without scheduling anything.
  def handle_info({:observatory_data_result, token, data}, state) do
    if SidebarWorkflow.observatory_collection_current?(state, token) do
      next_token = make_ref()
      timer = Process.send_after(self(), {:observatory_tick, next_token}, 1_000)

      case SidebarWorkflow.complete_observatory_refresh(
             state,
             token,
             data,
             {timer, next_token}
           ) do
        {:accepted, new_state} -> {:noreply, Renderer.render_or_async(new_state)}
        {:stale, new_state} -> {:noreply, new_state}
      end
    else
      {:noreply, state}
    end
  end

  # ── Handler-delegated bare atom events ─────────────────────────────────────
  # Bare atom messages routed to HighlightHandler or SessionHandler via a module
  # attribute map (guard-safe via is_map_key/2).

  @handler_atom_dispatch %{
    setup_highlight: HighlightHandler,
    evict_parser_trees: HighlightHandler,
    check_swap_recovery: SessionHandler,
    save_session: SessionHandler
  }

  def handle_info(msg, state) when is_map_key(@handler_atom_dispatch, msg) do
    handler = @handler_atom_dispatch[msg]
    {:noreply, handler.dispatch(state, msg)}
  end

  def handle_info({:ensure_highlight, buffer} = msg, state) when is_pid(buffer) do
    {:noreply, HighlightHandler.dispatch(state, msg)}
  end

  # ── Highlight events from Parser.Manager ──────────────────────────────────────
  # These arrive as {:minga_highlight, event} from the dedicated parser process.
  # Legacy {:minga_input, event} forms are also accepted for backward
  # compatibility during the transition (headless tests, etc.).
  # Log messages from the renderer port also arrive via {:minga_input, {:log_message, ...}}.
  # All {:minga_highlight, _} messages go straight to HighlightHandler.

  def handle_info({:minga_highlight, _} = msg, state) do
    {:noreply, HighlightHandler.dispatch(state, msg)}
  end

  # Remaining {:minga_input, _} messages are highlight/parser events forwarded
  # via the legacy input tag. All input-specific :minga_input clauses (ready,
  # resize, key_press, paste_event, mouse_event, gui_action,
  # capabilities_updated) are matched above, so this catch-all is safe.
  def handle_info({:minga_input, _} = msg, state) do
    {:noreply, HighlightHandler.dispatch(state, msg)}
  end

  # LSP/completion timer events routed through a focused handler.
  def handle_info({:timeout, _timer, :completion_debounce} = msg, state) do
    {:noreply, LspEventHandler.dispatch(state, msg)}
  end

  def handle_info({:lsp_response, ref, result} = msg, state) do
    case ordered_lsp_response(state, ref, result) do
      {:handled, state} -> {:noreply, drain_input(state)}
      :unrelated -> {:noreply, state |> LspEventHandler.dispatch(msg) |> observe_input_focus()}
    end
  end

  def handle_info({:lsp_document_admitted, _ref, _context} = msg, state) do
    {:noreply, LspEventHandler.dispatch(state, msg)}
  end

  # A buffer's process converted a semantic token answer (`MingaEditor.SemanticTokenSync`).
  def handle_info({:buffer_lines, {:semantic_tokens, _ref}, _result} = msg, state) do
    {:noreply, LspEventHandler.dispatch(state, msg)}
  end

  @lsp_format_timer_tags [:lsp_format_spinner, :lsp_format_cancellable, :lsp_format_timeout]

  def handle_info({tag, _ref} = msg, state) when tag in @lsp_format_timer_tags do
    {:noreply, state |> LspEventHandler.dispatch(msg) |> observe_input_focus()}
  end

  @lsp_debounce_atoms [:inlay_hint_scroll_debounce, :document_highlight_debounce]

  def handle_info(msg, state) when msg in @lsp_debounce_atoms do
    {:noreply, LspEventHandler.dispatch(state, msg)}
  end

  def handle_info({:completion_resolve, _session_id, _gen, _provider_id, _item_id} = msg, state) do
    {:noreply, LspEventHandler.dispatch(state, msg)}
  end

  def handle_info({:completion_resolve, _gen, _raw_item} = msg, state) do
    {:noreply, LspEventHandler.dispatch(state, msg)}
  end

  def handle_info(:request_code_lens_and_inlay_hints = msg, state) do
    {:noreply, LspEventHandler.dispatch(state, msg)}
  end

  def handle_info({:task_review_source_opened, tab, buffer}, state) when is_pid(buffer) do
    {:noreply, BufferRegistry.retain_review_file(state, tab, buffer)}
  end

  def handle_info({:retry_task_review_refresh, tab}, state) do
    {:noreply, MingaEditor.Shell.Traditional.TaskReviewWorkflow.retry_refresh(state, tab)}
  end

  # ── Event bus messages ────────────────────────────────────────────────────────
  # All {:minga_event, event, payload} messages are routed through a single
  # catch-all to the appropriate handler or inline logic. This replaces 10
  # individual thin router clauses (LSP, diagnostics, tool, file events).
  def handle_info(
        {:minga_event, :buffer_review_changed, %Minga.Events.BufferEvent{buffer: buf} = event},
        state
      ) do
    state = MingaEditor.Shell.Traditional.TaskReviewWorkflow.source_changed(state, event)

    if MingaEditor.State.Windows.find_by_buffer(state.workspace.windows, buf),
      do: {:noreply, schedule_render(state, 16)},
      else: {:noreply, state}
  end

  def handle_info(
        {:minga_event, :review_index_changed, %Minga.Session.ReviewIndex.ChangedEvent{}},
        state
      ),
      do: {:noreply, schedule_render(state, 16)}

  def handle_info(
        {:minga_event, :session_catalog_changed,
         %MingaAgent.SessionCatalog.ChangedEvent{} = event},
        state
      ) do
    state =
      MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.on_session_catalog_changed(
        state,
        event
      )

    {:noreply, schedule_render(state, 16)}
  end

  def handle_info({:renderer_refresh_intent, _renderer_pid}, state) do
    state = MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.rebind_if_catalog_stale(state)
    {:noreply, schedule_render(state, 0)}
  end

  def handle_info(
        {:minga_event, :extension_badges_changed, %Minga.Events.ExtensionBadgesChangedEvent{}},
        state
      ),
      do: {:noreply, schedule_render(state, 16)}

  def handle_info({:home_cursor_snapshot, home_ref, path_or_paths, line}, state)
      when is_reference(home_ref) and (is_binary(path_or_paths) or is_list(path_or_paths)) and
             is_integer(line) and line >= 0 do
    {:noreply, record_home_cursor_snapshot(state, home_ref, path_or_paths, line)}
  end

  def handle_info({:minga_event, event, payload} = msg, state) do
    {:noreply, state |> EventDispatcher.dispatch(event, payload, msg) |> observe_input_focus()}
  end

  def handle_info({:lsp_project_stopped, keys}, state) do
    state = MingaEditor.Commands.Lsp.project_stopped(state, keys)
    {:noreply, schedule_render(state, 16)}
  end

  # Debounced render timer fired — perform the actual render only for the
  # semantic identity that still owns the scheduled window.
  def handle_info({:debounced_render, timer_identity}, state) do
    {:noreply, RenderHandler.handle_debounced_render(state, timer_identity)}
  end

  # Correlated file-tree debounce timers enter the domain workflow directly.
  def handle_info({:file_tree_refresh_timer, token}, state) when is_reference(token) do
    {:noreply, MingaEditor.FileTree.Freshness.begin_refresh(state, token)}
  end

  def handle_info({:file_tree_watcher_retry, token, opts}, state)
      when is_reference(token) and is_list(opts) do
    state = MingaEditor.FileTree.Freshness.retry_watcher_sync(state, token, opts)
    {:noreply, schedule_render(state, 16)}
  end

  # Renderer.Server writeback after each async frame completes.
  # EditorState narrows the merge to renderer-owned fields only.
  def handle_info({:render_done, %MingaEditor.Renderer.RenderReceipt{} = receipt}, state) do
    {:noreply, RenderHandler.handle_render_done(state, receipt)}
  end

  # A synchronous (headless) frame armed a window for residence; the follow-up frame promotes it (#4689).
  def handle_info(:residence_promotion, state), do: {:noreply, schedule_render(state, 16)}

  # The connected renderer rejected a transcript update and kept its last good
  # root. The next submission seeds it from the Editor's projection.
  def handle_info({:renderer_transcript_reseed, renderer}, state) when is_pid(renderer) do
    render = MingaEditor.State.Render.require_transcript_seed(state.render, renderer)
    {:noreply, schedule_render(%{state | render: render}, 16)}
  end

  # Concern-specific animation messages carry semantic generations.
  def handle_info({:nav_flash_step, generation}, state) do
    {:noreply, MingaEditor.Shell.Traditional.FlashesWorkflow.advance_nav(state, generation)}
  end

  def handle_info({:yank_flash_step, generation}, state) do
    {:noreply, MingaEditor.Shell.Traditional.FlashesWorkflow.advance_yank(state, generation)}
  end

  # ── Agent events ──────────────────────────────────────────────────────────
  #
  # All agent events are tagged with the session pid so we can route them
  # Agent events are handled directly via Agent.Events, which reads and
  # writes agent/agentic fields on EditorState directly.

  def handle_info({:agent_event, session, {:editor_arrival_ready, token, capture}}, state) do
    {:noreply, Arrival.ready(state, session, token, capture)}
  end

  def handle_info({:subagent_peek_sent, identity, token, result}, state) do
    {:noreply, state |> SubagentPeekComposer.sent(identity, token, result) |> schedule_render(16)}
  end

  def handle_info({:agent_arrival_deadline, token}, state) do
    {:noreply, Arrival.presentation_deadline(state, token)}
  end

  def handle_info({:agent_event, session, {:session_start_attached, token}}, state) do
    {:noreply, state |> SessionStart.attached(session, token) |> schedule_render(16)}
  end

  def handle_info({:task_turn_accepted, session, handle, request}, state),
    do: {:noreply, TaskWorkflow.accept_receipt(state, handle, session, request)}

  def handle_info({:task_turn_completed, session, handle, request, result}, state),
    do: {:noreply, TaskWorkflow.settle_receipt(state, handle, session, request, result)}

  def handle_info({:mcp_turn_accepted, session, handle, request}, state),
    do: {:noreply, ControlSessions.on_turn_accepted(state, session, handle, request)}

  def handle_info({:mcp_turn_completed, session, handle, request, result, telemetry}, state),
    do:
      {:noreply,
       ControlSessions.on_turn_completed(state, session, handle, request, result, telemetry)}

  def handle_info({:task_conversation_released, id, token}, state),
    do: {:noreply, SessionStart.task_view_released(state, id, token)}

  def handle_info({:mcp_server_started, pid, mode}, state)
      when is_pid(pid) and mode in [:read_only, :sessions] do
    monitor = Process.monitor(pid)
    {:noreply, state |> EditorState.accept_mcp_server(pid, monitor, mode) |> schedule_render(16)}
  end

  def handle_info({:mcp_server_stopped, pid}, %{session: %{mcp_server: %{pid: pid}}} = state) do
    {:noreply,
     state
     |> EditorState.clear_mcp_server()
     |> MingaEditor.Shell.Traditional.McpPopoverWorkflow.dismiss()
     |> schedule_render(16)}
  end

  def handle_info({:mcp_server_stopped, _pid}, state) do
    {:noreply, state}
  end

  def handle_info({:mcp_clients, pid, count}, %{session: %{mcp_server: %{pid: pid}}} = state)
      when is_integer(count) and count >= 0 do
    {:noreply, state |> EditorState.accept_mcp_client_count(pid, count) |> schedule_render(16)}
  end

  def handle_info({:mcp_clients, _pid, _count}, state), do: {:noreply, state}

  def handle_info({:agent_session_start_timeout, token}, state) do
    {:noreply, state |> SessionStart.timeout(token) |> schedule_render(16)}
  end

  def handle_info({:agent_session_follow_up_timeout, token}, state) do
    {:noreply, state |> SessionFollowUp.timeout(token) |> schedule_render(16)}
  end

  def handle_info({:remote_result, ref, {:volatile_recall, failure}, receipt}, state) do
    case Minga.Distribution.Work.accept(ref, receipt) do
      {:error, :disconnected} -> handle_info(failure, state)
      result -> handle_info(result, state)
    end
  end

  def handle_info({{:remote_failed, {:volatile_recall, failure}}, _, :process, _, _}, state),
    do: handle_info(failure, state)

  def handle_info({:volatile_queue_recalled, session, conversation, workspace, queued}, state) do
    {:noreply,
     MingaEditor.Agent.DraftWorkflow.apply_volatile_recall(
       state,
       session,
       conversation,
       workspace,
       queued
     )}
  end

  def handle_info(
        {:volatile_queue_recalled, session, conversation, workspace, queued, opts},
        state
      ) do
    {:noreply,
     MingaEditor.Agent.DraftWorkflow.apply_volatile_recall(
       state,
       session,
       conversation,
       workspace,
       queued,
       opts
     )}
  end

  def handle_info(
        {:volatile_queue_recall_failed, session, conversation, workspace, opts},
        state
      ) do
    {:noreply,
     MingaEditor.Agent.DraftWorkflow.apply_volatile_recall_failure(
       state,
       session,
       conversation,
       workspace,
       opts
     )}
  end

  def handle_info(
        {:volatile_recall_acked, session, conversation, workspace, recall_ref, receipt},
        state
      ) do
    if Minga.Distribution.Work.accept(recall_ref, receipt) == :ok do
      {:noreply,
       MingaEditor.Agent.DraftWorkflow.ack_volatile_recall_confirmed(
         state,
         session,
         conversation,
         workspace,
         recall_ref
       )}
    else
      {:noreply, state}
    end
  end

  def handle_info({:agent_event, session_pid, event}, state) when node(session_pid) == node() do
    Log.debug(:agent, "[event] #{inspect(event)}")

    state
    |> SubagentPeekSession.observe(session_pid, event)
    |> route_agent_event(session_pid, event)
  end

  def handle_info({:agent_event, session_pid, event}, state) when is_pid(session_pid) do
    if remote_subagent_followed?(state, session_pid) do
      Log.debug(:agent, "[remote-subagent-event] #{inspect(event)}")

      state
      |> SubagentPeekSession.observe(session_pid, event)
      |> route_agent_event(session_pid, event)
    else
      {:noreply, state}
    end
  end

  def handle_info({:remote_agent_event, endpoint, session, event}, state) do
    case MingaEditor.Remote.SessionClient.driver(state, session) do
      %{pid: ^endpoint} -> route_agent_event(state, session, event)
      _retired -> {:noreply, state}
    end
  end

  def handle_info({:remote_skills_report, conversation_id, session, result}, state) do
    case MingaEditor.State.Conversations.fetch(state, conversation_id) do
      {:ok, %{session: ^session}} ->
        if session == MingaEditor.State.Conversations.session(state) do
          {:noreply,
           state
           |> MingaEditor.Agent.SlashCommand.apply_skills_report(session, result)
           |> schedule_render(16)}
        else
          {:noreply, state}
        end

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info({:remote_agent_authority_ready, endpoint, session}, state) do
    state = MingaEditor.Agent.ConversationRestore.terminal_ready(state, session, endpoint)

    state =
      case MingaEditor.Remote.SessionClient.driver(state, session) do
        %{pid: ^endpoint} ->
          state
          |> MingaEditor.Agent.DraftWorkflow.driver_reattached(session)
          |> MingaEditor.Agent.QueueWorkflow.refresh(session)

        _retired ->
          state
      end

    {:noreply, state}
  end

  def handle_info({:remote_agent_released, key, endpoint, completion, result}, state)
      when result in [:detached, :uncertain] do
    case MingaEditor.State.Remote.released(state.remote, key, endpoint, completion, result) do
      {:ok, remote} ->
        Process.demonitor(completion, [:flush])
        {:noreply, %{state | remote: remote}}

      :stale ->
        {:noreply, state}
    end
  end

  # A staged endpoint can die before processing its commit. A live endpoint's
  # more specific retirement arrives first; the identity check ignores duplicates.
  def handle_info({{:remote_driver_down, session}, _ref, :process, endpoint, _reason}, state),
    do: handle_info({:remote_agent_down, endpoint, session, :noconnection}, state)

  def handle_info({:remote_agent_down, endpoint, session, reason}, state) do
    case MingaEditor.Remote.SessionClient.driver(state, session) do
      %{pid: ^endpoint, id: id} ->
        event = %MingaAgent.SessionManager.SessionStoppedEvent{
          session_id: id,
          pid: session,
          reason: reason
        }

        {:noreply,
         MingaEditor.Handlers.EventDispatcher.dispatch(state, :agent_session_stopped, event, nil)}

      _retired ->
        {:noreply, state}
    end
  end

  def handle_info({:agent_question_response_failed, offer, reason}, state) do
    {:noreply, MingaEditor.Agent.QuestionResponse.failed(state, offer, reason)}
  end

  # Coalesced agent stream batch from MingaEditor.Agent.Ingest (#2289). One
  # batch replaces N per-delta messages: applied once (one bump_message_version,
  # one :sync_agent_transcript, one render) instead of once per delta, so streaming
  # load no longer floods the Editor mailbox ahead of queued keystrokes.
  def handle_info({:agent_stream_batch, session_pid, batch}, state) do
    state
    |> SubagentPeekSession.refresh(session_pid)
    |> route_agent_stream_batch(session_pid, batch)
  end

  def handle_info({:inline_ask_prompt_sent, session_pid, result}, state) do
    state = InlineAskEvents.handle_prompt_result(state, session_pid, result)
    {:noreply, schedule_render(state, 16)}
  end

  def handle_info({:inline_edit_prompt_sent, session_pid, result}, state) do
    state = InlineEditEvents.handle_prompt_result(state, session_pid, result)
    {:noreply, schedule_render(state, 16)}
  end

  def handle_info(:agent_spinner_tick, state) do
    state = MingaEditor.Agent.SessionEventWorkflow.spinner_tick(state)
    {:noreply, state}
  end

  def handle_info({:sessions_retry_countdown_tick, token}, state) when is_reference(token) do
    case MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.handle_retry_countdown_tick(
           state,
           token
         ) do
      {:render, next_state} -> {:noreply, schedule_render(next_state, 0)}
      {:stale, next_state} -> {:noreply, next_state}
    end
  end

  def handle_info(
        {:DOWN, ref, :process, pid, _reason},
        %{session: %{mcp_server: %{pid: pid, monitor: ref}}} = state
      ) do
    {:noreply,
     state
     |> EditorState.clear_mcp_server()
     |> MingaEditor.Shell.Traditional.McpPopoverWorkflow.dismiss()
     |> schedule_render(16)}
  end

  def handle_info({ref, {:command_findings, id, result}}, state) when is_reference(ref) do
    next = CommandFindingsWorkflow.complete(state, ref, id, result)

    {:noreply,
     if(next == state, do: state, else: next |> observe_input_focus() |> schedule_render(16))}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{interaction: %{command_findings: %{task: %Task{ref: ref}}}} = state
      ) do
    {:noreply, state |> CommandFindingsWorkflow.worker_down(ref, reason) |> schedule_render(16)}
  end

  def handle_info(
        {:extension_publication_changed, epoch},
        %{extension_surfaces: %{panel_publication: %{epoch: epoch}}} = state
      ),
      do:
        {:noreply,
         state
         |> MingaEditor.Extension.PanelOffers.capture()
         |> MingaEditor.Extension.Sidebar.View.capture()
         |> observe_input_focus()
         |> schedule_render(0)}

  def handle_info({:extension_publication_changed, _epoch}, state), do: {:noreply, state}

  def handle_info(
        {:DOWN, ref, :process, pid, reason},
        %{extension_surfaces: %{panel_publication: %{owner: pid}, panel_owner_monitor: ref}} =
          state
      ),
      do: {:stop, {:shutdown, {:extension_publication_down, reason}}, state}

  # Process died. Check buffer monitors and git remote tasks.
  # Agent session deaths are handled via :agent_session_stopped events from SessionManager.
  def handle_info({:DOWN, ref, :process, pid, reason} = message, state) do
    case Commands.Onboarding.handle_finish_down(state, ref, reason) do
      {:handled, updated} ->
        {:noreply, Renderer.render_or_async(updated)}

      :unrelated ->
        case Commands.Onboarding.handle_oauth_owner_down(state, ref, reason) do
          {:handled, updated} ->
            {:noreply, Renderer.render_or_async(updated)}

          :unrelated ->
            handle_non_onboarding_down(message, ref, pid, reason, state)
        end
    end
  end

  @toast_duration_ms 3_000

  def handle_info({:timeout, timer, {:mouse_hover_timeout, observation}}, state) do
    case MouseState.dwell_elapsed(state.workspace.mouse, timer) do
      {:ready, mouse} ->
        workspace = MingaEditor.Session.State.set_mouse(state.workspace, mouse)
        state = %{state | workspace: workspace}

        case CodeHoverWorkflow.open_pointer(state, observation) do
          ^state -> {:noreply, state}
          next -> {:noreply, Renderer.render_or_async(next)}
        end

      :stale ->
        {:noreply, state}
    end
  end

  def handle_info(:dismiss_toast, state) do
    state = MingaEditor.Agent.SessionEventWorkflow.dismiss_toast(state)

    if UIState.toast_visible?(state.workspace.agent_ui) and state.frontend.backend != :headless do
      Process.send_after(self(), :dismiss_toast, @toast_duration_ms)
    end

    {:noreply, state}
  end

  def handle_info({:dismiss_notification, id, dismiss_ref}, state) do
    state = %{
      state
      | feedback: MingaEditor.State.Feedback.dismiss_notification(state.feedback, id, dismiss_ref)
    }

    {:noreply, Renderer.render_or_async(state)}
  end

  # ── File/git events (delegated to FileEventHandler) ─────────────────────────

  # ── Async completion processing result ──────────────────────────────────
  # LSP completion responses are parsed/sorted/filtered in a Task off the
  # Editor hot path. The Task sends this message back with the processed menu.
  # apply_processed/7 applies it cheaply and uses the generation and buffer
  # identity to discard stale, superseded results.
  def handle_info({:completion_processed, fact, payload}, state) do
    new_state = CompletionHandling.apply_processed(state, fact, payload)

    {:noreply, Renderer.render_or_async(new_state)}
  end

  def handle_info(
        {:completion_processed, gen, mode, payload, trigger_pos, buffer, snapshot},
        state
      ) do
    new_state =
      CompletionHandling.apply_processed(state, gen, mode, payload, trigger_pos, buffer, snapshot)

    {:noreply, Renderer.render_or_async(new_state)}
  end

  # Slow-effect lifecycle and terminal candidates dispatch through the typed
  # request's domain handler. The Editor has no resource- or lane-specific switch.
  def handle_info({:effect_lifecycle, %Outcome{} = outcome}, state) do
    {new_state, final_outcome} = apply_effect_lifecycle(state, outcome)
    {:noreply, new_state |> drain_input() |> maybe_render_effect_outcome(final_outcome)}
  end

  def handle_info(:resume_review_operations, state) do
    {:noreply,
     state |> InFileReview.resume_operations() |> drain_input() |> Renderer.render_or_async()}
  end

  def handle_info({:review_writer_settled, relay, receipts}, state) when is_pid(relay) do
    {:noreply,
     state
     |> TaskReviewWorkflow.writer_settled(relay, receipts)
     |> Renderer.render_or_async()}
  end

  def handle_info({:effect_result, scheduler, %Outcome{} = outcome}, state) do
    apply_current_scheduler_result(state, scheduler, outcome)
  end

  def handle_info({:result_list_open_next, id}, state) do
    case ResultListWorkflow.continue_open(state, id) do
      {:waiting, next} -> {:noreply, next}
      {:finished, next} -> {:noreply, Renderer.render_or_async(next)}
    end
  end

  def handle_info({:composer_draft_due, owner, token}, state) do
    {:noreply, MingaEditor.Agent.DraftWorkflow.due(state, owner, token)}
  end

  def handle_info({:composer_mentions_read, pressed, result}, state) do
    {:noreply, MingaEditor.Commands.Agent.deliver_read_mentions(state, pressed, result)}
  end

  def handle_info({:composer_images_read, attempt, result}, state) do
    {:noreply, MingaEditor.Agent.ImageAttach.read(state, attempt, result)}
  end

  def handle_info({:composer_texts_read, attempt, snapshots}, state) do
    {:noreply,
     MingaEditor.Agent.DraftWorkflow.attach_texts(state, attempt.owner, snapshots, attempt)}
  end

  def handle_info(
        {:drop_image_prepared, ref, prepared_payload},
        %{interaction: %{ordered_input: %{dispatching?: false}}} = state
      ) do
    {:noreply, enqueue_durable_input(state, {:drop_image_prepared, ref, prepared_payload})}
  end

  def handle_info({:drop_image_prepared, ref, prepared_payload}, state) do
    {:noreply, MingaEditor.Agent.ImageAttach.data_prepared(state, ref, prepared_payload)}
  end

  def handle_info({:composer_image_opened, number, result}, state) do
    {:noreply, MingaEditor.Agent.InlineObjects.opened(state, number, result)}
  end

  def handle_info({:composer_mentions_resolved, owner, ref, result}, state) do
    {:noreply, MingaEditor.Agent.DraftWorkflow.mentions_resolved(state, owner, ref, result)}
  end

  def handle_info({:composer_held_send, owner, press}, state) do
    {:noreply, MingaEditor.Commands.Agent.deliver_held_send(state, owner, press)}
  end

  def handle_info(
        {:remote_result, ref, {:draft, session, id, correlation, failure}, reply},
        state
      ) do
    result =
      case Minga.Distribution.Work.accept(ref, reply) do
        {:error, :disconnected} -> failure
        accepted -> accepted
      end

    handle_info({:composer_draft_result, session, id, correlation, result}, state)
  end

  def handle_info(
        {{:remote_failed, {:draft, session, id, correlation, failure}}, _, :process, _, _},
        state
      ) do
    handle_info({:composer_draft_result, session, id, correlation, failure}, state)
  end

  def handle_info({:composer_draft_result, session, id, {owner, ref}, result}, state) do
    {state, outcome} =
      MingaEditor.Agent.DraftWorkflow.handle_result_with_outcome(
        state,
        session,
        id,
        owner,
        ref,
        result
      )

    {:noreply,
     MingaEditor.Commands.BufferManagement.continue_quit_draft_save(state, owner, outcome)}
  end

  def handle_info({:agent_session_organization_result, origin, change, result}, state) do
    {:noreply,
     MingaEditor.Agent.SessionOrganization.receive_result(state, origin, change, result)}
  end

  def handle_info({:project_move_event, event}, state) do
    {:noreply, MingaEditor.Agent.ProjectMove.receive_event(state, event)}
  end

  def handle_info(message, state) do
    case local_request_response(state, message) do
      {:handled, updated} -> {:noreply, updated}
      :unrelated -> {:noreply, state}
    end
  end

  defoverridable handle_call: 3, handle_cast: 2, handle_info: 2

  @impl true
  def handle_call(request, from, state),
    do: MingaEditor.Agent.CommandHelp.observe_transition(super(request, from, state), state)

  @impl true
  def handle_cast(message, state),
    do: MingaEditor.Agent.CommandHelp.observe_transition(super(message, state), state)

  @impl true
  def handle_info(message, state),
    do: MingaEditor.Agent.CommandHelp.observe_transition(super(message, state), state)

  @spec ordered_lsp_response(state(), reference(), term()) :: {:handled, state()} | :unrelated
  defp ordered_lsp_response(state, ref, result) do
    with :unrelated <-
           Input.Ordered.complete(state, {:navigation, ref}, fn state ->
             LspEventHandler.complete_navigation(state, ref, result)
           end) do
      Input.Ordered.complete(state, {:selection, ref}, fn state ->
        LspEventHandler.complete_selection(state, ref, result)
      end)
    end
  end

  @spec render_handled({:handled, state()} | :unrelated) :: {:handled, state()} | :unrelated
  defp render_handled({:handled, state}), do: {:handled, schedule_render(state, 16)}
  defp render_handled(:unrelated), do: :unrelated

  # Replies and monitors for the Editor's outstanding local requests.
  @spec local_request_response(state(), term()) :: {:handled, state()} | :unrelated
  defp local_request_response(state, message) do
    with :unrelated <- ordered_request_response(state, message),
         :unrelated <- review_request_response(state, message),
         :unrelated <- Arrival.response(state, message),
         :unrelated <- TranscriptSync.response(state, message) |> render_handled(),
         :unrelated <- SubagentPeekSession.response(state, message) |> render_handled(),
         :unrelated <- TurnRequest.response(state, message) |> render_handled(),
         :unrelated <- TaskWorkflow.receipt_down(state, message),
         :unrelated <- ControlSessions.response(state, message),
         :unrelated <- SessionStart.response(state, message) |> render_handled() do
      SessionFollowUp.response(state, message) |> render_handled()
    end
  end

  @spec review_request_response(state(), term()) :: {:handled, state()} | :unrelated
  defp review_request_response(state, message) do
    case InFileReview.response(state, message) do
      {:handled, state} -> {:handled, drain_input(state)}
      :unrelated -> :unrelated
    end
  end

  @spec ordered_request_response(state(), term()) :: {:handled, state()} | :unrelated
  defp ordered_request_response(state, message) do
    result =
      with :unrelated <- Input.ParserQuery.response(state, message),
           do: Input.ClipboardPaste.response(state, message)

    case result do
      {:handled, state} -> {:handled, drain_input(state)}
      :unrelated -> :unrelated
    end
  end

  @spec enqueue_durable_input(state(), term()) :: state()
  defp enqueue_durable_input(state, event) do
    event = Input.SnapshotDrawer.KeyBinding.capture_key(event, state.interaction.keymap_server)

    state
    |> Input.Ordered.admit(event, &dispatch_admitted_input/2)
    |> present_deferred_extension_confirmation()
  end

  @spec admit_sidebar_input(state(), term(), MingaEditor.Extension.Sidebar.Offers.wire_action()) ::
          state()
  defp admit_sidebar_input(state, event, action) do
    if MingaEditor.Extension.Sidebar.Offers.offered?(state, action),
      do: enqueue_durable_input(state, event),
      else: state
  end

  @spec admit_panel_input(state(), term(), MingaEditor.Extension.PanelOffers.wire_action()) ::
          state()
  defp admit_panel_input(state, event, action) do
    if MingaEditor.Extension.PanelOffers.offered?(state, action),
      do: enqueue_durable_input(state, event),
      else: state
  end

  @spec observe_native_extension_focus(
          state(),
          MingaEditor.Extension.NativeFocus.surface(),
          :enter | :leave,
          pos_integer(),
          MingaEditor.Extension.NativeFocus.in_flight() | nil
        ) :: state()
  defp observe_native_extension_focus(state, surface, edge, offer, pending) do
    case MingaEditor.Extension.NativeFocus.observe(state, surface, edge, offer, pending) do
      ^state -> state
      next -> schedule_render(next, 0)
    end
  end

  @spec settle_display_status(state(), term(), {non_neg_integer(), non_neg_integer()}) :: state()
  defp settle_display_status(%{render: %{renderer: renderer}} = state, status, frame_id) do
    if is_pid(renderer), do: MingaEditor.Renderer.Server.frame_status(renderer, status)
    MingaEditor.Extension.NativeFocus.retire_in_flight(state, frame_id)
  end

  @spec dispatch_physical_key(state(), tuple(), Input.Router.key_capture()) :: state()
  defp dispatch_physical_key(
         state,
         {:key_press, codepoint, modifiers, seq, nil, drawer},
         shortcut
       ),
       do: dispatch_physical_key(state, codepoint, modifiers, seq, shortcut, drawer)

  defp dispatch_physical_key(
         state,
         {:key_press, codepoint, modifiers, seq, offer, drawer},
         shortcut
       ) do
    MingaEditor.Agent.PromptInput.with_offer(state, offer, fn scoped ->
      dispatch_physical_key(scoped, codepoint, modifiers, seq, shortcut, drawer)
    end)
  end

  defp dispatch_physical_key(state, {:key_press, codepoint, modifiers, seq, offer}, shortcut),
    do:
      dispatch_physical_key(
        state,
        {:key_press, codepoint, modifiers, seq, offer, :legacy},
        shortcut
      )

  defp dispatch_physical_key(state, {:key_press, codepoint, modifiers}, shortcut),
    do: dispatch_physical_key(state, codepoint, modifiers, 0, shortcut, :legacy)

  defp dispatch_physical_key(state, {:key_press, codepoint, modifiers, seq}, shortcut),
    do: dispatch_physical_key(state, codepoint, modifiers, seq, shortcut, :legacy)

  @spec dispatch_physical_key(
          state(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          Input.Router.key_capture(),
          Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: state()
  defp dispatch_physical_key(state, codepoint, modifiers, seq, shortcut, drawer) do
    state = admit_interaction(state)
    state = MingaEditor.Shell.Traditional.FlashesWorkflow.cancel_nav(state)
    state = MingaEditor.Shell.Traditional.FlashesWorkflow.cancel_yank(state)
    state = Input.CUA.SpaceLeader.clear_held_space(state)

    Minga.Telemetry.span([:minga, :input, :dispatch], %{input_seq: seq}, fn ->
      case shortcut do
        {:native_escape, focus} ->
          Input.Router.dispatch_native_escape(state, focus, seq, drawer)

        _key ->
          state = %{
            state
            | frontend: MingaEditor.State.Frontend.correlate_input(state.frontend, seq)
          }

          Input.Router.dispatch(state, codepoint, modifiers, shortcut, drawer)
      end
    end)
  end

  @spec dispatch_witnessed_clipboard_paste(
          state(),
          Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: state()
  defp dispatch_witnessed_clipboard_paste(state, witness)
       when witness in [:legacy, :unowned] do
    state
    |> Input.CUA.SpaceLeader.clear_held_space()
    |> Input.ClipboardPaste.begin()
  end

  defp dispatch_witnessed_clipboard_paste(state, :unknown) do
    state
    |> Input.CUA.SpaceLeader.clear_held_space()
    |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      "Key not accepted yet; waiting for display focus after restart"
    )
    |> Renderer.render_or_async()
  end

  defp dispatch_witnessed_clipboard_paste(
         state,
         %Input.SnapshotDrawer.KeyBinding{} = witness
       ) do
    state = Input.CUA.SpaceLeader.clear_held_space(state)

    if Input.SnapshotDrawer.admits_gui_action?(state, witness) do
      Input.ClipboardPaste.begin(state)
    else
      state
      |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        "Key not accepted; its drawer is no longer open"
      )
      |> Renderer.render_or_async()
    end
  end

  @spec dispatch_gui_input(state(), term()) :: state()
  defp dispatch_gui_input(state, action) do
    tag = gui_action_tag(action)
    state = admit_gui_interaction(state, action, tag)
    snapshot = Input.Router.capture_snapshot(state)

    # Span synchronous dispatch; effects admitted to the generation scheduler
    # leave it quickly.
    new_state =
      Minga.Telemetry.span([:minga, :gui, :action], %{action: tag}, fn ->
        GuiActionHandler.dispatch(state, action)
      end)

    if unchanged_geometry_report?(tag, state, new_state),
      do: new_state,
      else: Input.Router.post_action_housekeeping(new_state, snapshot)
  end

  @spec unchanged_geometry_report?(atom(), state(), state()) :: boolean()
  defp unchanged_geometry_report?(tag, state, new_state)
       when tag in [:agent_prompt_fit, :pane_row_fit],
       do: new_state == state

  defp unchanged_geometry_report?(_tag, _state, _new_state), do: false

  @doc "Authorizes one exact MCP operation registration on this local editor."
  @spec authorize_mcp_operation(GenServer.server(), String.t()) ::
          {:ok, MingaEditor.State.Session.mcp_operation_grant()}
          | {:error, MingaEditor.MCP.Control.grant_error()}
  def authorize_mcp_operation(server, operation_id) when is_binary(operation_id) do
    GenServer.call(server, {:mcp_authorize_operation, operation_id})
  end

  @doc "Revokes one explicit MCP operation grant on this local editor."
  @spec revoke_mcp_operation(GenServer.server(), String.t()) :: :ok
  def revoke_mcp_operation(server, operation_id) when is_binary(operation_id) do
    GenServer.call(server, {:mcp_revoke_operation, operation_id})
  end

  @doc "Revokes all explicit MCP operation grants on this local editor."
  @spec revoke_all_mcp_operations(GenServer.server()) :: :ok
  def revoke_all_mcp_operations(server) do
    GenServer.call(server, :mcp_revoke_all_operations)
  end

  @doc "Reports whether the published sidebar owns keyboard focus in the Editor."
  @spec sidebar_focused?(GenServer.server(), Minga.Extension.Publication.key()) :: boolean()
  def sidebar_focused?(server, key), do: GenServer.call(server, {:sidebar_focused?, key})

  @spec observe_input_focus(state()) :: state()
  defp observe_input_focus(state) do
    state
    |> MingaEditor.Shell.Traditional.ModalWorkflow.reconcile_completion_buffer()
    |> Input.Ordered.observe_focus()
    |> drain_input()
  end

  @spec drain_input(state()) :: state()
  defp drain_input(%{workspace: %{buffers: %{active: buffer}}} = state) do
    if buffer == nil or Process.alive?(buffer) do
      state
      |> Input.Ordered.drain(&dispatch_admitted_input/2)
      |> present_deferred_extension_confirmation()
    else
      state
    end
  end

  @spec present_deferred_extension_confirmation(state()) :: state()
  defp present_deferred_extension_confirmation(
         %{session: %{pending_extension_updates: []}} = state
       ),
       do: state

  defp present_deferred_extension_confirmation(state) do
    case MingaEditor.Commands.Extensions.resume_update_confirmation(state) do
      ^state -> state
      next -> next |> Input.Ordered.track_focus() |> Renderer.render_or_async()
    end
  end

  @spec dispatch_admitted_input(tuple(), state()) :: state()
  defp dispatch_admitted_input({:resolved_text_event, event, target}, state),
    do: dispatch_text_event(state, event, target)

  defp dispatch_admitted_input({:api_command, command}, state) do
    snapshot = Input.Router.capture_snapshot(state)
    state |> dispatch_command(command) |> Input.Router.post_action_housekeeping(snapshot)
  end

  defp dispatch_admitted_input(event, state) do
    {:noreply, state} = handle_info({:minga_input, event}, state)
    state
  end

  @spec dispatch_text_event(
          state(),
          MingaEditor.Mouse.TextEvent.t(),
          MingaEditor.Renderer.TextPresentation.target() | nil
        ) :: state()
  defp dispatch_text_event(
         %{render: %{text_interaction_reader: nil}} = state,
         %{button: button, event_type: type},
         nil
       )
       when button != :left or type != :release,
       do: state

  defp dispatch_text_event(state, event, target) do
    state = admit_pointer_interaction(state, event.event_type)

    state =
      if event.event_type == :motion,
        do: state,
        else: Input.CUA.SpaceLeader.clear_held_space(state)

    target =
      if rejecting_text_target?(state, target) or
           (event.event_type == :release and MingaEditor.ResultListWorkflow.focused(state) == nil),
         do: nil,
         else: target

    snapshot = Input.Router.capture_snapshot(state)

    state
    |> MingaEditor.Mouse.handle_text_event(event, target)
    |> Input.Router.post_action_housekeeping(snapshot)
  end

  @spec rejecting_text_target?(state(), MingaEditor.Renderer.TextPresentation.target() | nil) ::
          boolean()
  defp rejecting_text_target?(state, {:fold_capsule, target}),
    do: rejecting_text_target?(state, target)

  defp rejecting_text_target?(state, %{buffer: buffer}),
    do: InFileReview.rejecting_buffer?(state, buffer)

  defp rejecting_text_target?(_state, _target), do: false

  @spec apply_current_scheduler_result(state(), pid(), Outcome.t()) :: {:noreply, state()}
  defp apply_current_scheduler_result(state, scheduler, outcome) do
    with ^scheduler <- GenServer.whereis(state.effect_scheduler),
         :ok <- EffectScheduler.claim(scheduler, outcome) do
      {new_state, final_outcome} = apply_effect_outcome(state, outcome)

      if Outcome.terminal?(final_outcome),
        do: EffectScheduler.finalize(scheduler, final_outcome)

      {:noreply, new_state |> drain_input() |> maybe_render_effect_outcome(final_outcome)}
    else
      _not_current -> {:noreply, state}
    end
  end

  @spec apply_effect_lifecycle(state(), Outcome.t()) :: {state(), Outcome.t()}
  defp apply_effect_lifecycle(
         state,
         %Outcome{request: %Request{source: nil}} = outcome
       ),
       do: apply_effect_outcome(state, outcome)

  defp apply_effect_lifecycle(
         state,
         %Outcome{request: %Request{id: request_id}} = outcome
       ) do
    if EffectScheduler.admitted?(state.effect_scheduler, request_id) do
      apply_effect_outcome(state, outcome)
    else
      {state, outcome}
    end
  end

  @spec apply_effect_outcome(state(), Outcome.t()) :: {state(), Outcome.t()}
  defp apply_effect_outcome(state, %Outcome{request: %Request{handler: handler}} = outcome) do
    if MingaEditor.Remote.Operation.accept_session?(state, outcome) do
      handler.apply(state, outcome)
    else
      # Let the handler retire any loading state, without publishing a stale value.
      {state, _} = handler.apply(state, Outcome.failed(outcome.request, :destination_changed))
      {state, Outcome.stale(outcome, :destination_changed)}
    end
  end

  @spec maybe_render_effect_outcome(state(), Outcome.t()) :: state()
  defp maybe_render_effect_outcome(state, %Outcome{request: %Request{handler: handler}} = outcome) do
    if handler.render?(outcome), do: Renderer.render_or_async(state), else: state
  end

  # Identifies the GUI action for the dispatch telemetry span (issue #2357 AC7),
  # so slow synchronous actions can be found by their tag without logging paths.
  @spec gui_action_tag(term()) :: atom()
  defp gui_action_tag({:witnessed, _witness, action}), do: gui_action_tag(action)
  defp gui_action_tag(action) when is_atom(action), do: action

  defp gui_action_tag(action) when is_tuple(action) and tuple_size(action) > 0,
    do: elem(action, 0)

  defp gui_action_tag(_action), do: :unknown

  # Run the blocking SystemObserver collection in a supervised Task so the
  # Editor GenServer mailbox stays free. The token is echoed back with the
  # result so the receiving clause can drop stale collections. Observatory
  # .Collector.collect/1 is total, so the Task always sends a result and the
  # refresh tick always re-arms even when collection fails.
  @spec spawn_observatory_collection(reference()) :: :ok
  defp spawn_observatory_collection(token) do
    editor = self()

    Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn ->
      send(editor, {:observatory_data_result, token, Observatory.Collector.collect()})
    end)

    :ok
  end

  # ── :DOWN classifier ────────────────────────────────────────────────────────

  @spec handle_non_onboarding_down(term(), reference(), pid(), term(), state()) ::
          {:noreply, state()}
  defp handle_non_onboarding_down(message, ref, pid, reason, state) do
    case local_request_response(state, message) do
      {:handled, updated} ->
        {:noreply, updated}

      :unrelated ->
        case MingaEditor.State.Remote.release_down(state.remote, pid, ref) do
          {:ok, remote} -> {:noreply, %{state | remote: remote}}
          :unrelated -> handle_dependency_down(state, ref, pid, reason)
        end
    end
  end

  @spec handle_dependency_down(EditorState.t(), reference(), pid(), term()) ::
          {:noreply, EditorState.t()}
  defp handle_dependency_down(state, ref, pid, reason) do
    case classify_down(state, ref, pid, reason) do
      :buffer ->
        state = MingaEditor.Handlers.BufferRegistry.retire_dead_buffer(state, pid)
        {:noreply, state |> observe_input_focus() |> Renderer.render_or_async()}

      :unknown ->
        case MingaEditor.Agent.ProjectMove.worker_down(state, ref, pid, reason) do
          {:handled, updated} -> {:noreply, updated}
          :unrelated -> language_client_down(state, ref, pid)
        end
    end
  end

  # A language client that supplied semantic tokens exited: its tokens go with it.
  @spec language_client_down(EditorState.t(), reference(), pid()) :: {:noreply, EditorState.t()}
  defp language_client_down(state, ref, pid) do
    case SemanticTokenSync.client_down(state, ref, pid) do
      {:ok, state} -> {:noreply, schedule_render(state, 16)}
      :unknown -> {:noreply, state}
    end
  end

  @spec classify_down(EditorState.t(), reference(), pid(), term()) :: :buffer | :unknown
  defp classify_down(state, _ref, pid, _reason) do
    if Map.has_key?(state.buffer_lifecycle.buffer_monitors, pid), do: :buffer, else: :unknown
  end

  @doc "Refreshes language tooling for the visible documents once Ready can submit its frame."
  @spec finish_frontend_ready(EditorState.t()) :: EditorState.t()
  def finish_frontend_ready(state) do
    StartupTimer.mark(:first_render_dispatched)
    StartupTimer.report()

    # Reconnects keep their colors; a restarted Editor asks for the shown documents again.
    state |> HighlightSync.ensure_shown_buffers() |> SemanticTokenSync.buffers_shown()
  end

  @doc """
  Rebuilds the cached native settings snapshot (#2119).

  The snapshot is emitted in-frame as the `config_state` semantic model, so this
  only refreshes the cached struct on `EditorState`; the next render delivers it
  inside the frame transaction. A keyframe re-emits it for free. For non-GUI
  frontends the snapshot stays nil and nothing is emitted.
  """
  @spec refresh_gui_config_state(EditorState.t()) :: EditorState.t()
  def refresh_gui_config_state(%MingaEditor.State{frontend: %{capabilities: caps}} = state) do
    if MingaEditor.Frontend.gui?(caps) do
      buffer = state.workspace.buffers.active
      scope = state.workspace.keymap_scope
      filetype = gui_menu_filetype(buffer)
      revision = Minga.Keymap.Active.routing_revision(state.interaction.keymap_server)

      snapshot =
        MingaEditor.Frontend.Protocol.GUI.config_state(
          state.interaction.options_server,
          state.interaction.keymap_server
        )
        |> MingaEditor.RenderModel.UI.ConfigStateBuilder.from_wire()
        |> put_gui_leader_menu(state)

      cache_gui_config(state, snapshot, {buffer, scope, filetype, revision})
    else
      state
    end
  catch
    :exit, _ -> state
  end

  @doc "Refreshes native shortcut and menu state when the keymap or context changes."
  @spec refresh_gui_leader_menu(EditorState.t(), :active_buffer | pid() | nil) :: EditorState.t()
  def refresh_gui_leader_menu(state, source \\ :active_buffer)

  def refresh_gui_leader_menu(
        %{
          workspace: %{buffers: %{active: buffer}, keymap_scope: scope},
          appearance: %{gui_menu_source: {cached_buffer, cached_scope, _, revision}}
        } = state,
        source
      )
      when source == :active_buffer or source == buffer do
    case Minga.Keymap.Active.routing_revision(state.interaction.keymap_server) do
      :unavailable ->
        state

      ^revision
      when source == :active_buffer and buffer == cached_buffer and scope == cached_scope ->
        state

      ^revision ->
        refresh_gui_menu_context(state, buffer, scope, revision)

      {:ok, _new_revision} ->
        refresh_gui_config_state(state)
    end
  end

  def refresh_gui_leader_menu(state, _inactive_buffer), do: state

  @spec refresh_gui_menu_context(
          EditorState.t(),
          pid() | nil,
          Minga.Keymap.Scope.scope_name(),
          {:ok, Minga.Keymap.Active.routing_revision()}
        ) :: EditorState.t()
  defp refresh_gui_menu_context(state, buffer, scope, revision) do
    appearance = state.appearance
    filetype = gui_menu_filetype(buffer)
    source = {buffer, scope, filetype, revision}

    case appearance.gui_menu_source do
      ^source ->
        state

      {_old_buffer, ^scope, ^filetype, ^revision} ->
        cache_gui_config(state, appearance.gui_config_state, source)

      {_old_buffer, _old_scope, _old_filetype, ^revision} ->
        snapshot = put_gui_leader_menu(appearance.gui_config_state, state)
        cache_gui_config(state, snapshot, source)
    end
  catch
    :exit, _ -> state
  end

  @spec gui_menu_filetype(pid() | nil) :: atom()
  defp gui_menu_filetype(nil), do: :text

  defp gui_menu_filetype(buffer) do
    Minga.Buffer.filetype(buffer)
  catch
    :exit, _ -> :text
  end

  @spec put_gui_leader_menu(Minga.RenderModel.UI.ConfigState.t(), EditorState.t()) ::
          Minga.RenderModel.UI.ConfigState.t()
  defp put_gui_leader_menu(snapshot, state) do
    {mode_leader_trie, label} = MingaEditor.Commands.mode_leader_for(state)
    platform_keys? = state.frontend.capabilities.platform == :macos

    items =
      MingaEditor.RenderModel.UI.LeaderMenuBuilder.build(
        KeyDispatch.leader_trie(state),
        mode_leader_trie,
        label,
        platform_keys?: platform_keys?
      )

    MingaEditor.RenderModel.UI.ConfigStateBuilder.with_leader_menu(snapshot, items)
  end

  @spec cache_gui_config(
          EditorState.t(),
          Minga.RenderModel.UI.ConfigState.t(),
          MingaEditor.State.Appearance.gui_menu_source()
        ) :: EditorState.t()
  defp cache_gui_config(state, snapshot, source) do
    %{
      state
      | appearance:
          MingaEditor.State.Appearance.cache_gui_config(state.appearance, snapshot, source)
    }
  end

  @spec apply_runtime_config_option(EditorState.t(), atom(), term()) :: EditorState.t()
  def apply_runtime_config_option(state, :theme, theme_name) when is_atom(theme_name) do
    theme = MingaEditor.UI.Theme.get!(theme_name)

    # No out-of-band theme push (#2119): applying the theme then invalidating the
    # layout forces a full re-render, and the frame transaction's ThemeEncoder
    # re-emits gui_theme semantically (the new theme changes the adapter cache
    # fingerprint). A keyframe re-emits it for free. See MingaEditor.RuntimeThemePushTest for the proof.
    state
    |> EditorState.apply_theme(theme)
    |> MingaEditor.AgentLifecycle.restyle_transcript()
    |> MingaEditor.Shell.Traditional.TaskReviewWorkflow.restyle()
    |> Layout.invalidate()
  end

  def apply_runtime_config_option(state, name, _value)
      when name in [:font_family, :font_size, :font_weight, :font_ligatures] do
    state = %{
      state
      | appearance: MingaEditor.State.Appearance.override_font_size(state.appearance, nil)
    }

    Startup.send_font_config(state)
    EditorState.reset_frontend_render_state(state)
  end

  def apply_runtime_config_option(state, name, value)
      when name in [:line_numbers, :wrap, :tab_width] do
    Enum.each(runtime_config_buffers(state), fn buffer ->
      Buffer.set_option(buffer, name, value)
    end)

    Layout.invalidate(state)
  end

  def apply_runtime_config_option(state, :cursorline, _value) do
    Layout.invalidate(state)
  end

  def apply_runtime_config_option(state, :mcp_server, mode)
      when mode in [:off, :read_only, :sessions] do
    if step4_finish_owns_mcp?(state) do
      state
    else
      MingaEditor.Effects.McpServerReconfigure.schedule(state)
    end
  end

  def apply_runtime_config_option(state, _name, _value), do: state

  @doc "Returns true when Step 4 onboarding Finish owns the MCP server lifecycle."
  @spec step4_finish_owns_mcp?(EditorState.t()) :: boolean()
  def step4_finish_owns_mcp?(%EditorState{
        interaction: interaction,
        shell_runtime: %MingaEditor.Shell.Runtime{
          state: %MingaEditor.Shell.Traditional.State{
            modal: {:onboarding, %MingaEditor.State.Onboarding{steps: steps} = onb}
          }
        }
      }) do
    (:integrations in steps and MingaEditor.State.Onboarding.finish_running?(onb)) or
      pending_step4_mcp_finish?(interaction)
  end

  def step4_finish_owns_mcp?(%EditorState{interaction: interaction}) do
    pending_step4_mcp_finish?(interaction)
  end

  @spec pending_step4_mcp_finish?(MingaEditor.State.Interaction.t()) :: boolean()
  defp pending_step4_mcp_finish?(%{
         pending_onboarding_finish: %{ref: ref, owns_step4_mcp?: true}
       })
       when is_reference(ref),
       do: true

  defp pending_step4_mcp_finish?(_interaction), do: false

  @spec runtime_config_buffers(EditorState.t()) :: [pid()]
  defp runtime_config_buffers(state) do
    state.workspace.buffers.list
    |> Enum.filter(&is_pid/1)
    |> Enum.uniq()
  end

  # ── LSP response dispatch ──────────────────────────────────────────────────

  # ── Agent event dispatch ──────────────────────────────────────────────────

  @spec route_agent_event(EditorState.t(), pid(), term()) :: {:noreply, EditorState.t()}
  defp route_agent_event(
         state,
         session,
         {:connection_input_requested, id, %{session: session, session_id: id} = target, ref,
          method}
       ) do
    state = MingaEditor.Agent.ConnectionSetup.offer(state, target, ref, method)
    {:noreply, schedule_render(state, 16)}
  end

  defp route_agent_event(
         state,
         session,
         {:connection_api_key_saved, id, %{session: session, session_id: id} = target, ref}
       ) do
    state = MingaEditor.Agent.ConnectionSetup.saved(state, target, ref)
    {:noreply, schedule_render(state, 16)}
  end

  defp route_agent_event(
         state,
         session,
         {:connection_gateway_saved, id, %{session: session, session_id: id} = target, ref}
       ) do
    state = MingaEditor.Agent.ConnectionSetup.gateway_saved(state, target, ref)
    {:noreply, schedule_render(state, 16)}
  end

  defp route_agent_event(
         state,
         session,
         {:oauth_manual_requested, id,
          %MingaAgent.OAuth.ManualReady{target: %{session: session, session_id: id}} = ready}
       ) do
    state = MingaEditor.Agent.ConnectionSetup.offer_oauth(state, ready)

    {:noreply, schedule_render(state, 16)}
  end

  defp route_agent_event(
         state,
         session,
         {:oauth_acquisition_failed, id, %{session: session, session_id: id} = target, ref,
          reason}
       ) do
    state = MingaEditor.Agent.ConnectionSetup.oauth_failed(state, target, ref, reason)
    {:noreply, schedule_render(state, 16)}
  end

  defp route_agent_event(
         state,
         session,
         {:connection_oauth_saved, id, %{session: session, session_id: id} = target, _ref}
       ) do
    state = MingaEditor.Agent.ConnectionSetup.oauth_saved(state, target)
    {:noreply, schedule_render(state, 16)}
  end

  defp route_agent_event(state, session, {:model_discovery_updated, revision, ids})
       when is_integer(revision) and revision > 0 and is_list(ids) do
    next =
      state
      |> MingaEditor.UI.Picker.AgentModelSource.remote_discovery_changed(session, revision, ids)
      |> MingaEditor.Commands.AgentSubStates.remote_discovery_changed(session, revision, ids)

    {:noreply, if(next == state, do: state, else: schedule_render(next, 16))}
  end

  defp route_agent_event(state, session_pid, event) do
    owner = agent_event_owner(state, session_pid)
    route_agent_event(observe_task(state, session_pid, event, owner), session_pid, event, owner)
  end

  @spec remote_subagent_followed?(EditorState.t(), pid()) :: boolean()
  defp remote_subagent_followed?(state, session_pid) do
    case Tasks.fetch(state.agent_connection.tasks, session_pid) do
      {:ok, %Tasks.Entry{parent: parent}} when is_pid(parent) -> true
      _other -> false
    end
  end

  # Every session the editor follows is a task, whichever tab shows it; inline sessions are not.
  @spec observe_task(EditorState.t(), pid(), term(), atom() | {:conversation, String.t()}) ::
          EditorState.t()
  defp observe_task(state, _session_pid, _event, owner) when owner in [:inline_edit, :inline_ask],
    do: state

  defp observe_task(state, session_pid, event, _owner) do
    state
    |> MingaEditor.Agent.TaskWorkflow.observe(session_pid, event)
    |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.sync_retry_countdown()
  end

  # Applies a coalesced stream batch (#2289). Mirrors route_agent_event owner
  # routing: the active foreground agent's batch mutates the agent surface once;
  # a background subagent's deltas carry no shell state (the shell only reacts to
  # control events, which Ingest forwards individually), so its batch just
  # schedules a render. Ephemeral inline sessions never route through Ingest.
  @spec route_agent_stream_batch(EditorState.t(), pid(), [term()]) :: {:noreply, EditorState.t()}
  defp route_agent_stream_batch(state, session_pid, batch) do
    owner = agent_event_owner(state, session_pid)
    state = observe_task(state, session_pid, :output_streamed, owner)
    route_agent_stream_batch(state, session_pid, batch, owner)
  end

  @spec route_agent_stream_batch(
          EditorState.t(),
          pid(),
          [term()],
          atom() | {:conversation, String.t()}
        ) ::
          {:noreply, EditorState.t()}
  defp route_agent_stream_batch(state, _session_pid, batch, :active_agent) do
    {:noreply, Events.dispatch_batch(state, batch)}
  end

  defp route_agent_stream_batch(state, _session_pid, _batch, :unreachable), do: {:noreply, state}

  defp route_agent_stream_batch(state, _session_pid, _batch, _owner) do
    {:noreply, schedule_render(state, 16)}
  end

  @spec route_agent_event(EditorState.t(), pid(), term(), atom() | {:conversation, String.t()}) ::
          {:noreply, EditorState.t()}
  defp route_agent_event(state, session_pid, event, :inline_edit) do
    state = InlineEditEvents.handle_event(state, session_pid, event)
    {:noreply, schedule_render(state, 16)}
  end

  defp route_agent_event(state, session_pid, event, :inline_ask) do
    state = InlineAskEvents.handle_event(state, session_pid, event)
    {:noreply, schedule_render(state, 16)}
  end

  defp route_agent_event(state, session_pid, event, :active_agent) do
    if Arrival.pending?(state, session_pid),
      do: {:noreply, Arrival.dispatch_before_capture(state, session_pid, event)},
      else: {:noreply, Events.dispatch(state, session_pid, event)}
  end

  defp route_agent_event(state, _session_pid, _event, :unreachable), do: {:noreply, state}

  defp route_agent_event(state, session_pid, event, {:conversation, id}) do
    state =
      MingaEditor.Handlers.EventDispatcher.background_conversation_event(
        state,
        id,
        session_pid,
        event
      )

    {:noreply, schedule_render(state, 16)}
  end

  defp route_agent_event(state, session_pid, event, :background) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)
    state = route_active_shell_agent_event(state, session_pid, event)
    state = route_stashed_shell_agent_event(state, session_pid, event)
    state = MingaEditor.Agent.ProjectMove.handle_background_event(state, session_pid, event)
    {:noreply, schedule_render(state, 16)}
  end

  @spec route_active_shell_agent_event(EditorState.t(), pid(), term()) :: EditorState.t()
  defp route_active_shell_agent_event(state, session_pid, event) do
    {runtime, workspace, persistence_change} =
      MingaEditor.Shell.Runtime.route_agent_event(
        state.shell_runtime,
        state.workspace,
        session_pid,
        event
      )

    runtime = persist_shell_changes(runtime, List.wrap(persistence_change))

    %{state | shell_runtime: runtime, workspace: workspace}
  end

  @spec route_stashed_shell_agent_event(EditorState.t(), pid(), term()) :: EditorState.t()
  defp route_stashed_shell_agent_event(state, session_pid, event) do
    {runtime, workspace, persistence_changes} =
      MingaEditor.Shell.Runtime.route_stashed_agent_event(
        state.shell_runtime,
        MingaEditor.Shell.Workflow.resolved_entries(state),
        state.workspace,
        session_pid,
        event
      )

    runtime = persist_shell_changes(runtime, persistence_changes)

    %{state | shell_runtime: runtime, workspace: workspace}
  end

  @spec persist_shell_changes(
          MingaEditor.Shell.Runtime.t(),
          [MingaEditor.Shell.Runtime.persistence_change()]
        ) :: MingaEditor.Shell.Runtime.t()
  defp persist_shell_changes(runtime, changes) do
    Enum.reduce(changes, runtime, fn {entry, _old_state, new_state}, runtime_acc ->
      persisted_state = persist_shell_state(entry.module, new_state)
      MingaEditor.Shell.Runtime.accept_persisted_state(runtime_acc, entry, persisted_state)
    end)
  end

  @spec persist_shell_state(module(), MingaEditor.Shell.shell_state()) ::
          MingaEditor.Shell.shell_state()
  defp persist_shell_state(module, shell_state) do
    if function_exported?(module, :persist_shell_state, 1),
      do: module.persist_shell_state(shell_state),
      else: shell_state
  end

  @spec agent_event_owner(EditorState.t(), pid()) ::
          :inline_edit
          | :inline_ask
          | :active_agent
          | :background
          | :unreachable
          | {:conversation, String.t()}
  defp agent_event_owner(state, session_pid) do
    if InlineEditEvents.session?(state, session_pid) do
      :inline_edit
    else
      agent_event_owner_without_inline_edit(state, session_pid)
    end
  end

  @spec agent_event_owner_without_inline_edit(EditorState.t(), pid()) ::
          :inline_ask | :active_agent | :background | :unreachable | {:conversation, String.t()}
  defp agent_event_owner_without_inline_edit(state, session_pid) do
    if InlineAskEvents.session?(state, session_pid) do
      :inline_ask
    else
      active_or_background_agent_event(state, session_pid)
    end
  end

  @spec open_panel_host(Minga.Extension.Publication.t() | GenServer.server() | nil) ::
          {:ok, Minga.Extension.Publication.t()} | {:error, term()}
  defp open_panel_host(nil) do
    with {:ok, pid} <- Minga.Extension.Publication.start_link(name: nil),
         do: Minga.Extension.Publication.host(pid)
  end

  defp open_panel_host(configured), do: Minga.Extension.Publication.host(configured)

  @spec active_or_background_agent_event(EditorState.t(), pid()) ::
          :active_agent | :background | :unreachable | {:conversation, String.t()}
  defp active_or_background_agent_event(state, session_pid) do
    MingaEditor.Handlers.EventDispatcher.conversation_event_owner(state, session_pid)
  end

  # ── Agent lifecycle ──────────────────────────────────────────────────────

  # Tab bar, view state, capabilities, parser subscription helpers

  # Agent lifecycle helpers (session startup, auto-context, buffer sync,

  # ── Render scheduling ────────────────────────────────────────────────────────

  # Schedules a render within `delay_ms` using throttle semantics.
  #
  # The first call renders immediately (delay_ms == 0 path) or schedules
  # at the given delay. Subsequent calls during an active window are
  # coalesced: the pending timer already covers them. The `:debounced_render`
  # handler clears the correlation owner's timer so the next event after the window can
  # schedule again.
  #
  # For streaming agent responses, this ensures new text is visible within
  # one frame (~16ms) of arriving at the BEAM, because:
  # 1. First delta triggers an immediate or near-immediate render.
  # 2. Deltas arriving mid-window are picked up by the pending timer.
  # 3. The timer fires, renders the latest state, and clears the guard
  #    so the next delta can schedule again.

  @spec schedule_render_delay_ms(state(), non_neg_integer()) :: non_neg_integer()
  def schedule_render_delay_ms(%EditorState{} = state, delay_ms)
      when is_integer(delay_ms) and delay_ms >= 0 do
    max(delay_ms, ResourcePressure.render_delay_ms(state.frontend.resource_pressure))
  end

  @spec schedule_render(state(), non_neg_integer()) :: state()
  def schedule_render(%EditorState{} = state, delay_ms)
      when is_integer(delay_ms) and delay_ms >= 0 do
    if MingaEditor.State.RenderCorrelation.scheduled?(state.render.render_correlation),
      do: state,
      else: schedule_new_render(state, delay_ms)
  end

  # In test mode (headless backend), render synchronously to eliminate timer
  # races that cause CI flakiness. No debounce needed when there's no real
  # display to coalesce frames for.
  @spec schedule_new_render(state(), non_neg_integer()) :: state()
  defp schedule_new_render(%EditorState{frontend: %{backend: :headless}} = state, _delay_ms) do
    state = RenderHandler.maybe_trigger_nav_flash(state)
    state = Renderer.render_or_async(state)

    %{
      state
      | render:
          MingaEditor.State.Render.accept_correlation(
            state.render,
            MingaEditor.State.RenderCorrelation.clear_timer(state.render.render_correlation)
          )
    }
  end

  defp schedule_new_render(state, delay_ms) do
    effective_delay_ms = schedule_render_delay_ms(state, delay_ms)
    correlation = state.render.render_correlation
    timer_identity = MingaEditor.State.RenderCorrelation.next_timer_identity(correlation)

    timer =
      Process.send_after(self(), {:debounced_render, timer_identity}, effective_delay_ms)

    {:scheduled, correlation} =
      MingaEditor.State.RenderCorrelation.schedule(correlation, timer_identity, timer)

    %{
      state
      | render: MingaEditor.State.Render.accept_correlation(state.render, correlation)
    }
  end

  # LSP status aggregation moved to MingaEditor.State.LSP

  # ── Diagnostic decorations ──────────────────────────────────────────────────

  # Applies diagnostic underline decorations to the buffer matching the URI.
  # Called when {:minga_event, :diagnostics_updated, ...} arrives via the event bus.
  @spec apply_diagnostic_decorations(state(), String.t()) :: :ok
  def apply_diagnostic_decorations(state, uri) do
    path = LspSyncServer.uri_to_path(uri)

    buf_pid =
      Enum.find(state.workspace.buffers.list, fn buf ->
        try do
          Buffer.file_path(buf) == path
        catch
          :exit, _ -> false
        end
      end)

    if buf_pid do
      DiagDecorations.apply(buf_pid, uri, state.appearance.theme.gutter)
    end

    :ok
  end

  # Resets nav-flash tracking after a buffer switch so the new buffer's
  # cursor line cannot be compared with the old buffer's line.
  @spec reset_nav_flash_tracking(state()) :: state()
  def reset_nav_flash_tracking(state) do
    state = MingaEditor.Shell.Traditional.FlashesWorkflow.cancel_nav(state)
    %{state | render: MingaEditor.State.Render.observe_cursor_line(state.render, nil)}
  end

  # ── Key dispatch ─────────────────────────────────────────────────────────────

  @doc false
  @spec do_handle_key(state(), non_neg_integer(), non_neg_integer()) :: state()
  defdelegate do_handle_key(state, codepoint, modifiers), to: KeyDispatch, as: :handle_key

  @doc false
  @spec dispatch_command(state(), Mode.command()) :: state()
  defdelegate dispatch_command(state, cmd), to: KeyDispatch

  @doc "Returns the resolved root for the current project, if available."
  @spec resolve_git_root() :: String.t() | nil
  def resolve_git_root do
    resolve_git_root(Minga.Project.resolve_root())
  end

  @spec resolve_git_root(String.t() | nil) :: String.t() | nil
  defp resolve_git_root(nil), do: nil

  defp resolve_git_root(root) do
    case Minga.Git.root_for(root) do
      {:ok, git_root} -> git_root
      :not_git -> nil
    end
  end

  @spec refresh_git_repo(String.t()) :: :ok
  def refresh_git_repo(git_root) do
    case Git.lookup_repo(git_root) do
      nil -> :ok
      pid -> Git.Repo.refresh(pid)
    end
  end

  # buffer_visible_in_window? moved to HighlightHandler

  # ── Window resize ────────────────────────────────────────────────────────

  @spec resize_all_windows(state()) :: state()
  defp resize_all_windows(%{workspace: %{windows: %{tree: nil}}} = state), do: state

  defp resize_all_windows(state) do
    layout = Layout.get(state)

    Enum.reduce(layout.window_layouts, state, fn {id, wl}, acc ->
      {_r, _c, width, height} = wl.total

      %{
        acc
        | workspace:
            MingaEditor.Session.State.set_windows(
              acc.workspace,
              MingaEditor.State.Windows.resize(acc.workspace.windows, id, height, width)
            )
      }
    end)
  end

  # ── File tree helpers ────────────────────────────────────────────────────

  # refresh_tree_git_status moved to FileEventHandler

  # ── Public housekeeping API for Input.Router ───────────────────────────────

  @doc false
  @spec do_accept_completion(state(), Completion.t()) :: state()
  defdelegate do_accept_completion(state, completion), to: CompletionHandling, as: :accept

  @doc false
  @spec do_maybe_handle_completion(state(), boolean(), non_neg_integer(), non_neg_integer()) ::
          state()
  defdelegate do_maybe_handle_completion(state, was_inserting, codepoint, modifiers),
    to: CompletionHandling,
    as: :maybe_handle

  @doc "Renders the supplied editor state immediately or through the async renderer."
  @spec do_render(state()) :: state()
  def do_render(state) do
    Renderer.render_or_async(state)
  end

  @doc false
  @spec do_dismiss_completion(state()) :: state()
  defdelegate do_dismiss_completion(state), to: CompletionHandling, as: :dismiss

  # One line when the terminal's answers are in, so a user who wonders why two terminals differ finds it in *Messages*.
  # The first report of a start still has open questions and is not worth a line.
  # Neither is a report that changes only how a feature was settled. `:checkhealth terminal` shows the rest.
  @spec log_terminal_report(
          MingaEditor.Frontend.TerminalReport.t() | nil,
          MingaEditor.Frontend.TerminalReport.t()
        ) :: :ok
  defp log_terminal_report(previous, report) do
    alias MingaEditor.Frontend.TerminalReport

    if TerminalReport.settled?(report) and TerminalReport.statuses_changed?(previous, report) do
      summary =
        report
        |> TerminalReport.statuses()
        |> Enum.map_join(", ", fn {feature, status} -> "#{feature} #{status}" end)

      Log.info(:port, "Terminal features: #{summary}")
    else
      :ok
    end
  end

  @spec announce_frontend_foreground(MingaEditor.State.t(), :foreground | :background | :unknown) ::
          MingaEditor.State.t()
  defp announce_frontend_foreground(%MingaEditor.State{} = state, status) do
    Log.debug(:port, "Frontend foreground: #{status}")

    EventBus.broadcast(
      :frontend_foreground_changed,
      %Minga.Events.FrontendForegroundChangedEvent{status: status},
      state.extension_surfaces.events_registry
    )

    state
  end

  @doc "Reconciles a watcher notification without sampling a file that an admitted Reject still owns."
  @spec reconcile_file_change(state(), String.t(), FileWatcherHelpers.change_source()) :: state()
  def reconcile_file_change(state, path, source) do
    case InFileReview.defer_disk_change(state, path, source) do
      {:held, state} -> state
      :independent -> apply_file_change(state, path, source)
    end
  end

  @spec apply_file_change(state(), String.t(), FileWatcherHelpers.change_source()) :: state()
  defp apply_file_change(state, path, source) do
    {new_state, buffer_source} = FileWatcherHelpers.reconcile(state, path, source)

    new_state =
      MessageLog.log_file(
        new_state,
        "External change detected",
        "External change detected: #{path}",
        buffer_source
      )

    new_state = FileEventHandler.dispatch(new_state, {:file_changed_on_disk, path})
    if buffer_source, do: schedule_render(new_state, 16), else: new_state
  end

  @spec admit_interaction(EditorState.t()) :: EditorState.t()
  defp admit_interaction(state),
    do: %{state | interaction: MingaEditor.State.Interaction.admit(state.interaction)}

  @spec admit_pointer_interaction(EditorState.t(), term()) :: EditorState.t()
  defp admit_pointer_interaction(state, :press), do: admit_interaction(state)

  defp admit_pointer_interaction(state, _event), do: state

  @spec admit_gui_interaction(EditorState.t(), term(), atom()) :: EditorState.t()
  defp admit_gui_interaction(state, _action, :space_leader_gesture), do: admit_interaction(state)

  defp admit_gui_interaction(state, action, _tag)
       when GuiActionHandler.is_service_action(action),
       do: state

  defp admit_gui_interaction(state, _action, _tag) do
    state
    |> Input.CUA.SpaceLeader.clear_held_space()
    |> admit_interaction()
  end

  @spec record_home_cursor_snapshot(
          state(),
          reference(),
          String.t() | [String.t()],
          non_neg_integer()
        ) :: state()
  defp record_home_cursor_snapshot(
         %{workspace: %{launchpad: %MingaEditor.State.Launchpad{snapshot_ref: home_ref}}} = state,
         home_ref,
         path_or_paths,
         line
       ) do
    entries =
      path_or_paths
      |> List.wrap()
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&{&1, line})

    state = MingaEditor.State.record_recent_cursors(state, entries)

    if MingaEditor.Input.EmptyState.showing_home?(state),
      do: schedule_render(state, 16),
      else: state
  end

  defp record_home_cursor_snapshot(state, _home_ref, _path_or_paths, _line), do: state
end
