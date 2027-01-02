defmodule Minga.Test.Storyboard.Session do
  @moduledoc """
  Drives one headless editor through the BEAM for the storyboard factory.

  A session wraps `Minga.Test.EditorCase.start_editor/2` with a project in a private temporary directory, so every scenario starts from the same cold start: `minga .` in a project with no saved session, which lands on the project home with the project's search module as recent file 1. The project is a copy of the frozen fixture in `test/fixtures/storyboard/project/` (see `fixture_project/0`): a small Elixir and Go application with docs, tests and the long lines, nested blocks and UTF-8 text of a real working day. `press/2` takes the key notation from `docs/design/scenarios.toml` (see `Minga.Test.Storyboard.Keys`), `click/2` sends a semantic click, and `model/1` returns the committed semantic frame as a `Minga.Test.Storyboard.Model`.

  Call `start/1` from an ExUnit test process: the editor is started with `start_supervised`, so it stops with the test. Rendering is disabled by default because the model is built from editor state with the same builder the render pipeline uses; pass `rendering: :enabled` when a caller also needs rendered frames (#4036).
  """

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.Syntax
  alias Minga.Events.LogMessageEvent
  alias Minga.Test.Call
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias Minga.Test.EditorCase
  alias Minga.Test.FakeTaskSession
  alias Minga.Test.HandledObserver
  alias Minga.Test.Storyboard.Keys
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.RemoteScene
  alias Minga.Test.StubServer
  alias Minga.Test.TempDir
  alias MingaEditor.Agent.{Activity, UIState}
  alias MingaEditor.Agent.QueueWorkflow
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry, as: TaskEntry
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.ToolApproval.{Public, Target}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Effects.ActMenuReviewDiff
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.MinibufferData
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.State.Windows
  alias MingaEditor.RenderModel.UI.Builder, as: UIBuilder
  alias MingaEditor.Shell.Traditional.HostsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.UI.Picker.MatchEffect

  @mod_ctrl MingaEditor.Input.mod_ctrl()

  @fixture_project Path.expand("../../fixtures/storyboard/project", __DIR__)

  # The file every scenario starts in, and where you last left it: inside a nested map in `parse_grep_line/1`,
  # so the editor opens on a scrolled viewport with three-digit gutter numbers, folds and deep breadcrumbs.
  @default_file "lib/ledger/search/project_search.ex"
  @default_cursor {293, 21}

  # The project home's recent files after the start file, most recent first.
  @recent_files [
    "lib/ledger/workspace/root.ex",
    "test/ledger/search/project_search_test.exs",
    "README.md"
  ]

  @type t :: %__MODULE__{
          ctx: EditorCase.editor_ctx(),
          child_id: reference(),
          children: [term()],
          root: Path.t(),
          file: Path.t(),
          peek_parent: {GenServer.server(), MingaEditor.Agent.Tasks.Subagent.identity()} | nil,
          home_window: pos_integer(),
          parser: GenServer.server() | nil,
          staged: pid() | nil,
          remote_scene: RemoteScene.t(),
          path: [String.t()]
        }

  @enforce_keys [:ctx, :root, :file, :home_window, :child_id]
  defstruct [
    :ctx,
    :root,
    :file,
    :home_window,
    :child_id,
    :parser,
    :peek_parent,
    :staged,
    :remote_scene,
    children: [],
    path: []
  ]

  @typedoc "A semantic click: a mouse press at a cell, or a GUI action the frontend would send."
  @type click ::
          {:mouse, non_neg_integer(), non_neg_integer()}
          | {:gui_action, term()}
          | {:panel_action, String.t(), String.t()}
          | {:extension_sidebar_action, String.t(), String.t() | nil}
          | {:subagent_started, String.t()}
          | {:tasks_row, String.t(), String.t()}
          | {:sessions_row, String.t()}
          | {:sessions_row, String.t(), String.t()}
          | {:picker_query, String.t()}
          | {:picker_item, String.t()}
          | {:queue_row, String.t()}
          | {:queue_hint, Minga.RenderModel.UI.Queue.action()}
          | :talk_review

  @doc """
  Starts a headless editor at the factory's cold start.

  Options: `:file_name` (the start file, relative to the project root, default `#{@default_file}`), `:content` (replaces that file's text), `:cursor` (a 0-indexed `{line, byte_col}`: where the start file opens, as if you left it there), `:width` and `:height` (default 120 by 36), and `:rendering` (`:disabled` by default).

  Projects copy the fixture project (`fixture_project/0`) by default. Set `:fixture_files` to a list of relative fixture paths to copy, or to `[]` for tests that supply their own `:content`. Without `:file_name` and `:content`, the start file opens mid-file at `default_cursor/0`; otherwise it opens at `:cursor`, or on the first line when none is given.

  `:initial_file` starts with the fixture file already open, as when launching with a file argument. `:log_messages` delivers typed events on the editor's private registry before the first input.

  `:place` says where `minga` was started: `:project` (default, the project home), `:folder` (a directory without project markers) or `:outside` (no project; the home lists the project as a recent project). `:no_projects` with `place: :outside` is a profile that has never opened a project: the home lists no recent projects and the editor's private project service knows none. `:restored` (default false) gives the project a saved session that shows the file in a vertical split, so the start is `minga .` picking up where you left off.

  Sessions default to the suite's real tree-sitter parser, and `settle/1` waits for syntax and any rendered frame before proceeding. Set `:parser_manager` to another running pool or worker, or to `nil` for tests that do not exercise syntax. Tests without a parser still wait for their rendered frames.

  `:minga` seeds a named background conversation and reports its status through normal editor events before the first key. Use `{:thinking, :in_file}` to make the fixture file the task's last edited file.

  `:conversation` starts a real Agent session before the first key. It takes `messages:`, `notices:`, `prompt:`, `turn:` (`:idle`, `:working`, `:stopped`, `:completed` or `{:provider_failure, reason}`), and `queue:` (follow-up messages queued while Minga works). Its held fixture provider finishes only when explicitly released. The provider failure starts a real Native turn and returns the given error before any output. By default the fixture returns to the file before the first key, so `SPC a v` opens the seeded conversation. Set `open?: true` when the scenario begins inside that conversation.

  A conversation's `draft:` may be a list of typed text and pasted image files (`t:draft_piece/0`); each paste settles into a marker or a refusal before the next piece. `images?:` gives the session and the composer a resolved model with (`true`) or without (`false`) image input. `turn_after_reach: :working` is for a reach that sends a message, which starts a turn the fixture did not seed.

  Supply `questions: [question_arguments, ...]` within `:conversation` to have a real Native turn invoke `ask_user` through offline inference. Use `open?: true` so the card remains in the conversation.

  Supply `thinking_change: level` within `:conversation` to start a real Native turn whose request never answers, then change the thinking level while it runs, so the change waits for the next model request.

  `:agent_provider_module` chooses a fixture provider without opening a conversation first, for flows that start their own task.

  `:new_task?` sets up an offline Native session with a resolved model and a held first response, so tasks with captured context can admit their durable draft and remain working.

  `:review_edits` opens the fixture file and applies attributed edits before the keys or clicks that lead to a review scenario.
  `:save_review_edits?` saves those edits before input for scenarios that need the saved-file review path. Within `:conversation`, it saves the conversation's `review_edits` the same way.

  `:review_neighbor` (`{relative_path, edits}`) tracks a second project file with its own attributed edits for a multi-file review journey.
  `:review_created` (`{relative_path, text, edit_source}`) writes a newly created project file through conditional mutation.
  `:review_keep` (`[{relative_path, task_id, source_line}]`) keeps already-attributed exact Review offers before opening the pane.

  `:review_task` binds the fixture's task identity and title. Its `:open?` option opens the review with the real leader keys and waits for the generated buffer before another key acts on it.

  `:diagnostics` publishes diagnostic records as `{relative_path, [diagnostic]}` pairs, for the start file and any other project file. `{:connected_empty, server_name}` attaches an isolated checker to the current file and publishes an explicit empty report. `:hover_source` supplies an isolated language-server hover response for the same file. The scenario still drives the editor's real input and render paths.
  `:lsp_replies` supplies method-keyed language-server replies for the open start file. The isolated client receives the real request (including the synchronized document context for code actions) before returning its reply.

  `:extensions` declares the scenario config's extensions, in config order, as `{name, source}` pairs (`{:module, module}`, `:hex` or `{:git, url}`), in a private registry the editor lists them from. `:extension_installs` (`pending: names, script: reports`) starts a real `Minga.Extension.BackgroundInstall` for the pending ones, whose runner sends the scripted reports (`{:stage, names, stage}`, `{:output, names, text}`, `{:done, name, result}`) and then holds, so the scene keeps its stages.

  `:fixture_extension` starts the named module from those declarations with the session's publication owner and a private code lease.

  `:recovery_problem` supplies a config failure, a failed config reload or a language server exit to the private editor before input. The focused live checks exercise the external loader and server separately.

  `:lsp_phase` reports the configured checker for the start file as `:starting` or `:ready` on the private event bus, without launching an external server. Stop LSP still runs through the editor's command path.

  `:modeline_context` opens a companion file, tracks the start file against its real saved content with an isolated Git backend, and sends a checklist event to the attached fixture conversation.

  `:file_picker_inventory` supplies a list of project-relative file paths before the first input. The scenario still opens, fetches and filters through the live editor.

  `:terminal_report` supplies terminal capability entries through the editor's frontend input route.

  `:options` applies scenario-specific config to a private options server before the editor starts.

  `:keymap_server` supplies a private keymap for a test that changes bindings.

  `:input_command` supplies `{name, binding, callback}` in a private command registry and keymap. The scenario invokes the callback through the live editor's config-command path.

  `:external_conflict` opens and edits the private fixture file, writes the supplied replacement and delivers its watcher notification.

  `:open` (default false) opens the start file with `1` and waits for its syntax before the first key, for key paths that need the parser's folds or text objects on their first key.

  The storyboard renderer (#4036) adds four more: `:root` (a fixed project directory, so the path the chrome shows is the same on every machine; the caller keeps it unique among concurrent sessions in one run, and the directory is written atomically and never deleted, so concurrent runs on one machine can share it), `:theme` (a built-in theme name such as `:astrodark`, set on a private options server before the editor starts), `:capabilities` (the `MingaEditor.Frontend.Capabilities` the frontend would report), and `:record_packets` (keep every packet for `packets/1`).

  A session that creates a reviewed file always gets a private project, even when the renderer supplies a fixed root.

  `:paste_draft?` is for text-grid checks only: paste the fixture composer's draft instead of sending one key per character.

  `:project_inventory` scans the fixture project with the real file finder, as the app does, and waits until its file list is installed, for scenes that rank project files.
  """
  @spec start(keyword()) :: t()
  def start(opts \\ []) do
    content = Keyword.get(opts, :content)
    file_name = Keyword.get(opts, :file_name, @default_file)
    cursor = Keyword.get_lazy(opts, :cursor, fn -> start_cursor(opts) end)
    fixture_files = Keyword.get_lazy(opts, :fixture_files, &fixture_files/0)
    conversation = opts[:conversation]

    private_edit? =
      conversation[:verified_source?] == true or conversation[:tasks_approval?] == true

    root =
      make_project(
        opts[:root],
        file_name,
        content,
        opts[:review_created] != nil or opts[:external_conflict] != nil or private_edit? or
          opts[:home_fixture] == true,
        fixture_files
      )

    project_identity =
      if conversation do
        {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)
        canonical_root
      else
        root
      end

    root = if private_edit?, do: project_identity, else: root

    file = Path.join(root, file_name)
    Enum.each(Keyword.get(opts, :empty_dirs, []), &File.mkdir_p!(Path.join(root, &1)))
    inventory = Keyword.get(opts, :file_picker_inventory)

    for {relative, text} <- Keyword.get(opts, :project_search_files, []) do
      path = Path.join(root, relative)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    case opts[:project_search_result] do
      {matches, coverage, count} ->
        :ok = Minga.Test.ProjectSearchStub.set_results(root, matches, coverage, count)

      results when is_map(results) ->
        :ok = Minga.Test.ProjectSearchStub.set_query_results(root, results)

      nil ->
        :ok
    end

    child_id = make_ref()
    parser = Keyword.get_lazy(opts, :parser_manager, &shared_parser!/0)

    place = Keyword.get(opts, :place, :project)
    initial_file? = Keyword.get(opts, :initial_file, false)

    {conversation_opts, conversation_children} =
      cond do
        opts[:new_task?] ->
          native_turn_editor_opts()

        opts[:native_models?] ->
          native_models_editor_opts(Keyword.get(opts, :unavailable_model?, false), nil)

        true ->
          conversation_editor_opts(conversation, root)
      end

    {session_store, conversation_opts} = Keyword.pop(conversation_opts, :fixture_session_store)

    session_store =
      session_store || if(Keyword.has_key?(opts, :tasks), do: TempDir.create!())

    editor_opts =
      [
        child_id: child_id,
        empty: not initial_file?,
        file_path: if(initial_file?, do: file),
        project_root: if(place == :outside, do: nil, else: root),
        home:
          home_opts(
            place,
            root,
            file_name,
            Keyword.get(opts, :no_projects, false)
          ) ++ Keyword.get(opts, :home_overrides, []),
        width: Keyword.get(opts, :width, 120),
        height: Keyword.get(opts, :height, 36),
        rendering:
          Keyword.get(
            opts,
            :rendering,
            if(opts[:panel_fixture] || opts[:fixture_extension], do: :enabled, else: :disabled)
          ),
        record_packets: Keyword.get(opts, :record_packets, false),
        parser_manager: parser
      ] ++
        restored_opts(Keyword.get(opts, :restored, false), root, file) ++
        Keyword.merge(conversation_opts, Keyword.take(opts, [:agent_task_clock]))

    {host_opts, host_scene, host_children} = fixture_hosts(opts[:remote_hosts], root)
    {option_opts, option_children} = fixture_options(opts)

    {command_opts, command_children} =
      fixture_commands(opts[:git_status], opts[:input_command], session_store)

    {extension_opts, extension_children} = extension_registry(Keyword.get(opts, :extensions))

    options = Keyword.fetch!(option_opts, :options_server)

    {project_opts, project_children} =
      cond do
        private_edit? or opts[:home_fixture] == true or opts[:project_inventory] == true ->
          isolated_project(root, Minga.Project.FileFind, options)

        Keyword.get(opts, :directory_workspace, false) or is_list(inventory) ->
          isolated_project(root, Minga.Project.SlowFileFind, options)

        place == :outside ->
          isolated_project(nil, Minga.Project.FileFind, options)

        true ->
          {[], []}
      end

    editor_opts =
      if opts[:home_fixture] == true do
        project = Keyword.fetch!(project_opts, :project_server)

        Enum.each(Enum.reverse([file_name | @recent_files -- [file_name]]), fn path ->
          Minga.Project.record_file(project, Path.join(root, path))
        end)

        # A synchronous read follows all the recorded visits.
        visits = Minga.Project.recent_visits(project)
        Keyword.put(editor_opts, :home, place: :project, recent_visits: visits, projects: [])
      else
        editor_opts
      end

    ctx =
      EditorCase.start_editor(
        if(initial_file?, do: content || File.read!(file), else: ""),
        [{:storyboard?, true} | editor_opts] ++
          Keyword.take(opts, [
            :capabilities,
            :text_inset,
            :agent_provider_module,
            :editing_model,
            :keymap_server
          ]) ++
          host_opts ++ option_opts ++ project_opts ++ command_opts ++ extension_opts
      )

    # A seeded conversation uses the canonical project identity. Leave ordinary
    # fixtures on their logical root so resetting the File Tree keeps that path.
    if place != :outside and root != project_identity do
      Call.replace_state(ctx.editor, fn state ->
        workspace = state.workspace
        file_tree = %{workspace.file_tree | original_root: project_identity}
        %{state | workspace: MingaEditor.Session.State.set_file_tree(workspace, file_tree)}
      end)
    end

    relay = start_relay(ctx, parser)
    restored? = Keyword.get(opts, :restored, false)
    staged = if restored?, do: nil, else: stage_cursor(ctx, file, cursor)

    # Outside a project nothing restores at start; the saved session waits for the project to be opened.
    await_restore!(ctx, place != :outside and restored? != false)
    settle_highlights(ctx, parser)

    if entries = Keyword.get(opts, :terminal_report) do
      report = MingaEditor.Frontend.TerminalReport.new(entries)
      send(ctx.editor, {:minga_input, {:terminal_report, report}})
      Call.state(ctx.editor)
    end

    seed_tasks(ctx, Keyword.get(opts, :tasks, []), project_identity)

    {scene, scene_children} = RemoteScene.seed(ctx, root, opts[:remote_scene])

    install_git_status(ctx, root, Keyword.get(opts, :git_status))

    {launcher, peek_parent} =
      start_conversation(
        ctx,
        parser,
        file,
        conversation,
        Keyword.get(opts, :paste_draft?, false)
      )

    session = %__MODULE__{
      ctx: ctx,
      root: root,
      file: file,
      home_window: 0,
      child_id: child_id,
      parser: parser,
      peek_parent: peek_parent,
      staged: staged,
      remote_scene: host_scene || scene,
      children:
        relay ++
          scene_children ++
          host_children ++
          option_children ++
          project_children ++
          conversation_children ++
          command_children ++
          extension_children
    }

    session =
      seed_review(session, Keyword.get(opts, :review_edits, []), opts[:save_review_edits?])

    session = seed_review_neighbor(session, Keyword.get(opts, :review_neighbor))
    session = seed_review_created(session, Keyword.get(opts, :review_created))
    session = seed_review_keep(session, Keyword.get(opts, :review_keep, []))
    # Restoring the split starts in chat. Its way out is the source pane,
    # just like a conversation opened from the editor with SPC a v.
    home_window =
      cond do
        launcher -> launcher
        restored? == :remote -> Windows.first_ordinary(Call.state(ctx.editor).workspace.windows)
        true -> EditorCase.active_window_id(ctx)
      end

    session = %{session | home_window: home_window}
    session = seed_review_task(session, Keyword.get(opts, :review_task))
    session = seed_home_fixture(session, opts[:home_fixture])
    session = seed_home_composer_image(session, opts[:home_composer_image])
    session = maybe_open_new_project_modal(session, opts[:new_project_modal])
    session = maybe_seed_onboarding_ai(session, opts[:onboarding_ai])
    session = maybe_seed_onboarding_integrations(session, opts[:onboarding_integrations])
    session = maybe_seed_onboarding_extras(session, opts[:onboarding_extras])
    install_minga_status(ctx, file, Keyword.get(opts, :minga))

    session =
      Enum.reduce(
        Keyword.get(opts, :extra_review_tasks, []),
        session,
        &seed_extra_review_task(&2, &1)
      )

    session = seed_modeline_context(session, Keyword.get(opts, :modeline_context))

    session
    |> seed_diagnostics(Keyword.get(opts, :diagnostics, []))
    |> seed_hover_source(Keyword.get(opts, :hover_source))
    |> seed_lsp_replies(Keyword.get(opts, :lsp_replies))
    |> seed_lsp_phase(Keyword.get(opts, :lsp_phase))
    |> seed_recovery_problem(Keyword.get(opts, :recovery_problem))
    |> seed_extension_installs(Keyword.get(opts, :extension_installs, []))
    |> seed_panel_fixture(Keyword.get(opts, :panel_fixture))
    |> seed_fixture_extension(Keyword.get(opts, :fixture_extension))
    |> seed_transcript_enrichment(Keyword.get(opts, :transcript_enrichment))
    |> seed_file_picker(project_opts[:project_server], inventory)
    |> await_project_inventory(project_opts[:project_server], opts[:project_inventory])
    |> seed_log_messages(Keyword.get(opts, :log_messages, []))
    |> open_start_file(Keyword.get(opts, :open, false))
    |> seed_external_conflict(opts[:external_conflict])
  end

  @spec seed_log_messages(t(), [LogMessageEvent.t()]) :: t()
  defp seed_log_messages(session, []), do: session

  defp seed_log_messages(%__MODULE__{ctx: ctx} = session, events) do
    Enum.each(events, fn %LogMessageEvent{} = event ->
      :ok = Minga.Events.broadcast(:log_message, event, ctx.events_registry)
    end)

    _ = EditorCase.editor_state(ctx)
    session
  end

  @spec seed_lsp_phase(t(), :starting | :ready | nil) :: t()
  defp seed_lsp_phase(session, nil), do: session

  defp seed_lsp_phase(%__MODULE__{ctx: ctx, file: file} = session, phase) do
    [config] = Minga.LSP.ServerRegistry.servers_for(:elixir)
    root = Minga.LSP.RootDetector.find_root(file, config.root_markers)
    :ok = Minga.Events.LspStatusEvent.publish({config.name, root}, phase, ctx.events_registry)
    session
  end

  @spec seed_recovery_problem(t(), :config | :config_reload | :lsp | nil) :: t()
  defp seed_recovery_problem(session, nil), do: session

  defp seed_recovery_problem(%__MODULE__{ctx: %{editor: editor}, root: root} = session, :config) do
    path = Path.join(root, "config.exs")
    atomic_write!(path, "use Minga.Config\n\n)\n")
    failure = Minga.Config.LoadFailure.new(path, "Unexpected closing parenthesis", 3)

    Call.replace_state(editor, fn state ->
      MingaEditor.Handlers.Notifications.report_config_load(state, failure)
    end)

    session
  end

  defp seed_recovery_problem(%__MODULE__{ctx: %{editor: editor}} = session, :config_reload) do
    entry = "Config reload failed, nothing was applied: config.exs:14: undefined function sett/2"

    Call.replace_state(editor, fn state ->
      MingaEditor.Handlers.Notifications.report_config_reload(state, :not_applied, entry)
    end)

    session
  end

  defp seed_recovery_problem(%__MODULE__{ctx: %{editor: editor}, root: root} = session, :lsp) do
    event = %Minga.Events.LspStatusEvent{
      name: :expert,
      status: :crashed,
      uri: "file://" <> root,
      failure: {:server_exited, 1}
    }

    send(editor, {:minga_event, :lsp_status_changed, event})
    session
  end

  @spec seed_modeline_context(t(), keyword() | nil) :: t()
  defp seed_modeline_context(session, nil), do: session

  defp seed_modeline_context(%__MODULE__{ctx: ctx, root: root, file: file} = session, context) do
    {relative, content} = Keyword.fetch!(context, :companion)
    companion = Path.join(root, relative)
    atomic_write!(companion, content)

    # Use the normal file-opening workflow so the duplicate basename is recorded by the buffer lifecycle.
    session =
      session
      |> press(":")
      |> paste("e #{companion}")
      |> press("↩")
      |> settle()
      |> press(":")
      |> paste("e #{file}")
      |> press("↩")
      |> settle()

    buffer = EditorCase.active_buffer(ctx)
    ^file = Buffer.file_path(buffer)
    :ok = Minga.Git.Stub.set_head(root, Path.relative_to(file, root), File.read!(file))
    :ok = Minga.Git.Stub.set_branch(root, "main")

    git =
      ExUnit.Callbacks.start_supervised!(
        {Minga.Git.Buffer,
         git_root: root,
         file_path: file,
         initial_content: Buffer.content(buffer),
         backend: Minga.Git.Stub},
        id: make_ref()
      )

    Minga.Git.Tracker.put_mapping(buffer, git)

    ExUnit.Callbacks.on_exit(fn ->
      Minga.Git.Tracker.remove_mapping(buffer)
      Minga.Git.Stub.clear(root)
    end)

    %{workspace: %{agent_ui: %{connection: %{target: %{session: pid}}}}} =
      EditorCase.editor_state(ctx)

    send(ctx.editor, {:agent_event, pid, {:todo_plan_updated, Keyword.fetch!(context, :todos)}})
    _ = EditorCase.editor_state(ctx)
    session
  end

  @spec open_start_file(t(), boolean()) :: t()
  defp open_start_file(session, false), do: session

  defp open_start_file(session, true),
    do: if(file_open?(session), do: settle(session), else: open_file(session))

  @spec seed_external_conflict(t(), String.t() | nil) :: t()
  defp seed_external_conflict(session, nil), do: session

  defp seed_external_conflict(session, replacement) do
    session = open_start_file(session, true)
    EditorCase.send_keys_sync(session.ctx, "ilocal <Esc>")
    atomic_write!(session.file, replacement)
    send(session.ctx.editor, {:file_changed_on_disk, session.file})
    _ = EditorCase.editor_state(session.ctx)
    session
  end

  @spec seed_diagnostics(
          t(),
          [{Path.t(), [Minga.Diagnostics.Diagnostic.t()]}] | {:connected_empty, atom()}
        ) :: t()
  defp seed_diagnostics(session, []), do: session

  defp seed_diagnostics(session, {:connected_empty, name}) do
    session = if file_open?(session), do: session, else: open_file(session)
    buffer = EditorCase.active_window_buffer(session.ctx)
    uri = Minga.LSP.SyncServer.path_to_uri(session.file)
    child = {:storyboard_diagnostics_checker, make_ref()}

    client =
      ExUnit.Callbacks.start_supervised!({Task, fn -> diagnostic_checker(name, session.root) end},
        id: child
      )

    Minga.LSP.SyncServer.put_clients(buffer, [client])
    Minga.Diagnostics.publish({name, client}, uri, [])

    ExUnit.Callbacks.on_exit(fn ->
      Minga.LSP.SyncServer.remove_buffer(buffer)
      Minga.Diagnostics.clear({name, client}, uri)
    end)

    %{session | children: [child | session.children]}
  end

  defp seed_diagnostics(session, diagnostics) do
    session = if file_open?(session), do: session, else: open_file(session)

    for {relative, records} <- diagnostics do
      uri = Minga.LSP.SyncServer.path_to_uri(Path.join(session.root, relative))
      Minga.Diagnostics.publish(:storyboard_diagnostics, uri, records)

      ExUnit.Callbacks.on_exit({:storyboard_diagnostics, uri}, fn ->
        Minga.Diagnostics.clear(:storyboard_diagnostics, uri)
      end)
    end

    session
  end

  @spec diagnostic_checker(atom(), Path.t()) :: no_return()
  defp diagnostic_checker(name, root) do
    receive do
      {:"$gen_call", from, :server_key} -> GenServer.reply(from, {name, root})
      {:"$gen_call", from, :status} -> GenServer.reply(from, :ready)
      {:"$gen_call", from, :server_name} -> GenServer.reply(from, name)
      {:"$gen_call", from, :encoding} -> GenServer.reply(from, :utf16)
      _notification -> :ok
    end

    diagnostic_checker(name, root)
  end

  @doc """
  The 0-indexed `{line, byte_col}` where `needle` starts on `line` of a fixture file.

  Raises unless `needle` appears exactly once on that line, so a scenario cannot silently point at other code.
  """
  @spec fixture_position(Path.t(), non_neg_integer(), String.t()) ::
          Minga.Buffer.Document.position()
  def fixture_position(relative, line, needle) do
    text =
      @fixture_project
      |> Path.join(relative)
      |> File.read!()
      |> String.split("\n")
      |> Enum.at(line, "")

    case :binary.matches(text, needle) do
      [{col, _length}] ->
        {line, col}

      matches ->
        raise ArgumentError,
              "expected #{inspect(needle)} once on line #{line} of #{relative}, found #{length(matches)}"
    end
  end

  @doc "An attributed edit that replaces `old` on `line` of a fixture file with `new` (see `fixture_position/3`)."
  @spec fixture_edit(Path.t(), non_neg_integer(), String.t(), String.t(), EditSource.t()) ::
          review_edit()
  def fixture_edit(relative, line, old, new, source),
    do: {fixture_position(relative, line, old), byte_size(old), new, source}

  @doc "The frozen fixture project every session copies into its root."
  @spec fixture_project() :: Path.t()
  def fixture_project, do: @fixture_project

  @doc "The start file, relative to the project root."
  @spec default_file() :: Path.t()
  def default_file, do: @default_file

  @doc "Where the default start file opens: a 0-indexed `{line, byte_col}`."
  @spec default_cursor() :: Minga.Buffer.Document.position()
  def default_cursor, do: @default_cursor

  @spec start_cursor(keyword()) :: Minga.Buffer.Document.position() | nil
  defp start_cursor(opts) do
    if Keyword.has_key?(opts, :file_name) or Keyword.has_key?(opts, :content),
      do: nil,
      else: @default_cursor
  end

  # Minga opens a file at its buffer's cursor. Acquiring the start file's buffer the way the editor does, with the
  # cursor where you left it, makes the first open land mid-file. Returns the buffer so `stop/1` can stop it.
  @spec stage_cursor(EditorCase.editor_ctx(), Path.t(), Minga.Buffer.Document.position() | nil) ::
          pid() | nil
  defp stage_cursor(_ctx, _file, nil), do: nil

  defp stage_cursor(ctx, file, cursor) do
    options_server = EditorCase.editor_state(ctx).interaction.options_server

    {:ok, buffer} =
      MingaEditor.Commands.start_buffer(file, options_server,
        allow_missing: true,
        events_registry: ctx.events_registry
      )

    :ok = Buffer.move_to(buffer, cursor)
    ExUnit.Callbacks.on_exit(fn -> unlink_and_stop(buffer) end)
    buffer
  end

  @spec seed_hover_source(t(), keyword() | nil) :: t()
  defp seed_hover_source(session, nil), do: session

  defp seed_hover_source(session, markdown: markdown) do
    # Keep hover on the same isolated request/reply boundary as other LSP scenarios.
    reply = %{"contents" => %{"kind" => "markdown", "value" => markdown}}
    seed_lsp_replies(session, %{"textDocument/hover" => reply})
  end

  @spec seed_lsp_replies(t(), map() | nil) :: t()
  defp seed_lsp_replies(session, nil), do: session

  defp seed_lsp_replies(session, replies) do
    session = if file_open?(session), do: session, else: open_file(session)
    buffer = EditorCase.active_window_buffer(session.ctx)
    uri = Minga.LSP.SyncServer.path_to_uri(Buffer.file_path(buffer))
    child = {:storyboard_lsp_provider, make_ref()}
    observer = self()

    client =
      ExUnit.Callbacks.start_supervised!(
        {Task,
         fn ->
           :ok = Minga.LSP.Client.Metadata.publish(%{}, :utf16)
           send(observer, {:storyboard_lsp_ready, self()})
           reply_to_lsp(replies, uri, buffer, observer)
         end},
        id: child
      )

    receive do
      {:storyboard_lsp_ready, ^client} -> :ok
    end

    Minga.LSP.SyncServer.put_clients(buffer, [client])
    ExUnit.Callbacks.on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)
    %{session | children: [child | session.children]}
  end

  @spec reply_to_lsp(map(), String.t(), pid(), pid()) :: no_return()
  defp reply_to_lsp(replies, uri, buffer, observer) do
    receive do
      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)

      {:"$gen_call", from, :ready_encoding} ->
        GenServer.reply(from, {:ok, :utf16})

      {:"$gen_call", from, :status} ->
        GenServer.reply(from, :ready)

      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, %{})

      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, :full)

      {:"$gen_call", from,
       {:request_document, ^uri, ^buffer, snapshot, method, params, caller, ref}} ->
        context = storyboard_lsp_context(uri, buffer, snapshot)
        GenServer.reply(from, {:ok, ref, context})
        reply_to_lsp_request(replies, method, params, caller, ref, uri, buffer, observer)

      {:"$gen_call", from, {:validate_document_version, ^uri, 1, ^buffer, revision, sequence}} ->
        result =
          if Buffer.sync_revision(buffer) == {revision, sequence},
            do: :ok,
            else: {:error, :version_mismatch}

        GenServer.reply(from, result)

      {:"$gen_cast",
       {:request_document_async, ^uri, ^buffer, snapshot, method, params, caller, ref}} ->
        context = storyboard_lsp_context(uri, buffer, snapshot)
        send(caller, {:lsp_document_admitted, ref, context})
        reply_to_lsp_request(replies, method, params, caller, ref, uri, buffer, observer)

      {:"$gen_cast", {:async_request, method, params, caller, ref}} ->
        reply_to_lsp_request(replies, method, params, caller, ref, uri, buffer, observer)

      _notification ->
        :ok
    end

    reply_to_lsp(replies, uri, buffer, observer)
  end

  @spec storyboard_lsp_context(String.t(), pid(), Buffer.TextSnapshot.t()) ::
          Minga.LSP.DocumentContext.t()
  defp storyboard_lsp_context(uri, buffer, snapshot) do
    documents = %{uri => Minga.LSP.Client.OpenDocument.open(uri, buffer, snapshot)}
    :ok = Minga.LSP.Client.Metadata.publish_open_documents(documents)

    %Minga.LSP.DocumentContext{
      client: self(),
      buffer: buffer,
      uri: uri,
      buffer_file_path: snapshot.file_path,
      buffer_revision: snapshot.version,
      buffer_sequence: snapshot.sequence,
      lsp_version: 1,
      encoding: :utf16,
      workspace_baselines: documents
    }
  end

  @spec reply_to_lsp_request(
          map(),
          String.t(),
          map(),
          pid(),
          reference(),
          String.t(),
          pid(),
          pid()
        ) :: :ok
  defp reply_to_lsp_request(
         replies,
         method,
         %{"textDocument" => %{"uri" => uri}} = params,
         caller,
         ref,
         uri,
         buffer,
         observer
       ) do
    send(observer, {:storyboard_lsp_request, buffer, method, params})

    case Map.fetch(replies, method) do
      {:ok, reply} when is_function(reply, 1) ->
        send(caller, {:lsp_response, ref, {:ok, reply.(params)}})

      {:ok, reply} ->
        send(caller, {:lsp_response, ref, {:ok, reply}})

      :error ->
        send(caller, {:lsp_response, ref, {:error, "Unsupported fixture request"}})
    end

    :ok
  end

  defp reply_to_lsp_request(_replies, _method, _params, caller, ref, _uri, _buffer, _observer) do
    send(caller, {:lsp_response, ref, {:error, "Wrong fixture document"}})
    :ok
  end

  @typedoc "An attributed edit: replace `length` bytes at a `{line, byte_col}` position with the text."
  @type review_edit ::
          {Minga.Buffer.Document.position(), non_neg_integer(), binary(), EditSource.t()}

  @typedoc """
  One piece of a composer draft built in order: text typed as keys, a multi-line text paste that collapses into a paste capsule (`{:paste, text}`), or an image file whose path is pasted the way a terminal pastes a dropped file.

  `{:image, name}` is a small PNG that attaches. `{:image, name, :too_large}` is 26 MB and `{:image, name, :unsupported}` is a BMP; both are refused.
  """
  @type draft_piece ::
          String.t()
          | {:paste, String.t()}
          | {:image, String.t()}
          | {:image, String.t(), :too_large | :unsupported}

  @typedoc "The `:conversation` start option."
  @type conversation :: [
          messages: [MingaAgent.Message.t()] | (pid() -> [MingaAgent.Message.t()]),
          notices: [{String.t(), :info | :warning | :error}],
          prompt: String.t(),
          turn:
            :idle | :working | :stopping | :stopped | :completed | {:provider_failure, String.t()},
          turn_events: [MingaAgent.Event.t()],
          reply: String.t() | nil,
          send_from_composer?: boolean(),
          queue: [String.t()],
          draft: String.t() | [draft_piece()],
          images?: boolean() | nil,
          turn_after_reach: :working | nil,
          peek?: boolean(),
          verified_source?: boolean(),
          tasks_approval?: boolean(),
          questions: [map()],
          thinking_change: String.t() | nil,
          native_models?: boolean(),
          skills: [{String.t(), String.t()}] | nil,
          open?: boolean(),
          whole_window?: boolean(),
          review_edits: (String.t() -> [review_edit()]) | nil,
          save_review_edits?: boolean()
        ]

  @spec conversation_editor_opts(conversation() | nil, Path.t()) :: {keyword(), [term()]}
  defp conversation_editor_opts(nil, _root), do: {[], []}

  defp conversation_editor_opts(conversation, root) do
    consent_store = prepare_conversation_skills(root, conversation[:skills])

    cond do
      conversation[:peek?] ->
        native_conversation_fixture(root, Minga.Test.Storyboard.SubagentPeekProvider)

      conversation[:verified_source?] ->
        native_conversation_fixture(root, Minga.Test.Storyboard.TranscriptSourceProvider)

      conversation[:tasks_approval?] ->
        native_conversation_fixture(root, Minga.Test.Storyboard.TasksActivityProvider)

      is_list(conversation[:questions]) ->
        provider = Minga.Test.Storyboard.QuestionProvider

        {opts, children} = native_fixture(provider.opts(conversation[:questions]))
        {[agent_task_clock: provider.task_clock()] ++ opts, children}

      is_binary(conversation[:thinking_change]) ->
        native_turn_editor_opts()

      match?({:provider_failure, _}, conversation[:turn]) ->
        {:provider_failure, reason} = conversation[:turn]
        attempts = :atomics.new(1, signed: false)

        native_turn_editor_opts(fn _model, messages, opts ->
          with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, opts) do
            case :atomics.add_get(attempts, 1, 1) do
              1 ->
                {:error, %ReqLLM.Error.API.Request{reason: reason}}

              _retry ->
                Minga.Test.SessionCase.build_stream_response([
                  ReqLLM.StreamChunk.text("Recovered answer.")
                ])
            end
          end
        end)

      conversation[:native_models?] ->
        native_models_editor_opts(false, consent_store)

      true ->
        {manager, store, children} = isolated_session_manager([])

        {[
           agent_provider_module: Minga.Test.SessionSlowMockProvider,
           agent_session_manager: manager,
           fixture_session_store: store,
           agent_arrival_budget_ms: 4_000
         ], children}
    end
  end

  @spec prepare_conversation_skills(Path.t(), [{String.t(), String.t()}] | nil) ::
          String.t() | nil
  defp prepare_conversation_skills(_root, nil), do: nil

  defp prepare_conversation_skills(root, skills) when is_list(skills) do
    for {name, description} <- skills do
      dir = Path.join([root, ".agents", "skills", name])
      File.mkdir_p!(dir)

      File.write!(Path.join(dir, "SKILL.md"), """
      ---
      name: #{name}
      description: #{description}
      ---

      Instructions for #{name}.
      """)
    end

    store = Path.join(TempDir.create!(), "trusted-projects.json")

    {:ok, _canon, _digest} =
      Minga.Project.Consent.trust!(root, store_path: store, broadcast?: false)

    store
  end

  @spec native_conversation_fixture(Path.t(), module()) :: {keyword(), [term()]}
  defp native_conversation_fixture(root, provider) do
    :ok = provider.prepare_files(root)
    {opts, children} = native_fixture(provider.opts())
    {[agent_task_clock: provider.task_clock()] ++ opts, children}
  end

  @spec native_models_editor_opts(boolean(), String.t() | nil) :: {keyword(), [term()]}
  defp native_models_editor_opts(unavailable_model?, consent_store) do
    suffix = System.unique_integer([:positive])
    registry_id = make_ref()
    registry = :"storyboard_model_routes_#{suffix}"

    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec({MingaAgent.InferenceRouteRegistry, name: registry}, id: registry_id)
    )

    if unavailable_model?, do: register_unavailable_model(registry)

    provider_opts =
      [
        model_resolver_opts: [
          backend_spec: MingaAgent.ProviderPacks.Native.spec(),
          inference_routes: registry,
          credential_snapshot:
            MingaAgent.Credentials.Snapshot.new(%{"anthropic" => :env, "openai" => :env}, nil),
          models: storyboard_native_models(),
          providers: [
            %{id: :anthropic, runtime: %{"base_url" => "https://anthropic.example/v1"}},
            %{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}
          ],
          apple_availability_fn: fn -> {:error, :unsupported} end
        ],
        credential_opts: [
          env: %{
            "ANTHROPIC_API_KEY" => "fixture-anthropic-key",
            "OPENAI_API_KEY" => "fixture-openai-key"
          }
        ],
        config: %MingaAgent.Config{tool_approval: :none},
        skip_api_key_env: true,
        max_retries: 0,
        llm_client: &hold_task_response/3
      ] ++ if(consent_store, do: [consent_store: consent_store], else: [])

    {opts, children} = native_fixture(provider_opts)

    {opts, [registry_id | children]}
  end

  defmodule TransientUnavailableRoute do
    @moduledoc false
    @behaviour MingaAgent.InferenceRoute

    @impl true
    @spec models(keyword()) :: [MingaAgent.InferenceRoute.Model.t()]
    def models(config), do: Keyword.get(config, :models, [])

    @impl true
    @spec availability(String.t(), MingaAgent.InferenceRoute.route_credential()) ::
            MingaAgent.InferenceRoute.availability()
    def availability(_route_id, _credential),
      do:
        {:unavailable, :unreachable,
         "Temporarily unreachable. Check your connection and try again."}

    @impl true
    @spec stream(MingaAgent.InferenceRoute.Request.t()) :: {:error, term()}
    def stream(_request), do: {:error, :unreachable}

    @impl true
    @spec classify_error(term()) :: {MingaAgent.Event.Error.kind(), String.t()}
    def classify_error(_reason),
      do: {:provider_error, "Temporarily unreachable. Check your connection and try again."}
  end

  defmodule SignedOutSubscriptionRoute do
    @moduledoc false
    @behaviour MingaAgent.InferenceRoute

    @remedy "Claude Code is not signed in. Run `claude auth login` in a terminal, then try again."

    @impl true
    @spec models(keyword()) :: [MingaAgent.InferenceRoute.Model.t()]
    def models(_config), do: []

    @impl true
    @spec availability(String.t(), MingaAgent.InferenceRoute.route_credential()) ::
            MingaAgent.InferenceRoute.availability()
    def availability(_route_id, _credential), do: {:unavailable, :not_signed_in, @remedy}

    @impl true
    @spec discover(keyword(), MingaAgent.InferenceRoute.route_credential()) ::
            {MingaAgent.InferenceRoute.availability(), []}
    def discover(_config, _credential), do: {{:unavailable, :not_signed_in, @remedy}, []}

    @impl true
    @spec stream(MingaAgent.InferenceRoute.Request.t()) :: {:error, term()}
    def stream(_request), do: {:error, :not_signed_in}

    @impl true
    @spec classify_error(term()) :: {MingaAgent.Event.Error.kind(), String.t()}
    def classify_error(_reason), do: {:auth_error, @remedy}
  end

  @spec register_unavailable_model(atom()) :: :ok
  defp register_unavailable_model(registry) do
    alias MingaAgent.InferenceRouteRegistry
    alias MingaAgent.Test.FixtureInferenceRoute

    {:ok, _reporter} =
      InferenceRouteRegistry.register(
        registry,
        [
          source: {:extension, :storyboard},
          id: "offline",
          display_name: "Offline Route",
          module: TransientUnavailableRoute
        ],
        config: [models: [FixtureInferenceRoute.model(display_name: "Offline Model")]]
      )

    {:ok, _reporter} =
      InferenceRouteRegistry.register(
        registry,
        [
          source: {:extension, :storyboard},
          id: "claude-subscription",
          display_name: "Claude (subscription)",
          module: SignedOutSubscriptionRoute
        ],
        config: []
      )

    [_, _] = InferenceRouteRegistry.refresh_availability(registry)
    :ok
  end

  @spec storyboard_native_models() :: [map()]
  defp storyboard_native_models do
    levels = ["off", "low", "medium", "high"]

    [
      storyboard_model(:anthropic, "claude-sonnet-4-5", "Claude Sonnet 4.5", 200_000, levels, %{
        "input" => 3,
        "output" => 15
      }),
      storyboard_model(:anthropic, "claude-opus-4", "Claude Opus 4", 200_000, levels, %{
        "input" => 15,
        "output" => 75
      }),
      storyboard_model(:openai, "gpt-4o", "GPT-4o", 128_000, levels, %{
        "input" => 2.5,
        "output" => 10
      }),
      storyboard_model(:openai, "gpt-4o-mini", "GPT-4o mini", 128_000, [], %{
        "input" => 0.15,
        "output" => 0.6
      })
    ]
  end

  @spec storyboard_model(
          :anthropic | :openai,
          String.t(),
          String.t(),
          pos_integer(),
          [String.t()],
          map()
        ) :: map()
  defp storyboard_model(provider, model_id, name, context, reasoning_options, cost) do
    text_exec =
      case provider do
        :anthropic ->
          %{
            supported: true,
            family: "anthropic_messages",
            wire_protocol: "anthropic_messages",
            transport: "http",
            provider_model_id: model_id,
            base_url: "https://anthropic.example/v1",
            path: "/v1/messages"
          }

        :openai ->
          %{
            supported: true,
            family: "openai_chat_compatible",
            wire_protocol: "openai_chat",
            transport: "http",
            provider_model_id: model_id,
            base_url: "https://api.openai.example/v1",
            path: "/chat/completions"
          }
      end

    extra =
      case reasoning_options do
        [] -> %{}
        options -> %{"reasoning_options" => options}
      end

    %{
      id: "#{provider}/#{model_id}",
      provider: provider,
      name: name,
      provider_model_id: model_id,
      aliases: [],
      deprecated: false,
      retired: false,
      catalog_only: false,
      modalities: %{"input" => ["text"], "output" => ["text", "image"]},
      capabilities: %{"tools" => %{"enabled" => true}, "streaming" => %{"text" => true}},
      limits: %{"context" => context, "input" => nil, "output" => 8_192},
      execution: %{text: text_exec},
      extra: extra,
      cost: cost
    }
  end

  @spec native_turn_editor_opts((LLMDB.Model.t(), [ReqLLM.Message.t()], keyword() ->
                                   {:ok, ReqLLM.StreamResponse.t()} | {:error, term()})) ::
          {keyword(), [term()]}
  defp native_turn_editor_opts(client \\ &hold_task_response/3) do
    native_fixture(
      model_resolver_opts: MingaAgent.Test.ModelSelectionFixture.resolver_opts(),
      credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
      config: %MingaAgent.Config{tool_approval: :none},
      skip_api_key_env: true,
      max_retries: 0,
      llm_client: client
    )
  end

  # The session owns and cancels the pending transport when the fixture stops.
  @spec hold_task_response(LLMDB.Model.t(), [ReqLLM.Message.t()], keyword()) :: {:error, term()}
  defp hold_task_response(_model, messages, opts) do
    case Minga.Test.SessionCase.admit_mock_request!(messages, opts) do
      :ok ->
        receive do
          :fixture_closed -> {:error, :fixture_closed}
        end

      {:error, _reason} = error ->
        error
    end
  end

  @spec native_fixture(keyword()) :: {keyword(), [term()]}
  defp native_fixture(provider_opts) do
    # The real Native route waits for the packaged catalog even with a fixture resolver. Complete that prerequisite before timing startup.
    {:ok, :ready} = MingaAgent.ModelCatalog.load()
    {manager, store, children} = isolated_session_manager(background_provider_opts: provider_opts)

    {
      [
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: provider_opts,
        agent_session_manager: manager,
        fixture_session_store: store,
        agent_arrival_budget_ms: 4_000
      ],
      children
    }
  end

  # Keep transcripts and artifacts private even when several captures use the same project root.
  @spec isolated_session_manager(keyword()) :: {pid(), Path.t(), [term()]}
  defp isolated_session_manager(manager_opts) do
    suffix = System.unique_integer([:positive])
    sessions_id = make_ref()
    manager_id = make_ref()
    artifacts_id = make_ref()

    artifact_root =
      Path.join(System.tmp_dir!(), "minga-storyboard-agent-artifacts-#{System.pid()}-#{suffix}")

    ExUnit.Callbacks.on_exit(artifacts_id, fn -> File.rm_rf!(artifact_root) end)

    artifact_opts = [
      name: nil,
      root: artifact_root,
      quota: :"storyboard_agent_quota_#{suffix}",
      registry: :"storyboard_agent_artifact_registry_#{suffix}",
      store_supervisor: :"storyboard_agent_artifact_stores_#{suffix}",
      synchronous: :off
    ]

    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec({MingaAgent.ArtifactSupervisor, artifact_opts}, id: artifacts_id)
    )

    {:ok, artifact_runtime} = MingaAgent.ArtifactSupervisor.runtime(artifact_opts)

    sessions =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {DynamicSupervisor,
           name: :"storyboard_agent_sessions_#{suffix}", strategy: :one_for_one},
          id: sessions_id
        )
      )

    manager =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {MingaAgent.SessionManager,
           [
             name: :"storyboard_agent_manager_#{suffix}",
             session_supervisor: sessions,
             artifact_runtime: artifact_runtime
           ] ++ manager_opts},
          id: manager_id
        )
      )

    store = TempDir.create!()
    relay_id = make_ref()

    relay =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({Task, fn -> session_store_relay(manager, store) end}, id: relay_id)
      )

    {relay, store, [relay_id, manager_id, sessions_id, artifacts_id]}
  end

  # Add the fixture's store before the real broker starts or restores a session.
  # Preserve the original caller and reply address for the broker's async requests.
  @spec session_store_relay(pid(), Path.t()) :: no_return()
  defp session_store_relay(manager, store) do
    receive do
      {:"$gen_call", from, {:start_session, opts}} ->
        opts = Keyword.put(opts, :session_store_dir, store)
        send(manager, {:"$gen_call", from, {:start_session, opts}})

      {:"$gen_call", from, {:start_or_get_session, id, opts}} ->
        opts = Keyword.put(opts, :session_store_dir, store)
        send(manager, {:"$gen_call", from, {:start_or_get_session, id, opts}})

      message ->
        send(manager, message)
    end

    session_store_relay(manager, store)
  end

  # Opens the conversation once to start its session, fills it through the
  # Session API, then closes it so the scenario's own keys open it again.
  @spec start_conversation(
          EditorCase.editor_ctx(),
          GenServer.server() | nil,
          Path.t(),
          conversation() | nil,
          boolean()
        ) ::
          {MingaEditor.Window.id() | nil,
           {GenServer.server(), MingaEditor.Agent.Tasks.Subagent.identity()} | nil}
  defp start_conversation(_ctx, _parser, _file, nil, _paste_draft?), do: {nil, nil}

  defp start_conversation(ctx, parser, file, conversation, paste_draft?) do
    conversation =
      Keyword.validate!(conversation,
        messages: [],
        notices: [],
        prompt: nil,
        turn: :idle,
        turn_events: [],
        reply: nil,
        send_from_composer?: false,
        queue: [],
        draft: "",
        images?: nil,
        turn_after_reach: nil,
        peek?: false,
        verified_source?: false,
        tasks_approval?: false,
        questions: nil,
        thinking_change: nil,
        native_models?: false,
        skills: nil,
        open?: false,
        whole_window?: false,
        review_edits: nil,
        save_review_edits?: false
      )

    launcher = open_conversation_fixture(ctx, parser, file, conversation[:whole_window?])
    session = await_conversation_session!(ctx)

    if conversation[:native_models?] do
      set_storyboard_native_model!(ctx, session)
    end

    if is_boolean(conversation[:images?]),
      do: set_image_input!(ctx, session, conversation[:images?])

    messages =
      case conversation[:messages] do
        fun when is_function(fun, 1) -> fun.(session)
        list when is_list(list) -> list
      end

    if messages != [] do
      :ok = MingaAgent.Session.seed_messages(session, messages)
      await_transcript!(ctx, session)
    end

    # Notices follow the seeded messages, the way Minga adds them to a conversation.
    for {text, level} <- conversation[:notices],
        do: MingaAgent.Session.add_system_message(session, text, level)

    peek_parent =
      cond do
        conversation[:peek?] ->
          run_peek_turn(ctx, session, conversation)

        conversation[:verified_source?] ->
          run_verified_source_turn(ctx, session, conversation)
          nil

        is_list(conversation[:questions]) ->
          run_question_turn(ctx, session, conversation)
          nil

        is_binary(conversation[:thinking_change]) ->
          run_thinking_change_turn(ctx, session, conversation)
          nil

        true ->
          run_turn(ctx, session, conversation)
          nil
      end

    unless conversation[:tasks_approval?], do: await_transcript!(ctx, session)

    seed_conversation_review(
      ctx,
      file,
      session,
      conversation[:review_edits],
      conversation[:save_review_edits?]
    )

    # A stopped task cannot write another edit. Install the edits that it already made before stopping it.
    if conversation[:turn] == :stopped, do: stop_turn!(ctx, session)
    if conversation[:turn] == :stopping, do: start_stopping_turn!(ctx, session)

    if conversation[:open?] do
      await_queue_contents!(ctx, conversation[:queue])
      seed_conversation_draft(ctx, conversation[:draft], paste_draft?)
    else
      EditorCase.send_keys_sync(ctx, "<Esc><Esc>q")

      EditorCase.wait_until(
        ctx,
        fn state ->
          is_nil(Windows.find_conversation(state.workspace.windows, state.last_conversation))
        end,
        message: "expected the storyboard conversation's split to close before the first key"
      )
    end

    if conversation[:tasks_approval?], do: run_tasks_approval_turn(ctx, session, conversation)

    {launcher, peek_parent}
  end

  @spec open_conversation_fixture(
          EditorCase.editor_ctx(),
          GenServer.server() | nil,
          Path.t(),
          boolean()
        ) :: MingaEditor.Window.id()
  defp open_conversation_fixture(ctx, _parser, _file, true) do
    launcher = EditorCase.active_window_id(ctx)
    EditorCase.send_keys_sync(ctx, "<SPC>an")
    launcher
  end

  defp open_conversation_fixture(ctx, parser, file, false) do
    EditorCase.send_keys_sync(ctx, "1")

    EditorCase.wait_until(
      ctx,
      fn state ->
        case state.workspace.buffers.active do
          buffer when is_pid(buffer) -> Minga.Buffer.file_path(buffer) == file
          nil -> false
        end
      end,
      message: "expected home shortcut 1 to open the conversation fixture file #{file}"
    )

    await_highlights!(ctx, parser)
    launcher = EditorCase.active_window_id(ctx)
    EditorCase.send_keys_sync(ctx, "<SPC>av")
    launcher
  end

  @spec seed_conversation_draft(EditorCase.editor_ctx(), String.t() | [draft_piece()], boolean()) ::
          :ok
  defp seed_conversation_draft(_ctx, "", _paste_draft?), do: :ok

  defp seed_conversation_draft(ctx, pieces, paste_draft?) when is_list(pieces) do
    dir = image_fixture_dir()
    Enum.each(pieces, &seed_draft_piece(ctx, dir, &1, paste_draft?))
  end

  defp seed_conversation_draft(ctx, draft, true), do: send_paste(ctx, draft)

  defp seed_conversation_draft(ctx, draft, false) do
    EditorCase.send_keys_sync(ctx, draft)
    :ok
  end

  @spec set_storyboard_native_model!(EditorCase.editor_ctx(), pid()) :: :ok
  defp set_storyboard_native_model!(ctx, session) do
    :ok = MingaAgent.Session.set_model(session, "anthropic:claude-sonnet-4-5", Call.timeout())
    :ok = MingaAgent.Session.set_thinking_level(session, "low")

    EditorCase.wait_until(
      ctx,
      fn state ->
        ui = state.workspace.agent_ui

        match?(%{route: %{model_id: "claude-sonnet-4-5"}}, UIState.model_selection(ui)) and
          ui.panel.thinking_level == "low"
      end,
      message: "expected the storyboard conversation to switch to anthropic:claude-sonnet-4-5"
    )

    :ok
  end

  # The fixture's model is unresolved; this gives the session and the composer the same
  # resolved model, with or without image input.
  @spec set_image_input!(EditorCase.editor_ctx(), pid(), boolean()) :: :ok
  defp set_image_input!(%{editor: editor}, session, images?) do
    selection =
      MingaAgent.Test.ModelSelectionFixture.selection(
        capabilities: %{tools: true, images: images?, streaming: true}
      )

    Call.replace_state(session, &%{&1 | model_selection: selection})

    Call.replace_state(editor, fn state ->
      ui = state.workspace.agent_ui
      ui = %{ui | connection: %{ui.connection | model_selection: selection}}
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
    end)

    :ok
  end

  @spec fixture_png(String.t()) :: binary()
  defp fixture_png(name) do
    {c1, c2, c3} =
      case name do
        "before.png" -> {{140, 170, 238}, {65, 69, 89}, {229, 200, 144}}
        "after.png" -> {{166, 209, 137}, {48, 52, 70}, {202, 158, 230}}
        _other -> {{140, 170, 238}, {65, 69, 89}, {202, 158, 230}}
      end

    width = 160
    height = 100
    ihdr = <<width::32, height::32, 8, 2, 0, 0, 0>>

    scanlines =
      for y <- 0..(height - 1), into: <<>> do
        row =
          for x <- 0..(width - 1), into: <<>> do
            t = (x / (width - 1) + y / (height - 1)) / 2
            {r, g, b} = gradient_color(t, c1, c2, c3)
            <<r, g, b>>
          end

        <<0, row::binary>>
      end

    <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> <>
      png_chunk("IHDR", ihdr) <>
      png_chunk("IDAT", :zlib.compress(scanlines)) <>
      png_chunk("IEND", <<>>)
  end

  @spec gradient_color(
          float(),
          {byte(), byte(), byte()},
          {byte(), byte(), byte()},
          {byte(), byte(), byte()}
        ) :: {byte(), byte(), byte()}
  defp gradient_color(t, c1, c2, _c3) when t <= 0.55,
    do: lerp_rgb(c1, c2, t / 0.55)

  defp gradient_color(t, _c1, c2, c3),
    do: lerp_rgb(c2, c3, (t - 0.55) / 0.45)

  @spec lerp_rgb({byte(), byte(), byte()}, {byte(), byte(), byte()}, float()) ::
          {byte(), byte(), byte()}
  defp lerp_rgb({r1, g1, b1}, {r2, g2, b2}, u) do
    {
      round(r1 + (r2 - r1) * u),
      round(g1 + (g2 - g1) * u),
      round(b1 + (b2 - b1) * u)
    }
  end

  @spec png_chunk(binary(), binary()) :: binary()
  defp png_chunk(type, data) do
    crc = :erlang.crc32([type, data])
    <<byte_size(data)::32, type::binary, data::binary, crc::32>>
  end

  # Image paths appear only in *Messages*; the composer shows the file's short name or its
  # marker, so a private directory per session keeps every render the same.
  @spec image_fixture_dir() :: Path.t()
  defp image_fixture_dir do
    dir =
      Path.join(
        System.tmp_dir!(),
        "minga-storyboard-images-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  @spec seed_draft_piece(EditorCase.editor_ctx(), Path.t(), draft_piece(), boolean()) :: :ok
  defp seed_draft_piece(ctx, _dir, text, paste_draft?) when is_binary(text),
    do: seed_conversation_draft(ctx, text, paste_draft?)

  defp seed_draft_piece(ctx, _dir, {:paste, text}, _paste_draft?) when is_binary(text) do
    before = composer_paste_count(ctx)
    :ok = send_paste(ctx, text)

    EditorCase.wait_until(ctx, fn _state -> composer_paste_count(ctx) == before + 1 end,
      observe: [prompt_buffer(ctx)],
      message: "expected the pasted text to become a collapsed paste"
    )

    :ok
  end

  defp seed_draft_piece(ctx, dir, {:image, name}, _paste_draft?) do
    path = Path.join(dir, name)
    File.write!(path, fixture_png(name))
    before = composer_marker_count(ctx)
    :ok = send_paste(ctx, path)

    EditorCase.wait_until(ctx, fn _state -> composer_marker_count(ctx) == before + 1 end,
      observe: [prompt_buffer(ctx)],
      message: "expected the pasted image #{name} to become a marker"
    )

    :ok
  end

  defp seed_draft_piece(ctx, dir, {:image, name, refusal}, _paste_draft?) do
    path = Path.join(dir, name)
    write_refused_image(path, refusal)
    :ok = send_paste(ctx, path)

    EditorCase.wait_until(
      ctx,
      fn _state -> EditorCase.minibuffer(ctx) =~ "Not attached: #{name}" end,
      observe: [prompt_buffer(ctx)],
      message: "expected the pasted image #{name} to be refused"
    )

    :ok
  end

  # A sparse file: the size check reads the file's length, never its bytes.
  @spec write_refused_image(Path.t(), :too_large | :unsupported) :: :ok
  defp write_refused_image(path, :too_large) do
    {:ok, file} = :file.open(path, [:write, :raw, :binary])
    :ok = :file.write(file, fixture_png("too_large.png"))
    {:ok, _} = :file.position(file, 26 * 1024 * 1024)
    :ok = :file.truncate(file)
    :ok = :file.close(file)
  end

  defp write_refused_image(path, :unsupported),
    do: File.write!(path, "BM" <> :binary.copy(<<0>>, 52))

  # The composer's prompt buffer: attaching or refusing an image edits it as well as the Editor.
  @spec prompt_buffer(EditorCase.editor_ctx()) :: pid()
  defp prompt_buffer(ctx), do: EditorCase.editor_state(ctx).workspace.agent_ui.panel.prompt_buffer

  @spec composer_marker_count(EditorCase.editor_ctx()) :: non_neg_integer()
  defp composer_marker_count(ctx) do
    ui = EditorCase.editor_state(ctx).workspace.agent_ui
    text = MingaEditor.Agent.PromptBuffer.input_text(ui)
    length(MingaAgent.DraftImages.live_ids(ui.panel.draft_images, text))
  end

  @spec composer_paste_count(EditorCase.editor_ctx()) :: non_neg_integer()
  defp composer_paste_count(ctx) do
    ui = EditorCase.editor_state(ctx).workspace.agent_ui
    length(ui.panel.pasted_blocks)
  end

  @spec seed_conversation_review(
          EditorCase.editor_ctx(),
          Path.t(),
          pid(),
          (String.t() -> [review_edit()]) | nil,
          boolean()
        ) :: :ok
  defp seed_conversation_review(_ctx, _file, _session, nil, _save?), do: :ok

  defp seed_conversation_review(ctx, file, session, edits, save?) do
    state =
      EditorCase.wait_until(ctx, fn state ->
        match?(
          %ConnectionSnapshot{target: %ConnectionTarget{session: ^session, session_id: id}}
          when is_binary(id),
          state.workspace.agent_ui.connection
        )
      end)

    id = UIState.task_id(state.workspace.agent_ui)
    {_, %{launched_from: launching}} = Windows.find_conversation(state.workspace.windows, id)
    %{content: {:buffer, buffer}} = Map.fetch!(state.workspace.windows.map, launching)
    ^file = Buffer.file_path(buffer)

    :ok = apply_review_edits(buffer, edits.(id))
    if save?, do: :ok = Buffer.save(buffer)
    :ok
  end

  @spec await_queue_contents!(EditorCase.editor_ctx(), [String.t()]) :: :ok
  defp await_queue_contents!(_ctx, []), do: :ok

  defp await_queue_contents!(ctx, expected) do
    EditorCase.wait_until(
      ctx,
      fn state ->
        case state.workspace.agent_ui.queue.contents do
          %{pending: pending} -> Enum.map(pending, & &1.preview) == expected
          _loading -> false
        end
      end,
      message: "expected the open conversation to display its seeded queue"
    )

    :ok
  end

  @spec isolated_project(Path.t() | nil, module(), pid()) :: {keyword(), [term()]}
  defp isolated_project(root, file_find_module, options) do
    id = make_ref()
    name = :"storyboard_project_#{System.unique_integer([:positive])}"

    project =
      ExUnit.Callbacks.start_supervised!(
        {Minga.Project,
         name: name,
         subscribe: false,
         options_server: options,
         command_frecency: %{},
         startup_directory: root,
         file_find_module: file_find_module},
        id: id
      )

    {[project_server: project], [id]}
  end

  @spec seed_file_picker(t(), pid() | nil, [String.t()] | nil) :: t()
  # `project_inventory: true` scans the fixture project for real, as the app does, and waits for the file list.
  @spec await_project_inventory(t(), GenServer.server() | nil, boolean() | nil) :: t()
  defp await_project_inventory(session, project, true) do
    EditorCase.wait_until(
      session.ctx,
      fn _state ->
        match?(
          %Minga.Project.WorkspaceSnapshot{rebuilding?: false, files: [_ | _]},
          Minga.Project.snapshot(project)
        )
      end,
      observe: [project],
      message: "expected the fixture project's file inventory"
    )

    session
  end

  defp await_project_inventory(session, _project, _no), do: session

  defp seed_file_picker(session, _project, nil), do: session

  defp seed_file_picker(%__MODULE__{ctx: ctx, root: root} = session, project, paths) do
    Enum.each(paths, fn path -> atomic_write!(Path.join(root, path), path <> "\n") end)
    %{rebuild_pid: worker} = Call.state(project)
    :ok = Minga.Project.SlowFileFind.complete(worker, {:ok, paths})

    EditorCase.wait_until(
      ctx,
      fn _state ->
        match?(
          %Minga.Project.WorkspaceSnapshot{rebuilding?: false},
          Minga.Project.snapshot(project)
        )
      end,
      observe: [project],
      message: "expected the file-list fixture inventory to be installed"
    )

    session
  end

  @doc """
  Waits until an open file's highlights are applied, after a key path opened one (`1` on the home).

  Returns at once when no file is open. `Minga.Test.Storyboard.Registry.drive/2` calls it after every reach. A session that renders also waits for the frame that shows the reached state, so the committed viewport `model/1` observes is the one the keys produced.
  """
  @spec settle(t()) :: t()
  def settle(%__MODULE__{ctx: ctx, parser: parser} = session) do
    settle_highlights(ctx, parser)
    if rendering?(ctx), do: await_rendered!(ctx)
    session
  end

  @spec rendering?(EditorCase.editor_ctx()) :: boolean()
  defp rendering?(%{rendering: :disabled}), do: false
  defp rendering?(_ctx), do: true

  @doc "Opens the project's file from the home with `1`, the way `edit.plain` is reached, and waits for its highlights."
  @spec open_file(t()) :: t()
  def open_file(%__MODULE__{ctx: ctx} = session) do
    session =
      case EditorCase.editor_state(ctx).workspace.launchpad do
        %{composer_focused?: true} -> press(session, "esc")
        _other -> session
      end

    session |> press("1") |> settle()
  end

  @spec seed_review(t(), [review_edit()], boolean() | nil) :: t()
  defp seed_review(session, [], _save?), do: session

  defp seed_review(session, edits, save?) do
    session = open_file(session)
    buffer = EditorCase.active_buffer(session.ctx)
    Enum.each(edits, &apply_drawn_edit(session.ctx, buffer, &1))
    if save?, do: :ok = Buffer.save(buffer)
    settle(session)
  end

  # Each edit moves the file's cursor, and the view follows the cursor only when a frame draws it, so where the view
  # stops depends on which cursor positions were drawn. An agent's edits arrive one at a time and each is drawn.
  # Without waiting for that frame, a render that happened to land between two edits moved the view in some runs only.
  # A session that never renders computes no view until it is read, so it sees only the last cursor.
  @spec apply_drawn_edit(EditorCase.editor_ctx(), pid(), review_edit()) :: :ok
  defp apply_drawn_edit(ctx, buffer, edit) do
    :ok = apply_review_edits(buffer, [edit])

    if rendering?(ctx) do
      version = Buffer.version(buffer)

      EditorCase.wait_until(ctx, &drawn?(&1, buffer, version),
        message: "expected the editor to draw the file after each review edit"
      )
    end

    :ok
  end

  @spec drawn?(MingaEditor.State.t(), pid(), non_neg_integer()) :: boolean()
  defp drawn?(state, buffer, version) do
    match?(
      %MingaEditor.Window{content: {:buffer, ^buffer}, render_cache: %{buffer_version: drawn}}
      when drawn >= version,
      MingaEditor.State.Windows.active_struct(state.workspace.windows)
    )
  end

  @spec seed_review_neighbor(t(), nil | {Path.t(), [review_edit()]}) :: t()
  defp seed_review_neighbor(session, nil), do: session

  defp seed_review_neighbor(%__MODULE__{ctx: ctx, root: root} = session, {relative, edits}) do
    path = Path.join(root, relative)

    buffer =
      ExUnit.Callbacks.start_supervised!(
        {Buffer, file_path: path, events_registry: ctx.events_registry},
        id: make_ref()
      )

    apply_review_edits(buffer, edits)

    retain_review_fixture(ctx, buffer)

    session
  end

  @spec seed_review_created(t(), nil | {Path.t(), String.t(), EditSource.t()}) :: t()
  defp seed_review_created(session, nil), do: session

  defp seed_review_created(%__MODULE__{ctx: ctx, root: root} = session, {relative, text, source}) do
    path = Path.join(root, relative)

    buffer =
      ExUnit.Callbacks.start_supervised!(
        {Buffer, file_path: path, allow_missing: true, events_registry: ctx.events_registry},
        id: make_ref()
      )

    {:ok, _receipt} =
      Buffer.conditional_mutate(buffer, :absent, {:create, text}, {:buffer, path}, source)

    retain_review_fixture(ctx, buffer)
    session
  end

  @spec seed_review_keep(t(), [{Path.t(), String.t(), non_neg_integer()}]) :: t()
  defp seed_review_keep(%__MODULE__{ctx: ctx, root: root} = session, keeps) do
    for {relative, task, line} <- keeps do
      path = Path.join(root, relative)
      state = EditorCase.editor_state(ctx)
      buffer = Enum.find(state.workspace.buffers.list, &(Buffer.file_path(&1) == path))
      {entries, _, _} = Buffer.task_review_entries(buffer, task)

      {_, offer, _, _} =
        Enum.find(entries, fn {_, _, ranges, _} ->
          Enum.any?(ranges, fn {{first, _}, _} -> first == line end)
        end)

      :ok = Buffer.decide_review(buffer, offer, :keep)
    end

    session
  end

  @spec retain_review_fixture(EditorCase.editor_ctx(), Buffer.t()) :: MingaEditor.State.t()
  defp retain_review_fixture(ctx, buffer) do
    Call.replace_state(ctx.editor, fn state ->
      buffers = MingaEditor.State.Buffers.add_background(state.workspace.buffers, buffer)
      %{state | workspace: MingaEditor.Session.State.set_buffers(state.workspace, buffers)}
    end)
  end

  @spec apply_review_edits(pid(), [review_edit()]) :: :ok
  defp apply_review_edits(buffer, edits) do
    Enum.each(edits, fn {position, length, text, source} ->
      {:ok, _version} =
        BufferProcess.replace_byte_range_if_version(
          buffer,
          Buffer.version(buffer),
          position,
          length,
          text,
          source
        )
    end)
  end

  @spec seed_home_fixture(t(), boolean() | :outside | nil) :: t()
  defp seed_home_fixture(session, true) do
    %{root: root, ctx: ctx} = session

    commit_date =
      DateTime.from_unix!(System.system_time(:second) - 7_500) |> DateTime.to_iso8601()

    # Run against a disposable repository, not the checkout or an invented status row.
    {_, 0} = System.cmd("git", ["init", "-b", "main"], cd: root)
    {_, 0} = System.cmd("git", ["add", "."], cd: root)

    # The fixture repository is disposable, so the developer's global hooks and signing stay out of it.
    {_, 0} =
      System.cmd(
        "git",
        [
          "-c",
          "user.name=Storyboard",
          "-c",
          "user.email=storyboard@example.invalid",
          "-c",
          "commit.gpgsign=false",
          "-c",
          "core.hooksPath=/dev/null",
          "commit",
          "-m",
          "Fixture"
        ],
        cd: root,
        env: [{"GIT_AUTHOR_DATE", commit_date}, {"GIT_COMMITTER_DATE", commit_date}]
      )

    relative = hd(@recent_files)
    File.write!(Path.join(root, relative), "\n# Local change\n", [:append])
    {:ok, branch} = Minga.Git.System.current_branch(root)
    {:ok, entries} = Minga.Git.System.status(root)
    {:ok, {_oid, _message, at}} = Minga.Git.System.head_commit_with_time(root)

    event = %Minga.Events.GitStatusEvent{
      git_root: root,
      branch: branch,
      entries: entries,
      ahead: 0,
      behind: 0,
      last_commit_at: at
    }

    send(ctx.editor, {:minga_event, :git_status_changed, event})
    seed_home_task(session)
  end

  defp seed_home_fixture(session, :outside), do: seed_home_task(session)
  defp seed_home_fixture(session, _other), do: session

  @spec seed_home_composer_image(t(), boolean() | nil) :: t()
  defp seed_home_composer_image(%__MODULE__{ctx: ctx, root: root} = session, true) do
    path = Path.join(root, "Screenshot.png")

    bytes =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8XcAAAAASUVORK5CYII="
      )

    image = %{
      path: path,
      bytes: bytes,
      media_type: "image/png",
      byte_size: byte_size(bytes),
      sha256: ""
    }

    Call.replace_state(ctx.editor, fn state ->
      home = state.workspace.launchpad
      offer = home.composer_image_offer
      {:ok, reading} = MingaEditor.State.Launchpad.begin_composer_image_drop(home, offer, 1, 1)

      {:ok, attached} =
        MingaEditor.State.Launchpad.finish_composer_image_drop(reading, offer, [image])

      %{state | workspace: MingaEditor.Session.State.set_launchpad(state.workspace, attached)}
    end)

    session
  end

  defp seed_home_composer_image(session, _), do: session

  @spec maybe_open_new_project_modal(t(), boolean() | nil) :: t()
  defp maybe_open_new_project_modal(%__MODULE__{ctx: ctx, root: root} = session, true) do
    target = Path.join(root, "pulse-cli")

    Call.replace_state(ctx.editor, fn state ->
      state
      |> MingaEditor.Commands.Project.execute(:project_new)
      |> MingaEditor.Handlers.GuiActionHandler.dispatch(
        {:surface_action_payload, 193, 1, "change", 0, 0, target}
      )
      |> MingaEditor.Renderer.render()
    end)

    session
  end

  defp maybe_open_new_project_modal(session, _other), do: session

  @spec maybe_seed_onboarding_ai(
          t(),
          :oauth_waiting | :oauth_failed | :gateway_verifying | :gateway_failed | nil
        ) :: t()
  defp maybe_seed_onboarding_ai(session, nil), do: session

  defp maybe_seed_onboarding_ai(%__MODULE__{ctx: ctx, root: root} = session, mode) do
    alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
    alias MingaEditor.Shell.Runtime
    alias MingaEditor.Shell.Traditional.State, as: ShellState
    alias MingaEditor.State.Onboarding

    config_path = Path.join(root, "config.exs")
    gui_settings_path = Path.join(root, "gui_settings.exs")

    Call.replace_state(ctx.editor, fn state ->
      opened =
        OnboardingCommands.open(state,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_settings_path,
          credential_opts: [path: Path.join(root, "credentials.json")],
          oauth_path: Path.join(root, "oauth.json"),
          loader_server: nil
        )

      updated =
        case opened.shell_runtime do
          %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}} = shell} = rt ->
            seeded =
              onb
              |> Onboarding.select_step(:ai)
              |> Map.put(:config_path_display, "~/.config/minga/config.exs")
              |> Map.put(:completed_steps, MapSet.new([:keys, :appearance]))
              |> Map.put(:cli_probe_ref, nil)
              |> Map.put(:apple_probe_ref, nil)
              |> Map.put(:apple_status, :unavailable)
              |> Map.put(:apple_reason, "Requires Apple Silicon on supported Mac")
              |> Map.put(:plugin_cli_statuses, %{
                claude_bridge: :missing,
                minga_antigravity: :missing
              })
              |> Onboarding.set_saved_api_keys([{"anthropic", "sk-ant-••••4f2a"}])
              |> seed_onboarding_ai_variant(mode)

            %{opened | shell_runtime: %{rt | state: %{shell | modal: {:onboarding, seeded}}}}

          _other ->
            opened
        end

      MingaEditor.Renderer.render(updated)
    end)

    session
  end

  @spec seed_onboarding_ai_variant(
          MingaEditor.State.Onboarding.t(),
          :oauth_waiting | :oauth_failed | :gateway_verifying | :gateway_failed
        ) :: MingaEditor.State.Onboarding.t()
  defp seed_onboarding_ai_variant(onb, :oauth_waiting) do
    MingaEditor.State.Onboarding.set_oauth_waiting(onb, make_ref())
  end

  defp seed_onboarding_ai_variant(onb, :oauth_failed) do
    ref = make_ref()

    onb
    |> MingaEditor.State.Onboarding.set_oauth_waiting(ref)
    |> MingaEditor.State.Onboarding.apply_oauth_result(ref, {:error, :timeout})
  end

  defp seed_onboarding_ai_variant(onb, :gateway_verifying) do
    onb
    |> MingaEditor.State.Onboarding.toggle_gateway(true)
    |> MingaEditor.State.Onboarding.set_gateway_name("work")
    |> MingaEditor.State.Onboarding.set_gateway_base_url("https://llm-proxy.company.internal/v1")
    |> MingaEditor.State.Onboarding.set_gateway_token("demo-token")
    |> MingaEditor.State.Onboarding.start_gateway_verify(make_ref())
  end

  defp seed_onboarding_ai_variant(onb, :gateway_failed) do
    ref = make_ref()

    draft =
      onb
      |> MingaEditor.State.Onboarding.toggle_gateway(true)
      |> MingaEditor.State.Onboarding.set_gateway_name("work")
      |> MingaEditor.State.Onboarding.set_gateway_base_url(
        "https://llm-proxy.company.internal/v1"
      )
      |> MingaEditor.State.Onboarding.set_gateway_token("demo-token")
      |> MingaEditor.State.Onboarding.start_gateway_verify(ref)

    MingaEditor.State.Onboarding.apply_gateway_verify_result(
      draft,
      ref,
      MingaEditor.State.Onboarding.gateway_draft_fingerprint(draft),
      {:error, "Could not verify /models (HTTP 401): check your bearer token and try again."}
    )
  end

  @spec maybe_seed_onboarding_integrations(t(), :no_harnesses | :invalid_ssh | nil) :: t()
  defp maybe_seed_onboarding_integrations(session, nil), do: session

  defp maybe_seed_onboarding_integrations(%__MODULE__{ctx: ctx, root: root} = session, mode) do
    alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
    alias MingaEditor.Shell.Runtime
    alias MingaEditor.Shell.Traditional.State, as: ShellState
    alias MingaEditor.State.Onboarding
    alias MingaEditor.State.Onboarding.Integrations

    config_path = Path.join(root, "config.exs")
    gui_settings_path = Path.join(root, "gui_settings.exs")

    Call.replace_state(ctx.editor, fn state ->
      opened =
        OnboardingCommands.open(state,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_settings_path,
          credential_opts: [path: Path.join(root, "credentials.json")],
          oauth_path: Path.join(root, "oauth.json"),
          loader_server: nil,
          probe_async?: false
        )

      updated =
        case opened.shell_runtime do
          %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}} = shell} = rt ->
            integrations =
              onb.integrations
              |> Map.put(:mcp_probe_ref, nil)
              |> Map.put(:harnesses, Integrations.default_harnesses())
              |> Integrations.set_mcp_mode(:read_only)
              |> seed_onboarding_integrations_variant(mode)

            seeded =
              onb
              |> Onboarding.select_step(:integrations)
              |> Map.put(:config_path_display, "~/.config/minga/config.exs")
              |> Map.put(:completed_steps, MapSet.new([:keys, :appearance, :ai]))
              |> Map.put(:cli_probe_ref, nil)
              |> Map.put(:apple_probe_ref, nil)
              |> Map.put(:apple_status, :unavailable)
              |> Map.put(:apple_reason, "Requires Apple Silicon on supported Mac")
              |> Map.put(:integrations, integrations)

            %{opened | shell_runtime: %{rt | state: %{shell | modal: {:onboarding, seeded}}}}

          _other ->
            opened
        end

      MingaEditor.Renderer.render(updated)
    end)

    session
  end

  @spec seed_onboarding_integrations_variant(
          MingaEditor.State.Onboarding.Integrations.t(),
          :no_harnesses | :invalid_ssh
        ) :: MingaEditor.State.Onboarding.Integrations.t()
  defp seed_onboarding_integrations_variant(integrations, :no_harnesses), do: integrations

  defp seed_onboarding_integrations_variant(integrations, :invalid_ssh) do
    MingaEditor.State.Onboarding.Integrations.set_remote_draft(
      integrations,
      "not a valid host!!"
    )
  end

  @spec maybe_seed_onboarding_extras(
          t(),
          :running | :failed | :saved_for_next_launch | :success | nil
        ) :: t()
  defp maybe_seed_onboarding_extras(session, nil), do: session

  defp maybe_seed_onboarding_extras(%__MODULE__{ctx: ctx, root: root} = session, mode) do
    alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
    alias MingaEditor.Shell.Runtime
    alias MingaEditor.Shell.Traditional.State, as: ShellState
    alias MingaEditor.State.Onboarding
    alias MingaEditor.State.Onboarding.Integrations

    config_path = Path.join(root, "config.exs")
    gui_settings_path = Path.join(root, "gui_settings.exs")

    Call.replace_state(ctx.editor, fn state ->
      opened =
        OnboardingCommands.open(state,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_settings_path,
          credential_opts: [path: Path.join(root, "credentials.json")],
          oauth_path: Path.join(root, "oauth.json"),
          loader_server: nil,
          probe_async?: false
        )

      updated =
        case opened.shell_runtime do
          %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}} = shell} = rt ->
            integrations =
              onb.integrations
              |> Map.put(:mcp_probe_ref, nil)
              |> Integrations.set_mcp_mode(:read_only)

            {finish, tasks, selected_plugins, config_saved?} =
              seed_onboarding_extras_variant(mode, onb.selected_plugins)

            extras = %{
              onb.extras
              | install_cli?: true,
                cli_already_installed?: false,
                cli_probe_ref: nil,
                cli_status_note: "",
                sandbox_enabled?: true,
                sandbox_available?: true,
                sandbox_probe_ref: nil,
                sandbox_status_note: "",
                finish_tasks: tasks
            }

            seeded =
              onb
              |> Onboarding.select_step(:extras)
              |> Map.put(:config_path_display, "~/.config/minga/config.exs")
              |> Map.put(:completed_steps, MapSet.new([:keys, :appearance, :ai, :integrations]))
              |> Map.put(:cli_probe_ref, nil)
              |> Map.put(:apple_probe_ref, nil)
              |> Map.put(:apple_status, :unavailable)
              |> Map.put(:apple_reason, "Requires Apple Silicon on supported Mac")
              |> Map.put(:selected_plugins, selected_plugins)
              |> Map.put(:integrations, integrations)
              |> Map.put(:extras, extras)
              |> Map.put(:finish, finish)
              |> Map.put(:config_saved?, config_saved?)

            %{opened | shell_runtime: %{rt | state: %{shell | modal: {:onboarding, seeded}}}}

          _other ->
            opened
        end

      MingaEditor.Renderer.render(updated)
    end)

    session
  end

  @spec seed_onboarding_extras_variant(
          :running | :failed | :saved_for_next_launch | :success,
          MapSet.t(atom())
        ) ::
          {map(), [Minga.RenderModel.UI.Onboarding.FinishTask.t()], MapSet.t(atom()), boolean()}
  defp seed_onboarding_extras_variant(:running, selected) do
    alias Minga.RenderModel.UI.Onboarding.FinishResult
    alias Minga.RenderModel.UI.Onboarding.FinishTask

    finish = %FinishResult{
      phase: :running,
      apply_outcome: :pending,
      status_text: "Applying setup…",
      recovery_text: "",
      restart_summary: "",
      can_retry?: false,
      can_open_home?: false,
      can_continue_to_home?: false
    }

    tasks = [
      %FinishTask{id: "save_config", label: "Save config.exs", status: :done, detail: ""},
      %FinishTask{id: "apply_config", label: "Apply settings", status: :done, detail: ""},
      %FinishTask{
        id: "mcp_harnesses",
        label: "Register MCP (:read_only)",
        status: :running,
        detail: ""
      },
      %FinishTask{
        id: "cli_launcher",
        label: "Link minga CLI into PATH",
        status: :pending,
        detail: ""
      },
      %FinishTask{
        id: "extensions",
        label: "Save extensions",
        status: :pending,
        detail: ""
      }
    ]

    {finish, tasks, MapSet.put(selected, :minga_git_extended), false}
  end

  defp seed_onboarding_extras_variant(:failed, selected) do
    alias Minga.RenderModel.UI.Onboarding.FinishResult
    alias Minga.RenderModel.UI.Onboarding.FinishTask

    finish = %FinishResult{
      phase: :failed,
      apply_outcome: :partially_applied,
      status_text: "Setup saved; minga CLI install failed",
      recovery_text: "Choose Retry failed after granting write access, or continue to Home.",
      restart_summary: "",
      can_retry?: true,
      can_open_home?: false,
      can_continue_to_home?: true
    }

    tasks = [
      %FinishTask{id: "save_config", label: "Save config.exs", status: :done, detail: ""},
      %FinishTask{id: "apply_config", label: "Apply settings", status: :done, detail: ""},
      %FinishTask{
        id: "extensions",
        label: "Save extensions",
        status: :saved_for_next_launch,
        detail: "Saved for next launch"
      },
      %FinishTask{
        id: "mcp_harnesses",
        label: "Register MCP (:read_only)",
        status: :done,
        detail: ""
      },
      %FinishTask{
        id: "ssh_bootstrap",
        label: "Bootstrap remote hosts",
        status: :background,
        detail: "Continuing in background"
      },
      %FinishTask{
        id: "cli_launcher",
        label: "Link minga CLI into PATH",
        status: :failed,
        detail: "Permission denied writing /usr/local/bin/minga (needs write access or sudo)"
      }
    ]

    {finish, tasks, MapSet.put(selected, :minga_git_extended), true}
  end

  defp seed_onboarding_extras_variant(:saved_for_next_launch, selected) do
    alias Minga.RenderModel.UI.Onboarding.FinishResult
    alias Minga.RenderModel.UI.Onboarding.FinishTask

    finish = %FinishResult{
      phase: :completed,
      apply_outcome: :saved_for_next_launch,
      status_text: "Saved for next launch",
      recovery_text: "",
      restart_summary: "Restart Minga to activate GitExtended before opening a repository.",
      can_retry?: false,
      can_open_home?: true,
      can_continue_to_home?: false
    }

    tasks = [
      %FinishTask{id: "save_config", label: "Save config.exs", status: :done, detail: ""},
      %FinishTask{id: "apply_config", label: "Apply settings", status: :done, detail: ""},
      %FinishTask{
        id: "extensions",
        label: "Save extensions",
        status: :saved_for_next_launch,
        detail: "Saved for next launch"
      },
      %FinishTask{
        id: "cli_launcher",
        label: "Link minga CLI into PATH",
        status: :done,
        detail: ""
      }
    ]

    {finish, tasks, MapSet.put(selected, :minga_git_extended), true}
  end

  defp seed_onboarding_extras_variant(:success, selected) do
    alias Minga.RenderModel.UI.Onboarding.FinishResult
    alias Minga.RenderModel.UI.Onboarding.FinishTask

    finish = %FinishResult{
      phase: :completed,
      apply_outcome: :applied,
      status_text: "Setup saved",
      recovery_text: "",
      restart_summary: "",
      can_retry?: false,
      can_open_home?: true,
      can_continue_to_home?: false
    }

    tasks = [
      %FinishTask{id: "save_config", label: "Save config.exs", status: :done, detail: ""},
      %FinishTask{id: "apply_config", label: "Apply settings", status: :done, detail: ""},
      %FinishTask{
        id: "cli_launcher",
        label: "Link minga CLI into PATH",
        status: :done,
        detail: ""
      }
    ]

    {finish, tasks, selected, true}
  end

  @doc "Sanitizes onboarding Storyboard fixtures so paths display `~/.config/minga/config.exs` and Apple Intelligence settles to unavailable."
  @spec normalize_onboarding_fixture(t(), String.t()) :: t()
  def normalize_onboarding_fixture(%__MODULE__{ctx: ctx} = session, scenario_name) do
    if String.starts_with?(scenario_name, "start.onboarding.") do
      alias MingaEditor.Shell.Runtime
      alias MingaEditor.Shell.Traditional.State, as: ShellState
      alias MingaEditor.State.Onboarding

      Call.replace_state(ctx.editor, fn state ->
        updated =
          case state.shell_runtime do
            %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}} = shell} = rt ->
              extras = %{
                onb.extras
                | cli_probe_ref: nil,
                  cli_already_installed?: false,
                  cli_status_note: "",
                  sandbox_probe_ref: nil,
                  sandbox_available?: true,
                  sandbox_status_note: ""
              }

              settled =
                onb
                |> Map.put(:config_path_display, "~/.config/minga/config.exs")
                |> Map.put(:apple_probe_ref, nil)
                |> Map.put(:apple_status, :unavailable)
                |> Map.put(:apple_reason, "Requires Apple Silicon on supported Mac")
                |> Map.put(:extras, extras)

              %{state | shell_runtime: %{rt | state: %{shell | modal: {:onboarding, settled}}}}

            _other ->
              state
          end

        MingaEditor.Renderer.render(updated)
      end)
    end

    session
  end

  @spec seed_home_task(t()) :: t()
  defp seed_home_task(%{root: root, ctx: ctx} = session) do
    {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)
    pid = start_fixture_session()
    id = "home-local-task"
    connection = fixture_connection(pid, id)
    Call.replace_state(pid, &Map.put(&1, :connection, connection))

    Call.replace_state(ctx.editor, fn state ->
      ui = UIState.project_connection(state.workspace.agent_ui, connection)

      state
      |> Conversations.open(Conversation.new(id, ui, canonical_root) |> Conversation.attach(pid))
      |> TaskWorkflow.follow(pid, session_id: id, title: "Update the project notes")
      |> TaskWorkflow.observe(pid, {:connection_changed, connection})
      |> TaskWorkflow.observe(pid, {:status_changed, :thinking})
      |> MingaEditor.Renderer.render()
    end)

    session
  end

  @spec seed_review_task(t(), keyword() | nil) :: t()
  defp seed_review_task(session, nil), do: session

  defp seed_review_task(%__MODULE__{ctx: ctx} = session, options) do
    session = if EditorCase.active_window_buffer(ctx), do: session, else: open_file(session)
    session = %{session | home_window: window_id(session)}
    task = Keyword.fetch!(options, :id)
    title = Keyword.fetch!(options, :title)
    pid = start_fixture_session()
    connection = fixture_connection(pid, task)
    Call.replace_state(pid, &Map.put(&1, :connection, connection))

    Call.replace_state(ctx.editor, fn state ->
      ui = UIState.project_connection(state.workspace.agent_ui, connection)

      state =
        state
        |> Conversations.open(Conversation.new(task, ui) |> Conversation.attach(pid))
        |> TaskWorkflow.follow(pid, session_id: task, title: title)
        |> TaskWorkflow.observe(pid, {:connection_changed, connection})
        |> Workflow.install_agent_ui(ui)

      if options[:completed?] do
        state
        |> TaskWorkflow.observe(pid, {:status_changed, :thinking})
        |> TaskWorkflow.observe(pid, {:status_changed, :idle})
      else
        state
      end
    end)

    if Keyword.get(options, :open?, false) do
      session = press(session, "SPC a r")

      EditorCase.wait_until(ctx, &(TaskReviewWorkflow.focused(&1) != nil),
        message: "expected the task review split to open"
      )

      session
    else
      session
    end
  end

  @spec seed_extra_review_task(t(), keyword()) :: t()
  defp seed_extra_review_task(%__MODULE__{ctx: ctx} = session, options) do
    task = Keyword.fetch!(options, :id)
    title = Keyword.fetch!(options, :title)
    pid = start_fixture_session()
    connection = fixture_connection(pid, task)
    Call.replace_state(pid, &Map.put(&1, :connection, connection))

    Call.replace_state(ctx.editor, fn state ->
      ui = UIState.project_connection(state.workspace.agent_ui, connection)

      state
      |> Conversations.open(Conversation.new(task, ui) |> Conversation.attach(pid))
      |> TaskWorkflow.follow(pid, session_id: task, title: title)
      |> TaskWorkflow.observe(pid, {:connection_changed, connection})
      |> TaskWorkflow.observe(pid, {:status_changed, :thinking})
    end)

    session
  end

  @spec fixture_connection(pid(), String.t()) :: ConnectionSnapshot.t()
  defp fixture_connection(pid, id) do
    %ConnectionSnapshot{
      target: ConnectionTarget.new(pid, id, nil, make_ref()),
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }
  end

  @spec start_fixture_session() :: pid()
  defp start_fixture_session do
    ExUnit.Callbacks.start_supervised!({StubServer, []}, id: make_ref())
  end

  # The project home's reads are fixed so every machine shows the same home: the start file is recent file 1.
  @spec home_opts(:project | :folder | :outside, Path.t(), String.t(), boolean()) :: keyword()
  defp home_opts(:outside, _root, _file_name, true),
    do: [
      place: :outside,
      recents: [],
      git: nil,
      launch_directory: System.user_home!(),
      project_visits: []
    ]

  defp home_opts(:project, _root, file_name, _no_projects?),
    do: [
      place: :project,
      recents: [file_name | @recent_files -- [file_name]],
      git: nil,
      projects: []
    ]

  defp home_opts(:folder, _root, _file_name, _no_projects?),
    do: [place: :folder, recents: [], git: nil, projects: []]

  defp home_opts(:outside, root, _file_name, false) do
    {:ok, root} = Minga.Project.Root.canonical_path(root)
    previous = Path.join(Path.dirname(root), Path.basename(root) <> "-previous")
    older = Path.join(Path.dirname(root), Path.basename(root) <> "-older")
    File.mkdir_p!(previous)
    File.mkdir_p!(older)
    now = System.system_time(:second)

    [
      place: :outside,
      recents: [],
      git: nil,
      launch_directory: System.user_home!(),
      project_visits: [{root, now}, {previous, now - 90_000}, {older, now - 7 * 86_400}]
    ]
  end

  @spec fixture_hosts(nil | [String.t()] | {:hosts, atom()}, Path.t()) ::
          {keyword(), RemoteScene.hosts_hold() | nil, [term()]}
  defp fixture_hosts(nil, _root), do: {[], nil, []}

  defp fixture_hosts({:hosts, phase}, _root) do
    child = {:storyboard_hosts, make_ref()}
    reads = :atomics.new(1, [])

    studio = %{
      name: "studio",
      node: :"minga@studio.example",
      cookie: :storyboard_private_cookie_0123456789
    }

    {hold, hold_children} = RemoteScene.hold_hosts(phase)
    ready = {:ok, [studio]}

    load = fn ->
      case {phase, :atomics.add_get(reads, 1, 1)} do
        {:unavailable, 1} -> {:error, :timeout}
        {:stale, 2} -> {:error, :timeout}
        {:pending, 1} -> with :ok <- RemoteScene.await_hosts_release(hold), do: ready
        {:refreshing, 2} -> with :ok <- RemoteScene.await_hosts_release(hold), do: ready
        _ -> ready
      end
    end

    manager =
      ExUnit.Callbacks.start_supervised!(
        {Minga.Distribution.ConnectionManager, name: nil, load_fun: load, timeout: 60_000},
        id: child
      )

    {[connection_manager: manager], hold, [child | hold_children]}
  end

  defp fixture_hosts(names, root) do
    child = {:storyboard_hosts, make_ref()}
    path = Path.join(root, ".storyboard-servers.exs")

    entries =
      Enum.map(names, fn name ->
        %{
          name: name,
          node: :"minga@#{name}.example",
          cookie: :storyboard_private_cookie_0123456789
        }
      end)

    File.write!(path, inspect(entries))

    manager =
      ExUnit.Callbacks.start_supervised!(
        {Minga.Distribution.ConnectionManager, name: nil, config_path: path},
        id: child
      )

    {[connection_manager: manager], nil, [child]}
  end

  @spec restored_opts(boolean() | :remote, Path.t(), Path.t()) :: keyword()
  defp restored_opts(false, _root, _file), do: []

  defp restored_opts(mode, root, file) do
    sessions = Path.join(root, ".storyboard-sessions-#{System.unique_integer([:positive])}")
    {line, col} = @default_cursor
    pane = %Minga.Session.Pane{file: file, cursor_line: line, cursor_col: col}

    other =
      if mode == :remote do
        %Minga.Session.Pane{
          session_id: "plan-limit",
          server_name: "studio",
          endpoint: "minga@studio.example",
          launcher_pane: 0,
          last_seen_event_id: 37
        }
      else
        %{pane | cursor_line: 0}
      end

    snapshot = %Minga.Session.Snapshot{
      version: Minga.Session.Snapshot.current_version(),
      project_root: root,
      buffers: [%Minga.Session.BufferEntry{file: file, cursor_line: line, cursor_col: col}],
      active_file: file,
      layout: {:split, :vertical, {:pane, pane}, {:pane, other}, 0},
      active_pane: if(mode == :remote, do: 1, else: 0)
    }

    :ok = Minga.Session.save(snapshot, session_dir: sessions, project_root: root)
    [session_dir: sessions]
  end

  @spec await_restore!(EditorCase.editor_ctx(), boolean()) :: :ok
  defp await_restore!(_ctx, false), do: :ok

  defp await_restore!(ctx, true) do
    EditorCase.wait_until(ctx, &match?([_ | _], &1.workspace.buffers.list),
      message: "the storyboard session was not restored"
    )

    :ok
  end

  # The Editor names the task and fills its transcript when it hears the Session's
  # messages changed; wait for that, so every theme's frame starts from the same state.
  @spec await_transcript!(EditorCase.editor_ctx(), pid()) :: map()
  defp await_transcript!(ctx, session) do
    expected = length(MingaAgent.Session.messages(session))

    EditorCase.wait_until(
      ctx,
      fn state ->
        MingaEditor.Agent.UIState.TranscriptProjection.source_count(
          state.workspace.agent_ui.panel.transcript
        ) == expected
      end,
      message: "expected the Editor to hold the storyboard conversation's transcript"
    )
  end

  # The fixture's model leaves the other three children working. Observe the first child's real report before checking its editor projection, so a slow reader does not spend the UI wait budget on provider work.
  @spec run_peek_turn(EditorCase.editor_ctx(), pid(), conversation()) ::
          {GenServer.server(), MingaEditor.Agent.Tasks.Subagent.identity()}
  defp run_peek_turn(ctx, parent, conversation) do
    :ok = MingaAgent.Session.subscribe(parent)
    relay_children!(ctx, parent)

    try do
      run_turn(ctx, parent, conversation)
      child = await_peek_report!(parent)
      await_peek_fanout!(ctx, parent, child)
    after
      :ok = MingaAgent.Session.unsubscribe(parent)
    end
  end

  # The fixture's SessionManager announces each child on the global event bus, as in the app, but the test editor listens on its own registry. Forward this parent's children to it.
  @spec relay_children!(EditorCase.editor_ctx(), pid()) :: :ok
  defp relay_children!(ctx, parent) do
    owner = self()

    ExUnit.Callbacks.start_supervised!(
      {Task,
       fn ->
         :ok = Minga.Events.subscribe(:background_subagent_started)
         send(owner, {:storyboard_child_relay, parent})
         relay_children(ctx.editor, parent)
       end},
      id: {:storyboard_child_relay, parent}
    )

    receive do
      {:storyboard_child_relay, ^parent} -> :ok
    after
      wait_timeout() -> raise ExUnit.AssertionError, message: "the child relay did not subscribe"
    end
  end

  @spec relay_children(pid(), pid()) :: no_return()
  defp relay_children(editor, parent) do
    receive do
      {:minga_event, :background_subagent_started, %{parent_pid: ^parent}} = event ->
        send(editor, event)

      _other ->
        :ok
    end

    relay_children(editor, parent)
  end

  # Returns the id the parent knows the reporting child by, which the peek names it with.
  @spec await_peek_report!(pid()) :: String.t()
  defp await_peek_report!(parent) do
    receive do
      {:agent_event, ^parent, {:child_agent_settled, session_id, :completed, _answer}} ->
        Enum.find_value(MingaAgent.Session.children(parent), fn
          %{session_id: ^session_id, id: id} -> id
          _other -> nil
        end)

      {:agent_event, ^parent, {:child_agent_settled, _session_id, outcome, answer}} ->
        raise ExUnit.AssertionError,
          message: "Fixture subagent #{outcome}: #{inspect(answer)}"
    after
      wait_timeout() ->
        raise ExUnit.AssertionError,
          message: "No subagent reported: #{inspect(MingaAgent.Session.messages(parent))}"
    end
  end

  # How many of the parent's children the editor follows, and how many of those it shows working. Each child's start
  # reaches the editor through the relay apart from the first report, so the scene waits for the other three as well.
  @spec peek_children_working(MingaEditor.State.t(), pid()) ::
          {non_neg_integer(), non_neg_integer()}
  defp peek_children_working(state, parent) do
    children =
      for %{item: %MingaEditor.Agent.Tasks.Entry{parent: ^parent} = entry} <-
            MingaEditor.Agent.Tasks.tree(state.agent_connection.tasks),
          do: MingaEditor.Agent.Tasks.Entry.state(entry)

    {length(children), Enum.count(children, &(&1 == :working))}
  end

  @spec await_peek_fanout!(EditorCase.editor_ctx(), pid(), String.t()) ::
          {GenServer.server(), MingaEditor.Agent.Tasks.Subagent.identity()}
  defp await_peek_fanout!(ctx, parent, child) do
    id = MingaAgent.Session.session_id(parent)
    token = MingaEditor.Agent.Tasks.Subagent.action_token({id, child})
    manager = EditorCase.editor_state(ctx).agent_connection.session_manager

    ExUnit.Callbacks.on_exit({__MODULE__, id}, fn ->
      if Process.alive?(manager), do: MingaAgent.SessionManager.stop_session(manager, id)
    end)

    EditorCase.wait_until(
      ctx,
      fn state ->
        case MingaEditor.RenderModel.UI.SubagentPeekBuilder.capture(state) do
          {%{
             steps: [
               {_scout, _, "Review the remote-host indicator at a narrow chat width.", "Working"},
               {_batch, ^token, "4 subagents", "Working · 1 of 4 reports in"}
             ]
           }, nil} ->
            peek_children_working(state, parent) == {5, 4}

          _not_ready ->
            false
        end
      end,
      message:
        "expected the working scout, the batch's first report, and its other three children working"
    )

    {manager, {id, child}}
  rescue
    error in ExUnit.AssertionError ->
      snapshot = MingaAgent.Session.editor_snapshot(parent)
      messages = MingaAgent.Session.messages(parent)
      state = EditorCase.editor_state(ctx)
      projection = MingaEditor.RenderModel.UI.SubagentPeekBuilder.capture(state)

      reraise %{
                error
                | message:
                    "#{error.message}\nParent status: #{inspect(snapshot.status)}\n" <>
                      "Peek offers: #{inspect(projection)}\nLast messages: #{inspect(Enum.take(messages, -8))}"
              },
              __STACKTRACE__
  end

  @spec run_verified_source_turn(EditorCase.editor_ctx(), pid(), conversation()) :: :ok
  defp run_verified_source_turn(ctx, session, conversation) do
    options_server = EditorCase.editor_state(ctx).interaction.options_server
    {:ok, _} = Minga.Config.Options.set(options_server, :agent_tool_approval, :destructive)
    :ok = MingaAgent.Session.send_prompt(session, conversation[:prompt])

    EditorCase.wait_until(
      ctx,
      fn _state ->
        match?(%{pending_approval: %{target: _}}, MingaAgent.Session.editor_snapshot(session))
      end,
      observe: [session],
      message: "expected the real conditional edit's approval request"
    )

    %{pending_approval: %{target: target} = approval} =
      MingaAgent.Session.editor_snapshot(session)

    if conversation[:turn] == :completed do
      :ok = MingaAgent.Session.respond_to_approval(session, target, :approve)

      EditorCase.wait_until(
        ctx,
        fn state ->
          agent_status(state) == :idle and
            Enum.any?(MingaAgent.Session.messages(session), fn
              {:tool_call, %MingaAgent.ToolCall{source: source}} when not is_nil(source) -> true
              _other -> false
            end)
        end,
        observe: [session],
        message: "expected the real completed edit to retain its verified source"
      )
    else
      EditorCase.wait_for_agent_approval(ctx, session, approval)
    end

    :ok
  rescue
    error in ExUnit.AssertionError ->
      snapshot = MingaAgent.Session.editor_snapshot(session)
      messages = MingaAgent.Session.messages(session)

      reraise %{
                error
                | message:
                    "#{error.message}\nSession status: #{inspect(snapshot.status)}\n" <>
                      "Last messages: #{inspect(Enum.take(messages, -8))}"
              },
              __STACKTRACE__
  end

  @spec run_question_turn(EditorCase.editor_ctx(), pid(), conversation()) :: :ok
  defp run_question_turn(ctx, session, conversation) do
    :ok = MingaAgent.Session.send_prompt(session, conversation[:prompt])

    EditorCase.wait_until(
      ctx,
      fn state ->
        agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

        case agent.pending_question do
          %MingaEditor.Agent.PendingQuestion{session: ^session} ->
            true

          _other ->
            false
        end
      end,
      message: "expected the real Native ask_user invocation to reach the question card"
    )

    # Exercise intentional answers without waiting for the real-time key guard.
    Call.replace_state(ctx.editor, fn state ->
      alias MingaEditor.State.Agent, as: AgentState
      agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
      %{target: target, question: question} = agent.pending_question

      agent =
        agent
        |> AgentState.retire_question(session, target)
        |> AgentState.project_question(
          session,
          {target, question},
          System.monotonic_time(:millisecond) - 300
        )

      Workflow.install_agent_state(state, agent)
    end)

    :ok
  end

  @spec run_tasks_approval_turn(EditorCase.editor_ctx(), pid(), conversation()) :: :ok
  defp run_tasks_approval_turn(ctx, session, conversation) do
    # Admit a real background task from a different remembered conversation through the Tasks owner.
    source = MingaAgent.Session.session_id(session)
    ^source = EditorCase.editor_state(ctx).last_conversation
    goal = conversation[:prompt]

    # This scenario asserts approval-card behavior, so opt into the beta explicitly.
    options_server = EditorCase.editor_state(ctx).interaction.options_server
    {:ok, _} = Minga.Config.Options.set(options_server, :agent_tool_approval, :destructive)

    Call.replace_state(ctx.editor, fn state ->
      {next, _row, _conversation} =
        TaskWorkflow.admit(state, goal, model: UIState.model_selection(state.workspace.agent_ui))

      next
    end)

    state =
      EditorCase.wait_until(
        ctx,
        fn state ->
          Enum.any?(Tasks.tree(state.agent_connection.tasks), fn
            %{
              item: %TaskEntry{
                title: ^goal,
                pid: pid,
                approval: %MingaEditor.Agent.PendingApproval{}
              }
            } ->
              pid != session

            _other ->
              false
          end)
        end,
        message: "expected the new background task to ask for edit approval"
      )

    ^source = state.last_conversation
    %{surface: :editor} = MingaEditor.FocusOwner.derive(state)
    :ok
  end

  @spec run_turn(EditorCase.editor_ctx(), pid(), conversation()) :: :ok
  defp run_turn(ctx, session, conversation) do
    case conversation[:turn] do
      :idle ->
        :ok

      {:provider_failure, _reason} ->
        :ok = MingaAgent.Session.send_prompt(session, conversation[:prompt])

        EditorCase.wait_until(ctx, &(agent_status(&1) == :error),
          observe: [session],
          message: "expected the provider to reject the storyboard conversation's prompt"
        )

        :ok

      turn when turn in [:working, :stopping, :stopped, :completed] ->
        if conversation[:send_from_composer?] do
          prompt = conversation[:prompt]

          EditorCase.wait_until(
            ctx,
            &match?(%{request: {:ready, _, _}}, &1.workspace.agent_ui.draft_save),
            message: "expected the saved composer to finish loading"
          )

          Call.replace_state(ctx.editor, fn state ->
            ui = UIState.set_model_name(state.workspace.agent_ui, "openai:test-model")
            MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
          end)

          EditorCase.send_keys_sync(ctx, prompt <> "<CR>")

          EditorCase.wait_until(
            ctx,
            &(prompt in &1.workspace.agent_ui.panel.prompt_history),
            message: "expected the composer to record the sent prompt in history"
          )
        else
          :ok = MingaAgent.Session.send_prompt(session, conversation[:prompt] || "Keep going")
        end

        await_working!(ctx)
        %{stop_target: {_, request}} = MingaAgent.Session.editor_snapshot(session)

        for event <- conversation[:turn_events] do
          send(session, {:agent_provider_event, request, event})
        end

        # A call to the Session observes all events just sent by this process
        # before stopping or queuing; none of these events invokes a provider.
        _ = MingaAgent.Session.editor_snapshot(session)

        for text <- conversation[:queue] do
          {:queued, :follow_up} = MingaAgent.Session.queue_follow_up(session, text)
        end

        if turn == :completed, do: finish_turn!(ctx, session, conversation[:reply]), else: :ok
    end
  end

  # The held request keeps the turn running, so the Session queues the new level for the next request.
  @spec run_thinking_change_turn(EditorCase.editor_ctx(), pid(), conversation()) :: :ok
  defp run_thinking_change_turn(ctx, session, conversation) do
    :ok = MingaAgent.Session.send_prompt(session, conversation[:prompt])
    await_working!(ctx)
    :queued = MingaAgent.Session.set_thinking_level(session, conversation[:thinking_change])

    EditorCase.wait_until(
      ctx,
      &(MingaEditor.Agent.UIState.queued_model_selection(&1.workspace.agent_ui) != nil),
      message: "expected the editor to show the thinking change waiting for the next request"
    )

    :ok
  end

  @spec finish_turn!(EditorCase.editor_ctx(), pid(), String.t() | nil) :: :ok
  defp finish_turn!(ctx, session, nil) do
    :ok = Minga.Test.SessionSlowMockProvider.proceed(MingaAgent.Session.get_provider(session))

    EditorCase.wait_until(ctx, &(agent_status(&1) == :idle),
      message: "expected the storyboard conversation to finish its turn"
    )

    :ok
  end

  defp finish_turn!(ctx, session, reply) when is_binary(reply) do
    %{stop_target: {_, request}} = MingaAgent.Session.editor_snapshot(session)

    send(
      session,
      {:agent_provider_event, request, %MingaAgent.Event.TextDelta{delta: "\n\n" <> reply}}
    )

    :ok =
      Minga.Test.SessionSlowMockProvider.proceed(MingaAgent.Session.get_provider(session), reply)

    EditorCase.wait_until(ctx, &(agent_status(&1) == :idle),
      message: "expected the storyboard conversation to finish its turn"
    )

    :ok
  end

  @spec start_stopping_turn!(EditorCase.editor_ctx(), pid()) :: :ok
  defp start_stopping_turn!(ctx, session) do
    %{stop_target: {_, _} = target} = MingaAgent.Session.editor_snapshot(session)

    Call.replace_state(ctx.editor, fn state ->
      request = %MingaEditor.Agent.TurnRequest{
        token: make_ref(),
        transport: :unsent,
        conversation: MingaEditor.Agent.DraftWorkflow.front_owner(state),
        session: session,
        work: {:stop, target}
      }

      MingaEditor.State.track_agent_turn_request(state, request)
    end)

    EditorCase.wait_until(
      ctx,
      &MingaEditor.Agent.TurnRequest.stopping?(&1, session, target),
      message: "expected the storyboard conversation to hold an in-flight stop request"
    )

    :ok
  end

  @spec stop_turn!(EditorCase.editor_ctx(), pid()) :: :ok
  defp stop_turn!(ctx, session) do
    %{stop_target: {_, _} = target} = MingaAgent.Session.editor_snapshot(session)
    :ok = MingaAgent.Session.stop_turn(session, target)

    EditorCase.wait_until(ctx, &(agent_status(&1) == :stopped),
      message: "expected the storyboard conversation to stop"
    )

    :ok
  end

  @spec await_working!(EditorCase.editor_ctx()) :: map()
  defp await_working!(ctx) do
    EditorCase.wait_until(ctx, &(agent_status(&1) in [:thinking, :tool_executing]),
      message: "expected the storyboard conversation to be working"
    )
  end

  @spec await_conversation_session!(EditorCase.editor_ctx()) :: pid()
  defp await_conversation_session!(ctx) do
    state =
      EditorCase.wait_until(
        ctx,
        fn state ->
          session = MingaEditor.State.Conversations.session(state)

          is_pid(session) and
            match?(
              %{connection: %{provider_phase: :running, target: %{session: ^session}}},
              state.workspace.agent_ui
            )
        end,
        message: "expected SPC a v to start the storyboard conversation's session"
      )

    MingaEditor.State.Conversations.session(state)
  end

  @spec agent_status(map()) :: atom()
  defp agent_status(state),
    do: MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state).runtime.status

  @spec install_minga_status(
          EditorCase.editor_ctx(),
          String.t(),
          Minga.Design.Tokens.agent_status()
          | {Minga.Design.Tokens.agent_status(), :in_file}
          | nil
        ) :: :ok
  defp install_minga_status(_ctx, _file, nil), do: :ok

  defp install_minga_status(%{editor: editor} = ctx, file, minga) do
    {status, changed_file} =
      case minga do
        {status, :in_file} -> {status, file}
        status -> {status, nil}
      end

    connection =
      case EditorCase.editor_state(ctx).workspace.agent_ui.connection do
        %ConnectionSnapshot{} = connection ->
          connection

        nil ->
          pid = start_fixture_session()
          fixture_connection(pid, FakeTaskSession.approval(pid).target.session_id)
      end

    %ConnectionTarget{session: pid, session_id: id} = connection.target
    {raw_status, display_status, pending} = fixture_status(status, pid, id)

    Call.replace_state(pid, fn snapshot ->
      Map.merge(snapshot, %{
        connection: connection,
        status: raw_status,
        display_status: display_status,
        pending_approval: pending
      })
    end)

    Call.replace_state(editor, fn state ->
      ui = UIState.project_connection(state.workspace.agent_ui, connection)
      ui = record_fixture_file(ui, id, changed_file)

      state
      |> Conversations.open(Conversation.new(id, ui) |> Conversation.attach(pid))
      |> Conversations.remember(id)
      |> TaskWorkflow.follow(pid, session_id: id)
      |> Workflow.install_agent_ui(ui)
    end)

    send(editor, {:agent_event, pid, {:status_changed, raw_status}})
    if pending, do: send(editor, {:agent_event, pid, {:approval_pending, pending}})
    send(editor, {:agent_event, pid, {:display_status_changed, display_status}})

    _ = EditorCase.editor_state(ctx)
    :ok
  end

  @spec record_fixture_file(UIState.t(), String.t(), String.t() | nil) :: UIState.t()
  defp record_fixture_file(ui, _id, nil), do: ui

  defp record_fixture_file(ui, id, file) do
    activity =
      Activity.record_file(
        ui.activity,
        Activity.task_author(id),
        file,
        Buffer.file_identity(file)
      )

    UIState.replace_activity(ui, activity)
  end

  @spec fixture_status(atom(), pid(), String.t()) :: {atom(), atom(), Public.t() | nil}
  defp fixture_status(status, pid, id) when status in [:approval_waiting, :needs_you] do
    %Public{target: target, name: name, args: args, preview: preview} =
      FakeTaskSession.approval(pid)

    target = Target.new(id, target.request_id, target.tool_call_id)
    {:tool_executing, :approval_waiting, Public.new(target, name, args, preview)}
  end

  defp fixture_status(status, _pid, _id), do: {status, status, nil}

  @typep input_command :: {atom(), String.t(), (Minga.Config.CommandInput.t() -> term())}

  # Each scenario owns its command registrations so concurrent exports cannot change its offers.
  @spec fixture_commands(map() | nil, input_command() | nil, Path.t() | nil) ::
          {keyword(), [term()]}
  defp fixture_commands(nil, nil, nil), do: {[], []}

  defp fixture_commands(facts, input_command, session_store) do
    registry = Module.concat(__MODULE__, "FixtureCommands#{System.unique_integer([:positive])}")
    ExUnit.Callbacks.start_supervised!({Minga.Command.Registry, name: registry}, id: registry)

    if session_store do
      open = fn state -> SessionsSidebarWorkflow.open(state, config_dir: session_store) end

      commands = MingaEditor.Commands.Agent.__commands__()

      for name <- [:agent_session_history, :agent_session_switcher] do
        command = Enum.find(commands, &(&1.name == name))

        :ok =
          Minga.Command.Registry.register_command(registry, :builtin, %{command | execute: open})
      end
    end

    for command <- Map.get(facts || %{}, :fixture_commands, []) do
      :ok =
        Minga.Command.Registry.register(registry, command, Atom.to_string(command), fn state ->
          MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, Atom.to_string(command))
        end)
    end

    case input_command do
      nil ->
        {[command_registry: registry], [registry]}

      {name, binding, callback} ->
        keymap_id = make_ref()

        keymap =
          ExUnit.Callbacks.start_supervised!({Minga.Keymap.Active, name: nil}, id: keymap_id)

        description = name |> Atom.to_string() |> String.replace("_", " ")

        :ok =
          Minga.Command.Registry.register(registry, name, description, fn state ->
            {:config_input_command, state, callback}
          end)

        :ok = Minga.Keymap.Active.bind(keymap, :normal, binding, name, description)
        {[command_registry: registry, keymap_server: keymap], [registry, keymap_id]}
    end
  end

  # The extensions a scenario's config declares, in config order, in a private registry the editor lists them from.
  @spec extension_registry([{atom(), term()}] | nil) :: {keyword(), [atom()]}
  defp extension_registry(nil), do: {[], []}

  defp extension_registry(declarations) do
    registry = Module.concat(__MODULE__, "Extensions#{System.unique_integer([:positive])}")
    ExUnit.Callbacks.start_supervised!({Minga.Extension.Registry, name: registry}, id: registry)

    for {name, source} <- declarations do
      :ok =
        case source do
          {:module, module} ->
            Minga.Extension.Registry.register_module(registry, name, module, [])

          :hex ->
            Minga.Extension.Registry.register_hex(registry, name, Atom.to_string(name), [])

          {:git, url} ->
            Minga.Extension.Registry.register_git(registry, name, url, [])
        end
    end

    installer = Module.concat(registry, Installer)
    {[extension_registry: registry, extension_installer: installer], [registry]}
  end

  @spec seed_panel_fixture(t(), nil | :initial | :refreshed) :: t()
  defp seed_panel_fixture(session, nil), do: session

  defp seed_panel_fixture(session, variant) do
    session = seed_fixture_extension(session, StoryboardBuildHealth)

    # The lifecycle event is delivered before start replies and the owner commits before notifying us.
    :sys.get_state(MingaEditor.Agent.SemanticUI.Registry)

    if variant == :refreshed do
      click(session, {:panel_action, "Build health", "refresh"})
    else
      session
    end
  end

  @spec seed_transcript_enrichment(t(), :published | :withdrawn | nil) :: t()
  defp seed_transcript_enrichment(session, nil), do: session

  defp seed_transcript_enrichment(session, variant) do
    alias MingaEditor.Agent.SemanticUI.Registry

    %{extension_surfaces: %{panel_publication: host}} = EditorCase.editor_state(session.ctx)
    source = {:bundle, :release_checks}
    body = {:system, "Release checks passed", :info}

    :ok =
      Registry.register(host, source, %{
        id: "release",
        surface: :transcript_enrichment,
        target: :agent_chat,
        payload: body
      })

    if variant == :withdrawn do
      EditorCase.wait_until(session.ctx, fn state ->
        {_, footer} = MingaEditor.Extension.PanelOffers.transcript(state)
        Enum.any?(footer, &match?({_, ^body}, &1))
      end)

      :ok = Registry.unregister_source(host, source)

      EditorCase.wait_until(session.ctx, fn state ->
        {_, footer} = MingaEditor.Extension.PanelOffers.transcript(state)
        Enum.all?(footer, &(not match?({_, ^body}, &1)))
      end)
    end

    session
  end

  @spec seed_fixture_extension(t(), module() | nil) :: t()
  defp seed_fixture_extension(session, nil), do: session

  defp seed_fixture_extension(%__MODULE__{ctx: ctx, children: children} = session, module) do
    name = module.name()
    %{extension_surfaces: surfaces} = EditorCase.editor_state(ctx)
    registry = surfaces.extension_registry
    root = Module.concat(registry, FixtureRoot)
    admission = Module.concat(registry, FixtureCodeLease)

    ExUnit.Callbacks.start_supervised!({Minga.Extension.CodeLease, name: admission},
      id: admission
    )

    ExUnit.Callbacks.start_supervised!({Minga.Extension.Supervisor, name: root}, id: root)
    {:ok, entry} = Minga.Extension.Registry.get(registry, name)

    {:ok, _child} =
      Minga.Extension.Supervisor.start_extension(root, registry, name, entry,
        publication_owner: surfaces.panel_publication,
        code_lease: admission
      )

    %{session | children: [root, admission | children]}
  end

  # A real background installer for the scenario's extensions, with a runner that reports the scripted steps and then holds, so the scene keeps its stages.
  @spec seed_extension_installs(t(), keyword()) :: t()
  defp seed_extension_installs(session, []), do: session

  defp seed_extension_installs(%__MODULE__{ctx: ctx} = session, installs) do
    state = EditorCase.editor_state(ctx)
    installer = state.extension_surfaces.extension_installer
    tasks = Module.concat(installer, Tasks)
    script = Keyword.get(installs, :script, [])

    ExUnit.Callbacks.start_supervised!({Task.Supervisor, name: tasks}, id: tasks)

    caller = self()

    # Only the first batch follows the script; a retry's batch just holds, so the scene shows it installing.
    first_batch = :counters.new(1, [])

    runner = fn _batch, report ->
      :counters.add(first_batch, 1, 1)

      if :counters.get(first_batch, 1) == 1 do
        Enum.each(script, report)
        send(caller, {:storyboard_installs_scripted, installer})
      end

      receive do
        :storyboard_never -> :ok
      end
    end

    ExUnit.Callbacks.start_supervised!(
      {Minga.Extension.BackgroundInstall,
       name: installer,
       pending: Keyword.fetch!(installs, :pending),
       registry: state.extension_surfaces.extension_registry,
       tasks: tasks,
       events_registry: ctx.events_registry,
       runner: runner,
       clock: fn -> 0 end},
      id: installer
    )

    # The script's reports reach the installer before the runner says it is done, so the installer's answer
    # follows every resulting event, and the editor's answer follows its handling of them.
    receive do
      {:storyboard_installs_scripted, ^installer} -> :ok
    after
      5_000 -> raise "the scripted background install did not run"
    end

    _jobs = Minga.Extension.BackgroundInstall.jobs(installer)
    _state = EditorCase.editor_state(ctx)
    %{session | children: [installer, tasks | session.children]}
  end

  # Git Status moved to the external GitExtended extension (#6057).
  @spec install_git_status(EditorCase.editor_ctx(), Path.t(), map() | nil) :: :ok
  defp install_git_status(_ctx, _root, _facts), do: :ok

  # Fake agent sessions for scenarios that show Minga's tasks (`Minga.Test.FakeTaskSession`), oldest first.
  @spec seed_tasks(
          EditorCase.editor_ctx(),
          [{String.t(), Minga.Test.FakeTaskSession.seed()}],
          String.t()
        ) ::
          :ok
  defp seed_tasks(_ctx, [], _root), do: :ok

  defp seed_tasks(ctx, tasks, root) do
    Enum.each(tasks, fn
      {title, :failed_output} ->
        pid = FakeTaskSession.start(ctx.editor, title, :failed_output)

        Call.replace_state(ctx.editor, fn state ->
          id = "storyboard-task-output"
          conversation = Conversation.new(id, UIState.new(), root) |> Conversation.attach(pid)
          state |> Conversations.open(conversation) |> TaskWorkflow.follow(pid, session_id: id)
        end)

      {title, seed} ->
        FakeTaskSession.start(ctx.editor, title, seed)
    end)

    _ = EditorCase.editor_state(ctx)
    :ok
  end

  @doc """
  Presses a key path in inventory notation, or already parsed key steps. Raises if the editor dies.

  Between keys, wait for a focused file-tree scan or an opening picker's fetch to settle before navigating their rows, so a list key moves through the loaded list.
  The final key may still leave a scan in flight.
  Review and picker match effects settle after each press, before another key or frame observation.
  """
  @spec press(t(), String.t() | [Keys.step()]) :: t()
  def press(%__MODULE__{} = session, notation) when is_binary(notation) do
    session
    |> press(Keys.parse!(notation))
    |> record(notation)
  end

  def press(%__MODULE__{ctx: ctx} = session, steps) when is_list(steps) do
    initial = {session, EditorCase.editor_state(ctx)}

    {session, _state} =
      Enum.reduce(steps, initial, fn key_step, {session, before} ->
        await_file_tree_scan!(ctx, before)
        await_picker_load!(ctx, before)
        mark = transcript_mark(before)
        approval = approval_mark(before)
        ignored_tokens = turn_request_tokens(before)
        state = press_step(session, before, key_step)
        state = await_parser_command!(ctx, state)

        state =
          if action_pending?(ctx, ignored_tokens),
            do: await_action!(ctx, ignored_tokens),
            else: state

        state = await_answered_approval!(ctx, state, approval)
        state = await_sent_messages!(ctx, state, mark)
        await_host_read(session, state, refresh_lookup(session.remote_scene, before, key_step))
      end)

    RemoteScene.deliver(ctx, session.remote_scene)
    await_picker_fetch!(ctx)
    await_queue_edit!(ctx)
    await_peek_reader!(ctx)
    await_keep!(ctx)
    session
  end

  @spec refresh_lookup(RemoteScene.t(), MingaEditor.State.t(), Keys.step()) :: pos_integer() | nil
  defp refresh_lookup({:hosts, _, _}, state, {:key, ?R, 0}) do
    with %{lookup: request, query_active?: false} when is_integer(request) <-
           HostsDrawerWorkflow.shown(state),
         %{surface: :snapshot_drawer} <- MingaEditor.FocusOwner.derive(state) do
      if HostsDrawerWorkflow.focused?(state) and
           not MingaEditor.Input.key_sequence_pending?(state),
         do: request
    else
      _ -> nil
    end
  end

  defp refresh_lookup(_scene, _state, _key), do: nil

  @spec await_host_read(t(), MingaEditor.State.t(), pos_integer() | nil) ::
          {t(), MingaEditor.State.t()}
  defp await_host_read(session, state, refresh_lookup) do
    case {session.remote_scene, HostsDrawerWorkflow.shown(state)} do
      {{:hosts, _, _} = hold, %{lookup: request}}
      when is_integer(request) and request == refresh_lookup ->
        # The real Refresh was handled and coalesced onto this exact read.
        :ok = RemoteScene.release_hosts(hold)
        {%{session | remote_scene: nil}, await_host_settle(session.ctx)}

      {{:hosts, :pending, _}, _} ->
        {session, state}

      {{:hosts, :refreshing, _}, %{all_rows: [_ | _]}} ->
        {session, state}

      {_, %{lookup: request}} when is_integer(request) ->
        {session, await_host_settle(session.ctx)}

      _ ->
        {session, state}
    end
  end

  @spec await_host_settle(EditorCase.editor_ctx()) :: MingaEditor.State.t()
  defp await_host_settle(ctx) do
    EditorCase.wait_until(ctx, &match?(%{lookup: nil}, HostsDrawerWorkflow.shown(&1)),
      message: "expected Remote Hosts to settle"
    )
  end

  @doc "Pastes setup text through the frontend input path without recording it as a key path."
  @spec paste(t(), String.t()) :: t()
  def paste(%__MODULE__{ctx: ctx} = session, text) do
    :ok = send_paste(ctx, text)
    session
  end

  @spec send_paste(EditorCase.editor_ctx(), String.t()) :: :ok
  defp send_paste(%{editor: editor}, text) do
    send(editor, {:minga_input, {:paste_event, text}})
    :ok
  end

  @spec turn_request_tokens(MingaEditor.State.t()) :: MapSet.t(term())
  defp turn_request_tokens(%{agent_connection: %{turn_requests: requests}}),
    do: MapSet.new(Map.keys(requests))

  defp turn_request_tokens(_state), do: MapSet.new()

  @spec await_action!(EditorCase.editor_ctx(), MapSet.t(term())) :: map()
  defp await_action!(ctx, ignored_tokens) do
    EditorCase.wait_until(
      ctx,
      fn _state -> not action_pending?(ctx, ignored_tokens) end,
      message: "expected the storyboard action to settle"
    )
  end

  @spec action_pending?(EditorCase.editor_ctx(), MapSet.t(term())) :: boolean()
  defp action_pending?(%{editor: editor}, ignored_tokens) do
    owner = self()
    ref = make_ref()

    # Inspect at the editor owner: a state snapshot can predate a deferred
    # refresh even when a subsequent scheduler query reports its lane idle.
    Call.replace_state(editor, fn state ->
      scheduler = state.effect_scheduler
      agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

      pending? =
        match?(%MingaEditor.Agent.PendingQuestion{submitting: true}, agent.pending_question) or
          match?({:new_project, %{submitting?: true}}, state.shell_runtime.state.modal) or
          Enum.any?(state.agent_connection.turn_requests, fn
            {token, %{work: {action, _}}} when action in [:stop, :continue] ->
              not MapSet.member?(ignored_tokens, token)

            _other ->
              false
          end) or
          state.interaction.command_findings != nil or
          TaskReviewWorkflow.pending?(state) or
          EffectScheduler.active?(scheduler, ActMenuReviewDiff) or
          EffectScheduler.active?(scheduler, RejectWorkflow) or
          EffectScheduler.active?(scheduler, MatchEffect) or
          EffectScheduler.active?(scheduler, QueueWorkflow) or
          composer_busy?(state.workspace.agent_ui)

      send(owner, {ref, pending?})
      state
    end)

    receive do
      {^ref, pending?} -> pending?
    end
  end

  # A send's answer and its message reach the Editor separately, so for a moment the
  # composer is empty while the transcript lacks the message. Wait until the Editor
  # shows as many new messages as the key added to the Session. Some fixtures hold
  # Session messages the Editor never shows, so only the change is compared.
  @spec transcript_mark(map()) :: {pid(), non_neg_integer(), non_neg_integer()} | nil
  defp transcript_mark(state) do
    with session when is_pid(session) <- MingaEditor.State.Conversations.session(state),
         {:ok, held} <- session_message_count(session) do
      {session, held, shown_messages(state)}
    else
      _none -> nil
    end
  end

  @spec await_sent_messages!(
          EditorCase.editor_ctx(),
          map(),
          {pid(), non_neg_integer(), non_neg_integer()} | nil
        ) :: map()
  defp await_sent_messages!(_ctx, state, nil), do: state

  defp await_sent_messages!(ctx, state, {session, held, shown}) do
    with ^session <- MingaEditor.State.Conversations.session(state),
         {:ok, now} when now > held <- session_message_count(session) do
      EditorCase.wait_until(ctx, &(shown_messages(&1) - shown >= now - held),
        message: "expected the Editor to show the messages the key sent"
      )
    else
      _unchanged -> state
    end
  end

  # The conversation's own approval card, as the tool call a key can answer. An agent that asks from the Agents drawer keeps its approval on its task row, so it is not marked here.
  @spec approval_mark(map()) :: {pid(), String.t()} | nil
  defp approval_mark(state) do
    case MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state).pending_approval do
      %MingaEditor.Agent.PendingApproval{
        session_pid: session,
        approval: %{target: %{tool_call_id: id}}
      } ->
        {session, id}

      _none ->
        nil
    end
  end

  # A key that answers the card lets the tool call run or refuses it. Either way the call ends, and the frame after the key shows how it ended, so the press waits for that. A scene that shows an approved call still running cannot be reached by pressing the approval key.
  @spec await_answered_approval!(EditorCase.editor_ctx(), map(), {pid(), String.t()} | nil) ::
          map()
  defp await_answered_approval!(_ctx, state, nil), do: state

  defp await_answered_approval!(ctx, state, {session, id} = mark) do
    # A key that only moves away, such as starting another conversation, leaves the Session still asking.
    if approval_mark(state) == mark or not Process.alive?(session) or still_asking?(session, id) do
      state
    else
      # The frame is drawn from the Editor's copy of the transcript, which arrives after the Session ends the call, so the wait reads that copy.
      EditorCase.wait_until(ctx, &shows_ended_tool_call?(&1, id),
        observe: [session],
        message: "expected the Editor to show the end of the tool call the key answered"
      )
    end
  end

  @spec still_asking?(pid(), String.t()) :: boolean()
  defp still_asking?(session, id) do
    match?(
      %{pending_approval: %{target: %{tool_call_id: ^id}}},
      MingaAgent.Session.editor_snapshot(session)
    )
  catch
    :exit, _reason -> false
  end

  @spec shows_ended_tool_call?(map(), String.t()) :: boolean()
  defp shows_ended_tool_call?(state, id) do
    state.workspace.agent_ui.panel.transcript
    |> MingaEditor.Agent.UIState.TranscriptProjection.presentation()
    |> Enum.any?(fn
      {_item, {:tool_call, %MingaAgent.ToolCall{id: ^id, status: status}}, _rendered} ->
        status != :running

      _other ->
        false
    end)
  end

  @spec shown_messages(map()) :: non_neg_integer()
  defp shown_messages(state),
    do:
      MingaEditor.Agent.UIState.TranscriptProjection.source_count(
        state.workspace.agent_ui.panel.transcript
      )

  @spec session_message_count(pid()) :: {:ok, non_neg_integer()} | :gone
  defp session_message_count(session) do
    case MingaAgent.Session.messages(session) do
      messages when is_list(messages) -> {:ok, length(messages)}
      _other -> :gone
    end
  catch
    :exit, _reason -> :gone
  end

  # A composer send out to the Session, or an image attach being read or stored, finishes
  # after the key; the frame the key leads to is the one after it.
  @spec composer_busy?(MingaEditor.Agent.UIState.t()) :: boolean()
  defp composer_busy?(%{draft_save: draft_save, panel: panel}) do
    match?(%{sending: {_, _}}, draft_save) or map_size(panel.image_attaches) > 0 or
      panel.held_image_attaches != []
  end

  @spec await_drawer_task_turn!(EditorCase.editor_ctx(), String.t()) :: map()
  defp await_drawer_task_turn!(ctx, goal) do
    EditorCase.wait_until(
      ctx,
      fn state ->
        Enum.any?(Tasks.tree(state.agent_connection.tasks), fn
          %{item: %TaskEntry{title: ^goal} = task} -> TaskEntry.state(task) == :working
          _other -> false
        end)
      end,
      message: "expected the drawer task to begin its first turn"
    )
  end

  @spec await_file_tree_scan!(EditorCase.editor_ctx(), map() | nil) :: :ok
  defp await_file_tree_scan!(ctx, %{workspace: %{keymap_scope: :file_tree, file_tree: tree}}) do
    if FileTreeState.status(tree) == :loading do
      EditorCase.wait_until(ctx, &(FileTreeState.status(&1.workspace.file_tree) != :loading),
        message: "expected the file tree scan to settle before the next key"
      )
    end

    :ok
  end

  defp await_file_tree_scan!(_ctx, _state), do: :ok

  @spec await_picker_load!(EditorCase.editor_ctx(), map() | nil) :: :ok
  defp await_picker_load!(_ctx, nil), do: :ok

  defp await_picker_load!(ctx, state) do
    if picker_loading?(state), do: await_picker_fetch!(ctx)
    :ok
  end

  @spec await_keep!(EditorCase.editor_ctx()) :: map()
  defp await_keep!(ctx) do
    EditorCase.wait_until(ctx, &is_nil(&1.interaction.keep_requests),
      message: "expected the in-file Keep decision to settle"
    )
  end

  @spec await_queue_edit!(EditorCase.editor_ctx()) :: :ok
  defp await_queue_edit!(ctx) do
    case EditorCase.editor_state(ctx).workspace.agent_ui.queue.edit_request do
      ref when is_reference(ref) ->
        EditorCase.wait_until(ctx, &(&1.workspace.agent_ui.queue.edit_request != ref),
          message: "expected the queue's Enter action to settle"
        )

      nil ->
        :ok
    end

    :ok
  end

  @spec await_peek_reader!(EditorCase.editor_ctx()) :: map()
  defp await_peek_reader!(ctx) do
    EditorCase.wait_until(
      ctx,
      fn state ->
        case state.agent_connection.peek_session do
          %{read: {_request, _dirty}} -> false
          _settled -> true
        end
      end,
      message: "expected the selected child reader to settle"
    )
  end

  @doc "Sends one semantic click and waits for the editor's Review and picker match effects to settle, as for a key."
  @spec click(t(), click()) :: t()
  def click(%__MODULE__{ctx: %{editor: editor} = ctx} = session, {:mouse, row, col}) do
    ignored_tokens = turn_request_tokens(EditorCase.editor_state(ctx))
    send(editor, {:minga_input, {:mouse_event, row, col, :left, 0, :press, 1}})
    send(editor, {:minga_input, {:mouse_event, row, col, :left, 0, :release, 1}})
    await_action!(ctx, ignored_tokens)
    record(session, "click #{row},#{col}")
  end

  def click(%__MODULE__{ctx: %{editor: editor} = ctx} = session, {:gui_action, action}) do
    ignored_tokens = turn_request_tokens(EditorCase.editor_state(ctx))
    send(editor, {:minga_input, {:gui_action, action}})
    await_action!(ctx, ignored_tokens)
    record(session, "click #{inspect(action)}")
  end

  def click(%__MODULE__{ctx: ctx} = session, {:panel_action, title, id}) do
    state =
      EditorCase.wait_until(ctx, fn state ->
        ui = semantic_ui(state)

        Enum.any?(ui.popover_cards, fn card ->
          card.surface_id == :extension_panel and card.title == title and
            Map.has_key?(state.extension_surfaces.displayed_panel_offers, card.offer)
        end)
      end)

    %{offer: offer, actions: actions} =
      Enum.find(semantic_ui(state).popover_cards, &(&1.title == title))

    %{native_input: input} = Enum.find(actions, &(&1.action_id == id))

    event =
      case input do
        :simple -> {:surface_action, 131, offer, id, 0}
        {:payload, row, aux, bytes} -> {:surface_action_payload, 131, offer, id, row, aux, bytes}
      end

    click(session, {:gui_action, event})
  end

  def click(%__MODULE__{} = session, :talk_review) do
    %{ui: %{agent_chat: %{pane_target: {window, generation}}}} = model(session)
    click(session, {:gui_action, {:execute_command, "task_review_open:#{window}:#{generation}"}})
  end

  def click(%__MODULE__{} = session, {:picker_query, query}) do
    await_picker_fetch!(session.ctx)
    %{ui: %{picker: %{visible?: true} = picker}} = model(session)
    next = picker.acknowledged_query_edit_seq + 1
    click(session, {:gui_action, {:picker_query_changed, picker.query_generation, next, query}})
  end

  def click(%__MODULE__{} = session, {:picker_item, label}) do
    await_picker_fetch!(session.ctx)

    %{ui: %{picker: %{visible?: true, activation_generation: generation, items: items}}} =
      model(session)

    case Enum.find(items, &(&1.label == label)) do
      %{activation_id: id} ->
        click(session, {:gui_action, {:picker_item_activate, generation, id}})

      nil ->
        raise ExUnit.AssertionError, message: "No offered picker row #{inspect(label)}"
    end
  end

  # A queue row or hint click carries the conversation and the row revisions the frontend drew, as the TUI and macOS do.
  def click(%__MODULE__{} = session, {:queue_row, preview}) do
    queue = displayed_queue!(session)

    case Enum.find(queue.pending, &(&1.preview == preview)) do
      %{id: id, revision: revision} ->
        click(session, queue_action(queue, :select, {id, revision}, nil))

      nil ->
        raise ExUnit.AssertionError, message: "No displayed queued row #{inspect(preview)}"
    end
  end

  def click(%__MODULE__{} = session, {:queue_hint, action}) do
    queue = displayed_queue!(session)

    unless List.keymember?(queue.hints, action, 2) do
      raise ExUnit.AssertionError, message: "No displayed queue hint for #{inspect(action)}"
    end

    selected =
      Enum.find_value(queue.pending, fn row ->
        if row.id == queue.selected_id, do: {row.id, row.revision}
      end)

    removed =
      case queue.removed do
        [%{id: id, revision: revision} | _] -> {id, revision}
        [] -> nil
      end

    action_click =
      case action do
        :close ->
          queue_action(queue, :close, nil, nil)

        paste when paste in [:paste_after, :paste_before] ->
          queue_action(queue, paste, selected, removed)

        row_action ->
          queue_action(queue, row_action, selected, nil)
      end

    click(session, action_click)
  end

  def click(%__MODULE__{} = session, {:tasks_row, title, action}) do
    %{ui: %{tasks_drawer: %{visible?: true, rows: rows}}} = model(session)
    row = Enum.find(rows, &(&1.title == title))

    unless row && (action == "select" || List.keymember?(row.actions, action, 0)) do
      raise ExUnit.AssertionError, message: "No displayed #{inspect(action)} action on #{title}"
    end

    click(
      session,
      {:gui_action,
       {:tasks_drawer_action, {:click, row.id, action},
        {row.approval_offer, row.approval_offer != 0}}}
    )
  end

  def click(%__MODULE__{} = session, {:sessions_row, title}),
    do: click(session, {:sessions_row, title, "visit"})

  def click(%__MODULE__{ctx: ctx} = session, {:sessions_row, title, action}) do
    state =
      EditorCase.wait_until(
        ctx,
        fn state ->
          with %{provider: :sessions, offer: offer} <-
                 state.extension_surfaces.displayed_sidebar_offer do
            match?(%{offer: ^offer}, Model.sessions_sidebar(model(session, state)))
          else
            _other -> false
          end
        end,
        message: "expected the frontend to acknowledge the displayed Sessions sidebar"
      )

    sidebar = Model.sessions_sidebar(model(session, state))
    row = Enum.find(sidebar.rows, &(&1.title == title))

    unless row do
      raise ExUnit.AssertionError, message: "No displayed sessions row titled #{inspect(title)}"
    end

    click(session, {:gui_action, {:surface_action, 7, sidebar.offer, action, row.id}})
  end

  def click(%__MODULE__{} = session, {:extension_sidebar_action, action, title}) do
    sidebar = Minga.Test.Storyboard.Model.extension_sidebar(model(session))

    row_id =
      case title do
        nil -> 0
        title -> Enum.find(sidebar.rows, &(&1.title == title)).id
      end

    click(session, {:gui_action, {:surface_action, 7, sidebar.offer, action, row_id}})
  end

  def click(%__MODULE__{} = session, {:subagent_started, label}) do
    %{ui: %{subagent_peek: %{parent_window_id: parent, steps: steps}}} = model(session)
    {_, target, ^label, _report} = Enum.find(steps, fn {_, _, text, _} -> text == label end)

    session
    |> click({:gui_action, {:subagent_peek_action, :started, parent, "", target, {0, 0}}})
    |> then(fn session ->
      await_peek_reader!(session.ctx)
      session
    end)
  end

  @doc """
  Scrolls the focused window by `lines` with the mouse wheel or a touchpad, and waits for the frame that commits it. Positive lines scroll down.

  Both frontends report a wheel or touchpad gesture as one intent, a `scroll_batch` of whole lines for the window under the pointer (Go `scrollWindowByWheel`, Swift `EditorNSView.scrollWheel`), after moving their own local presentation offset. This sends that intent, so the BEAM commits the position the frontend already shows. Requires `rendering: :enabled`.
  """
  @spec wheel(t(), integer()) :: t()
  def wheel(%__MODULE__{ctx: %{editor: editor} = ctx} = session, lines)
      when is_integer(lines) and lines in -0x8000..0x7FFF do
    direction = if lines < 0, do: :up, else: :down
    send(editor, {:minga_input, {:scroll_batch, window_id(session), lines, direction}})
    _ = EditorCase.editor_state(ctx)
    await_rendered!(ctx)
    record(session, "wheel #{lines}")
  end

  @typedoc "One row a frontend paints: the buffer line it belongs to, its row kind and its text."
  @type presented_row :: %{
          line: non_neg_integer(),
          kind: :normal | :fold_start | :virtual_line | :block | :wrap_continuation,
          text: String.t()
        }

  @typedoc """
  The focused window as its last committed frame presents it: the committed viewport (`top`, `row_offset`, `left`, `rows`, `text_cols`), the store's size (`total_lines`, `total_visual_rows`), and `visible`, the rows a resident frontend paints with no local scroll offset, top to bottom.

  `last_row_visible?` is true when the store's last row, the bottom of the buffer, is among them.
  """
  @type presented :: %{
          top: non_neg_integer(),
          row_offset: non_neg_integer(),
          left: non_neg_integer(),
          rows: pos_integer(),
          text_cols: pos_integer(),
          total_lines: non_neg_integer(),
          total_visual_rows: non_neg_integer(),
          visible: [presented_row()],
          last_row_visible?: boolean()
        }

  @doc """
  What the focused window's last committed frame shows, read from the frame the headless frontend applied (see `t:presented/0`).

  The rows are the store the frontend holds, minus the rows a closed fold hides, starting at the committed top. This is what both frontends paint once their local offset is gone, so a scroll that commits the wrong rows, or no rows, shows here. Requires `rendering: :enabled`.
  """
  @spec presented(t()) :: presented()
  def presented(%__MODULE__{ctx: ctx} = session) do
    await_rendered!(ctx)

    present(
      Minga.Test.HeadlessPort.window(ctx.port, window_id(session)),
      Minga.Test.HeadlessPort.capabilities(ctx.port)
    )
  end

  @spec present(map(), Capabilities.t()) :: presented()
  defp present(%{rows: rows, geometry: %{viewport: viewport}} = window, capabilities) do
    shown = shown_rows(rows, Map.get(window, :hidden_ranges, []))
    start = Enum.find_index(shown, &group_start?(&1, viewport.top)) || 0
    visible = Enum.slice(shown, start + viewport.visual_row_offset, viewport.rows)

    %{
      top: viewport.top,
      row_offset: viewport.visual_row_offset,
      left: viewport.left,
      rows: viewport.rows,
      text_cols: text_columns(window, shown, capabilities),
      total_lines: viewport.total_lines,
      total_visual_rows: viewport.total_visual_rows,
      visible: Enum.map(visible, &presented_row/1),
      last_row_visible?: shown != [] and List.last(shown) in visible
    }
  end

  # The wire text rectangle includes room for Go's one-cell vertical scrollbar unless a trailing margin was already
  # authored. Like windowRowComposition/computeScrollbar in the Go frontend, count visible resident rows, not source
  # lines, and leave the native GUI's text rectangle unchanged.
  @spec text_columns(map(), [map()], Capabilities.t()) :: pos_integer()
  defp text_columns(%{geometry: geometry} = window, shown, %{frontend_type: :tui}) do
    %{
      viewport: viewport,
      content_rect: {_, content_col, content_width, _},
      text_rect: {_, text_col, text_width, _}
    } = geometry

    total_rows =
      case window do
        %{wrapped_rows: true} -> viewport.total_visual_rows
        %{scroll_presentation: %{wrapped: true}} -> 0
        %{sequential_rows: true} -> length(shown)
        _windowed -> viewport.total_lines
      end

    if total_rows > viewport.rows and content_col + content_width == text_col + text_width do
      max(viewport.cols - 1, 1)
    else
      viewport.cols
    end
  end

  defp text_columns(%{geometry: %{viewport: viewport}}, _shown, _capabilities),
    do: viewport.cols

  @spec shown_rows([map()], [{non_neg_integer(), non_neg_integer()}]) :: [map()]
  defp shown_rows(rows, []), do: rows

  defp shown_rows(rows, hidden) do
    rows
    |> Enum.with_index()
    |> Enum.reject(fn {_row, index} ->
      Enum.any?(hidden, fn {first, count} -> index >= first and index < first + count end)
    end)
    |> Enum.map(&elem(&1, 0))
  end

  @spec group_start?(map(), non_neg_integer()) :: boolean()
  defp group_start?(%{buf_line: line, row_type: kind}, top),
    do: line == top and kind in [:normal, :fold_start]

  @spec presented_row(map()) :: presented_row()
  defp presented_row(row), do: %{line: row.buf_line, kind: row.row_type, text: row.text}

  @doc """
  Delivers an interruption while you are somewhere else: a warning arrives in the editor's log, the way a failing background job reports one.

  The event goes through this session's private events registry, never the global bus.
  """
  @spec interrupt(t(), String.t()) :: t()
  def interrupt(%__MODULE__{} = session, text) do
    session
    |> seed_log_messages([%LogMessageEvent{text: text, level: :warning}])
    |> record("interrupt #{inspect(text)}")
  end

  @doc """
  Returns every packet the editor has sent to its frontend so far, oldest first.

  Requires `record_packets: true` and `rendering: :enabled`. Replaying the packets in order through a frontend's production decoder rebuilds the frame the session shows now.
  """
  @spec packets(t()) :: [binary()]
  def packets(%__MODULE__{ctx: ctx}) do
    _ = EditorCase.editor_state(ctx)
    Minga.Test.HeadlessPort.packets(ctx.port)
  end

  @doc "The text grid the headless frontend shows now, one string per row. Requires `rendering: :enabled`."
  @spec screen_text(t()) :: [String.t()]
  def screen_text(%__MODULE__{ctx: ctx}) do
    await_rendered!(ctx)
    Minga.Test.HeadlessPort.get_screen_text(ctx.port)
  end

  @doc "True when the focused window shows a file, not the project home."
  @spec file_open?(t()) :: boolean()
  def file_open?(%__MODULE__{ctx: ctx}) do
    state = EditorCase.editor_state(ctx)

    match?(
      %{content: {:buffer, _}},
      MingaEditor.Session.State.active_window_struct(state.workspace)
    )
  end

  @doc "Returns whether the focused buffer has a supported Tree-sitter grammar."
  @spec highlight_expected?(t()) :: boolean()
  def highlight_expected?(%__MODULE__{ctx: ctx}) do
    case EditorCase.active_buffer(ctx) do
      buffer when is_pid(buffer) ->
        match?({:ok, _}, Minga.Language.Grammar.language_for_filetype(Buffer.filetype(buffer)))

      _no_buffer ->
        false
    end
  end

  @doc """
  Waits for the headless frontend to show the frame the capture will measure.

  Every file on screen must be highlighted from its current text first: an edit made after the last settle (the scripted agent's review edits, a key) is reparsed asynchronously, so without this wait the edited lines are sometimes captured without syntax.
  """
  @spec await_frame(t()) :: t()
  def await_frame(%__MODULE__{ctx: ctx, parser: parser} = session) do
    settle_highlights(ctx, parser)
    await_rendered!(ctx)
    session
  end

  # A key schedules its render on a short timer, so the grid can lag the editor.
  # A conversation that is still arriving holds its frame back, so nothing is
  # scheduled yet while the grid still shows the tab the user left. Wait until no
  # frame is held or scheduled and the frontend has acknowledged the latest one.
  @spec await_rendered!(EditorCase.editor_ctx()) :: map()
  defp await_rendered!(ctx) do
    alias MingaEditor.State.RenderCorrelation

    EditorCase.wait_until(
      ctx,
      fn %{render: %{render_correlation: correlation}} = state ->
        not MingaEditor.Agent.Arrival.defer_frame?(state) and
          not RenderCorrelation.scheduled?(correlation) and
          RenderCorrelation.last_receipt_revision(correlation) ==
            RenderCorrelation.latest_intent_revision(correlation)
      end,
      message: "expected the headless frontend to show the editor's latest frame"
    )
  end

  @doc """
  Whether any open buffer has tree-sitter spans. This includes the file beside a focused composer or picker.
  """
  @spec highlighted?(t()) :: boolean()
  def highlighted?(%__MODULE__{ctx: ctx}) do
    state = EditorCase.editor_state(ctx)

    Enum.any?(state.parser.highlighting.highlights, fn {_buffer, highlight} ->
      highlight |> MingaEditor.UI.Highlight.syntax() |> Syntax.has_records?()
    end)
  end

  @doc "Relays a changed frontend grid size or text inset and waits for the frame laid out for it."
  @spec resize(t(), pos_integer(), pos_integer(), non_neg_integer() | nil) :: t()
  def resize(%__MODULE__{ctx: ctx} = session, cols, rows, text_inset \\ nil) do
    current = {ctx.width, ctx.height, Map.get(ctx, :text_inset, 0)}

    if current == {cols, rows, text_inset || elem(current, 2)},
      do: session,
      else: relay_resize(session, cols, rows, text_inset)
  end

  @spec relay_resize(t(), pos_integer(), pos_integer(), non_neg_integer() | nil) :: t()
  defp relay_resize(%__MODULE__{ctx: ctx} = session, cols, rows, text_inset) do
    ctx = EditorCase.send_resize(ctx, cols, rows, text_inset)
    await_rendered!(ctx)
    %{session | ctx: ctx}
  end

  @doc """
  Installs the macOS composer's reported fit and waits for the frame laid out for it.

  The storyboard has no retained frontend prompt presentation, so it installs the fit through the panel owner, as `MingaEditor.Agent.PromptInput.fit/5` does after admitting a live frontend's report.
  """
  @spec fit_prompt(t(), pos_integer(), pos_integer()) :: t()
  def fit_prompt(%__MODULE__{ctx: %{editor: editor} = ctx} = session, cols, rows) do
    Call.replace_state(editor, fn state ->
      agent_ui = state.workspace.agent_ui
      panel = MingaEditor.Agent.UIState.Panel.fit_prompt(agent_ui.panel, cols, rows)

      state
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        MingaEditor.Agent.UIState.replace_panel(agent_ui, panel)
      )
      |> MingaEditor.Renderer.render()
    end)

    await_rendered!(ctx)

    case EditorCase.editor_state(ctx).workspace.agent_ui.panel.prompt_viewport.fit do
      {^cols, ^rows} ->
        session

      other ->
        raise "the editor did not keep the composer fit #{cols}x#{rows}; it holds #{inspect(other)}"
    end
  end

  @doc "Returns the semantic frame the editor would commit now, or for the state a wait just read."
  @spec model(t()) :: Model.t()
  def model(%__MODULE__{ctx: ctx} = session), do: model(session, EditorCase.editor_state(ctx))

  @spec model(t(), MingaEditor.State.t()) :: Model.t()
  def model(%__MODULE__{ctx: ctx}, %MingaEditor.State{} = state) do
    ui = semantic_ui(state)

    ui
    |> with_resident_transcript(state)
    |> Model.from_ui(state.appearance.theme)
    |> Model.observe_review(review_text(state))
    |> Model.observe_help(help_text(state))
    |> Model.observe_window(committed_window(ctx, state))
  end

  # The focused buffer window's cursor and the viewport its last committed frame shows. Only a rendering session
  # commits frames, so a session without rendering observes none.
  @spec committed_window(EditorCase.editor_ctx(), MingaEditor.State.t()) :: Model.window() | nil
  defp committed_window(ctx, state) do
    if rendering?(ctx), do: committed_buffer_window(ctx, state)
  end

  @spec committed_buffer_window(EditorCase.editor_ctx(), MingaEditor.State.t()) ::
          Model.window() | nil
  defp committed_buffer_window(ctx, state) do
    with %{id: id, content: {:buffer, buffer}} <-
           MingaEditor.Session.State.active_window_struct(state.workspace),
         %{geometry: %{viewport: _viewport}} = window <-
           Minga.Test.HeadlessPort.window(ctx.port, id) do
      presented = present(window, Minga.Test.HeadlessPort.capabilities(ctx.port))

      %{
        cursor: Buffer.cursor(buffer),
        top: presented.top,
        row_offset: presented.row_offset,
        left: presented.left,
        rows: presented.rows,
        text_cols: presented.text_cols,
        lines: presented.total_lines,
        shown: presented.visible |> Enum.map(& &1.line) |> Enum.dedup(),
        last_line_shown?: presented.last_row_visible?,
        minga_cursor: Map.get(window, :minga_cursor),
        minga_cursors: Map.get(window, :minga_cursors, [])
      }
    else
      _no_committed_buffer_window -> nil
    end
  end

  @spec help_text(MingaEditor.State.t()) :: String.t() | nil
  defp help_text(%{workspace: %{buffers: %{help: pid, active: pid}}}) when is_pid(pid),
    do: Buffer.content(pid)

  defp help_text(_state), do: nil

  @spec review_text(MingaEditor.State.t()) :: String.t() | nil
  defp review_text(state) do
    case TaskReviewWorkflow.focused(state) do
      {_, {buffer, _, _}} ->
        body = Buffer.content(buffer)

        case TaskReviewWorkflow.document(state.workspace) do
          {_, ^buffer, _, view, _, _} ->
            pinned_summary =
              view.chrome_by_line
              |> Enum.sort_by(&elem(&1, 0))
              |> Enum.flat_map(fn
                {_line, %{kind: kind, fields: fields}} when kind in [:task, :summary] ->
                  [Enum.map_join(fields, & &1.text)]

                _ ->
                  []
              end)

            case pinned_summary do
              [] -> body
              lines -> Enum.join(lines, "\n") <> "\n" <> body
            end

          _ ->
            body
        end

      nil ->
        nil
    end
  end

  @spec semantic_ui(map(), non_neg_integer()) :: Minga.RenderModel.UI.t()
  defp semantic_ui(state, retries \\ 3) do
    status_bar = StatusBarData.from_state(state)
    minibuffer = MinibufferData.from_state(state)

    state |> Context.from_editor_state() |> UIBuilder.build_ui(status_bar, minibuffer)
  rescue
    error in [MingaEditor.Renderer.StaleIntentError] ->
      if retries > 0 do
        state
        |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.rebind_if_catalog_stale()
        |> semantic_ui(retries - 1)
      else
        reraise error, __STACKTRACE__
      end
  end

  # The conversation's resident transcript belongs to the renderer, so a model
  # built from editor state alone has no messages. Admit a fresh seed the way a
  # new renderer would, so checks see the transcript the frontends draw.
  @spec with_resident_transcript(Minga.RenderModel.UI.t(), map()) :: Minga.RenderModel.UI.t()
  defp with_resident_transcript(%{agent_chat: %{visible?: true}} = ui, state),
    do: %{ui | agent_chat: Minga.Test.AgentWorkflowDriver.chat_model(state)}

  defp with_resident_transcript(ui, _state), do: ui

  @doc """
  Stops the session's editor, buffer and headless port before the test ends.

  Callers that start many sessions in one test (the flow explorer, the key walk) stop each one when done, so idle editors do not pile up. Safe to call on a session whose editor already died.
  """
  @spec stop(t()) :: :ok
  def stop(
        %__MODULE__{ctx: ctx, child_id: child_id, children: children, peek_parent: peek} = session
      ) do
    stop_peek_fixture(peek)
    RemoteScene.stop(session.remote_scene)

    # The editor opened its files itself, under the global buffer supervisor; they go with the session, so the next
    # session on the same project directory opens fresh buffers. So does the start file's staged buffer.
    opened = Enum.uniq(opened_buffers(ctx) ++ List.wrap(session.staged))
    _ = ExUnit.Callbacks.stop_supervised(child_id)
    Enum.each(opened, &unlink_and_stop/1)
    Enum.each(children, &ExUnit.Callbacks.stop_supervised/1)

    for pid <- [ctx.buffer, ctx.port], is_pid(pid), Process.alive?(pid) do
      unlink_and_stop(pid)
    end

    :ok
  end

  @spec stop_peek_fixture(
          {GenServer.server(), MingaEditor.Agent.Tasks.Subagent.identity()}
          | nil
        ) :: :ok
  defp stop_peek_fixture(nil), do: :ok

  # Stopping the parent stops its child runners, which stop the child sessions.
  defp stop_peek_fixture({manager, {parent, _child}}) do
    case MingaAgent.SessionManager.stop_session(manager, parent) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  end

  @doc "True while the editor process is alive."
  @spec alive?(t()) :: boolean()
  def alive?(%__MODULE__{ctx: %{editor: editor}}), do: Process.alive?(editor)

  @doc "The key path pressed so far, in inventory notation."
  @spec path(t()) :: String.t()
  def path(%__MODULE__{path: path}), do: path |> Enum.reverse() |> Enum.join(" · ")

  @doc "The id of the window that has focus now."
  @spec window_id(t()) :: pos_integer()
  def window_id(%__MODULE__{ctx: ctx}), do: EditorCase.active_window_id(ctx)

  # AppKit consumes these key equivalents before the editor sees a key event.
  @menu_actions (for {command, {mac, _linux}} <-
                       Minga.Keymap.ShortcutDisplay.cua_desktop_shortcuts(),
                     command != :find_file,
                     into: %{} do
                   [key] = Keys.parse!(mac)

                   action =
                     case command do
                       :toggle_file_tree -> {:toggle_panel, 0}
                       _ -> {:execute_command, Atom.to_string(command)}
                     end

                   {key, action}
                 end)

  @spec press_step(t(), MingaEditor.State.t(), Keys.step()) :: MingaEditor.State.t()
  defp press_step(%__MODULE__{ctx: ctx} = session, state, {:key, codepoint, mods} = key) do
    action =
      case MingaEditor.FocusOwner.derive(state).surface do
        :empty_state when is_map_key(@menu_actions, key) ->
          Map.fetch!(@menu_actions, key)

        :tasks ->
          offer = model(session).ui.tasks_drawer.key_offer
          {:tasks_drawer_action, {:key, codepoint, mods}, {offer, offer != 0}}

        :act_menu ->
          case model(session).ui.act_menu do
            %{bound_keys?: true, id: offer} -> {:act_menu_key, offer, codepoint, mods, true}
            _ordinary -> nil
          end

        :prompt when codepoint == 13 and mods == 0 ->
          # Desktop frontends consume unfocused Return on a partial Extras failure.
          # The separate Retry button sends "retry_failed" instead.
          case state.shell_runtime.state.modal do
            {:onboarding, %{active_step: :extras, finish: %{phase: :failed} = finish}}
            when finish.can_continue_to_home? or finish.can_open_home? ->
              {:surface_action, 194, 1, "open_home", 0}

            _other ->
              nil
          end

        :prompt when codepoint in [?y, ?Y, ?n, ?N] and mods in [0, 1] ->
          case model(session).ui.minibuffer do
            %{mode: :review_confirm, generation: generation} ->
              %MingaEditor.Target{
                surface: :command_completion,
                intent: :accept,
                generation: generation,
                item_id: if(codepoint in [?y, ?Y], do: "Yes", else: "No")
              }

            _ordinary ->
              nil
          end

        :editor when codepoint in [?y, ?n, ?Y] and mods in [0, 1] ->
          # A Review decision needs a presented offer, but a pending key sequence owns its continuation.
          if MingaEditor.Input.key_sequence_pending?(state) or
               MingaEditor.Input.CUA.TUISpaceLeader.pending?(state) or
               state.shell_runtime.state.whichkey.node != nil do
            nil
          else
            case model(session).ui.task_review do
              %{window_id: window, generation: generation, offer: offer}
              when window == state.workspace.windows.active and offer > 0 ->
                command =
                  case codepoint do
                    ?y -> :task_review_keep
                    ?n -> :task_review_reject
                    ?Y -> :task_review_keep_all
                  end

                {:task_review_action, window, generation, offer, {:decision, command}}

              _ordinary ->
                nil
            end
          end

        _other ->
          nil
      end

    if action do
      send(ctx.editor, {:minga_input, {:gui_action, action}})
      EditorCase.editor_state(ctx)
    else
      step(ctx, key)
    end
  end

  defp press_step(%__MODULE__{ctx: ctx}, _state, step), do: step(ctx, step)

  @spec step(EditorCase.editor_ctx(), Keys.step()) :: map()
  defp step(ctx, {:key, 13, 0}) do
    case EditorCase.editor_state(ctx) do
      %{
        shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: %{kind: :new_task, text: text}}}}}
      } = state ->
        goal = String.trim(text)
        next = EditorCase.submit_new_task(ctx)

        if goal != "" and
             state.agent_connection.agent_provider_module in [
               Minga.Test.SessionSlowMockProvider,
               MingaAgent.Providers.Native
             ],
           do: await_drawer_task_turn!(ctx, goal),
           else: next

      _other ->
        EditorCase.send_key_sync(ctx, 13, 0)
    end
  end

  defp step(ctx, {:key, ?., @mod_ctrl}) do
    await_picker_fetch!(ctx)
    EditorCase.send_key_sync(ctx, ?., @mod_ctrl)
  end

  defp step(ctx, {:key, codepoint, mods}), do: EditorCase.send_key_sync(ctx, codepoint, mods)

  defp step(%{editor: editor} = ctx, :pause) do
    # The test config never fires the which-key timer, so a pause delivers the reveal the timer would send.
    generation = EditorCase.editor_state(ctx).shell_runtime.state.whichkey.generation
    send(editor, {:whichkey_reveal, generation})
    EditorCase.editor_state(ctx)
  end

  @spec opened_buffers(EditorCase.editor_ctx()) :: [pid()]
  defp opened_buffers(%{editor: editor} = ctx) do
    if Process.alive?(editor),
      do: MingaEditor.Handlers.BufferRegistry.buffer_inventory(EditorCase.editor_state(ctx)),
      else: []
  catch
    :exit, _reason -> []
  end

  @spec unlink_and_stop(pid()) :: :ok
  defp unlink_and_stop(pid) do
    Process.unlink(pid)
    GenServer.stop(pid, :normal)
  catch
    :exit, _reason -> :ok
  end

  @spec record(t(), String.t()) :: t()
  defp record(%__MODULE__{path: path} = session, label), do: %{session | path: [label | path]}

  @shared_parser Minga.Test.Storyboard.Parser

  @doc """
  The child spec of the parser every storyboard session shares.

  `test/test_helper.exs` starts it once, before any test runs, because it opens the native `minga-parser` Port and OS processes must not be spawned while async tests run. Sessions only register their buffers with it.
  """
  @spec shared_parser_child_spec() :: Supervisor.child_spec()
  def shared_parser_child_spec,
    do: Supervisor.child_spec({Minga.Parser.Pool, name: @shared_parser}, id: @shared_parser)

  @spec shared_parser!() :: GenServer.server()
  defp shared_parser! do
    case Process.whereis(@shared_parser) do
      nil ->
        raise "the storyboard parser is not running; test/test_helper.exs starts it with Session.shared_parser_child_spec/0"

      _pid ->
        @shared_parser
    end
  end

  # File and special buffers wait for the final render. Only a supported grammar waits for the parser.
  @spec settle_highlights(EditorCase.editor_ctx(), GenServer.server() | nil) :: :ok
  defp settle_highlights(ctx, parser) do
    if EditorCase.editor_state(ctx).workspace.buffers.active,
      do: await_highlights!(ctx, parser),
      else: :ok
  end

  # The parser answers asynchronously: the buffer takes the spans and publishes its syntax, the editor adopts it and
  # schedules a render; conceals and fold ranges follow, and the parse's completion, which the buffer publishes with its
  # fold ranges, ends the parse. A session is ready when the newest parse is complete and, when it renders, the frame
  # that shows all of it has reached the headless frontend (#4314). The editor adopts each step and records each render
  # receipt in a handled message, so the check runs again after each message the editor handles.
  @spec await_highlights!(EditorCase.editor_ctx(), GenServer.server() | nil) :: :ok
  defp await_highlights!(%{rendering: :disabled}, nil), do: :ok

  defp await_highlights!(ctx, parser) do
    message =
      if parser do
        "the storyboard parser applied no highlights, or never completed the parse; " <>
          "is priv/minga-parser built and current (mix native.build.support)?"
      else
        "the storyboard frame did not reach the headless frontend"
      end

    HandledObserver.await_any(
      [ctx.editor],
      fn ->
        state = EditorCase.editor_state(ctx)
        (is_nil(parser) or highlights_settled?(state)) and rendered?(ctx, state)
      end,
      message: message
    )

    :ok
  end

  defp rendered?(%{rendering: :disabled}, _state), do: true

  defp rendered?(%{port: port}, state) do
    correlation = state.render.render_correlation

    settled =
      not RenderCorrelation.scheduled?(correlation) and
        RenderCorrelation.last_receipt_revision(correlation) >=
          RenderCorrelation.latest_intent_revision(correlation)

    # The receipt says the renderer handed the frame over; reading the port orders this after the port applied it.
    if settled, do: Minga.Test.HeadlessPort.ready?(port)
    settled
  end

  @spec await_parser_command!(EditorCase.editor_ctx(), MingaEditor.State.t()) ::
          MingaEditor.State.t()
  defp await_parser_command!(ctx, state) do
    case MingaEditor.Input.Ordered.waiting_for(state) do
      {:parser, _ref} ->
        HandledObserver.await_any(
          [ctx.editor],
          fn ->
            case MingaEditor.Input.Ordered.waiting_for(EditorCase.editor_state(ctx)) do
              {:parser, _} -> false
              _settled -> true
            end
          end,
          message: "the parser-backed editor command did not settle"
        )

        EditorCase.editor_state(ctx)

      _other ->
        state
    end
  end

  # An async picker (project search, find file) opens while it loads and fills in when its fetch lands.
  # A scenario that ends on one is the frame after the fetch, so pressing waits for it, and for the frame that shows it.
  # The editor takes the fetch, the file tree listing and the render receipt in handled messages.
  @spec await_picker_fetch!(EditorCase.editor_ctx()) :: :ok
  defp await_picker_fetch!(ctx) do
    HandledObserver.await_any(
      [ctx.editor],
      fn ->
        state = EditorCase.editor_state(ctx)
        not picker_loading?(state) and not tree_loading?(state) and rendered?(ctx, state)
      end,
      message: "the picker fetch or file tree load did not finish"
    )

    :ok
  end

  # A rerooted or opened file tree lists its folder off the Editor process.
  @spec tree_loading?(MingaEditor.State.t()) :: boolean()
  defp tree_loading?(state),
    do: MingaEditor.State.FileTree.status(state.workspace.file_tree) == :loading

  @spec picker_loading?(MingaEditor.State.t()) :: boolean()
  defp picker_loading?(state),
    do: match?({:picker, %{picker_ui: %{load_status: :loading}}}, state.shell_runtime.state.modal)

  @spec highlights_settled?(MingaEditor.State.t()) :: boolean()
  defp highlights_settled?(state) do
    buffer =
      case TaskReviewWorkflow.focused(state) do
        {_, {_, _, parent}} ->
          case state.workspace.windows.map[parent] do
            %MingaEditor.Window{content: {:buffer, buffer}} -> buffer
            %MingaEditor.Window{content: {:agent_chat, _}} -> nil
          end

        nil ->
          state.workspace.buffers.active
      end

    focused_highlighted?(state, buffer) and
      Enum.all?(MingaEditor.HighlightSync.shown_buffers(state), &highlight_current?(state, &1))
  end

  # The focused file shows spans, so a scenario never passes on a parse that applied none.
  @spec focused_highlighted?(MingaEditor.State.t(), pid() | nil) :: boolean()
  defp focused_highlighted?(_state, nil), do: true

  defp focused_highlighted?(state, buffer) do
    not grammar?(buffer) or
      MingaEditor.UI.Highlight.has_line_spans?(
        MingaEditor.HighlightSync.get_highlight(state, buffer)
      )
  end

  # A buffer's highlights are current when its newest parse is complete and read the buffer's text as it is now.
  # A settled parse of older text is not enough: after an edit (a scripted agent's review edits, a key) the old parse
  # stays settled until the reparse arrives, and the frame would show the edited lines without syntax.
  @spec highlight_current?(MingaEditor.State.t(), pid()) :: boolean()
  defp highlight_current?(state, buffer) do
    if grammar?(buffer) do
      highlight = MingaEditor.HighlightSync.get_highlight(state, buffer)
      {_version, sequence} = Buffer.sync_revision(buffer)

      MingaEditor.UI.Highlight.parse_settled?(highlight) and
        match?(
          {_, _, parsed} when parsed >= sequence,
          Syntax.parse(MingaEditor.UI.Highlight.syntax(highlight))
        )
    else
      true
    end
  end

  @spec grammar?(pid()) :: boolean()
  defp grammar?(buffer),
    do:
      match?(
        {:ok, _language},
        Minga.Language.Grammar.language_for_filetype(Buffer.filetype(buffer))
      )

  # The relay is a supervised child of the test, stopped with the session.
  @spec start_relay(EditorCase.editor_ctx(), GenServer.server() | nil) :: [term()]
  defp start_relay(_ctx, nil), do: []

  defp start_relay(ctx, parser) do
    id = {:storyboard_parser_relay, make_ref()}

    ExUnit.Callbacks.start_supervised!(
      {Minga.Test.Storyboard.ParserRelay, registry: ctx.events_registry, parser: parser},
      id: id
    )

    [id]
  end

  @spec fixture_options(keyword()) :: {keyword(), [term()]}
  defp fixture_options(opts) do
    values = Keyword.get(opts, :options, [])
    theme = Keyword.get(opts, :theme)
    start_options(if theme, do: Keyword.put(values, :theme, theme), else: values)
  end

  @spec start_options(keyword()) :: {keyword(), [term()]}
  defp start_options(values) do
    # A scenario's edits must still be unsaved when it is captured. The default one-second autosave would save them
    # on a slow machine before the capture, so the tab drops its [+] and themes draw different grids.
    # A setup reload can change the application's persistence settings mid-run.
    values =
      values
      |> Keyword.put_new(:auto_save_delay_ms, 0)
      |> Keyword.put_new(:persist_known_projects, false)
      |> Keyword.put_new(:persist_recent_files, false)

    events = :"minga_storyboard_events_#{System.unique_integer([:positive])}"
    ExUnit.Callbacks.start_supervised!({Minga.Events, name: events}, id: events)
    options_id = {:storyboard_options, events}

    options =
      ExUnit.Callbacks.start_supervised!(
        {Minga.Config.Options, name: nil, events_registry: events},
        id: options_id
      )

    Enum.each(values, fn {key, value} ->
      {:ok, _configured} = Minga.Config.Options.set(options, key, value)
    end)

    # Keep `events` under ExUnit supervision until test exit because `Registry.register/3` links subscribed test processes.
    {[events_registry: events, options_server: options], [options_id]}
  end

  # A review creation writes a new file to disk, so it must not use the fixed render root a later theme or another
  # capture will open.
  @spec make_project(Path.t() | nil, Path.t(), String.t() | nil, boolean(), [Path.t()]) ::
          Path.t()
  # Under `tmp/MingaEditor.*`, the project registry treats the root as a test fixture and never remembers it, so a
  # session that opens its project (the home's recent-project row) cannot add it to another session's project list.
  defp make_project(root, file_name, content, private?, files) when is_nil(root) or private? do
    name = if root, do: Path.basename(root), else: "project"
    private_root = Path.join([TempDir.create!(), "tmp", "MingaEditor.Storyboard", name])
    write_project(private_root, file_name, content, :private, files)
  end

  defp make_project(root, file_name, content, false, files) do
    write_project(root, file_name, content, :shared, files)
  end

  @spec write_project(Path.t(), Path.t(), String.t() | nil, :private | :shared, [Path.t()]) ::
          Path.t()
  defp write_project(root, file_name, content, sharing, files) do
    Enum.each(files, fn relative ->
      contents = File.read!(Path.join(@fixture_project, relative))
      write_fixture!(Path.join(root, relative), contents, sharing)
    end)

    cond do
      content -> write_fixture!(Path.join(root, file_name), content, sharing)
      files == [] -> File.mkdir_p!(root)
      true -> :ok
    end

    # The scenarios search for words the project does not hold, so the search answers from memory, never ripgrep.
    :ok = Minga.Test.ProjectSearchStub.set_results(root, [])
    root
  end

  @spec fixture_files() :: [Path.t()]
  defp fixture_files do
    @fixture_project
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, @fixture_project))
  end

  @spec write_fixture!(Path.t(), String.t(), :private | :shared) :: :ok
  defp write_fixture!(path, content, :private) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp write_fixture!(path, content, :shared) do
    # The next theme and concurrent captures already have most of these files.
    case File.read(path) do
      {:ok, ^content} -> :ok
      _needs_refresh -> atomic_write!(path, content)
    end
  end

  @spec atomic_write!(Path.t(), String.t()) :: :ok
  defp atomic_write!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    temporary = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(temporary, content)
    File.rename!(temporary, path)
  end

  @spec displayed_queue!(t()) :: Minga.RenderModel.UI.Queue.t()
  defp displayed_queue!(session) do
    case model(session) do
      %Model{ui: %{agent_queue: %{visible?: true} = queue}} -> queue
      _hidden -> raise ExUnit.AssertionError, message: "The queue is not displayed"
    end
  end

  @spec queue_action(Minga.RenderModel.UI.Queue.t(), atom(), term(), term()) :: click()
  defp queue_action(queue, action, row, removed),
    do:
      {:gui_action,
       {:agent_queue_action, {queue.workspace_id, queue.record_id}, action, row, removed}}

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
