defmodule MingaEditor.RenderPipeline.FrameIntent do
  @moduledoc "Explicit allowlisted top-level Editor-to-Renderer frame boundary."

  alias Minga.Config.Options
  alias Minga.Diagnostics
  alias Minga.Extension.BackgroundInstall
  alias Minga.Extension.Badge, as: ExtensionBadge
  alias Minga.Git.Tracker, as: GitTracker
  alias Minga.Keymap.ShortcutDisplay
  alias Minga.LSP.SyncServer
  alias Minga.RenderModel.UI.{AgentChat, EmptyState}
  alias Minga.Session.ReviewIndex
  alias Minga.Tool.Manager, as: ToolManager
  alias MingaAgent.ModelCatalog
  alias MingaAgent.SessionCatalog
  alias MingaEditor.Agent.TranscriptSourceTarget
  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.RenderPipeline.WorkspaceIntent
  alias MingaEditor.RenderModel.UI.InstallOutputDrawerBuilder
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.State.BufferLifecycle.FileIdentities
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.Pins
  alias MingaEditor.State.TabBar
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.UI.Highlight.SemanticLayer

  @fields [
    :port_manager,
    :theme,
    :capabilities,
    :shell_id,
    :shell,
    :shell_identity,
    :shell_state,
    :notifications,
    :active_left_sidebar,
    :extension_surfaces,
    :extension_panels,
    :extension_panel_binding,
    :face_override_registries,
    :editing_model,
    :keymap_server,
    :backend,
    :layout,
    :focus_tree,
    :focus_owner,
    :act_menu,
    :status_bar_data,
    :highlighting,
    :semantic_tokens,
    :semantic_token_revisions,
    :terminal_viewport,
    :last_input_seq,
    :force_keyframe?,
    :line_spacing,
    :cursor_animate,
    :gui_config_state,
    :presentation_target
  ]

  # Drawer and project home models are derived from editor-owned state at capture time.
  # The quit prompt rides beside them so the minibuffer can show it.
  @defaults [
    home_tasks: [],
    home_installing_count: 0,
    home_provider_status: nil,
    home_model_label: "",
    home_thinking_label: "",
    home_composer_images: [],
    home_review_count: 0,
    home_pinned_paths: MapSet.new(),
    home_edited_paths: MapSet.new(),
    home_recent_locations: %{},
    home_file_errors: %{},
    home_open_files: %{},
    home_git_status_available?: false,
    conversation_title: nil,
    conversation_working_folder: nil,
    disconnected_chat: nil,
    active_remote_driver: nil,
    minga_tasks: %{},
    task_titles: %{},
    transcript_enrichments: [],
    transcript_enrichment_version: nil,
    transcript_source_scope: nil,
    agent_stop_key_hint: nil,
    agent_stopping?: false,
    tasks_drawer: nil,
    tasks_drawer_slice: nil,
    structured_lists: nil,
    snapshot_key_policy: {:visit, %{}},
    snapshot_key_mode: :normal,
    sessions_sidebar_slice: nil,
    quit_prompt: nil,
    git_clean_tree: nil,
    chat_enter_sends: true,
    ctrl_enter: false,
    text_inset: 0,
    store_versions: %{},
    minute_bucket: 0,
    second_bucket: nil,
    active_buffer_path: nil,
    picker_buffer_paths: %{},
    dirty_paths: MapSet.new(),
    dirty_paths_rev: 0,
    mcp_grants: []
  ]

  @enforce_keys @fields
  defstruct @fields ++ @defaults

  @material_fields (@fields --
                      [
                        :last_input_seq,
                        :force_keyframe?,
                        :semantic_token_revisions,
                        :semantic_tokens
                      ]) ++ (Keyword.keys(@defaults) -- [:transcript_enrichments])

  @typedoc "O(1) `{epoch, rev}` snapshot versions for active Category 1 external data stores."
  @type store_version :: {pos_integer(), pos_integer()} | nil

  @typedoc "Map of Category 1 store versions captured into `@material_fields`."
  @type store_versions :: %{
          optional(:diagnostics) => store_version(),
          optional(:extension_badges) => store_version(),
          optional(:extension_installs) => store_version(),
          optional(:git_tracker) => store_version(),
          optional(:model_catalog) => store_version(),
          optional(:session_catalog) => store_version(),
          optional(:tool_manager) => store_version(),
          optional(:review_index) => %{String.t() => store_version()}
        }

  @typedoc "Reads one version from the editor's auxiliary render stores without blocking."
  @type auxiliary_version_reader :: (atom() -> store_version())

  @type t :: %__MODULE__{
          port_manager: GenServer.server() | nil,
          theme: term(),
          capabilities: term(),
          shell_id: atom(),
          shell: module(),
          shell_identity: term(),
          shell_state: term(),
          notifications: term(),
          active_left_sidebar: MingaEditor.Extension.Sidebar.entry() | nil,
          extension_surfaces: MingaEditor.State.ExtensionSurfaces.t(),
          extension_panels: [MingaEditor.Extension.PanelOffers.card()],
          extension_panel_binding: MingaEditor.Extension.PanelOffers.frame_binding(),
          face_override_registries: map(),
          editing_model: atom(),
          keymap_server: Minga.Keymap.server(),
          backend: atom(),
          layout: term(),
          focus_tree: term(),
          focus_owner: Minga.RenderModel.UI.FocusOwner.t(),
          act_menu: Minga.RenderModel.UI.ActMenu.t() | :hidden,
          status_bar_data: term(),
          highlighting: MingaEditor.State.Highlighting.t(),
          semantic_tokens: %{pid() => MingaEditor.State.LSP.semantic_layer()},
          semantic_token_revisions: %{pid() => reference()},
          terminal_viewport: term(),
          text_inset: non_neg_integer(),
          last_input_seq: non_neg_integer(),
          force_keyframe?: boolean(),
          line_spacing: number() | nil,
          cursor_animate: boolean() | nil,
          gui_config_state: term(),
          presentation_target: MingaEditor.PresentationTarget.t() | nil,
          home_tasks: [MingaEditor.State.Launchpad.task()],
          home_installing_count: non_neg_integer(),
          home_provider_status: :none | :connected | :installing | nil,
          home_model_label: String.t(),
          home_thinking_label: String.t(),
          home_composer_images: [{pos_integer(), String.t()}],
          home_review_count: non_neg_integer(),
          home_pinned_paths: MapSet.t(String.t()),
          home_edited_paths: MapSet.t(String.t()),
          home_recent_locations: %{String.t() => non_neg_integer()},
          home_file_errors: %{String.t() => non_neg_integer()},
          home_open_files: %{String.t() => non_neg_integer()},
          home_git_status_available?: boolean(),
          chat_enter_sends: boolean(),
          agent_stop_key_hint: String.t() | nil,
          agent_stopping?: boolean(),
          ctrl_enter: boolean(),
          conversation_title: String.t() | nil,
          conversation_working_folder: Minga.RenderModel.UI.AgentChat.working_folder() | nil,
          disconnected_chat: MingaEditor.State.Conversation.RemoteSession.t() | nil,
          active_remote_driver: MingaEditor.Remote.SessionClient.Attachment.t() | nil,
          minga_tasks: %{String.t() => String.t()},
          task_titles: %{String.t() => String.t()},
          transcript_enrichments: [AgentChat.message()],
          transcript_enrichment_version: Minga.Extension.Publication.version() | nil,
          transcript_source_scope: TranscriptSourceTarget.scope() | nil,
          tasks_drawer: Minga.RenderModel.UI.TasksDrawer.t() | nil,
          tasks_drawer_slice: map() | nil,
          structured_lists: [Minga.RenderModel.UI.StructuredList.t()] | nil,
          snapshot_key_policy: MingaEditor.Input.SnapshotDrawer.KeyBinding.policy(),
          snapshot_key_mode: atom(),
          sessions_sidebar_slice: map() | nil,
          quit_prompt: MingaEditor.State.QuitPrompt.t() | nil,
          store_versions: store_versions(),
          minute_bucket: non_neg_integer(),
          second_bucket: non_neg_integer() | nil,
          active_buffer_path: String.t() | nil,
          picker_buffer_paths: %{optional(pid()) => String.t()},
          dirty_paths: MapSet.t(String.t()),
          dirty_paths_rev: non_neg_integer(),
          mcp_grants: [String.t()]
        }

  @type home_facts :: %{
          optional(:minute_bucket) => integer(),
          editing_model: ShortcutDisplay.editing_model(),
          platform: ShortcutDisplay.platform(),
          keymap_server: Minga.Keymap.server(),
          tasks: [MingaEditor.State.Launchpad.task()],
          installing_count: non_neg_integer(),
          provider_status: :none | :connected | :installing,
          model_label: String.t(),
          thinking_label: String.t(),
          composer_images: [{pos_integer(), String.t()}],
          review_count: non_neg_integer(),
          pinned_paths: MapSet.t(String.t()),
          edited_paths: MapSet.t(String.t()),
          recent_locations: %{String.t() => non_neg_integer()},
          file_errors: %{String.t() => non_neg_integer()},
          open_files: %{String.t() => non_neg_integer()},
          git_status_available?: boolean()
        }

  @doc "Derives the project home's frame facts from editor state without computing work while Home is hidden."
  @spec home_facts(EditorState.t()) :: home_facts()
  def home_facts(%EditorState{} = state) do
    editing_model = if state.interaction.editing_model == :cua, do: :cua, else: :vim

    platform =
      case state.frontend.capabilities do
        %{platform: plat} when plat in [:macos, :gtk4, :tui, :web, :headless] -> plat
        _other -> :macos
      end

    if showing_home?(state) do
      installing_count = home_installing_count(state)
      {provider_status, model_label, thinking_label} = home_summary(state)

      %{
        editing_model: editing_model,
        platform: platform,
        keymap_server: state.interaction.keymap_server,
        tasks: home_tasks(state),
        installing_count: installing_count,
        provider_status: provider_status,
        model_label: model_label,
        thinking_label: thinking_label,
        composer_images: Launchpad.composer_image_labels(state.workspace.launchpad),
        review_count: home_review_count(state),
        pinned_paths: home_pinned_paths(state),
        edited_paths: home_edited_paths(state),
        recent_locations: home_recent_locations(state),
        file_errors: home_file_errors(state),
        open_files: home_open_files(state),
        git_status_available?: Launchpad.git_status_available?(state)
      }
    else
      %{
        editing_model: editing_model,
        platform: platform,
        keymap_server: state.interaction.keymap_server,
        tasks: [],
        installing_count: 0,
        provider_status: :none,
        model_label: "",
        thinking_label: "",
        composer_images: [],
        review_count: 0,
        pinned_paths: MapSet.new(),
        edited_paths: MapSet.new(),
        recent_locations: %{},
        file_errors: %{},
        open_files: %{},
        git_status_available?: false
      }
    end
  end

  @spec agent_stopping?(EditorState.t()) :: boolean()
  defp agent_stopping?(%EditorState{} = state) do
    case Runtime.state(state.shell_runtime) do
      %ShellState{} = shell_state ->
        agent = ShellState.agent(shell_state)

        case {MingaEditor.State.Conversations.session(state), agent.stop_target} do
          {session, {session, target}} when is_pid(session) ->
            MingaEditor.Agent.TurnRequest.stopping?(state, session, target)

          _other ->
            false
        end

      _other ->
        false
    end
  end

  @spec showing_home?(EditorState.t()) :: boolean()
  defp showing_home?(%EditorState{workspace: %{launchpad: %Launchpad{}}} = state),
    do: MingaEditor.Input.EmptyState.showing_home?(state)

  defp showing_home?(%EditorState{}), do: false

  @doc "Compares render inputs exactly, ignoring input echo, base selection and token refresh bookkeeping."
  @spec same_material?(t(), t()) :: boolean()
  def same_material?(%__MODULE__{} = left, %__MODULE__{} = right) do
    left === right or
      (Enum.all?(@material_fields, &(Map.fetch!(left, &1) === Map.fetch!(right, &1))) and
         same_semantic_tokens?(left.semantic_tokens, right.semantic_tokens))
  end

  @spec same_semantic_tokens?(map(), map()) :: boolean()
  defp same_semantic_tokens?(left, right) do
    left === right or
      (map_size(left) == map_size(right) and
         Enum.all?(left, fn {buffer, layer} ->
           case right do
             %{^buffer => other} -> SemanticLayer.same_display?(layer, other)
             %{} -> false
           end
         end))
  end

  @spec from_editor_state(EditorState.t()) :: t()
  @spec from_editor_state(EditorState.t(), WorkspaceIntent.file_identities() | nil) :: t()
  @spec from_editor_state(
          EditorState.t(),
          WorkspaceIntent.file_identities() | nil,
          integer() | nil
        ) :: t()
  def from_editor_state(%EditorState{} = state, file_identities \\ nil, now_ms \\ nil) do
    {active_sidebar, sidebar_binding} = MingaEditor.Extension.Sidebar.View.frame(state)
    {footer_version, footer} = PanelOffers.transcript(state)
    focus_owner = MingaEditor.FocusOwner.derive(state)
    resolved_now_ms = resolve_now_ms(state, now_ms)
    minute_bucket = if is_integer(resolved_now_ms), do: div(resolved_now_ms, 60_000), else: 0
    tasks_slice = tasks_drawer_slice(state, focus_owner.surface == :tasks, resolved_now_ms)
    second_bucket = tasks_second_bucket(tasks_slice, resolved_now_ms)
    home = home_facts(state)

    home_provider_status =
      if state.workspace.launchpad && showing_home?(state), do: home.provider_status, else: nil

    %__MODULE__{
      port_manager: state.frontend.port_manager,
      theme: state.appearance.theme,
      capabilities: state.frontend.capabilities,
      shell_id: Runtime.id(state.shell_runtime),
      shell: Runtime.module(state.shell_runtime),
      shell_identity: Runtime.identity(state.shell_runtime),
      shell_state: Runtime.render_snapshot(state.shell_runtime),
      notifications: state.feedback.notifications,
      active_left_sidebar: active_sidebar,
      extension_surfaces:
        MingaEditor.State.ExtensionSurfaces.for_render(state.extension_surfaces),
      extension_panels: PanelOffers.cards(state),
      extension_panel_binding: PanelOffers.frame_binding(state, sidebar_binding),
      transcript_enrichments: footer,
      transcript_enrichment_version: footer_version,
      face_override_registries: state.parser.face_override_registries,
      editing_model: state.interaction.editing_model,
      keymap_server: state.interaction.keymap_server,
      backend: state.frontend.backend,
      layout: state.render.layout,
      focus_tree: state.render.focus_tree,
      focus_owner: focus_owner,
      agent_stop_key_hint: MingaEditor.Input.Scoped.agent_stop_key_hint(state, focus_owner),
      agent_stopping?: agent_stopping?(state),
      act_menu: act_menu(Runtime.state(state.shell_runtime), state.session.pending_quit),
      status_bar_data: safe_status_bar_data(state, file_identities, focus_owner),
      highlighting: state.parser.highlighting,
      semantic_tokens: state.lsp.semantic_tokens,
      semantic_token_revisions: state.lsp.semantic_token_revisions,
      terminal_viewport: state.frontend.terminal_viewport,
      text_inset: state.frontend.text_inset,
      last_input_seq: state.frontend.last_input_seq,
      force_keyframe?: false,
      line_spacing: Options.get(state.interaction.options_server, :line_spacing) || 1.0,
      cursor_animate: Options.get(state.interaction.options_server, :cursor_animate),
      gui_config_state: state.appearance.gui_config_state,
      presentation_target: MingaEditor.PresentationTarget.from_editor_state(state),
      home_tasks: home.tasks,
      home_installing_count: home.installing_count,
      home_provider_status: home_provider_status,
      home_model_label: home.model_label,
      home_thinking_label: home.thinking_label,
      home_composer_images: home.composer_images,
      home_review_count: home.review_count,
      home_pinned_paths: home.pinned_paths,
      home_edited_paths: home.edited_paths,
      home_recent_locations: home.recent_locations,
      home_file_errors: home.file_errors,
      home_open_files: home.open_files,
      home_git_status_available?: home.git_status_available?,
      conversation_title: conversation_title(state),
      conversation_working_folder: conversation_working_folder(state),
      disconnected_chat: disconnected_chat(state),
      active_remote_driver: active_remote_driver(state),
      minga_tasks: minga_tasks(state),
      task_titles: task_titles(state),
      transcript_source_scope: TranscriptSourceTarget.scope(state),
      tasks_drawer: nil,
      tasks_drawer_slice: tasks_slice,
      structured_lists: [
        diagnostics_list(state, focus_owner.surface == :diagnostics),
        quickfix_list(state, focus_owner.surface == :quickfix),
        output_list(state),
        install_output_list(state, focus_owner.surface == :install_output),
        snapshot_drawer_list(state, focus_owner.surface == :snapshot_drawer)
      ],
      snapshot_key_policy: MingaEditor.Shell.Traditional.SnapshotDrawer.key_policy(state),
      snapshot_key_mode:
        if(focus_owner.surface == :snapshot_drawer,
          do: Minga.Editing.binding_state(state),
          else: :normal
        ),
      sessions_sidebar_slice:
        if(match?(%{id: "sessions"}, active_sidebar),
          do:
            sessions_sidebar_slice(
              state,
              focus_owner.surface == :sessions_sidebar,
              minute_bucket,
              resolved_now_ms
            )
        ),
      quit_prompt: state.session.pending_quit,
      chat_enter_sends: Options.get(state.interaction.options_server, :chat_enter_sends) != false,
      ctrl_enter: ctrl_enter?(state.frontend),
      store_versions: capture_store_versions(state),
      minute_bucket: minute_bucket,
      second_bucket: second_bucket,
      active_buffer_path: active_buffer_path(state),
      picker_buffer_paths: picker_buffer_paths(state),
      dirty_paths: BufferLifecycle.dirty_paths(state.buffer_lifecycle),
      dirty_paths_rev: BufferLifecycle.dirty_paths_rev(state.buffer_lifecycle),
      mcp_grants:
        if(MingaEditor.State.Session.mcp_server(state.session) != nil,
          do: MingaEditor.MCP.Control.active_grant_ids(state),
          else: []
        )
    }
  end

  @spec active_buffer_path(EditorState.t()) :: String.t() | nil
  defp active_buffer_path(%EditorState{
         workspace: %{buffers: %{active: buf}},
         buffer_lifecycle: %{file_identities: identities}
       })
       when is_pid(buf) do
    case FileIdentities.local_paths(identities, buf) do
      [path | _] -> path
      [] -> nil
    end
  end

  defp active_buffer_path(%EditorState{}), do: nil

  @spec picker_buffer_paths(EditorState.t()) :: %{optional(pid()) => String.t()}
  defp picker_buffer_paths(%EditorState{
         shell_runtime: %{state: %{modal: {:picker, _}}},
         workspace: %{buffers: %{list: list}},
         buffer_lifecycle: %{file_identities: identities}
       }) do
    Enum.reduce(list, %{}, fn buf_pid, acc ->
      case FileIdentities.path(identities, buf_pid) do
        nil -> acc
        path -> Map.put(acc, buf_pid, path)
      end
    end)
  end

  defp picker_buffer_paths(%EditorState{}), do: %{}

  @spec resolve_now_ms(EditorState.t(), integer() | nil) :: integer() | nil
  defp resolve_now_ms(_state, now_ms) when is_integer(now_ms), do: now_ms

  defp resolve_now_ms(%EditorState{agent_connection: %{task_clock: clock}}, _now_ms)
       when is_function(clock, 1),
       do: clock.(:current)

  defp resolve_now_ms(%EditorState{}, _now_ms), do: nil

  @spec tasks_second_bucket(map() | nil, integer() | nil) :: non_neg_integer() | nil
  defp tasks_second_bucket(%{ticking?: true}, now_ms) when is_integer(now_ms),
    do: div(now_ms, 1_000)

  defp tasks_second_bucket(_slice, _now_ms), do: nil

  @spec tasks_drawer_slice(EditorState.t(), boolean(), integer() | nil) :: map() | nil
  defp tasks_drawer_slice(
         %EditorState{shell_runtime: %{state: %ShellState{} = shell}} = state,
         focused?,
         now_ms
       ) do
    drawers = ShellState.drawers(shell)

    if Drawers.showing?(drawers, :tasks) do
      tasks = MingaEditor.Agent.WorkspaceStatus.tasks_for_drawer(state)

      ticking? =
        Enum.any?(tasks.entries, fn {_pid, e} -> e.status in [:working, :waiting] end) or
          map_size(tasks.starting) > 0

      conversation_scopes =
        Map.new(state.conversations, fn {id, conv} ->
          {id, {conv.id, conv.session, conv.remote_session, conv.project_root}}
        end)

      %{
        tasks: tasks,
        drawers: drawers,
        now_ms: now_ms || 0,
        focused?: focused?,
        covered_title: ShellState.tasks_cover_title(shell),
        conversations: state.conversations,
        conversation_scopes: conversation_scopes,
        width: MingaEditor.Agent.TaskOutput.width(state.frontend),
        retryable_starts: MingaEditor.Agent.SessionFollowUp.retryable_attached_tasks(state),
        ticking?: ticking?
      }
    else
      nil
    end
  end

  defp tasks_drawer_slice(%EditorState{}, _focused?, _now_ms), do: nil

  @spec sessions_sidebar_slice(
          EditorState.t(),
          boolean(),
          non_neg_integer(),
          integer() | nil
        ) :: map() | nil
  defp sessions_sidebar_slice(
         %EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell}} = state,
         focused?,
         minute_bucket,
         now_ms
       ) do
    sidebar = ShellState.sessions_sidebar(shell)

    if sidebar.visible? do
      tasks = MingaEditor.Agent.WorkspaceStatus.tasks_for_drawer(state)
      project_root = MingaEditor.Agent.WorkspaceStatus.active_project_root(state) || ""
      retryable_starts = MingaEditor.Agent.SessionFollowUp.retryable_attached_tasks(state)

      retry_ticking? =
        Enum.any?(tasks.entries, fn {_pid, e} -> MingaEditor.Agent.Tasks.Entry.retrying?(e) end)

      retry_second_bucket =
        if retry_ticking? and is_integer(now_ms), do: div(now_ms, 1_000), else: nil

      tasks_sig =
        {map_size(tasks.entries), map_size(tasks.starting),
         Enum.map(tasks.entries, fn {pid, e} ->
           {pid, e.seq, e.task_id, e.title, e.status, e.changed_at, e.last_message_at, e.turns,
            e.model, e.host, e.failure, e.worked?, e.parent, e.waiting, e.save_waits,
            e.question != nil, e.stop_target != nil, e.activity && e.activity.active_action,
            e.approval && e.approval.offer}
         end),
         Enum.map(tasks.starting, fn {k, s} ->
           {k, s.seq, s.id, s.title, s.failure, s.started_at}
         end)}

      conversations_sig =
        Enum.map(state.conversations, fn {id, conv} ->
          gen = edit_timeline_generation(conv)
          {id, conv.project_root, conv.launch_folder, gen, conversation_lifecycle_sig(conv)}
        end)

      %{
        visible?: true,
        focused?: focused?,
        sidebar: sidebar,
        project_root: project_root,
        last_conversation: state.last_conversation,
        tasks: tasks,
        conversations: state.conversations,
        retryable_starts: retryable_starts,
        tasks_sig: tasks_sig,
        conversations_sig: conversations_sig,
        minute_bucket: sidebar.offer_minute_bucket || minute_bucket,
        second_bucket: retry_second_bucket,
        catalog_version: sidebar.catalog_version
      }
    else
      nil
    end
  end

  defp sessions_sidebar_slice(%EditorState{}, _focused?, _minute_bucket, _now_ms), do: nil

  @spec conversation_lifecycle_sig(term()) :: term()
  defp conversation_lifecycle_sig(%{ui: %{chat_lifecycle: {:failed, %{message: msg, remedy: r}}}}) do
    {:failed, msg, r != nil}
  end

  defp conversation_lifecycle_sig(%{ui: %{chat_lifecycle: lifecycle}}), do: lifecycle
  defp conversation_lifecycle_sig(_conv), do: nil

  @spec edit_timeline_generation(term()) :: non_neg_integer()
  defp edit_timeline_generation(%{ui: %{edit_timeline: %{generation: g}}}), do: g
  defp edit_timeline_generation(_conv), do: 0

  @spec capture_store_versions(EditorState.t()) :: store_versions()
  defp capture_store_versions(%EditorState{render: render} = state) do
    reader = render.read_auxiliary_version

    %{
      diagnostics: Diagnostics.version(render.diagnostics_store),
      extension_badges: store_version(reader, :extension_badges, &ExtensionBadge.version/0),
      extension_installs:
        store_version(reader, :extension_installs, &BackgroundInstall.version/0),
      git_tracker: store_version(reader, :git_tracker, &GitTracker.version/0),
      model_catalog: store_version(reader, :model_catalog, &ModelCatalog.version/0),
      session_catalog: store_version(reader, :session_catalog, &SessionCatalog.version/0),
      tool_manager: store_version(reader, :tool_manager, &ToolManager.version/0),
      review_index: review_index_versions(state)
    }
  end

  @spec store_version(auxiliary_version_reader() | nil, atom(), (-> store_version())) ::
          store_version()
  defp store_version(nil, _key, read), do: read.()
  defp store_version(reader, key, _default), do: reader.(key)

  @spec review_index_versions(EditorState.t()) :: %{String.t() => store_version()}
  defp review_index_versions(%EditorState{} = state) do
    if ReviewIndex.any_running?() do
      project_root = MingaEditor.Session.State.project_root(state.workspace)

      case state.workspace.launchpad do
        %Launchpad{root: root, canonical_root: canonical_root} ->
          %{}
          |> put_review_index_version(project_root)
          |> put_review_index_version(root)
          |> put_review_index_version(canonical_root)

        _other ->
          put_review_index_version(%{}, project_root)
      end
    else
      %{}
    end
  end

  @spec put_review_index_version(%{String.t() => store_version()}, String.t() | nil) ::
          %{String.t() => store_version()}
  defp put_review_index_version(acc, root) when is_binary(root) do
    expanded = Path.expand(root)

    if Map.has_key?(acc, expanded) do
      acc
    else
      case ReviewIndex.version(expanded) do
        nil -> acc
        version -> Map.put(acc, expanded, version)
      end
    end
  end

  defp put_review_index_version(acc, _root), do: acc

  # The macOS app always tells ⌃↩ from ↩; a terminal does only with the Kitty keyboard protocol.
  @spec ctrl_enter?(MingaEditor.State.Frontend.t()) :: boolean()
  defp ctrl_enter?(frontend) do
    MingaEditor.Frontend.gui?(frontend.capabilities) or
      kitty_keyboard?(MingaEditor.State.Frontend.terminal_report(frontend))
  end

  @spec kitty_keyboard?(MingaEditor.Frontend.TerminalReport.t() | nil) :: boolean()
  defp kitty_keyboard?(%MingaEditor.Frontend.TerminalReport{} = report),
    do: MingaEditor.Frontend.TerminalReport.status(report, :kitty_keyboard) == :detected

  defp kitty_keyboard?(nil), do: false

  defp disconnected_chat(state) do
    case Map.get(state.conversations, state.last_conversation) do
      %Conversation{remote_session: %{connection_status: :disconnected} = remote} -> remote
      _ -> nil
    end
  end

  @spec active_remote_driver(EditorState.t()) ::
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
  defp active_remote_driver(%EditorState{} = state) do
    case active_agent_session_pid(state) do
      pid when is_pid(pid) and node(pid) != node() ->
        MingaEditor.Remote.SessionClient.driver(state, pid)

      _local_or_none ->
        nil
    end
  end

  @spec active_agent_session_pid(EditorState.t()) :: pid() | nil
  defp active_agent_session_pid(%EditorState{workspace: %{agent_ui: agent_ui}} = state) do
    case agent_ui do
      %{draft_save: %MingaEditor.Agent.DraftSave{target: {pid, _id}}} when is_pid(pid) ->
        pid

      %{connection: %{target: %{session: pid}}} when is_pid(pid) ->
        pid

      _other ->
        MingaEditor.State.Conversations.session(state)
    end
  end

  @spec conversation_title(EditorState.t()) :: String.t() | nil
  defp conversation_title(%EditorState{last_conversation: id, agent_connection: connection})
       when is_binary(id),
       do: MingaEditor.Agent.Tasks.title_for(connection.tasks, id)

  defp conversation_title(%EditorState{}), do: nil

  @spec conversation_working_folder(EditorState.t()) ::
          Minga.RenderModel.UI.AgentChat.working_folder() | nil
  defp conversation_working_folder(%EditorState{workspace: %{windows: windows}} = state) do
    displayed_id = displayed_agent_chat_id(windows)

    case displayed_id && MingaEditor.State.Conversations.fetch(state, displayed_id) do
      {:ok, %Conversation{} = conv} -> build_working_folder_badge(conv)
      _none -> nil
    end
  end

  @spec displayed_agent_chat_id(MingaEditor.State.Windows.t()) :: String.t() | nil
  defp displayed_agent_chat_id(windows) do
    case Map.get(windows.map, windows.active) do
      %{content: {:agent_chat, id}} when is_binary(id) ->
        id

      _other ->
        windows.map
        |> Enum.sort_by(fn {win_id, _window} -> win_id end)
        |> Enum.find_value(&agent_chat_window_id/1)
    end
  end

  @spec agent_chat_window_id({term(), map()}) :: String.t() | nil
  defp agent_chat_window_id({_win_id, %{content: {:agent_chat, id}}}) when is_binary(id), do: id
  defp agent_chat_window_id(_other), do: nil

  @spec build_working_folder_badge(Conversation.t()) ::
          Minga.RenderModel.UI.AgentChat.working_folder() | nil
  defp build_working_folder_badge(%Conversation{} = conv) do
    alias MingaAgent.WorkingFolder

    folder = resolved_conversation_folder(conv)
    {remote_host, remote_status} = remote_badge_attribution(conv.remote_session)
    remote? = remote_host != ""

    can_move? =
      not remote? and is_nil(conv.read_only_peek) and not WorkingFolder.read_only?(folder)

    format_working_folder_badge(folder, can_move?, remote_host, remote_status)
  end

  # Remote chats never fall back to the local window's project_root or launch_folder.
  @spec resolved_conversation_folder(Conversation.t()) :: MingaAgent.WorkingFolder.t() | nil
  defp resolved_conversation_folder(%Conversation{
         remote_session: %MingaEditor.State.Conversation.RemoteSession{},
         working_folder: folder
       }),
       do: folder

  # Respect an explicit working_folder (including {:unavailable, _reason}) instead of overriding it with project_root.
  defp resolved_conversation_folder(%Conversation{working_folder: folder})
       when folder != nil,
       do: folder

  defp resolved_conversation_folder(%Conversation{launch_folder: {{kind, _} = folder, _}})
       when kind in [:project, :folder, :scratch],
       do: folder

  defp resolved_conversation_folder(%Conversation{project_root: root})
       when is_binary(root) and root != "",
       do: {:project, root}

  defp resolved_conversation_folder(%Conversation{}), do: nil

  @spec remote_badge_attribution(MingaEditor.State.Conversation.RemoteSession.t() | nil) ::
          {String.t(), Minga.RenderModel.UI.AgentChat.remote_connection_status()}
  defp remote_badge_attribution(nil), do: {"", :local}

  defp remote_badge_attribution(%{
         server_name: server_name,
         connection_status: connection_status,
         activation: activation
       }) do
    status =
      case activation do
        phase when phase in [:checking, :connecting] -> :reconnecting
        {:attaching, _destination} -> :reconnecting
        _other -> connection_status
      end

    {server_name, status}
  end

  @spec format_working_folder_badge(
          MingaAgent.WorkingFolder.t() | nil,
          boolean(),
          String.t(),
          Minga.RenderModel.UI.AgentChat.remote_connection_status()
        ) :: Minga.RenderModel.UI.AgentChat.working_folder() | nil
  defp format_working_folder_badge({:scratch, dir}, can_move?, remote_host, remote_status) do
    %{
      kind: :scratch,
      label: "Scratch",
      path: dir,
      detail:
        "File and shell tools run in this chat's isolated scratch folder. Move it to a project anytime with SPC m p.",
      can_move?: can_move?,
      remote_host: remote_host,
      remote_status: remote_status
    }
  end

  defp format_working_folder_badge({:project, root}, can_move?, remote_host, remote_status) do
    %{
      kind: :project,
      label: "Project · #{Path.basename(root)}",
      path: root,
      detail: "",
      can_move?: can_move?,
      remote_host: remote_host,
      remote_status: remote_status
    }
  end

  defp format_working_folder_badge({:folder, root}, can_move?, remote_host, remote_status) do
    %{
      kind: :folder,
      label: "Folder · #{Path.basename(root)}",
      path: root,
      detail: "",
      can_move?: can_move?,
      remote_host: remote_host,
      remote_status: remote_status
    }
  end

  defp format_working_folder_badge(
         {:unavailable, _reason} = unavailable,
         can_move?,
         remote_host,
         remote_status
       ) do
    label =
      if MingaAgent.WorkingFolder.read_only?(unavailable), do: "Read-only", else: "No folder"

    %{
      kind: :unavailable,
      label: label,
      path: "",
      detail: MingaAgent.WorkingFolder.refusal(unavailable),
      can_move?: can_move?,
      remote_host: remote_host,
      remote_status: remote_status
    }
  end

  defp format_working_folder_badge(nil, _can_move?, "", _remote_status), do: nil

  defp format_working_folder_badge(nil, can_move?, remote_host, remote_status) do
    %{
      kind: :unavailable,
      label: "No folder",
      path: "",
      detail: "",
      can_move?: can_move?,
      remote_host: remote_host,
      remote_status: remote_status
    }
  end

  @spec minga_tasks(EditorState.t()) :: %{String.t() => String.t()}
  defp minga_tasks(state) do
    alias MingaEditor.Agent.Tasks.Entry

    for {_pid, %Entry{task_id: id} = entry} <- state.agent_connection.tasks.entries,
        is_binary(id),
        Entry.state(entry) in [:working, :waiting, :needs_you],
        into: %{},
        do: {id, Entry.title(entry)}
  end

  @spec task_titles(EditorState.t()) :: %{String.t() => String.t()}
  defp task_titles(state) do
    alias MingaEditor.Agent.Tasks.Entry

    for {_pid, %Entry{task_id: id} = entry} <- state.agent_connection.tasks.entries,
        is_binary(id),
        into: %{},
        do: {id, Entry.title(entry)}
  end

  @spec act_menu(term(), term()) :: Minga.RenderModel.UI.ActMenu.t() | :hidden
  defp act_menu(_shell, pending_quit) when pending_quit != nil, do: :hidden

  defp act_menu(%ShellState{act_menu: menu, modal: modal}, nil) when menu != nil do
    case MingaEditor.State.ModalOverlay.tag(modal) do
      :conflict -> :hidden
      _parent -> ActMenu.model(menu)
    end
  end

  defp act_menu(_shell, _pending_quit), do: :hidden

  # The tasks the project home lists, from the shared task model; none while the home is not shown.
  @spec home_tasks(EditorState.t()) :: [MingaEditor.State.Launchpad.task()]
  defp home_tasks(
         %EditorState{workspace: %{launchpad: %MingaEditor.State.Launchpad{} = home}} = state
       ) do
    MingaEditor.State.Launchpad.tasks(state.agent_connection.tasks, state.conversations, home)
  end

  defp home_tasks(%EditorState{}), do: []

  @spec home_installing_count(EditorState.t()) :: non_neg_integer()
  defp home_installing_count(%EditorState{feedback: feedback}) do
    feedback |> MingaEditor.State.Feedback.installing_extensions() |> length()
  end

  @spec home_summary(EditorState.t()) ::
          {:none | :connected | :installing, String.t(), String.t()}
  defp home_summary(
         %EditorState{workspace: %{launchpad: %MingaEditor.State.Launchpad{} = home}} = state
       ) do
    MingaEditor.State.Launchpad.home_summary(state, home)
  end

  @spec home_review_count(EditorState.t()) :: non_neg_integer()
  defp home_review_count(%EditorState{workspace: workspace}),
    do: MingaEditor.Shell.Traditional.TaskReviewWorkflow.pending_file_count(workspace)

  @spec home_pinned_paths(EditorState.t()) :: MapSet.t(String.t())
  defp home_pinned_paths(
         %EditorState{workspace: %{launchpad: %Launchpad{place: place, root: root} = home}} =
           state
       )
       when place != :outside do
    project_root = MingaEditor.Session.State.project_root(state.workspace) || root

    pins =
      case state.pins do
        %Pins{root: ^project_root} = p -> p
        %Pins{root: c_root} = p when is_binary(c_root) and c_root == home.canonical_root -> p
        _other -> EditorState.pins(state)
      end

    pins
    |> Pins.paths()
    |> Enum.flat_map(&[&1, Path.expand(&1)])
    |> MapSet.new()
  end

  defp home_pinned_paths(%EditorState{}), do: MapSet.new()

  @spec home_edited_paths(EditorState.t()) :: MapSet.t(String.t())
  defp home_edited_paths(
         %EditorState{workspace: %{launchpad: %Launchpad{place: place, root: root} = home}} =
           state
       )
       when place != :outside and is_binary(root) do
    roots =
      [root, home.canonical_root]
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    if Enum.any?(roots, &ReviewIndex.running?/1) do
      roots
      |> Enum.flat_map(&ReviewIndex.files/1)
      |> MapSet.new()
    else
      timeline_edited_paths(state, roots)
    end
  end

  defp home_edited_paths(%EditorState{}), do: MapSet.new()

  @spec timeline_edited_paths(EditorState.t(), [String.t()]) :: MapSet.t(String.t())
  defp timeline_edited_paths(state, roots) do
    active_timelines = active_timeline_entries(state, roots)

    conversation_timelines =
      for {_id, %Conversation{remote_session: nil, session: session} = conv} <-
            state.conversations,
          not is_pid(session) or node(session) == node() do
        timeline_roots = conversation_timeline_roots(conv, roots)
        {conv.ui.edit_timeline, timeline_roots}
      end

    for {timeline, timeline_roots} <- active_timelines ++ conversation_timelines,
        path <- Map.keys(timeline.entries) ++ Map.keys(timeline.recovered_files),
        expanded <- expand_under_roots(path, timeline_roots),
        into: MapSet.new(),
        do: expanded
  end

  @spec active_timeline_entries(EditorState.t(), [String.t()]) ::
          [{MingaEditor.Agent.EditTimeline.t(), [String.t()]}]
  defp active_timeline_entries(%EditorState{last_conversation: id} = state, roots)
       when is_binary(id) do
    case Map.fetch(state.conversations, id) do
      {:ok, %Conversation{} = conv} ->
        if local_conversation?(conv),
          do: [{state.workspace.agent_ui.edit_timeline, conversation_timeline_roots(conv, roots)}],
          else: []

      :error ->
        [{state.workspace.agent_ui.edit_timeline, roots}]
    end
  end

  defp active_timeline_entries(%EditorState{} = state, roots) do
    case MingaEditor.State.Conversations.session(state) do
      pid when is_pid(pid) and node(pid) != node() -> []
      _local_or_none -> [{state.workspace.agent_ui.edit_timeline, roots}]
    end
  end

  @spec local_conversation?(Conversation.t()) :: boolean()
  defp local_conversation?(%Conversation{remote_session: nil, session: session}) do
    not is_pid(session) or node(session) == node()
  end

  defp local_conversation?(%Conversation{}), do: false

  @spec conversation_timeline_roots(Conversation.t(), [String.t()]) :: [String.t()]
  defp conversation_timeline_roots(%Conversation{project_root: root}, _fallback)
       when is_binary(root),
       do: [root]

  defp conversation_timeline_roots(%Conversation{}, fallback), do: fallback

  @spec expand_under_roots(String.t(), [String.t()]) :: [String.t()]
  defp expand_under_roots(path, [root, canonical_root | _]) do
    path
    |> Launchpad.expanded_candidate_paths(root, canonical_root)
    |> Enum.filter(&(Path.type(&1) == :absolute))
  end

  defp expand_under_roots(path, [root]) do
    path
    |> Launchpad.expanded_candidate_paths(root, nil)
    |> Enum.filter(&(Path.type(&1) == :absolute))
  end

  defp expand_under_roots(path, []), do: [Path.expand(path)]

  @spec home_recent_locations(EditorState.t()) :: %{String.t() => non_neg_integer()}
  defp home_recent_locations(
         %EditorState{workspace: %{launchpad: %Launchpad{place: place}}} = state
       )
       when place != :outside do
    identities = state.buffer_lifecycle.file_identities

    tab_cursors =
      case Runtime.state(state.shell_runtime) do
        %ShellState{tab_bar: %TabBar{tabs: tabs}} ->
          for %{context: %{windows: %{map: map}}} when is_map(map) <- tabs,
              {_id, %{content: {:buffer, pid}, cursor: {line, _col}}} <- map,
              path <- FileIdentities.local_paths(identities, pid),
              into: %{},
              do: {Path.expand(path), line}

        _other ->
          %{}
      end

    Map.merge(tab_cursors, state.buffer_lifecycle.recent_cursors)
  end

  defp home_recent_locations(%EditorState{}), do: %{}

  @spec home_file_errors(EditorState.t()) :: %{String.t() => non_neg_integer()}
  defp home_file_errors(%EditorState{
         workspace: %{
           launchpad: %Launchpad{place: place, recents: recents} = home
         },
         buffer_lifecycle: %{file_identities: identities}
       })
       when place != :outside and recents != [] do
    if is_pid(Process.whereis(Diagnostics)) do
      collect_recent_errors(home, FileIdentities.alias_map(identities))
    else
      %{}
    end
  end

  defp home_file_errors(%EditorState{}), do: %{}

  @spec collect_recent_errors(
          Launchpad.t(),
          %{optional(String.t()) => [String.t()]}
        ) :: %{String.t() => non_neg_integer()}
  defp collect_recent_errors(%Launchpad{recents: recents} = home, aliases) do
    for path <- Enum.take(recents, EmptyState.max_primary_rows()),
        abs_path <- Launchpad.recent_candidate_paths(home, path),
        Path.type(abs_path) == :absolute,
        errors = diagnostic_error_count_with_aliases(abs_path, aliases),
        errors > 0,
        into: %{} do
      {abs_path, errors}
    end
  end

  @spec diagnostic_error_count_with_aliases(
          String.t(),
          %{optional(String.t()) => [String.t()]}
        ) :: non_neg_integer()
  defp diagnostic_error_count_with_aliases(abs_path, aliases) do
    [abs_path | Map.get(aliases, abs_path, [])]
    |> Enum.reduce(0, fn path, acc -> max(acc, safe_diagnostic_error_count(path)) end)
  end

  @spec safe_diagnostic_error_count(String.t()) :: non_neg_integer()
  defp safe_diagnostic_error_count(abs_path) do
    case Diagnostics.count_tuple(SyncServer.path_to_uri(abs_path)) do
      {errors, _w, _i, _h} when is_integer(errors) and errors > 0 -> errors
      _other -> 0
    end
  rescue
    ArgumentError -> 0
  catch
    :exit, _ -> 0
  end

  @spec home_open_files(EditorState.t()) :: %{String.t() => non_neg_integer()}
  defp home_open_files(
         %EditorState{
           workspace: %{launchpad: %Launchpad{place: :outside, projects: [_ | _] = projects}}
         } = state
       ) do
    home = state.workspace.launchpad
    open_paths = open_file_paths(state.buffer_lifecycle.file_identities)

    if open_paths == [] do
      %{}
    else
      projects
      |> Enum.take(EmptyState.max_primary_rows())
      |> Map.new(&{&1, count_open_files_for_project(&1, home.canonical_projects, open_paths)})
    end
  end

  defp home_open_files(%EditorState{}), do: %{}

  @spec count_open_files_for_project(
          String.t(),
          %{String.t() => String.t()},
          [{String.t(), String.t()}]
        ) :: non_neg_integer()
  defp count_open_files_for_project(proj_root, canonical_projects, open_paths) do
    canonical_root = Map.get(canonical_projects, proj_root)

    Enum.count(open_paths, fn {path, key} ->
      under_root?(path, proj_root) or
        (is_binary(canonical_root) and under_root?(key, canonical_root))
    end)
  end

  @spec open_file_paths(FileIdentities.t()) :: [{String.t(), String.t()}]
  defp open_file_paths(%FileIdentities{by_pid: by_pid}) when map_size(by_pid) == 0, do: []

  defp open_file_paths(%FileIdentities{by_pid: by_pid}) do
    by_pid
    |> Enum.flat_map(fn
      {_pid, {:local, %{path: path, key: key}}} -> [{Path.expand(path), Path.expand(key)}]
      _other -> []
    end)
    |> Enum.uniq()
  end

  @spec under_root?(String.t(), String.t()) :: boolean()
  defp under_root?(path, root) do
    expanded_root = Path.expand(root)
    prefix = if expanded_root == "/", do: "/", else: expanded_root <> "/"
    path == expanded_root or String.starts_with?(path, prefix)
  end

  @spec diagnostics_list(EditorState.t(), boolean()) :: Minga.RenderModel.UI.StructuredList.t()
  defp diagnostics_list(
         %EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell}},
         focused?
       ) do
    drawer = ShellState.diagnostics_drawer(shell)
    StructuredListBuilder.build_diagnostics(drawer, focused?)
  end

  defp diagnostics_list(%EditorState{}, _focused?),
    do: Minga.RenderModel.UI.StructuredList.hidden(:diagnostics)

  @spec quickfix_list(EditorState.t(), boolean()) :: Minga.RenderModel.UI.StructuredList.t()
  defp quickfix_list(
         %EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell}} = state,
         focused?
       ) do
    StructuredListBuilder.build_quickfix(
      ShellState.quickfix_drawer(shell),
      state.interaction.quickfix,
      focused?
    )
  end

  defp quickfix_list(%EditorState{}, _focused?),
    do: Minga.RenderModel.UI.StructuredList.hidden(:quickfix)

  @spec output_list(EditorState.t()) :: Minga.RenderModel.UI.StructuredList.t()
  defp output_list(%EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell}} = state) do
    shell
    |> ShellState.output_drawer(state.render.message_store)
    |> StructuredListBuilder.build_output()
  end

  defp output_list(%EditorState{}), do: Minga.RenderModel.UI.StructuredList.hidden(:output)

  @spec install_output_list(EditorState.t(), boolean()) :: Minga.RenderModel.UI.StructuredList.t()
  defp install_output_list(
         %EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell}} = state,
         focused?
       ) do
    case ShellState.install_output_drawer(shell) do
      nil ->
        Minga.RenderModel.UI.StructuredList.hidden(:install_output)

      drawer ->
        job = MingaEditor.State.Feedback.extension_install(state.feedback, drawer.name)
        InstallOutputDrawerBuilder.build(drawer, job, focused?)
    end
  end

  defp install_output_list(%EditorState{}, _focused?),
    do: Minga.RenderModel.UI.StructuredList.hidden(:install_output)

  @spec snapshot_drawer_list(EditorState.t(), boolean()) ::
          Minga.RenderModel.UI.StructuredList.t()
  defp snapshot_drawer_list(
         %EditorState{shell_runtime: %{state: %ShellState{} = shell}},
         focused?
       ) do
    case ShellState.snapshot_drawer(shell) do
      %MingaEditor.Shell.Traditional.SnapshotDrawer{} = binding ->
        MingaEditor.Shell.Traditional.SnapshotDrawer.present(binding, focused?)

      nil ->
        Minga.RenderModel.UI.StructuredList.hidden(:snapshot_drawer)
    end
  end

  defp snapshot_drawer_list(%EditorState{}, _focused?),
    do: Minga.RenderModel.UI.StructuredList.hidden(:snapshot_drawer)

  @doc "Replaces only the bulk highlight payload while preserving frame metadata."
  @spec with_highlight_payload(t(), %{pid() => MingaEditor.UI.Highlight.t()}, map()) :: t()
  def with_highlight_payload(%__MODULE__{} = frame, highlights, semantic_tokens) do
    %{
      frame
      | highlighting:
          MingaEditor.State.Highlighting.restore_render_payload(frame.highlighting, highlights),
        semantic_tokens: semantic_tokens
    }
  end

  @spec force_keyframe(t()) :: t()
  def force_keyframe(%__MODULE__{} = frame), do: %{frame | force_keyframe?: true}

  @doc "Normalizes transport-only recovery flags when comparing semantic frame identity."
  @spec semantic_identity(t()) :: t()
  def semantic_identity(%__MODULE__{} = frame), do: %{frame | force_keyframe?: false}

  @doc "Copies input-echo bookkeeping from a materially identical intent."
  @spec refresh_bookkeeping(t(), t()) :: t()
  def refresh_bookkeeping(%__MODULE__{} = target, %__MODULE__{} = incoming),
    do: %{target | last_input_seq: incoming.last_input_seq}

  @doc "Projects an editor intent onto an independently owned frontend connection."
  @spec for_frontend(t(), GenServer.server(), keyword()) :: t()
  def for_frontend(%__MODULE__{} = frame, manager, opts) do
    %{
      frame
      | port_manager: manager,
        backend: :gui,
        layout: nil,
        focus_tree: nil,
        capabilities: Keyword.get(opts, :capabilities, frame.capabilities),
        theme: Keyword.get(opts, :theme, frame.theme),
        line_spacing: Keyword.get(opts, :line_spacing, frame.line_spacing)
    }
  end

  @spec safe_status_bar_data(
          EditorState.t(),
          WorkspaceIntent.file_identities() | nil,
          Minga.RenderModel.UI.FocusOwner.t()
        ) :: StatusBarData.t() | nil
  defp safe_status_bar_data(%EditorState{} = state, file_identities, focus_owner) do
    StatusBarData.from_state(state, file_identities, focus_owner)
  catch
    :exit, _ -> nil
  end
end
