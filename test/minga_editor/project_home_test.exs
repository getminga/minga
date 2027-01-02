defmodule MingaEditor.ProjectHomeTest do
  @moduledoc """
  The project home, `*home*`, in the running editor: a resting view where `q` does nothing, number keys open recent files, `SPC p h` brings it back over open buffers without letting keys reach a hidden buffer, and `SPC q n` starts fresh into it.
  """

  # The screenshot regression drives the real native file reader.
  use Minga.Test.EditorCase, async: false
  @moduletag timeout: 30_000

  alias Minga.Command.Registry
  alias Minga.Config.Options
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.EmptyStateEncoder
  alias Minga.RenderModel.UI.EmptyState
  alias Minga.Test.{AgentSessionStart, Call, HandledObserver, ScriptedProvider}
  alias MingaAgent.Session
  alias MingaEditor.CommandStateHelpers
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.EmptyState, as: HomeInput
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Startup
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.FileTree
  alias MingaEditor.State.Frontend
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Picker.FetchEffect
  alias MingaEditor.{VimState, Window, WindowTree}

  setup tags do
    if tags[:no_project_fixture] do
      :ok
    else
      root = Path.join(Minga.Test.TempDir.create!(), "project")
      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject do\nend\n")
      File.write!(Path.join(root, "lib/a.ex"), "alpha\nbeta\n")
      %{root: root}
    end
  end

  defp second_file(ctx) do
    path = Path.join(ctx.root, "lib/b.ex")
    File.write!(path, "bravo\n")
    path
  end

  defp home_state(opts \\ []) do
    editing_model = Keyword.get(opts, :editing_model, :vim)
    window = Window.new_empty_state(1, 24, 80)

    workspace = %SessionState{
      windows: Windows.new(WindowTree.new(1), 1, 2, %{1 => window}),
      editing: VimState.new()
    }

    home_opts =
      Keyword.merge(
        [
          place: :project,
          recents: ["lib/a.ex"],
          projects: [],
          git: nil,
          editing_model: editing_model
        ],
        Keyword.get(opts, :home, [])
      )

    %EditorState{
      workspace: SessionState.enter_home(workspace, home_opts),
      interaction:
        Interaction.new(
          Keyword.take(opts, [:editing_model, :keymap_server, :options_server, :command_registry])
        ),
      frontend: Frontend.new(rendering: :disabled)
    }
  end

  defp file_home(root, opts \\ []) do
    home = [project_root: root, recents: Keyword.get(opts, :recents, ["lib/a.ex"])]
    dependencies = with_private_options([])
    options = Keyword.fetch!(dependencies, :options_server)
    events = Keyword.fetch!(dependencies, :events_registry)
    assert {:ok, _} = Options.set(options, :persist_recent_files, false)
    assert {:ok, _} = Options.set(options, :auto_save_delay_ms, 0)

    state =
      home_state(
        home: home,
        options_server: options,
        editing_model: Keyword.get(opts, :editing_model, :vim)
      )

    paths = Enum.map(home[:recents], &Path.join(root, &1)) ++ Keyword.get(opts, :extra_paths, [])

    on_exit(fn ->
      for path <- paths, {:ok, buffer} <- [Minga.Buffer.pid_for_file(path)] do
        DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer)
      end
    end)

    %{
      state
      | extension_surfaces:
          ExtensionSurfaces.install_events_registry(state.extension_surfaces, events)
    }
  end

  defp native_home_state(options, provider_opts) do
    state = home_state(options_server: options)

    connection =
      AgentConnection.new(
        MingaAgent.Providers.Native,
        provider_opts,
        AgentConnection.default_arrival_budget_ms(),
        self()
      )

    Launchpad.refresh_readiness(%{state | agent_connection: connection})
  end

  defp home_options(overrides \\ []) do
    options = Keyword.fetch!(with_private_options([]), :options_server)
    for {key, value} <- overrides, do: assert({:ok, _} = Options.set(options, key, value))
    options
  end

  defp assert_recent_file_open(state, path) do
    refute HomeInput.showing_home?(state)
    assert Minga.Buffer.file_path(state.workspace.buffers.active) == path
    state.workspace.buffers.active
  end

  defp decoded_input(state, event) do
    {:noreply, next} = MingaEditor.handle_info({:minga_input, event}, state)
    next
  end

  defp home_click(item_id) do
    action = "activate_item"

    {:ok, event} =
      Protocol.decode_event(
        <<0x07, 0x8A, 192, 1::64, byte_size(action), action::binary, 0::64, 0::64,
          byte_size(item_id)::16, item_id::binary>>
      )

    event
  end

  defp dispatch_home_click(state, item_id) do
    {:gui_action, click} = home_click(item_id)
    GuiActionHandler.dispatch(state, click)
  end

  defp decoded_keys(state, keys) do
    Enum.reduce(keys, state, &decoded_input(&2, {:key_press, &1, 0}))
  end

  defp decoded_ex(state, command) do
    state |> decoded_keys(~c":#{command}") |> decoded_input({:key_press, 13, 0})
  end

  defp home_with_recent_open(root) do
    state = file_home(root)
    options = state.interaction.options_server
    assert {:ok, _} = Options.set(options, :persist_known_projects, false)

    project =
      start_supervised!(
        {Minga.Project,
         name: nil,
         subscribe: false,
         startup_directory: root,
         options_server: options,
         file_find_module: Minga.Project.SlowFileFind,
         command_frecency: %{}}
      )

    shell = ShellState.install_tab_bar(Runtime.state(state.shell_runtime), TabBar.new_empty())
    file_tree = FileTree.set_project_root(state.workspace.file_tree, root)

    state = %{
      state
      | interaction: %{state.interaction | project_server: project},
        shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell),
        workspace: SessionState.set_file_tree(state.workspace, file_tree)
    }

    decoded_keys(state, [?1])
  end

  defp command_scheduler do
    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())
    scheduler
  end

  defp settle_home_picker(state, source) do
    assert EffectScheduler.active?(state.effect_scheduler, FetchEffect)
    state = CommandStateHelpers.settle_effects(state, FetchEffect)

    assert {:picker, %{picker_ui: %{source: ^source, load_status: :ready}}} =
             state.shell_runtime.state.modal

    state
  end

  defp assert_completed_home_turn(ctx, draft, reply) do
    session = Conversations.session(editor_state(ctx))
    assert is_pid(session)

    assert HandledObserver.await(session, fn _ ->
             Session.status(session) == :idle and {:assistant, reply} in Session.messages(session)
           end)

    wait_until(ctx, fn state ->
      id = Conversations.focused_id(state)

      match?({:ok, %{pending_home_draft: nil}}, Conversations.fetch(state, id)) and
        map_size(state.agent_connection.session_follow_ups) == 0
    end)

    assert [^draft] = for({:user, text} <- Session.messages(session), do: text)
    assert Session.get_queued_messages(session) == {[], []}
    session
  end

  defp assert_one_scripted_prompt(session, provider) do
    assert Session.get_provider(session) == provider
    # This call crosses Session to the same provider, after its earlier prompt messages.
    assert {:ok, []} = Session.get_commands(session)
    assert ScriptedProvider.prompt_count(provider) == 1
  end

  defp buffer_state(editing_model) do
    state =
      MingaEditor.RenderPipeline.TestHelpers.base_state(
        content: "hello\nworld",
        filetype: :text,
        rendering: :disabled,
        port_manager: nil
      )

    %{state | interaction: Interaction.new(editing_model: editing_model)}
  end

  defp submit_connected_home(root, text) do
    state =
      home_state(
        home: [project_root: root, provider_status: :connected],
        options_server: home_options()
      )

    file_tree = FileTree.set_project_root(state.workspace.file_tree, root)
    workspace = SessionState.set_file_tree(state.workspace, file_tree)

    owner = self()
    manager = start_supervised!({Task, fn -> home_start_manager(owner) end}, id: make_ref())

    connection =
      AgentConnection.new(
        ScriptedProvider,
        [],
        AgentConnection.default_arrival_budget_ms(),
        manager
      )

    pending =
      %{state | agent_connection: connection, workspace: workspace}
      |> decoded_input(
        {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, text}}
      )
      |> decoded_input({:gui_action, {:surface_action, 192, 1, "composer_submit", 0}})

    {pending, manager}
  end

  defp home_start_manager(owner) do
    receive do
      {:"$gen_call", from, {:start_session, opts}} ->
        send(owner, {:home_start_requested, from, opts})

      {:reply, from, result} ->
        GenServer.reply(from, result)
    end

    home_start_manager(owner)
  end

  defp settle_home_start(state) do
    AgentSessionStart.settle(state, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
  end

  defp open_home(ctx, opts \\ []) do
    opts =
      Keyword.merge(
        [
          empty: true,
          project_root: ctx.root,
          home: [place: :project, recents: ["lib/a.ex"], git: nil],
          agent_provider_module: Minga.Test.ScriptedProvider,
          rendering: :disabled
        ],
        opts
      )

    opts =
      if opts[:agent_provider_module] == Minga.Test.ScriptedProvider,
        do:
          Keyword.put_new_lazy(opts, :agent_provider_opts, fn ->
            Minga.Test.ScriptedProvider.scripts([])
          end),
        else: opts

    start_editor("", with_private_options(opts))
  end

  defp with_private_options(opts) do
    if Keyword.has_key?(opts, :options_server) do
      opts
    else
      opts =
        Keyword.put_new_lazy(opts, :events_registry, fn ->
          name = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
          start_supervised!({Minga.Events, name: name}, id: name)
          name
        end)

      events = Keyword.fetch!(opts, :events_registry)
      options = start_supervised!({Options, name: nil, events_registry: events}, id: make_ref())
      Keyword.put(opts, :options_server, options)
    end
  end

  defp showing_home?(editor), do: editor |> editor_state() |> HomeInput.showing_home?()

  defp send_ex_command(editor, command) do
    send_keys_async(editor, ":#{command}<CR>")
    editor_state(editor)
  end

  for {key, direction} <- [{?s, :horizontal}, {?v, :vertical}] do
    @tag :no_project_fixture
    test "<Space>w#{<<key>>} from Home splits into visible buffer panes without an opaque Home overlay" do
      state = home_state(options_server: home_options())
      assert HomeInput.showing_home?(state)

      before_model =
        state
        |> MingaEditor.Frontend.Emit.Context.from_editor_state()
        |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

      assert before_model.visible?

      state = decoded_keys(state, [32, ?w, unquote(key)])

      on_exit(fn ->
        Enum.each(state.workspace.buffers.list, fn pid ->
          DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, pid)
        end)
      end)

      refute HomeInput.showing_home?(state)
      assert state.workspace.launchpad == nil
      assert MingaEditor.State.Windows.split?(state.workspace.windows)

      assert {:split, unquote(direction), {:leaf, first}, {:leaf, second}, _ratio} =
               state.workspace.windows.tree

      assert %{content: {:buffer, buf}} = state.workspace.windows.map[first]
      assert %{content: {:buffer, ^buf}} = state.workspace.windows.map[second]
      assert state.workspace.buffers.active == buf
      assert Minga.Buffer.buffer_name(buf) == "Untitled-1"

      after_model =
        state
        |> MingaEditor.Frontend.Emit.Context.from_editor_state()
        |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

      refute after_model.visible?
    end
  end

  test "a project opens on its home, and q does nothing there", ctx do
    editor = open_home(ctx)
    assert showing_home?(editor)

    send_keys_sync(editor, "q")

    assert showing_home?(editor)
    assert editor_state(editor).workspace.buffers.list == []
  end

  @tag :no_project_fixture
  test "Vim i focuses the Home composer instead of creating an Untitled buffer, and CUA launches focused" do
    state = home_state()
    refute state.workspace.launchpad.composer_focused?

    focused = decoded_keys(state, ~c"i")
    assert HomeInput.showing_home?(focused)
    assert focused.workspace.buffers.list == []
    assert focused.workspace.launchpad.composer_focused?

    typed = decoded_keys(focused, ~c"Hello 123 jk")
    assert typed.workspace.launchpad.composer_text == "Hello 123 jk"

    escaped = decoded_keys(typed, [27])
    refute escaped.workspace.launchpad.composer_focused?

    cua = home_state(editing_model: :cua)
    assert cua.workspace.launchpad.composer_focused?
  end

  @tag :no_project_fixture
  test "composer submit ignores empty text and preserves the draft when no provider is configured" do
    state = home_state(home: [place: :outside, provider_status: :none])
    state = %{state | effect_scheduler: command_scheduler()}
    state = decoded_keys(state, ~c"i   " ++ [13])
    assert HomeInput.showing_home?(state)
    assert state.shell_runtime.state.modal == :none

    source = MingaEditor.UI.Picker.AgentConnectionSource

    state =
      state
      |> decoded_input(
        {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep me"}}
      )
      |> decoded_input({:gui_action, {:surface_action, 192, 1, "composer_submit", 0}})
      |> settle_home_picker(source)

    assert state.workspace.launchpad.composer_text == "Keep me"
    assert HomeInput.showing_home?(state)
    state = decoded_keys(state, [27])
    assert state.shell_runtime.state.modal == :none

    state =
      state
      |> decoded_input({:gui_action, {:surface_action, 192, 1, "pick_model", 0}})
      |> settle_home_picker(source)

    assert state.workspace.launchpad.composer_text == "Keep me"
  end

  test "a connected Home composer sends its exact multiline draft once and opens the conversation",
       ctx do
    connected =
      open_home(ctx,
        agent_provider_opts:
          Minga.Test.ScriptedProvider.script([
            {:event, %MingaAgent.Event.AgentStart{}},
            {:event, %MingaAgent.Event.TextDelta{delta: "Reply"}},
            {:event, %MingaAgent.Event.AgentEnd{}}
          ])
      )

    send(
      connected.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Draft prompt"}}}
    )

    send(
      connected.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_insert_newline", 0}}}
    )

    assert editor_state(connected).workspace.launchpad.composer_text == "Draft prompt\n"

    send(
      connected.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    refute showing_home?(connected)
    state = editor_state(connected)
    id = Conversations.focused_id(state)
    assert is_binary(id)
    assert map_size(state.conversations) == 1
    assert editor_state(connected).workspace.launchpad.composer_text == ""
    assert_receive {:scripted_provider_prompt, provider, "Draft prompt\n"}
    session = assert_completed_home_turn(connected, "Draft prompt\n", "Reply")
    assert_one_scripted_prompt(session, provider)
  end

  test "a warm Home frame publishes attachment changes and a renewed drop offer" do
    alias MingaEditor.Frontend.Emit.Context
    alias MingaEditor.RenderModel.UI.Builder
    alias MingaEditor.Renderer.SurfaceCache

    state = home_state(options_server: home_options())
    home = state.workspace.launchpad
    offer = home.composer_image_offer

    render = fn home, surface_cache ->
      workspace = SessionState.set_launchpad(state.workspace, home)
      ctx = Context.from_editor_state(%{state | workspace: workspace})
      Builder.build_ui_cached(%{ctx | surface_cache: surface_cache}, nil, nil)
    end

    {%{empty_state: before}, cache} = render.(home, SurfaceCache.new())
    assert %{composer_image_offer: ^offer, composer_images: []} = before
    {before_command, encoder_cache} = EmptyStateEncoder.encode(before, Caches.new())

    image = %{
      path: "/capture/From Finder.png",
      bytes: "image",
      media_type: "image/png",
      byte_size: 5,
      sha256: ""
    }

    assert {:ok, reading} = Launchpad.begin_composer_image_drop(home, offer, 1, 1)
    assert {:ok, attached} = Launchpad.finish_composer_image_drop(reading, offer, [image])
    {%{empty_state: with_image}, cache} = render.(attached, cache)
    assert %{composer_images: [{id, "From Finder.png"}]} = with_image
    {command, encoder_cache} = EmptyStateEncoder.encode(with_image, encoder_cache)
    assert is_binary(command) and command =~ "From Finder.png"

    removed = Launchpad.remove_composer_image(attached, id)
    {%{empty_state: without_image}, cache} = render.(removed, cache)
    assert %{composer_images: []} = without_image

    assert {^before_command, encoder_cache} =
             EmptyStateEncoder.encode(without_image, encoder_cache)

    assert {:ok, pending} = Launchpad.reserve_composer_image(removed, offer, 2)
    canceled = Launchpad.cancel_composer_image(pending, offer, 2)
    {%{empty_state: renewed}, _cache} = render.(canceled, cache)
    assert %{composer_image_offer: new_offer, composer_images: []} = renewed
    assert new_offer != offer
    {command, _encoder_cache} = EmptyStateEncoder.encode(renewed, encoder_cache)
    assert is_binary(command)
  end

  test "Home sends the remaining screenshot with its first prompt after the source is removed",
       ctx do
    provider_opts =
      Minga.Test.ScriptedProvider.script([
        {:event, %MingaAgent.Event.AgentStart{}},
        {:event, %MingaAgent.Event.TextDelta{delta: "I see the screenshot"}},
        {:event, %MingaAgent.Event.AgentEnd{}}
      ])

    session_manager = MingaAgent.ArtifactRuntimeCase.start_session_manager()
    owner = self()
    start_proxy = start_supervised!({Task, fn -> home_start_manager(owner) end}, id: make_ref())

    editor =
      open_home(ctx,
        agent_session_manager: start_proxy,
        agent_provider_opts: [observe_requests?: true] ++ provider_opts
      )

    source = Path.join(ctx.root, "Screenshot.png")
    other = Path.join(ctx.root, "From Finder.png")
    bytes = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> <> :binary.copy(<<1>>, 150_000)
    File.write!(source, bytes)
    File.write!(other, <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "other">>)

    draft = "Explain this screenshot."

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, draft}}}
    )

    before = editor_state(editor).workspace
    offer = before.launchpad.composer_image_offer

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_image_promise", 1, offer, ""}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert editor_state(editor).workspace.launchpad.composer_image_promise == 1
    refute_receive {:home_start_requested, _, _}, 0

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:drop_files, 1, {:home, offer}, [source]}}}
    )

    wait_until(editor, fn state ->
      match?([{_, %{path: ^source}}], state.workspace.launchpad.composer_images)
    end)

    send(editor.editor, {:minga_input, {:gui_action, {:drop_files, 2, {:home, offer}, [other]}}})

    wait_until(editor, fn state ->
      match?(
        [{_, %{path: ^source}}, {_, %{path: ^other}}],
        state.workspace.launchpad.composer_images
      )
    end)

    assert showing_home?(editor)
    attached = editor_state(editor)
    assert attached.workspace.buffers == before.buffers
    refute_receive {:scripted_provider_request, _}, 0

    assert %{state: :redacted} =
             MingaEditor.format_status(%{state: attached, message: :unrelated})

    intent = MingaEditor.RenderPipeline.Intent.from_editor_state(attached)
    assert intent.workspace.launchpad.composer_images == []
    assert [{_, "Screenshot.png"}, {_, "From Finder.png"}] = intent.frame.home_composer_images

    home = attached.workspace.launchpad
    [{keep, _}, {remove, _}] = home.composer_images

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_remove_image", remove}}}
    )

    assert [{^keep, _}] = editor_state(editor).workspace.launchpad.composer_images
    File.rm!(source)

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert_receive {:home_start_requested, from, opts}

    assert {:ok, _id, _session} =
             started =
             MingaAgent.SessionManager.start_session(
               session_manager,
               Keyword.put(opts, :provider_capabilities, [:images])
             )

    send(start_proxy, {:reply, from, started})

    assert_receive {:scripted_provider_request, request}

    assert [
             %{
               content: [
                 %ReqLLM.Message.ContentPart{type: :text, text: ^draft},
                 %ReqLLM.Message.ContentPart{type: :image, media_type: "image/png", data: ^bytes}
               ]
             }
           ] = Enum.filter(request.messages, &(&1.role == :user))

    refute showing_home?(editor)
    assert editor_state(editor).workspace.launchpad.composer_images == []
    session = Conversations.session(editor_state(editor))

    assert HandledObserver.await(session, fn _ ->
             {:assistant, "I see the screenshot"} in Session.messages(session)
           end)

    assert [{:user, ^draft, [_attachment]}] =
             Enum.filter(Session.messages(session), &match?({:user, _, _}, &1))

    state = editor_state(editor)
    failed_draft = %{text: draft, root: home.root, images: [hd(home.composer_images)]}
    origin = state.last_conversation

    state =
      state
      |> MingaEditor.State.show_home()
      |> MingaEditor.Commands.Launchpad.change_composer("New draft")
      |> MingaEditor.Commands.AgentSession.track_pending_home_draft(origin, session, failed_draft)

    retained =
      MingaEditor.Handlers.EventDispatcher.background_conversation_event(
        state,
        origin,
        session,
        {:error, "First send failed"}
      )

    assert {:ok, %{restored_home_draft_error: "First send failed"}} =
             Conversations.fetch(retained, origin)

    assert retained.workspace.launchpad.composer_text == "New draft"
    assert retained.workspace.launchpad.composer_images == []

    empty = MingaEditor.Commands.Launchpad.change_composer(retained, "")
    offer = empty.workspace.launchpad.composer_image_offer

    receiving =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        empty,
        {:surface_action_payload, 192, 1, "composer_image_promise", 3, offer, ""}
      )

    assert ^receiving = Launchpad.recover_home_image_prompt(receiving)

    recovered =
      receiving
      |> MingaEditor.Commands.Launchpad.cancel_composer_image(offer, 3)
      |> MingaEditor.State.show_home()

    assert ^failed_draft =
             MingaEditor.State.Launchpad.composer_submission(recovered.workspace.launchpad)

    assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(recovered, origin)

    offer = recovered.workspace.launchpad.composer_image_offer

    covered =
      recovered
      |> MingaEditor.Handlers.GuiActionHandler.dispatch(
        {:surface_action_payload, 192, 1, "composer_image_promise", 3, offer, ""}
      )
      |> MingaEditor.Commands.Launchpad.pick_model()

    covered =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        covered,
        {:drop_files, 3, {:home, offer}, [other]}
      )

    assert covered.workspace.launchpad.composer_image_promise == nil
    assert covered.workspace.launchpad.composer_image_offer != offer

    assert ^failed_draft =
             MingaEditor.State.Launchpad.composer_submission(covered.workspace.launchpad)
  end

  test "Home reports an expired image promise and ignores an older expiry" do
    home = home_state()
    offer = home.workspace.launchpad.composer_image_offer

    pending =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        home,
        {:surface_action_payload, 192, 1, "composer_image_promise", 1, offer, ""}
      )

    assert {:noreply, ^pending} =
             MingaEditor.handle_info({:home_image_promise_expired, offer, 2}, pending)

    assert {:noreply, expired} =
             MingaEditor.handle_info({:home_image_promise_expired, offer, 1}, pending)

    assert expired.workspace.launchpad.composer_image_promise == nil
    assert expired.workspace.launchpad.composer_image_offer != offer
    assert NoticeWorkflow.message(expired) == "The dropped image did not arrive. Drop it again."
  end

  test "Home accepts raw image data drops and refuses unsupported raw bytes with provenance",
       ctx do
    Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)

    editor =
      open_home(ctx,
        editing_model: :cua,
        capabilities: %MingaEditor.Frontend.Capabilities{
          frontend_type: :native_gui,
          semantic_ui: true
        },
        record_packets: true
      )

    offer = editor_state(editor).workspace.launchpad.composer_image_offer
    png = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "home-pixels">>

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:drop_image_data, 10, {:home, offer},
         %{media_type: "image/png", suggested_name: "", source_label: "Firefox", data: png}}}}
    )

    wait_until(editor, fn state ->
      match?([{_, %{path: "image.png", bytes: ^png}}], state.workspace.launchpad.composer_images)
    end)

    assert_home_logged(:info, "Attached image.png from Firefox as Image 1 · PNG · 19 bytes")

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:drop_image_data, 11, {:home, offer},
         %{media_type: "", suggested_name: "diagram.png", source_label: "", data: png}}}}
    )

    wait_until(editor, fn state ->
      match?(
        [{_, %{path: "image.png"}}, {_, %{path: "diagram.png", bytes: ^png}}],
        state.workspace.launchpad.composer_images
      )
    end)

    assert_home_logged(
      :info,
      "Attached diagram.png (dropped image data) as Image 2 · PNG · 19 bytes"
    )

    attached = editor_state(editor)
    intent = MingaEditor.RenderPipeline.Intent.from_editor_state(attached)
    assert [{_, "image.png"}, {_, "diagram.png"}] = intent.frame.home_composer_images

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:drop_image_data, 12, {:home, offer},
         %{
           media_type: "image/bmp",
           suggested_name: "bad.bmp",
           source_label: "Firefox",
           data: "BM...."
         }}}}
    )

    assert_home_logged(
      :warning,
      "Not attached: bad.bmp from Firefox isn't a PNG, JPEG, GIF or WebP image"
    )

    wait_until(editor, fn state ->
      NoticeWorkflow.message(state) ==
        "Not attached: bad.bmp isn't a PNG, JPEG, GIF or WebP image"
    end)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:drop_image_data, 13, {:home, offer},
         %{media_type: "image/bmp", suggested_name: "bad.bmp", source_label: "", data: "BM...."}}}}
    )

    assert_home_logged(
      :warning,
      "Not attached: bad.bmp (dropped image data) isn't a PNG, JPEG, GIF or WebP image"
    )

    wait_until(editor, fn _state ->
      {13, :refused, "Not attached: bad.bmp isn't a PNG, JPEG, GIF or WebP image"} in home_drop_results(
        editor.port
      )
    end)

    assert home_drop_results(editor.port) == [
             {10, :attached, "Attached image.png"},
             {11, :attached, "Attached diagram.png"},
             {12, :refused, "Not attached: bad.bmp isn't a PNG, JPEG, GIF or WebP image"},
             {13, :refused, "Not attached: bad.bmp isn't a PNG, JPEG, GIF or WebP image"}
           ]

    assert [_, _] = editor_state(editor).workspace.launchpad.composer_images

    # Rejected file drop on Home (e.g. >25 MB) also writes a *Messages* warning.
    huge_file = Path.join(ctx.root, "huge-home.png")

    File.write!(
      huge_file,
      <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, :binary.copy(<<0>>, 25 * 1024 * 1024)::binary>>
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:drop_files, 14, {:home, offer}, [huge_file]}}}
    )

    assert_home_logged(:warning, "Not attached: the dropped file is")
  end

  test "Home refuses an oversized PNG file drop with a *Messages* warning while preserving typed prompt",
       ctx do
    Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)

    editor =
      open_home(ctx,
        editing_model: :cua,
        capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gtk),
        record_packets: true
      )

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep my prompt"}}}
    )

    wait_until(editor, fn state ->
      state.workspace.launchpad.composer_text == "Keep my prompt"
    end)

    dir = Minga.Test.TempDir.create!()
    huge_path = Path.join(dir, "huge.png")
    huge_png = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> <> :binary.copy(<<0>>, 26 * 1024 * 1024)
    File.write!(huge_path, huge_png)

    offer = editor_state(editor).workspace.launchpad.composer_image_offer

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:drop_files, 41, {:home, offer}, [huge_path]}}}
    )

    wait_until(editor, fn _state ->
      Enum.any?(home_drop_results(editor.port), fn
        {41, :refused, msg} -> String.contains?(msg, "the limit is 25 MB")
        _ -> false
      end)
    end)

    assert_home_logged(:warning, "Not attached: the dropped file is 26.1 MB, the limit is 25 MB")
    assert editor_state(editor).workspace.launchpad.composer_text == "Keep my prompt"
    assert editor_state(editor).workspace.launchpad.composer_images == []
  end

  test "Home holds Send while a GTK drop promise is in flight and delivers prompt + image once it settles",
       ctx do
    provider_opts =
      Minga.Test.ScriptedProvider.script([
        {:event, %MingaAgent.Event.AgentStart{}},
        {:event, %MingaAgent.Event.TextDelta{delta: "I see the screenshot"}},
        {:event, %MingaAgent.Event.AgentEnd{}}
      ])

    session_manager = MingaAgent.ArtifactRuntimeCase.start_session_manager()
    owner = self()
    start_proxy = start_supervised!({Task, fn -> home_start_manager(owner) end}, id: make_ref())

    editor =
      open_home(ctx,
        editing_model: :cua,
        capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gtk),
        agent_session_manager: start_proxy,
        agent_provider_opts: [observe_requests?: true] ++ provider_opts
      )

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Inspect this screenshot"}}}
    )

    wait_until(editor, fn state ->
      state.workspace.launchpad.composer_text == "Inspect this screenshot"
    end)

    offer = editor_state(editor).workspace.launchpad.composer_image_offer
    drop_id = Bitwise.bor(0x4000_0000, 1)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_image_promise", drop_id, offer, ""}}}
    )

    wait_until(editor, fn state ->
      state.workspace.launchpad.composer_image_promise == drop_id
    end)

    # Pressing Send while GTK is still reading the drop must not start a text-only conversation.
    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    wait_until(editor, fn state ->
      NoticeWorkflow.message(state) == "Wait for the images to attach before sending."
    end)

    refute_receive {:home_start_requested, _, _}, 50
    assert editor_state(editor).workspace.launchpad.composer_text == "Inspect this screenshot"

    # Once GTK finishes reading and sends DropImageData with the same drop_id, Send delivers both.
    png = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "held-gtk-bytes">>

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:drop_image_data, drop_id, {:home, offer},
         %{media_type: "image/png", suggested_name: "shot.png", source_label: "", data: png}}}}
    )

    wait_until(editor, fn state ->
      state.workspace.launchpad.composer_image_promise == nil and
        match?([{_, %{path: "shot.png", bytes: ^png}}], state.workspace.launchpad.composer_images)
    end)

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert_receive {:home_start_requested, from, start_opts}

    assert {:ok, _id, _session} =
             started =
             MingaAgent.SessionManager.start_session(
               session_manager,
               Keyword.put(start_opts, :provider_capabilities, [:images])
             )

    send(start_proxy, {:reply, from, started})

    assert_receive {:scripted_provider_request, request}

    assert [
             %{
               content: [
                 %ReqLLM.Message.ContentPart{type: :text, text: "Inspect this screenshot"},
                 %ReqLLM.Message.ContentPart{type: :image, media_type: "image/png", data: ^png}
               ]
             }
           ] = Enum.filter(request.messages, &(&1.role == :user))
  end

  test "Home raw image drop against a stale offer logs only the stale refusal, not a validation error" do
    Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)

    port =
      start_supervised!(
        {Minga.Test.HeadlessPort,
         capabilities: %MingaEditor.Frontend.Capabilities{
           frontend_type: :native_gui,
           semantic_ui: true
         },
         record_packets: true,
         record_only: true}
      )

    home = home_state()

    home = %{
      home
      | frontend: %MingaEditor.State.Frontend{
          home.frontend
          | port_manager: port,
            capabilities: %MingaEditor.Frontend.Capabilities{
              frontend_type: :native_gui,
              semantic_ui: true
            }
        }
    }

    stale_offer = home.workspace.launchpad.composer_image_offer + 999
    image_name = "stale-offer.bmp"

    request =
      MingaEditor.Effects.HomeImageDrop.request_data(stale_offer, 14, %{
        media_type: "image/bmp",
        suggested_name: image_name,
        source_label: "Firefox",
        data: "BM...."
      })

    outcome = %MingaEditor.Effect.Outcome{
      request: request,
      value: {:failed, {:refusal, :unsupported}}
    }

    {settled, _outcome} = MingaEditor.Effects.HomeImageDrop.apply(home, outcome)

    assert NoticeWorkflow.message(settled) == "The Home draft changed. Drop the image again."

    assert home_drop_results(port) == [
             {14, :refused, "The Home draft changed. Drop the image again."}
           ]

    # The effect publishes synchronously, but the global log can also contain unrelated messages.
    {:messages, mailbox} = Process.info(self(), :messages)

    drop_logs =
      for {:minga_event, :log_message, %Minga.Events.LogMessageEvent{level: level, text: text}} <-
            mailbox,
          String.contains?(text, image_name),
          do: {level, text}

    assert [{:warning, warning}] = drop_logs

    assert warning =~
             "Not attached: #{image_name} from Firefox, because the Home draft changed. Drop the image again"

    # Canceled / timed-out raw-data drop settles with provenance on the active offer.
    active_offer = home.workspace.launchpad.composer_image_offer

    {:ok, reading_launchpad} =
      Launchpad.begin_composer_image_drop(home.workspace.launchpad, active_offer, 1, 15)

    reading_home = %{home | workspace: %{home.workspace | launchpad: reading_launchpad}}

    cancel_request =
      MingaEditor.Effects.HomeImageDrop.request_data(active_offer, 15, %{
        media_type: "image/png",
        suggested_name: "clip.png",
        source_label: "Safari",
        data: <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "x">>
      })

    cancel_outcome = %MingaEditor.Effect.Outcome{
      request: cancel_request,
      value: {:canceled, :timeout}
    }

    {canceled_state, _} = MingaEditor.Effects.HomeImageDrop.apply(reading_home, cancel_outcome)
    assert NoticeWorkflow.message(canceled_state) == "The dropped images could not be read."

    assert_home_logged(
      :warning,
      "Not attached: clip.png from Safari, because the dropped images could not be read"
    )

    # 4-image Home limit refusal logs provenance on the active offer.
    png_image = %{
      path: "shot.png",
      bytes: <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "x">>,
      media_type: "image/png",
      byte_size: 9,
      sha256: String.duplicate("a", 64)
    }

    full_launchpad = %{
      home.workspace.launchpad
      | composer_images: for(n <- 1..4, do: {n, png_image})
    }

    full_home = %{home | workspace: %{home.workspace | launchpad: full_launchpad}}

    full_refused =
      MingaEditor.Commands.Launchpad.drop_composer_image_data(full_home, active_offer, 16, %{
        media_type: "image/png",
        suggested_name: "fifth.png",
        source_label: "",
        data: png_image.bytes
      })

    assert NoticeWorkflow.message(full_refused) == "Home can attach up to 4 images."

    assert_home_logged(
      :warning,
      "Not attached: fifth.png (dropped image data), because Home can attach up to 4 images"
    )
  end

  defp home_drop_results(port) do
    drop_result = Minga.Protocol.Opcodes.gui_drop_result()

    for packet <- Minga.Test.HeadlessPort.packets(port),
        <<^drop_result, _length::32, id::32, outcome, size::16, text::binary-size(size)>> <- [
          packet
        ] do
      {id, Enum.at([:attached, :refused, :opened], outcome), text}
    end
  end

  defp assert_home_logged(level, expected) do
    timeout = Application.fetch_env!(:ex_unit, :assert_receive_timeout)

    receive do
      {:minga_event, :log_message, %Minga.Events.LogMessageEvent{text: text, level: ^level}} ->
        if String.contains?(text, expected), do: text, else: assert_home_logged(level, expected)
    after
      timeout ->
        flunk("expected a #{level} *Messages* line containing #{inspect(expected)}")
    end
  end

  test "covered Home and modal panels refuse drop_image_data cleanly" do
    Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)

    home = home_state()
    offer = home.workspace.launchpad.composer_image_offer
    png = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "covered">>

    home_image_data = %{
      media_type: "image/png",
      suggested_name: "shot.png",
      source_label: "Firefox",
      data: png
    }

    transcript_image_data = %{
      media_type: "image/png",
      suggested_name: "shot.png",
      source_label: "",
      data: png
    }

    covered =
      home
      |> MingaEditor.Handlers.GuiActionHandler.dispatch(
        {:surface_action_payload, 192, 1, "composer_image_promise", 5, offer, ""}
      )
      |> MingaEditor.Commands.Launchpad.pick_model()

    refused_home =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        covered,
        {:drop_image_data, 5, {:home, offer}, home_image_data}
      )

    assert refused_home.workspace.launchpad.composer_image_promise == nil
    assert refused_home.workspace.launchpad.composer_image_offer != offer

    assert_home_logged(
      :warning,
      "Not attached: shot.png from Firefox, because Home is covered by another panel. Drop the image again after closing it"
    )

    refused_transcript =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        covered,
        {:drop_image_data, 6, :transcript, transcript_image_data}
      )

    assert NoticeWorkflow.message(refused_transcript) ==
             "Close the active panel before dropping an image."

    assert_home_logged(
      :warning,
      "Not attached: shot.png (dropped image data), because another panel is open. Close the active panel before dropping an image"
    )
  end

  test "a supported long paste remains visible, encodes in v3, and can be sent", ctx do
    editor =
      open_home(ctx,
        editing_model: :cua,
        agent_provider_opts:
          Minga.Test.ScriptedProvider.script([
            {:event, %MingaAgent.Event.AgentStart{}},
            {:event, %MingaAgent.Event.TextDelta{delta: "Reply"}},
            {:event, %MingaAgent.Event.AgentEnd{}}
          ])
      )

    max_draft = String.duplicate("λ", div(Launchpad.max_composer_bytes(), 2))
    assert byte_size(max_draft) == Launchpad.max_composer_bytes()

    send(editor.editor, {:minga_input, {:paste_event, max_draft}})
    state = editor_state(editor)

    assert showing_home?(editor)
    assert state.workspace.launchpad.composer_text == max_draft

    model =
      state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

    assert model.composer_text == max_draft
    {cmd, _caches} = EmptyStateEncoder.encode(model, Caches.new())
    assert <<_op::8, len::16, _payload::binary-size(len)>> = cmd
    assert len <= EmptyState.max_payload_bytes()

    send_keys_sync(editor, "<CR>")
    refute showing_home?(editor)

    assert_receive {:scripted_provider_prompt, provider, ^max_draft}
    session = assert_completed_home_turn(editor, max_draft, "Reply")
    assert_one_scripted_prompt(session, provider)
  end

  @tag :no_project_fixture
  test "input beyond the composer draft limit is handled visibly without losing the existing draft" do
    existing = "Keep this existing draft"
    limit = Launchpad.max_composer_bytes()
    too_big = String.duplicate("x", limit)

    state = decoded_input(home_state(editing_model: :cua), {:paste_event, existing})
    assert state.workspace.launchpad.composer_text == existing

    state = decoded_input(state, {:paste_event, too_big})
    assert state.workspace.launchpad.composer_text == existing
    assert NoticeWorkflow.message(state) == Launchpad.composer_limit_notice()

    state =
      state
      |> NoticeWorkflow.dismiss()
      |> decoded_input(
        {:gui_action,
         {:surface_action_payload, 192, 1, "composer_change", 0, 0, existing <> too_big}}
      )

    assert state.workspace.launchpad.composer_text == existing
    assert NoticeWorkflow.message(state) == Launchpad.composer_limit_notice()

    state =
      decoded_input(
        state,
        {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 1, ""}}
      )

    assert state.workspace.launchpad.composer_text == ""

    full_draft = String.duplicate("a", limit)
    state = decoded_input(state, {:paste_event, full_draft})
    assert state.workspace.launchpad.composer_text == full_draft

    for event <- [
          {:key_press, ?z, 0},
          {:gui_action, {:surface_action, 192, 1, "composer_insert_newline", 0}}
        ] do
      rejected = state |> NoticeWorkflow.dismiss() |> decoded_input(event)
      assert rejected.workspace.launchpad.composer_text == full_draft
      assert NoticeWorkflow.message(rejected) == Launchpad.composer_limit_notice()
    end
  end

  @tag :no_project_fixture
  test "clicking All sessions opens the session picker from Home" do
    state =
      home_state(
        home: [
          place: :project,
          recents: ["lib/a.ex"],
          git: nil,
          recent_chats: [%{id: "chat", label: "Recent chat", live_state: :done, group: :earlier}]
        ]
      )
      |> decoded_input(home_click("action-agent_session_history"))

    assert_session_picker(state)
  end

  defp assert_session_picker(state) do
    sidebar = MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.state(state)
    assert sidebar.visible?
    assert sidebar.focused?
  end

  @tag :no_project_fixture
  test "keyboard navigation and Return stay within the byte-budgeted recent chat rows" do
    long_recents =
      for i <- 1..EmptyState.max_primary_rows() do
        "lib/#{String.duplicate("dir_", 30)}file_#{i}.ex"
      end

    # Use long ids, labels, snippets, and tags so the 32,767-byte non-composer budget trims below max_recent_chats (50).
    long_chats =
      for i <- 1..EmptyState.max_recent_chats() do
        %{
          id: "#{String.duplicate("c", 247)}-#{String.pad_leading("#{i}", 2, "0")}",
          label: "Chat #{i} #{String.duplicate("l", 120)}",
          live_state: :done,
          group: :earlier,
          target_label: String.duplicate("p", 64),
          recency_label: String.duplicate("r", 32),
          snippet: String.duplicate("s", 160)
        }
      end

    state = home_state(home: [recents: long_recents, recent_chats: long_chats])

    model =
      state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

    retained_chats =
      model.sections
      |> Enum.find(&(&1.id == :recent_chats))
      |> Map.fetch!(:items)
      |> Enum.filter(&(&1.kind == :recent_chat))

    assert retained_chats != []
    assert length(retained_chats) < EmptyState.max_recent_chats()

    retained_chat_ids = Enum.map(retained_chats, & &1.id)
    trimmed_chat_id = Launchpad.task_id(List.last(long_chats).id)
    refute trimmed_chat_id in retained_chat_ids

    expected_last_chat_id = List.last(retained_chat_ids)
    assert byte_size(expected_last_chat_id) == 255
    first_action_id = Launchpad.action_id(:project_find_file)

    after_down = state |> focus_home(expected_last_chat_id) |> decoded_keys([0xF701])
    assert after_down.workspace.launchpad.focused_id == first_action_id

    after_up = decoded_keys(after_down, [0xF700])
    assert after_up.workspace.launchpad.focused_id == expected_last_chat_id

    assert MingaEditor.RenderModel.UI.EmptyStateBuilder.retained_chat_ids(after_up) ==
             retained_chat_ids

    # Return on a stale/omitted chat id does not activate or leave Home.
    after_return = after_up |> focus_home(trimmed_chat_id) |> decoded_keys([13])
    assert HomeInput.showing_home?(after_return)
    assert after_return.workspace.launchpad.focused_id == trimmed_chat_id
    assert dispatch_home_click(after_up, trimmed_chat_id) == after_up
  end

  @tag :no_project_fixture
  test "a long Vim leader remap bounds the displayed chord, keeps Home navigation working, and still invokes the binding" do
    keymap = start_supervised!({Minga.Keymap.Active, name: nil})
    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC p n")
    long_keys = List.duplicate("z", 145)
    long_binding = "SPC " <> Enum.join(long_keys, " ")
    assert byte_size(long_binding) > 255

    :ok =
      Minga.Keymap.Active.bind(keymap, :normal, long_binding, :project_new, "Long new project")

    state = home_state(keymap_server: keymap, home: [place: :outside, recents: []])

    model =
      state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

    new_project_item =
      model.sections
      |> Enum.find(&(&1.id == :next))
      |> Map.fetch!(:items)
      |> Enum.find(&(&1.id == "action-project_new"))

    assert String.valid?(new_project_item.chord)
    assert byte_size(new_project_item.chord) <= 64
    assert String.ends_with?(new_project_item.chord, "…")

    {cmd, _} = EmptyStateEncoder.encode(model, Caches.new())
    assert <<_op::8, len::16, _::binary-size(len)>> = cmd
    assert len <= EmptyState.max_payload_bytes()

    # Home keyboard navigation computes retained chat rows through the builder without raising EncodingError.
    navigated = decoded_keys(state, [0xF701, 0xF700])
    assert HomeInput.showing_home?(navigated)

    # The underlying long leader binding remains active on Home.
    opened = decoded_keys(navigated, [?\s | List.duplicate(?z, length(long_keys))])
    assert {:new_project, _payload} = opened.shell_runtime.state.modal
  end

  @tag :no_project_fixture
  test "SPC p n opens the window-level New project modal and Cancel or Escape closes it" do
    opened = decoded_keys(home_state(), ~c" pn")
    assert {:new_project, %{path_text: ""}} = opened.shell_runtime.state.modal

    changed =
      decoded_input(opened, {:gui_action, {:surface_action_payload, 193, 1, "change", 0, 0, "~"}})

    assert {:new_project, broad} = changed.shell_runtime.state.modal
    assert broad.error != ""
    refute broad.can_submit?

    cancelled = decoded_input(changed, {:gui_action, {:surface_action, 193, 1, "cancel", 0}})
    assert cancelled.shell_runtime.state.modal == :none
    assert decoded_keys(changed, [27]).shell_runtime.state.modal == :none
  end

  @tag :no_project_fixture
  test "new_project_modal_submit validates empty, invalid, unchanged, and stale payloads safely" do
    opened = home_state() |> decoded_keys(~c" pn")
    submit = {:gui_action, {:surface_action, 193, 1, "submit", 0}}

    empty_state = decoded_input(opened, submit)
    assert {:new_project, empty} = empty_state.shell_runtime.state.modal
    assert empty.path_text == ""
    assert empty.error == ""
    refute empty.submitting?
    refute empty.can_submit?

    changed =
      decoded_input(
        empty_state,
        {:gui_action, {:surface_action_payload, 193, 1, "change", 0, 0, "~"}}
      )

    assert {:new_project, broad} = changed.shell_runtime.state.modal
    assert broad.error != ""
    refute broad.can_submit?

    unchanged_state = decoded_input(changed, submit)
    assert {:new_project, unchanged} = unchanged_state.shell_runtime.state.modal
    assert unchanged.path_text == "~"
    assert unchanged.error == broad.error
    refute unchanged.submitting?
    refute unchanged.can_submit?

    # Even if cached error/can_submit? fields are stale, submit re-validates payload.path_text.
    stale_payload = %MingaEditor.State.ModalOverlay.NewProject{
      path_text: "relative/app",
      error: "",
      can_submit?: false,
      submitting?: false
    }

    state =
      unchanged_state
      |> MingaEditor.Shell.Traditional.ModalWorkflow.transition({:new_project, stale_payload})
      |> decoded_input(submit)

    assert {:new_project, revalidated} = state.shell_runtime.state.modal
    assert revalidated.path_text == "relative/app"
    assert revalidated.error != ""
    refute revalidated.submitting?
    refute revalidated.can_submit?
  end

  test "1 opens the first recent file in place of the home", ctx do
    state = ctx.root |> file_home() |> decoded_keys([?1])
    assert_recent_file_open(state, Path.join(ctx.root, "lib/a.ex"))
  end

  @tag :no_project_fixture
  test "an absent number is a no-op that disarms the pending home chord" do
    pending = home_state() |> decoded_keys(~c"g")
    assert pending.workspace.launchpad.pending_g?

    after_number = decoded_keys(pending, ~c"9")
    assert HomeInput.showing_home?(after_number)
    refute after_number.workspace.launchpad.pending_g?
  end

  test "SPC p h shows the home over open buffers, and editing keys never reach them", ctx do
    opened = home_with_recent_open(ctx.root)
    buffer = opened.workspace.buffers.active

    home = decoded_keys(opened, ~c" ph")
    assert HomeInput.showing_home?(home)

    after_edit = decoded_keys(home, ~c"ddx fs")

    assert Minga.Buffer.content(buffer) == "alpha\nbeta\n"
    refute Minga.Buffer.dirty?(buffer)
    assert HomeInput.showing_home?(after_edit)

    # Opening the file again replaces the home with the same buffer.
    reopened = decoded_ex(after_edit, "e #{Path.join(ctx.root, "lib/a.ex")}")
    refute HomeInput.showing_home?(reopened)
    assert reopened.workspace.buffers.active == buffer
  end

  test "j moves the focus and Enter opens the focused row", ctx do
    second = second_file(ctx)
    state = file_home(ctx.root, recents: ["lib/a.ex", "lib/b.ex"])
    assert state.workspace.launchpad.focused_id == "recent-1"
    second_row = decoded_keys(state, [?j])
    assert second_row.workspace.launchpad.focused_id == "recent-2"
    assert decoded_keys(second_row, [?k]).workspace.launchpad.focused_id == "recent-1"
    assert_recent_file_open(decoded_keys(second_row, [13]), second)
  end

  test "a click on a row opens it, as its key does", ctx do
    clicked =
      decoded_input(file_home(ctx.root), {:gui_action, {:empty_state_activate, "recent-1"}})

    assert_recent_file_open(clicked, Path.join(ctx.root, "lib/a.ex"))
  end

  test "SPC q n starts fresh into the home", ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "1")

    send_keys_sync(editor, "<Space>qn")

    assert showing_home?(editor)
    assert editor_state(editor).workspace.buffers.list == []
  end

  test "a file argument that cannot be opened says why instead of showing the home in silence",
       ctx do
    editor =
      start_editor("",
        empty: true,
        startup_file: Path.join(ctx.root, "lib"),
        project_root: ctx.root,
        rendering: :disabled
      )

    assert notice_message(editor) =~ ~r/^Could not open .*lib: /
  end

  test "a missing file argument opens an empty buffer and :w creates the file", ctx do
    path = Path.join(ctx.root, "new.txt")

    editor =
      start_editor("",
        empty: true,
        startup_file: path,
        project_root: ctx.root,
        rendering: :disabled
      )

    buffer = active_window_buffer(editor)
    assert Minga.Buffer.file_path(buffer) == path
    assert Minga.Buffer.content(buffer) == ""
    refute File.exists?(path)

    send_keys_sync(editor, ":w<CR>")
    assert File.read!(path) == ""
  end

  test ":e opens a missing path without creating it, then :w writes the edits", ctx do
    path = Path.join(ctx.root, "new.txt")

    opened =
      ctx.root
      |> file_home(extra_paths: [path])
      |> decoded_keys(~c"1:e #{path}" ++ [13])

    buffer = assert_recent_file_open(opened, path)
    assert Minga.Buffer.content(buffer) == ""
    refute File.exists?(path)

    decoded_keys(opened, ~c"inew content" ++ [27, ?:, ?w, 13])
    assert File.read!(path) == "new content"
  end

  test ":e reports a real open error without replacing the active buffer", ctx do
    path = Path.join(ctx.root, "lib/a.ex/new.txt")
    opened = ctx.root |> file_home() |> decoded_keys([?1])
    buffer = opened.workspace.buffers.active

    failed = decoded_keys(opened, ~c":e #{path}" ++ [13])
    assert failed.workspace.buffers.active == buffer

    assert %{title: title} =
             MingaEditor.UI.NotificationCenter.newest_error(failed.feedback.notifications)

    assert title =~ "Could not open #{path}"
  end

  test "buffer-mutating and navigation Ex commands on the home leave the files behind it alone",
       ctx do
    opened = home_with_recent_open(ctx.root)
    buffer = opened.workspace.buffers.active
    Minga.Buffer.insert_text(buffer, "edited ")
    home = decoded_keys(opened, ~c" ph")

    for command <- [
          "%s/alpha/X/",
          "w",
          "x",
          "wq",
          "sort",
          "g/alpha/d",
          "normal dd",
          "1",
          "e!",
          "set ft=ruby",
          "bn",
          "bp",
          "close"
        ],
        reduce: home do
      state ->
        after_command = decoded_ex(state, command)

        assert Minga.Buffer.content(buffer) == "edited alpha\nbeta\n",
               ":#{command} modified the hidden buffer"

        assert Minga.Buffer.dirty?(buffer), ":#{command} cleared dirty on the hidden buffer"
        assert HomeInput.showing_home?(after_command), ":#{command} dismissed the home"
        after_command
    end
  end

  test "quitting from the home asks about a modified file behind it", ctx do
    opened = home_with_recent_open(ctx.root)
    buffer = opened.workspace.buffers.active
    Minga.Buffer.insert_text(buffer, "edited ")

    quitting = opened |> decoded_keys(~c" ph") |> decoded_ex("q")

    assert %MingaEditor.State.QuitPrompt{origin: :editor, unsaved: 1} =
             quitting.session.pending_quit

    assert Minga.Buffer.dirty?(buffer)
  end

  test "the session saved from the home keeps the splits of the tab behind it", ctx do
    snapshot =
      ctx.root
      |> home_with_recent_open()
      |> decoded_ex("vsplit")
      |> decoded_keys(~c" ph")
      |> MingaEditor.Session.Capture.snapshot()

    assert [_, _] = Minga.Session.Layout.panes(snapshot.layout)
    assert snapshot.active_file == Path.join(ctx.root, "lib/a.ex")
  end

  test "SPC , on the home lists the files behind it and opens their tab", ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "1")
    send_keys_sync(editor, "<Space>ph")

    send_keys_sync(editor, "<Space>,")
    await_picker_fetch(editor)
    send_keys_sync(editor, "<CR>")

    refute showing_home?(editor)

    assert Minga.Buffer.file_path(editor_state(editor).workspace.buffers.active) ==
             Path.join(ctx.root, "lib/a.ex")
  end

  test "SPC p h from a split shows the home, and opening the file brings the split back", ctx do
    split = ctx.root |> home_with_recent_open() |> decoded_ex("vsplit")
    assert Windows.split?(split.workspace.windows)

    home = decoded_keys(split, ~c" ph")
    refute Windows.split?(home.workspace.windows)
    assert HomeInput.showing_home?(home)

    reopened = decoded_ex(home, "e #{Path.join(ctx.root, "lib/a.ex")}")
    assert Windows.split?(reopened.workspace.windows)
    refute HomeInput.showing_home?(reopened)
  end

  test "SPC , on the home over a split opens the file in the focused window and brings the split back",
       ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "1")
    send_keys_sync(editor, ":vsplit<CR>")
    send_ex_command(editor, "e #{second_file(ctx)}")

    send_keys_sync(editor, "<Space>ph")
    assert showing_home?(editor)

    send_keys_sync(editor, "<Space>,")
    await_picker_fetch(editor)
    send_keys_sync(editor, "a.ex")
    send_keys_sync(editor, "<CR>")

    refute showing_home?(editor)
    assert has_split?(editor)

    assert Minga.Buffer.file_path(editor_state(editor).workspace.buffers.active) ==
             Path.join(ctx.root, "lib/a.ex")

    assert [_editor] = file_tab_ids(editor)
  end

  test "standalone AgentConnectionSource omits sign_out and forwards the chosen connect method",
       ctx do
    editor =
      open_home(ctx,
        agent_provider_module: nil,
        agent_session_manager: self(),
        home: [place: :outside, provider_status: :none]
      )

    picker_ctx = MingaEditor.UI.Picker.Context.from_editor_state(editor_state(editor))

    {:ok, items, _meta} =
      MingaEditor.UI.Picker.AgentConnectionSource.async_fetch(%{
        picker_ctx
        | picker_ui: %{picker_ctx.picker_ui | context: %{mode: :standalone, draft: "Keep me"}}
      })

    refute Enum.any?(items, &match?(%{meta: %{intent: {:sign_out, _}}}, &1))

    item = Enum.find(items, &match?(%{meta: %{intent: {:connect, :oauth_browser}}}, &1))
    assert item != nil

    Call.replace_state(
      editor.editor,
      &MingaEditor.UI.Picker.AgentConnectionSource.on_select(item, &1)
    )

    assert_receive {:"$gen_call", from, {:start_session, opts}}
    id = Keyword.fetch!(opts, :session_id)

    test_pid = self()

    session =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:"$gen_call", from, msg} ->
               send(test_pid, {:session_call, msg})
               GenServer.reply(from, {:error, :cancelled})
           end
         end},
        id: :standalone_connect_test
      )

    GenServer.reply(from, {:ok, id, session})

    wait_until(editor, fn st ->
      MingaEditor.Agent.SessionFollowUp.pending_connect(st, id) == {session, :oauth_browser}
    end)

    snapshot = %MingaAgent.Session.ConnectionSnapshot{
      target: MingaAgent.Session.ConnectionTarget.new(session, id, nil, make_ref()),
      credential_readiness: :unconfigured,
      model_selection: nil,
      provider_phase: :idle,
      operation: :idle,
      problem: nil
    }

    send(editor.editor, {:agent_event, session, {:connection_changed, snapshot}})

    assert_receive {:session_call, {:begin_connection, _target, :oauth_browser, _owner, _sub}}
    assert MingaEditor.State.Conversations.focused_id(editor_state(editor)) == id
  end

  test "a live task returns to Home and the number, Return, and row action reopen the same session",
       ctx do
    {editor, session} = start_task_and_return_home(ctx)
    send(editor.editor, {:agent_event, session, {:title_changed, "Live task"}})

    assert [%{id: task_id, jump_key: "2", label: "Live task"}] =
             home_task_rows(editor_state(editor))

    for activate <- [
          fn -> send_keys_sync(editor, "2") end,
          fn ->
            focus_home_row(editor, task_id)
            send_keys_sync(editor, "<CR>")
          end,
          fn ->
            {:gui_action, action} = home_click(task_id)
            send_gui_action_sync(editor, action)
          end
        ] do
      activate.()
      refute showing_home?(editor)
      state = editor_state(editor)
      assert Conversations.focused_id(state) == state.last_conversation
      assert {:ok, %{session: ^session}} = Conversations.fetch(state, state.last_conversation)

      send_keys_sync(editor, "<Esc><Esc>q")
      assert showing_home?(editor)
      assert [%{id: ^task_id}] = home_task_rows(editor_state(editor))
    end
  end

  @tag :no_project_fixture
  test "Project Home omits action-git_status_toggle until :git_status_toggle is registered" do
    registry = __MODULE__.GitStatusCommands
    start_supervised!({Registry, name: registry})
    state = home_state(command_registry: registry, options_server: home_options())

    assert dispatch_home_click(state, "action-git_status_toggle") == state
    refute_received :project_home_git_status_toggle_ran

    refute "action-git_status_toggle" in Launchpad.item_ids(
             Launchpad.put_git_status_available(
               state.workspace.launchpad,
               Launchpad.git_status_available?(state)
             ),
             []
           )

    test_pid = self()

    :ok =
      Registry.register(
        registry,
        {:extension, :project_home_git_test},
        :git_status_toggle,
        "Toggle git status",
        fn current_state ->
          send(test_pid, :project_home_git_status_toggle_ran)
          current_state
        end
      )

    assert "action-git_status_toggle" in Launchpad.item_ids(
             Launchpad.put_git_status_available(
               state.workspace.launchpad,
               Launchpad.git_status_available?(state)
             ),
             []
           )

    decoded_input(state, home_click("action-git_status_toggle"))
    assert_received :project_home_git_status_toggle_ran
    refute_received :project_home_git_status_toggle_ran
  end

  test "opening a task from a symlinked project's home preserves its source project identity",
       ctx do
    alias_root = Path.join(Path.dirname(ctx.root), "alias")
    File.ln_s!(ctx.root, alias_root)
    {:ok, %{path: project_root}} = Minga.Project.Root.directory(alias_root)
    refute project_root == alias_root

    {editor, session} = start_task_and_return_home(%{ctx | root: alias_root})
    send(editor.editor, {:agent_event, session, {:title_changed, "Add tests"}})
    state = editor_state(editor)
    assert [%{id: task_id, label: "Add tests"}] = home_task_rows(state)

    assert {:ok, %{session: ^session, project_root: ^project_root}} =
             Conversations.fetch(state, state.last_conversation)

    send(editor.editor, {:minga_input, home_click(task_id)})

    state = editor_state(editor)
    refute showing_home?(editor)

    assert {:ok, %{session: ^session, project_root: ^project_root}} =
             Conversations.fetch(state, Conversations.focused_id(state))

    send_keys_sync(editor, "q")
    assert [%{id: ^task_id, label: "Add tests"}] = home_task_rows(editor_state(editor))
  end

  @tag :no_project_fixture
  test "Home clicks cannot dispatch a known command not offered by this Home" do
    state = home_state()
    id = "action-agent_new_task"
    assert dispatch_home_click(state, id) == state

    assert {:ok, {:gui_action, legacy}} =
             Protocol.decode_event(<<0x07, 0x5B, byte_size(id), id::binary>>)

    assert GuiActionHandler.dispatch(state, legacy) == state
  end

  test "a first message admitted while the model counts is named by its session, on the home and in the drawer",
       ctx do
    {editor, session} = start_task_and_return_home(ctx)

    # While the send is admitting, the session reports a working turn with the targets it will carry.
    send(editor.editor, {:agent_event, session, {:status_changed, :thinking}})
    send(editor.editor, {:agent_event, session, {:stop_target_changed, {"record", "request"}}})

    # The send's answer ({:sent, queue_target}) names nothing: the session's first-goal event does.
    send(editor.editor, {:agent_event, session, {:title_changed, "Add tests"}})
    state = editor_state(editor)

    assert [%{label: "Add tests"}] = home_task_rows(state)

    assert {:ok, %MingaEditor.Agent.Tasks.Entry{title: "Add tests"} = entry} =
             MingaEditor.Agent.Tasks.fetch(state.agent_connection.tasks, session)

    assert MingaEditor.Agent.Tasks.Entry.state(entry) == :working
  end

  defp home_with_two_files(ctx) do
    second = second_file(ctx)
    editor = open_home(ctx)
    assert :ok = MingaEditor.open_file(editor.editor, Path.join(ctx.root, "lib/a.ex"))
    assert :ok = MingaEditor.open_file(editor.editor, second)
    send_keys_sync(editor, "<Space>ph")
    assert showing_home?(editor)
    editor
  end

  defp file_tab_ids(editor) do
    editor
    |> editor_state()
    |> then(& &1.shell_runtime.state.tab_bar.tabs)
    |> Enum.filter(&(&1.kind == :file))
    |> Enum.map(& &1.id)
  end

  test "moving through SPC , on the home and leaving with Esc keeps the home", ctx do
    editor = home_with_two_files(ctx)

    send_keys_sync(editor, "<Space>,")
    await_picker_fetch(editor)
    send_keys_sync(editor, "<C-j>")
    send_keys_sync(editor, "<C-k>")
    send_keys_sync(editor, "<Esc>")

    assert showing_home?(editor)
  end

  test "killing a file via the buffer picker keeps the home", ctx do
    editor = home_with_two_files(ctx)
    state = editor_state(editor)
    [buffer | _] = MingaEditor.Handlers.BufferRegistry.buffer_inventory(state)
    item = %MingaEditor.UI.Picker.Item{id: {:buffer, buffer}, label: "a"}

    # The action runs in the Editor process, as the picker runs it.
    Call.replace_state(
      editor.editor,
      &MingaEditor.UI.Picker.BufferSource.on_action(:kill, item, &1)
    )

    state = editor_state(editor)

    assert MingaEditor.Input.EmptyState.showing_home?(state)
    refute buffer in MingaEditor.Handlers.BufferRegistry.buffer_inventory(state)
    assert [_] = file_tab_ids(editor)
  end

  test "a task started from the home with files behind it returns to the home", ctx do
    editor = home_with_two_files(ctx)

    send_keys_sync(editor, "<Space>an")
    assert is_binary(Conversations.focused_id(editor_state(editor)))
    send_keys_sync(editor, "<Esc><Esc>q")

    assert showing_home?(editor)
    assert [_] = file_tab_ids(editor)
  end

  describe "a conversation opened from the home" do
    test "SPC a n fills the window with a new conversation and q returns to the home", ctx do
      editor = open_home(ctx)
      home = editor_state(editor).workspace.windows.active

      send_keys_sync(editor, "<Space>an")
      state = editor_state(editor)
      id = Conversations.focused_id(state)
      assert is_binary(id)
      assert [{^id, _window}] = panes(state)
      assert state.workspace.agent_ui.panel.input_focused
      assert editor_mode(editor) == :insert

      send_keys_sync(editor, "<Esc><Esc>q")

      # The home comes back in the window it was opened from, with focus in it.
      assert showing_home?(editor)
      assert [{:empty, %{id: ^home}}] = panes(editor_state(editor))
      assert editor_state(editor).workspace.windows.active == home
      assert editor_state(editor).workspace.keymap_scope == :editor
    end

    test "SPC a v fills the window, and SPC a v or the close button closes it to the home", ctx do
      editor = open_home(ctx, rendering: :enabled)

      send_keys_sync(editor, "<Space>av")
      id = Conversations.focused_id(editor_state(editor))
      assert [{^id, _window}] = panes(editor_state(editor))

      send_keys_sync(editor, "<Esc><Esc><Space>av")
      assert showing_home?(editor)
      assert [{:empty, _window}] = panes(editor_state(editor))

      # With no file in front SPC a v is SPC a n, so it starts another conversation.
      send_keys_sync(editor, "<Space>av")
      next = Conversations.focused_id(editor_state(editor))
      assert next != id
      assert [{^next, _window}] = panes(editor_state(editor))
      send_gui_action(editor, {:execute_command, "agent_close"})

      assert showing_home?(editor)
      assert [{:empty, _window}] = panes(editor_state(editor))
    end

    test "with a file in front, SPC a n hides the file's pane and q shows it again", ctx do
      editor = open_home(ctx)
      send_keys_sync(editor, "<Space>an")
      send_keys_sync(editor, "<Esc><Esc>q")
      path = Path.join(ctx.root, "front.ex")
      File.write!(path, "front\n")
      send_ex_command(editor, "e #{path}")
      file_window = editor_state(editor).workspace.windows.active

      send_keys_sync(editor, "<Space>an")
      state = editor_state(editor)
      conversation = state.workspace.windows.active
      assert Map.keys(MingaEditor.Layout.get(state).window_layouts) == [conversation]

      send_keys_sync(editor, "<Esc><Esc>q")
      state = editor_state(editor)
      assert state.workspace.windows.active == file_window
      assert Map.keys(MingaEditor.Layout.get(state).window_layouts) == [file_window]
      assert [{{:buffer, _pid}, _window}] = panes(state)
    end

    test "once focus returns to the file, SPC a v shows the conversation beside it", ctx do
      editor = open_home(ctx)
      path = Path.join(ctx.root, "beside.ex")
      File.write!(path, "beside\n")
      send_ex_command(editor, "e #{path}")
      send_keys_sync(editor, "<Space>an")
      send_keys_sync(editor, "<Esc><Esc><Space>wh")
      assert map_size(MingaEditor.Layout.get(editor_state(editor)).window_layouts) == 2

      send_keys_sync(editor, "<Space>av")
      state = editor_state(editor)
      assert is_binary(Conversations.focused_id(state))
      assert map_size(MingaEditor.Layout.get(state).window_layouts) == 2
    end

    test "SPC a [ and SPC a ] move between conversations", ctx do
      editor = open_home(ctx)
      send_keys_sync(editor, "<Space>an")
      first = Conversations.focused_id(editor_state(editor))
      send_keys_sync(editor, "<Esc><Esc><Space>an")
      second = Conversations.focused_id(editor_state(editor))

      send_keys_sync(editor, "<Esc><Esc><Space>a[")
      assert Conversations.focused_id(editor_state(editor)) == first

      send_keys_sync(editor, "<Esc><Esc><Space>a]")
      assert Conversations.focused_id(editor_state(editor)) == second
      assert [{^second, _window}] = panes(editor_state(editor))
    end

    test "with a popup focused, SPC a n replaces the whole-window conversation with a new one",
         ctx do
      editor = open_home(ctx)
      send_keys_sync(editor, "<Space>an")
      first = Conversations.focused_id(editor_state(editor))

      # A help-style popup opens beside the conversation and takes focus, so the conversation is the only
      # ordinary pane left when the next one starts.
      table = :"project_home_popup_#{:erlang.unique_integer([:positive])}"
      Minga.Popup.Registry.init(table)

      Minga.Popup.Registry.register(
        Minga.Popup.Rule.new("*Help*", side: :bottom, focus: true),
        table
      )

      help = start_supervised!({Minga.Buffer.Process, content: "help"})

      Call.replace_state(editor.editor, fn state ->
        {:ok, state} =
          MingaEditor.UI.Popup.Lifecycle.open_popup(state, "*Help*", help, registry: table)

        state
      end)

      assert %{popup_meta: %{}} =
               MingaEditor.State.Windows.active_struct(editor_state(editor).workspace.windows)

      send_keys_sync(editor, "<Space>an")

      state = editor_state(editor)
      second = Conversations.focused_id(state)
      assert is_binary(second) and second != first
      assert [{^second, _chat}, {{:buffer, ^help}, _popup}] = panes(state)
      assert state.workspace.agent_ui.panel.input_focused
    end

    test "a file opened from it shows beside the conversation, which stays open", ctx do
      editor = open_home(ctx)
      home = editor_state(editor).workspace.windows.active
      send_keys_sync(editor, "<Space>an")
      id = Conversations.focused_id(editor_state(editor))
      path = Path.join(ctx.root, "lib/a.ex")

      # The action runs in the Editor process, as the project file picker runs it.
      Call.replace_state(
        editor.editor,
        &MingaEditor.Handlers.BufferRegistry.open_file_by_path(&1, path)
      )

      state = editor_state(editor)
      assert [{{:buffer, buffer}, %{id: ^home}}, {^id, _chat}] = panes(state)
      assert Minga.Buffer.file_path(buffer) == path
      assert state.workspace.windows.active == home
      refute showing_home?(editor)

      # Back to the conversation, then closing it leaves the file in front.
      send_keys_sync(editor, "<Space>av")
      assert Conversations.focused_id(editor_state(editor)) == id
      send_keys_sync(editor, "<Esc><Esc>q")

      assert [{{:buffer, ^buffer}, _source}] = panes(editor_state(editor))
    end
  end

  # The panes in the window tree, left to right: a conversation by its id, any other window by its content.
  defp panes(state) do
    windows = state.workspace.windows

    for id <- MingaEditor.WindowTree.leaves(windows.tree) do
      window = Map.fetch!(windows.map, id)

      case window.content do
        {:agent_chat, conversation} -> {conversation, window}
        {:empty, :semantic} -> {:empty, window}
        content -> {content, window}
      end
    end
  end

  defp start_task_and_return_home(ctx) do
    editor = open_home(ctx, agent_session_manager: self())
    send_keys_sync(editor, "<Space>an")
    id = Conversations.focused_id(editor_state(editor))
    assert is_binary(id)
    assert_receive {:"$gen_call", from, {:start_session, opts}}
    assert Keyword.fetch!(opts, :session_id) == id

    send_keys_sync(editor, "<Esc><Esc>q")
    assert showing_home?(editor)
    assert editor_state(editor).workspace.keymap_scope == :editor

    # The delayed start can bind only the named conversation that requested it.
    session =
      start_supervised!({Task, fn -> receive do: (:stop -> :ok) end}, id: :home_task_session)

    GenServer.reply(from, {:ok, id, session})

    wait_until(editor, fn state ->
      match?({:ok, %{session: ^session}}, Conversations.fetch(state, id))
    end)

    {editor, session}
  end

  defp home_task_rows(state) do
    model =
      state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

    Enum.flat_map(model.sections, fn
      %{id: :recent_chats, items: items} -> Enum.filter(items, &(&1.kind == :recent_chat))
      _other -> []
    end)
  end

  for which <- [:highlighted, :other] do
    test "a click on a #{which} row of SPC , on the home opens its file and closes the picker, as Return does",
         ctx do
      editor = home_with_two_files(ctx)
      send_keys_sync(editor, "<Space>,")
      await_picker_fetch(editor)

      state = editor_state(editor)
      {:picker, %{picker_ui: picker_ui}} = state.shell_runtime.state.modal
      offer = picker_ui.activation_offer
      selected = picker_ui.picker.selected

      {activation_id, _index, %{id: {:file, path}}} =
        Enum.find(offer.items, fn {_id, index, _item} ->
          if unquote(which) == :highlighted, do: index == selected, else: index != selected
        end)

      # Both frontends send one item activation for a click on a picker row.
      send(
        editor.editor,
        {:minga_input, {:gui_action, {:picker_item_activate, offer.generation, activation_id}}}
      )

      state = editor_state(editor)
      refute showing_home?(editor)

      assert {:ok, ^path} =
               state.workspace.buffers.active
               |> Minga.Buffer.file_path()
               |> Minga.Project.Root.canonical_path()

      refute match?({:picker, _}, state.shell_runtime.state.modal)
    end
  end

  @tag :no_project_fixture
  test "mode pill reflects focused Home composer in Vim and CUA and the New project modal" do
    vim = home_state()
    assert {"NORMAL", _} = mode_and_file_text(vim)

    focused = decoded_keys(vim, ~c"i")
    assert {"INSERT", _} = mode_and_file_text(focused)

    escaped = decoded_keys(focused, [27])
    assert {"NORMAL", _} = mode_and_file_text(escaped)

    modal = decoded_keys(escaped, ~c" pn")
    assert {"INSERT", "New project"} = mode_and_file_text(modal)

    cua = home_state(editing_model: :cua)
    assert {"CUA", _} = mode_and_file_text(cua)
  end

  describe "macOS named keys and modal command ownership (#6128)" do
    test "Tab to Home lists, macOS Kitty and AppKit arrows move focus, and Return activates",
         ctx do
      second = second_file(ctx)

      state = file_home(ctx.root, editing_model: :cua, recents: ["lib/a.ex", "lib/b.ex"])
      assert state.workspace.launchpad.composer_focused?

      # Tab blurs the composer to the Home lists.
      after_tab = decoded_keys(state, [9])
      refute after_tab.workspace.launchpad.composer_focused?
      assert after_tab.workspace.launchpad.focused_id == "recent-1"

      # macOS Kitty Down (57_353) moves selection to the second recent file; Up (57_352) returns.
      after_down = decoded_keys(after_tab, [57_353])
      assert after_down.workspace.launchpad.focused_id == "recent-2"

      after_up = decoded_keys(after_down, [57_352])
      assert after_up.workspace.launchpad.focused_id == "recent-1"

      after_appkit_down = decoded_keys(after_up, [0xF701])
      assert after_appkit_down.workspace.launchpad.focused_id == "recent-2"
      after_appkit_up = decoded_keys(after_appkit_down, [0xF700])
      assert after_appkit_up.workspace.launchpad.focused_id == "recent-1"

      assert_recent_file_open(decoded_keys(after_appkit_up, [57_353, 13]), second)
    end

    @tag :no_project_fixture
    test "Home and New project consume named keys while accepting literal private-use text" do
      home = home_state(editing_model: :cua) |> decoded_keys(~c"draft")

      named_keys = [
        # Kitty arrows, Home/End, page keys, F1/F12, Forward Delete, and legacy Delete.
        57_350,
        57_351,
        57_352,
        57_353,
        57_360,
        57_361,
        57_362,
        57_363,
        57_364,
        57_375,
        57_376,
        57_349,
        # AppKit private-use keys, a surrogate, and an out-of-range scalar.
        0xF700,
        0xF701,
        0xF702,
        0xF703,
        0xF728,
        0xF747,
        0xD800,
        0x110000
      ]

      home =
        Enum.reduce(named_keys, home, fn code, state ->
          next = decoded_keys(state, [code])
          assert next.workspace.launchpad.composer_text == "draft"
          assert next.workspace.launchpad.composer_focused?
          next
        end)

      # U+F8FF and U+E62D are literal text, not reserved Kitty or AppKit key codes.
      literal = <<0xF8FF::utf8, 0xE62D::utf8>>
      typed = decoded_input(home, {:gui_action, {:text_commit, :ordered, literal}})
      assert typed.workspace.launchpad.composer_text == "draft" <> literal

      opened = decoded_input(typed, {:gui_action, {:execute_command, "project_new"}})
      assert {:new_project, _} = opened.shell_runtime.state.modal

      project = decoded_keys(opened, ~c"~/code/app")
      assert {:new_project, %{path_text: "~/code/app"}} = project.shell_runtime.state.modal

      project =
        Enum.reduce([9 | named_keys], project, fn code, state ->
          next = decoded_keys(state, [code])
          assert {:new_project, %{path_text: "~/code/app"}} = next.shell_runtime.state.modal
          next
        end)

      typed = decoded_input(project, {:gui_action, {:text_commit, :ordered, <<0xF8FF::utf8>>}})

      assert {:new_project, %{path_text: <<"~/code/app", 0xF8FF::utf8>>}} =
               typed.shell_runtime.state.modal
    end

    @tag :no_project_fixture
    test "repeating New project or dispatching outside commands preserves the dialog and its path" do
      open = {:gui_action, {:execute_command, "project_new"}}

      modal =
        home_state(editing_model: :cua)
        |> decoded_input(open)
        |> decoded_keys(~c"~/code/keep-me")

      assert {:new_project, %{path_text: "~/code/keep-me"}} = modal.shell_runtime.state.modal

      # Repeating project_new via GUI menu command, keybinding, or direct command execution keeps the path.
      repeated =
        modal
        |> decoded_input(open)
        |> decoded_input({:key_press, ?n, Bitwise.bor(0x08, 0x01)})
        |> decoded_input({:key_press, ?N, Bitwise.bor(0x02, 0x01)})
        |> MingaEditor.Commands.Project.execute(:project_new)

      assert {:new_project, %{path_text: "~/code/keep-me"}} = repeated.shell_runtime.state.modal

      # Outside GUI commands respect the modal's input ownership.
      blocked =
        Enum.reduce(
          [
            {:execute_command, "new_buffer"},
            {:execute_command, "project_find_file"},
            {:execute_command, "command_palette"},
            {:execute_command, "quit"},
            {:toggle_panel, 0},
            {:search_focus, false},
            {:empty_state_activate, "recent-1"},
            {:surface_action_payload, 192, 1, "composer_change", 0, 0, "leaked"}
          ],
          repeated,
          fn action, state ->
            next = decoded_input(state, {:gui_action, action})
            assert {:new_project, %{path_text: "~/code/keep-me"}} = next.shell_runtime.state.modal
            assert HomeInput.showing_home?(next)
            assert next.workspace.buffers.list == []
            assert next.workspace.launchpad.composer_text == ""
            next
          end
        )

      # Modal's own paste and cancel actions still work.
      pasted = decoded_input(blocked, {:paste_event, "-v2"})
      assert {:new_project, %{path_text: "~/code/keep-me-v2"}} = pasted.shell_runtime.state.modal

      closed = decoded_input(pasted, {:gui_action, {:surface_action, 193, 1, "cancel", 0}})
      assert closed.shell_runtime.state.modal == :none
    end

    @tag :no_project_fixture
    test "CUA space_leader_gesture types literal spaces and chorded characters into New project path" do
      after_tap =
        home_state(editing_model: :cua)
        |> decoded_input({:gui_action, {:execute_command, "project_new"}})
        |> decoded_keys(~c"~/My")
        |> decoded_input({:gui_action, {:space_leader_gesture, :begin}})
        |> decoded_input({:gui_action, {:space_leader_gesture, :tap}})

      assert {:new_project, %{path_text: "~/My "}} = after_tap.shell_runtime.state.modal

      after_chord =
        after_tap
        |> decoded_input({:gui_action, {:space_leader_gesture, :begin}})
        |> decoded_input({:gui_action, {:space_leader_gesture, {:chord, ?P, 0}}})

      assert {:new_project, %{path_text: "~/My  P"}} = after_chord.shell_runtime.state.modal
    end

    @tag :no_project_fixture
    test "Settings config_update succeeds while New project owns editor input, while open_config stays gated" do
      options_server = start_supervised!({Minga.Config.Options, name: nil})

      after_update =
        home_state(editing_model: :cua, options_server: options_server)
        |> decoded_input({:gui_action, {:execute_command, "project_new"}})
        |> decoded_keys(~c"~/code/keep-me")
        |> decoded_input({:gui_action, {:config_update, :tab_width, 4}})

      assert Minga.Config.Options.get(options_server, :tab_width) == 4

      assert {:new_project, %{path_text: "~/code/keep-me"}} =
               after_update.shell_runtime.state.modal

      after_open_config =
        decoded_input(after_update, {:gui_action, {:execute_command, "open_config"}})

      assert after_open_config.workspace.buffers.list == []

      assert {:new_project, %{path_text: "~/code/keep-me"}} =
               after_open_config.shell_runtime.state.modal
    end

    @tag :no_project_fixture
    test "opening New project while GUI search is active claims prompt focus and handles Esc" do
      state = %{buffer_state(:cua) | effect_scheduler: command_scheduler()}

      searching =
        state
        |> decoded_input({:gui_action, {:search_focus, false}})
        |> CommandStateHelpers.settle_effects(MingaEditor.Effects.GuiSearchBuild)

      assert MingaEditor.FocusOwner.derive(searching).responder == :search_query

      opened = decoded_input(searching, {:gui_action, {:execute_command, "project_new"}})
      assert {:new_project, _} = opened.shell_runtime.state.modal
      assert %{responder: :editor_view, surface: :prompt} = MingaEditor.FocusOwner.derive(opened)

      typed = decoded_keys(opened, ~c"~/code/app")
      assert {:new_project, %{path_text: "~/code/app"}} = typed.shell_runtime.state.modal

      after_esc = decoded_keys(typed, [27])
      assert after_esc.shell_runtime.state.modal == :none
      assert MingaEditor.FocusOwner.derive(after_esc).responder == :search_query
    end

    @tag :no_project_fixture
    test "Ctrl+. in Vim Insert over a buffer does not open Act menu while New project is open" do
      inserting = buffer_state(:vim) |> decoded_keys(~c"i")
      assert inserting.workspace.editing.mode == :insert

      opened = decoded_input(inserting, {:gui_action, {:execute_command, "project_new"}})
      assert {:new_project, %{path_text: ""}} = opened.shell_runtime.state.modal

      after_ctrl_period = decoded_input(opened, {:key_press, ?., 0x02})
      assert after_ctrl_period.shell_runtime.state.act_menu == nil

      assert {:new_project, %{path_text: ""}} =
               after_ctrl_period.shell_runtime.state.modal

      assert %{responder: :editor_view, surface: :prompt} =
               MingaEditor.FocusOwner.derive(after_ctrl_period)
    end

    @tag :no_project_fixture
    test "open which-key panel does not intercept Escape or run commands while New project is open" do
      # Open the leader which-key panel via the mode pill path, then open New project.
      state = buffer_state(:cua)
      with_which_key = MingaEditor.Input.WhichKey.open(state)
      assert with_which_key.shell_runtime.state.whichkey.node != nil

      opened = MingaEditor.Commands.execute(with_which_key, :project_new)
      assert {:new_project, %{path_text: ""}} = opened.shell_runtime.state.modal

      after_key = MingaEditor.Input.Router.route_key(opened, ?b, 0)
      assert {:new_project, %{path_text: "b"}} = after_key.shell_runtime.state.modal

      after_esc = MingaEditor.Input.Router.route_key(after_key, 27, 0)
      assert after_esc.shell_runtime.state.modal == :none

      # Clicking the mode pill path while New project is open without an existing panel stays closed.
      fresh_opened = MingaEditor.Commands.execute(state, :project_new)
      assert fresh_opened.shell_runtime.state.whichkey.node == nil

      assert MingaEditor.Input.WhichKey.open(fresh_opened).shell_runtime.state.whichkey.node ==
               nil
    end

    test "live editor renders async New project failure without extra input and opens Home on success",
         ctx do
      ro_dir = Path.join(ctx.root, "readonly-parent")
      File.mkdir_p!(ro_dir)
      File.chmod!(ro_dir, 0o555)
      on_exit(fn -> File.chmod(ro_dir, 0o755) end)
      bad_path = Path.join(ro_dir, "blocked-app")

      project_server =
        start_supervised!(
          {Minga.Project,
           name: nil, subscribe: false, file_find_module: Minga.Project.SlowFileFind},
          id: {:project, System.unique_integer([:positive])}
        )

      editor =
        start_editor("hello\nworld",
          empty: false,
          editing_model: :cua,
          rendering: :enabled,
          project_server: project_server
        )

      send_gui_action_sync(editor, {:execute_command, "project_new"})
      send_gui_action_sync(editor, {:surface_action_payload, 193, 1, "change", 0, 0, bad_path})
      send_gui_action_sync(editor, {:surface_action, 193, 1, "submit", 0})

      failed =
        wait_until(editor, fn state ->
          match?(
            {:new_project, %{submitting?: false, error: err}} when err != "",
            state.shell_runtime.state.modal
          )
        end)

      assert {:new_project, %{path_text: ^bad_path, error: err}} =
               failed.shell_runtime.state.modal

      assert err =~ "Could not create"

      # Path remains editable after the async failure.
      after_backspace = send_key_sync(editor, 127)

      assert {:new_project, %{path_text: edited_path, error: ""}} =
               after_backspace.shell_runtime.state.modal

      assert edited_path == String.slice(bad_path, 0..-2//1)

      # Submitting an existing folder ignores a late GUI edit and opens Home without spawning git init.
      outside =
        Path.join(System.tmp_dir!(), "minga-live-new-proj-#{System.unique_integer([:positive])}")

      good_path = Path.join(outside, "live-home-app")
      File.mkdir_p!(good_path)
      on_exit(fn -> File.rm_rf!(outside) end)
      {:ok, canonical} = Minga.Project.Root.canonical_path(good_path)

      send_gui_action_sync(editor, {:surface_action_payload, 193, 1, "change", 0, 0, good_path})
      send_gui_action_sync(editor, {:surface_action, 193, 1, "submit", 0})

      send_gui_action_sync(
        editor,
        {:surface_action_payload, 193, 1, "change", 0, 0, Path.join(outside, "late-edit")}
      )

      opened_home =
        wait_until(editor, fn state ->
          state.shell_runtime.state.modal == :none and
            match?(%{place: :folder, root: ^canonical}, state.workspace.launchpad)
        end)

      assert opened_home.workspace.buffers.active == nil
      assert opened_home.workspace.file_tree.project_root == canonical
    end
  end

  describe "CUA Home All sessions footer reachability (#6133)" do
    @tag :no_project_fixture
    test "Tab and Down reach the footer with empty and truncated recent chats, and Return opens Sessions" do
      many_chats =
        for i <- 1..60 do
          %{id: "c-#{i}", label: "Chat #{i}", live_state: :done, group: :earlier}
        end

      for {recents, chats, first, shown_chats} <- [
            {[], [], "action-project_find_file", 0},
            {["lib/a.ex"], many_chats, "recent-1", EmptyState.max_recent_chats()}
          ] do
        state =
          home_state(
            editing_model: :cua,
            home: [place: :project, recents: recents, git: nil, recent_chats: chats]
          )

        assert state.workspace.launchpad.composer_focused?
        after_tab = decoded_keys(state, [9])
        refute after_tab.workspace.launchpad.composer_focused?
        assert after_tab.workspace.launchpad.focused_id == first

        retained = EmptyStateBuilder.retained_chat_ids(after_tab)
        assert length(retained) == shown_chats
        steps = length(Launchpad.item_ids(after_tab.workspace.launchpad, retained)) - 1
        focused = decoded_keys(after_tab, List.duplicate(57_353, steps))
        assert focused.workspace.launchpad.focused_id == "action-agent_session_history"

        model = home_empty_state(focused)
        assert model.focused_id == "action-agent_session_history"
        refute model.composer_focused?

        assert_session_picker(decoded_keys(focused, [13]))
      end
    end
  end

  defp focus_home_row(editor, id), do: Call.replace_state(editor.editor, &focus_home(&1, id))

  defp focus_home(state, id) do
    home = %{state.workspace.launchpad | focused_id: id}
    %{state | workspace: SessionState.set_launchpad(state.workspace, home)}
  end

  defp mode_and_file_text(state) do
    theme = MingaEditor.UI.Theme.get!(MingaEditor.UI.Theme.default())

    data =
      state
      |> MingaEditor.StatusBar.Data.from_state()
      |> MingaEditor.StatusBar.Data.to_modeline_data()

    %{left: left} = MingaEditor.Shell.Traditional.Modeline.gui_segments(data, theme)
    mode = Enum.find(left, &(&1.id == :mode)).text
    file = Enum.find(left, &(&1.id == :filename)).text
    {mode, file}
  end

  describe "Home Native provider readiness, model selection, and first send (#6127)" do
    @tag :no_project_fixture
    test "shows :none when Native has no credentials and :connected when Native credentials are configured without an open conversation" do
      unconfigured =
        native_home_state(home_options(),
          credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
          model_resolver_opts: [
            inference_routes: __MODULE__.UnconfiguredRoutes,
            models: [],
            providers: []
          ]
        )

      unconfigured_model = home_empty_state(unconfigured)
      assert unconfigured_model.provider_status == :none
      assert unconfigured_model.composer_placeholder =~ "connects a provider"
      assert unconfigured.conversations == %{}

      with_picker =
        %{unconfigured | effect_scheduler: command_scheduler()}
        |> decoded_input(
          {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep draft"}}
        )
        |> decoded_input({:gui_action, {:surface_action, 192, 1, "pick_model", 0}})
        |> settle_home_picker(MingaEditor.UI.Picker.AgentConnectionSource)

      assert with_picker.workspace.launchpad.composer_text == "Keep draft"

      configured_options =
        home_options(agent_model: "openai:gpt-6.1-sol", agent_thinking_level: "medium")

      configured_state =
        native_home_state(configured_options,
          credential_opts: [
            env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
            credentials_reader: fn _path -> {:ok, %{}} end
          ],
          model_resolver_opts:
            MingaAgent.Test.ModelSelectionFixture.resolver_opts(
              model_id: "gpt-6.1-sol",
              display_name: "GPT 6.1 Sol"
            )
        )

      assert configured_state.conversations == %{}
      configured_model = home_empty_state(configured_state)
      assert configured_model.provider_status == :connected
      assert configured_model.model_label == "GPT 6.1 Sol"
      assert configured_model.thinking_label == "Medium"
      refute configured_model.composer_placeholder =~ "connects a provider"
    end

    test "model selector on Home picks a model and thinking level, updates Home, and sends the first prompt on that exact model",
         ctx do
      test_pid = self()
      provider_calls = :atomics.new(1, [])
      options = start_supervised!({Minga.Config.Options, name: nil})

      resolver_opts =
        [
          backend_spec: MingaAgent.ProviderPacks.Native.spec(),
          credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil),
          models: [
            native_test_model("gpt-first", "GPT First", ["low", "high"]),
            native_test_model("gpt-second", "GPT Second", ["low", "high"])
          ],
          providers: [%{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}]
        ]

      provider_opts = [
        credential_opts: [
          env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
          credentials_reader: fn _path -> {:ok, %{}} end
        ],
        model_resolver_opts: resolver_opts,
        config: %MingaAgent.Config{tool_approval: :none},
        max_retries: 0,
        llm_client: fn model, messages, opts ->
          :atomics.add(provider_calls, 1, 1)
          send(test_pid, {:llm_request, model.id, messages, opts})
          stream_text_reply("Confirmed from Home")
        end
      ]

      editor =
        open_home(ctx,
          options_server: options,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: provider_opts
        )

      # Clicking the model selector opens available model choices, not provider setup.
      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
      )

      await_picker_fetch(editor)

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource} = pui}} =
               editor_state(editor).shell_runtime.state.modal

      {second_idx, _index, _item} =
        Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "GPT Second"
        end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, pui.activation_offer.generation, second_idx}}}
      )

      # Selecting a model with multiple thinking levels opens AgentModelLevelSource.
      assert {:picker,
              %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelLevelSource} = lpui}} =
               editor_state(editor).shell_runtime.state.modal

      {high_idx, _index, _item} =
        Enum.find(lpui.activation_offer.items, fn {_id, _idx, item} -> item.id == "high" end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, lpui.activation_offer.generation, high_idx}}}
      )

      assert editor_state(editor).shell_runtime.state.modal == :none
      home_model = home_empty_state(editor_state(editor))
      assert home_model.provider_status == :connected
      assert home_model.model_label == "GPT Second"
      assert home_model.thinking_label == "High"

      # Send starts one conversation and submits the prompt once after the session is ready.
      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Explain home send"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:llm_request, "gpt-second", messages, llm_opts}
      assert Enum.any?(messages, &match?(%{role: :user}, &1))
      assert Keyword.get(llm_opts, :reasoning_effort) == :high
      session = assert_completed_home_turn(editor, "Explain home send", "Confirmed from Home")
      assert :atomics.get(provider_calls, 1) == 1

      wait_until(editor, fn state ->
        match?({:conversation, ^session}, state.workspace.agent_ui.chat_lifecycle) and
          state.workspace.agent_ui.panel.model_name == "GPT Second" and
          state.workspace.agent_ui.panel.thinking_level == "high" and
          state.shell_runtime.state.agent_surfaces.presentation.runtime.status == :idle
      end)

      state = editor_state(editor)
      assert map_size(state.conversations) == 1
      assert state.shell_runtime.state.agent_surfaces.presentation.error == nil
      assert MingaEditor.Agent.PromptBuffer.prompt_text(state.workspace.agent_ui) == ""

      # After the first turn succeeds, a later turn's error does not restore the already-sent Home draft.
      send(
        editor.editor,
        {:agent_event, session, {:error, "Later turn failed"}}
      )

      wait_until(editor, fn st ->
        st.shell_runtime.state.agent_surfaces.presentation.error == "Later turn failed"
      end)

      assert MingaEditor.Agent.PromptBuffer.prompt_text(editor_state(editor).workspace.agent_ui) ==
               ""
    end

    test "retains draft and shows error when Native rejects the initial request asynchronously at the service",
         ctx do
      editor =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [
              env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
              credentials_reader: fn _path -> {:ok, %{}} end
            ],
            model_resolver_opts:
              MingaAgent.Test.ModelSelectionFixture.resolver_opts(
                model_id: "gpt-6.1-sol",
                display_name: "GPT 6.1 Sol"
              ),
            config: %MingaAgent.Config{tool_approval: :none},
            max_retries: 0,
            llm_client: fn _model, _messages, _opts ->
              {:error, :upstream_service_unavailable}
            end
          ]
        )

      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep on async refusal"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      wait_until(editor, fn st ->
        MingaEditor.Agent.PromptBuffer.prompt_text(st.workspace.agent_ui) ==
          "Keep on async refusal" and
          is_binary(st.shell_runtime.state.agent_surfaces.presentation.error)
      end)

      state = editor_state(editor)

      assert MingaEditor.Agent.PromptBuffer.prompt_text(state.workspace.agent_ui) ==
               "Keep on async refusal"

      assert is_binary(state.shell_runtime.state.agent_surfaces.presentation.error)
    end

    test "editing or clearing the restored draft before Retry does not send the original Home prompt",
         %{root: root} do
      test_pid = self()

      for action <- [:edit, :clear] do
        {pending, manager} = submit_connected_home(root, "Original draft")
        id = Conversations.focused_id(pending)
        assert_receive {:home_start_requested, from, opts}
        assert Keyword.fetch!(opts, :session_id) == id
        send(manager, {:reply, from, {:error, :start_rejected}})

        failed = settle_home_start(pending)
        assert {:failed, _} = failed.workspace.agent_ui.chat_lifecycle

        assert MingaEditor.Agent.PromptBuffer.prompt_text(failed.workspace.agent_ui) ==
                 "Original draft"

        buf = failed.workspace.agent_ui.panel.prompt_buffer
        expected_text = if action == :edit, do: "Edited after failure", else: ""
        :ok = Minga.Buffer.replace_content(buf, expected_text)

        retrying = MingaEditor.Commands.AgentSession.retry_start(failed)
        assert_receive {:home_start_requested, retry_from, retry_opts}
        assert Keyword.fetch!(retry_opts, :session_id) == id

        session =
          start_supervised!({Task, fn -> retry_session_loop(test_pid) end}, id: make_ref())

        send(manager, {:reply, retry_from, {:ok, id, session}})
        bound = settle_home_start(retrying)
        assert Conversations.session(bound) == session

        fence = make_ref()
        send(session, {:retry_fence, fence})
        assert_receive {:retry_fence_passed, ^fence}
        refute_received {:unexpected_retry_send, _}

        assert MingaEditor.Agent.PromptBuffer.prompt_text(bound.workspace.agent_ui) ==
                 expected_text
      end
    end

    test "retains draft and shows the reason when session start fails before binding", %{
      root: root
    } do
      text = "Preserve on start failure"
      {pending, manager} = submit_connected_home(root, text)
      id = Conversations.focused_id(pending)
      assert_receive {:home_start_requested, from, opts}
      assert Keyword.fetch!(opts, :session_id) == id
      send(manager, {:reply, from, {:error, :start_rejected}})

      failed = settle_home_start(pending)
      assert {:failed, failure} = failed.workspace.agent_ui.chat_lifecycle
      assert failure.message != ""
      assert MingaEditor.Agent.PromptBuffer.prompt_text(failed.workspace.agent_ui) == text

      retrying = MingaEditor.Commands.AgentSession.retry_start(failed)
      assert_receive {:home_start_requested, retry_from, retry_opts}
      assert Keyword.fetch!(retry_opts, :session_id) == id
      send(manager, {:reply, retry_from, {:error, :start_rejected_again}})

      failed_again = settle_home_start(retrying)
      assert {:failed, _} = failed_again.workspace.agent_ui.chat_lifecycle
      assert MingaEditor.Agent.PromptBuffer.prompt_text(failed_again.workspace.agent_ui) == text
    end

    @tag :no_project_fixture
    test "FrameIntent returns nil Home fields off Home and reads cached readiness on Home without disk I/O" do
      off_home =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> MingaEditor.RenderPipeline.FrameIntent.from_editor_state()

      assert off_home.home_provider_status == nil
      assert off_home.home_model_label == ""
      assert off_home.home_thinking_label == ""

      reads = :atomics.new(1, [])
      sidebar = __MODULE__.FrameIntentSidebar
      start_supervised!({MingaEditor.Extension.Sidebar, name: sidebar, notify: false})
      project = start_supervised!({Minga.Project, name: nil, subscribe: false})

      startup_opts =
        with_private_options(
          rendering: :disabled,
          port_manager: nil,
          parser_manager: nil,
          sidebar_registry: sidebar,
          project_server: project,
          editing_model: :vim,
          startup_file: nil,
          startup_directory: nil,
          home: [place: :outside, recents: [], projects: [], recent_chats: [], git: nil],
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [
              env: %{},
              credentials_reader: fn _path ->
                :atomics.add(reads, 1, 1)
                {:ok, %{}}
              end
            ],
            model_resolver_opts: [
              inference_routes: __MODULE__.FrameIntentRoutes,
              models: [],
              providers: []
            ]
          ]
        )

      state = Startup.build_initial_state(startup_opts)

      reads_after_open = :atomics.get(reads, 1)
      assert reads_after_open > 0
      assert HomeInput.showing_home?(state)

      intent = MingaEditor.RenderPipeline.FrameIntent.from_editor_state(state)
      assert intent.home_provider_status == :none
      assert :atomics.get(reads, 1) == reads_after_open
    end

    test "removing credentials after picking a Native model on Home drops readiness to :none and retains the draft",
         ctx do
      config_dir = Minga.Test.TempDir.create!()
      File.mkdir_p!(Path.join(config_dir, "minga"))

      credential_opts = [
        config_dir: config_dir,
        env: %{},
        oauth_path: Path.join(config_dir, "oauth.json")
      ]

      :ok = MingaAgent.Credentials.store("openai", "fixture-key", credential_opts)

      editor =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: credential_opts,
            model_resolver_opts: [
              backend_spec: MingaAgent.ProviderPacks.Native.spec(),
              credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :file}, nil),
              models: [native_test_model("gpt-file", "GPT File", [])],
              providers: [
                %{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}
              ]
            ]
          ]
        )

      # Click model selector and choose the Native model; Home shows :connected.
      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
      )

      await_picker_fetch(editor)

      {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

      {idx, _i, _item} =
        Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "GPT File"
        end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, pui.activation_offer.generation, idx}}}
      )

      assert editor_state(editor).shell_runtime.state.modal == :none
      assert home_empty_state(editor_state(editor)).provider_status == :connected

      # Remove credentials and notify the editor; Home drops back to :none and blocks submit.
      File.rm!(Path.join([config_dir, "minga", "credentials.json"]))
      send(editor.editor, {:minga_event, :agent_shared_model_discovery_changed, %{}})

      wait_until(editor, fn st ->
        home_empty_state(st).provider_status == :none
      end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep me"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert editor_state(editor).workspace.launchpad.composer_text == "Keep me"

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}} =
               editor_state(editor).shell_runtime.state.modal
    end

    test "retains draft and shows the reason when the started session rejects the prompt", %{
      root: root
    } do
      test_pid = self()
      text = "Keep rejected draft"
      {pending, manager} = submit_connected_home(root, text)
      id = Conversations.focused_id(pending)
      assert_receive {:home_start_requested, from, opts}
      assert Keyword.fetch!(opts, :session_id) == id

      # Start a session stand-in that rejects the send_prompt follow-up.
      session =
        start_supervised!(
          {Task,
           fn ->
             reject_loop(test_pid)
           end},
          id: :home_reject_session
        )

      send(manager, {:reply, from, {:ok, id, session}})
      bound = settle_home_start(pending)
      assert_receive {:rejected_send_prompt, ^text}
      rejected = AgentSessionStart.settle_follow_ups(bound)

      assert MingaEditor.Agent.PromptBuffer.prompt_text(rejected.workspace.agent_ui) == text

      assert NoticeWorkflow.message(rejected) ==
               "Could not send prompt: the model was still starting"
    end

    test "implicit Codex OAuth-only or Apple-only setup shows :connected with empty label until a model is picked, while keeping the picker available",
         ctx do
      oauth_dir = Minga.Test.TempDir.create!()
      oauth_path = Path.join(oauth_dir, "oauth.json")

      File.write!(
        oauth_path,
        JSON.encode!(%{"openai-codex" => %{"accountId" => "codex-acct-1"}})
      )

      codex_only =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [
              env: %{},
              credentials_reader: fn _path -> {:ok, %{}} end,
              oauth_path: oauth_path
            ],
            model_resolver_opts: [
              inference_routes: :"codex_only_routes_#{System.unique_integer([:positive])}",
              models: [native_test_model("gpt-5.4", "GPT 5.4", [])],
              providers: [
                %{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}
              ]
            ]
          ]
        )

      codex_model = home_empty_state(editor_state(codex_only))
      assert codex_model.provider_status == :connected
      assert codex_model.model_label == ""
      refute MingaEditor.State.Launchpad.send_ready?(editor_state(codex_only))
      assert MingaEditor.State.Launchpad.any_provider_ready?(editor_state(codex_only))

      send(
        codex_only.editor,
        {:minga_input,
         {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Use Codex"}}}
      )

      send(
        codex_only.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      codex_state = editor_state(codex_only)
      assert codex_state.workspace.launchpad.composer_text == "Use Codex"
      assert codex_state.shell_runtime.state.notice.message =~ "Codex"

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
               codex_state.shell_runtime.state.modal

      await_picker_fetch(codex_only)
      {:picker, %{picker_ui: cpui}} = editor_state(codex_only).shell_runtime.state.modal

      {codex_idx, _i, _item} =
        Enum.find(cpui.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "GPT 5.4"
        end)

      send(
        codex_only.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, cpui.activation_offer.generation, codex_idx}}}
      )

      assert home_empty_state(editor_state(codex_only)).provider_status == :connected
      assert home_empty_state(editor_state(codex_only)).model_label == "GPT 5.4"
      assert editor_state(codex_only).workspace.launchpad.composer_text == "Use Codex"

      apple_only =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
            model_resolver_opts: [
              inference_routes: :"apple_only_routes_#{System.unique_integer([:positive])}",
              apple_discovery: {:ok, 4096},
              models: [],
              providers: []
            ]
          ]
        )

      apple_model = home_empty_state(editor_state(apple_only))
      assert apple_model.provider_status == :connected
      assert apple_model.model_label == ""
      refute MingaEditor.State.Launchpad.send_ready?(editor_state(apple_only))
      assert MingaEditor.State.Launchpad.any_provider_ready?(editor_state(apple_only))

      send(
        apple_only.editor,
        {:minga_input,
         {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Use Apple"}}}
      )

      send(
        apple_only.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert editor_state(apple_only).workspace.launchpad.composer_text == "Use Apple"

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
               editor_state(apple_only).shell_runtime.state.modal

      await_picker_fetch(apple_only)
      {:picker, %{picker_ui: apui}} = editor_state(apple_only).shell_runtime.state.modal

      {apple_idx, _i, _item} =
        Enum.find(apui.activation_offer.items, fn {_id, _idx, item} ->
          item.label =~ "Apple Intelligence"
        end)

      send(
        apple_only.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, apui.activation_offer.generation, apple_idx}}}
      )

      assert home_empty_state(editor_state(apple_only)).provider_status == :connected
      assert home_empty_state(editor_state(apple_only)).model_label =~ "Apple Intelligence"
      assert editor_state(apple_only).workspace.launchpad.composer_text == "Use Apple"
    end

    test "selected Native contributed route going offline drops readiness to :none while another route stays ready, and Home switches without losing the draft",
         ctx do
      events = :"route_home_events_#{System.unique_integer([:positive])}"
      registry = :"route_home_registry_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: events})
      start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry, events: events})

      model_a =
        MingaAgent.Test.FixtureInferenceRoute.model(
          id: "model-a",
          display_name: "Model A",
          reasoning_levels: ["off"]
        )

      model_b =
        MingaAgent.Test.FixtureInferenceRoute.model(
          id: "model-b",
          display_name: "Model B",
          reasoning_levels: ["off"]
        )

      {:ok, reporter_a} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          [
            source: {:extension, :route_a},
            id: "route_a",
            module: MingaAgent.Test.FixtureInferenceRoute,
            display_name: "Route A"
          ],
          config: [models: [model_a]]
        )

      {:ok, reporter_b} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          [
            source: {:extension, :route_b},
            id: "route_b",
            module: MingaAgent.Test.FixtureInferenceRoute,
            display_name: "Route B"
          ],
          config: [models: [model_b]]
        )

      :ok =
        MingaAgent.InferenceRouteRegistry.report_status(registry, reporter_a, {:ready, "acct"})

      :ok =
        MingaAgent.InferenceRouteRegistry.report_status(registry, reporter_b, {:ready, "acct"})

      editor =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_session_manager: self(),
          agent_provider_opts: [
            credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
            model_resolver_opts: [
              inference_routes: registry,
              models: [],
              providers: []
            ]
          ]
        )

      # Open an unrelated ready conversation so we also verify open chats do not mask an offline route.
      ready_pid = start_supervised!({Minga.Test.StubServer, []}, id: :unrelated_ready_chat)

      Call.replace_state(editor.editor, fn st ->
        conn = %MingaAgent.Session.ConnectionSnapshot{
          target:
            MingaAgent.Session.ConnectionTarget.new(ready_pid, "chat-ready", nil, make_ref()),
          credential_readiness: :configured,
          model_selection: nil,
          provider_phase: :idle,
          operation: :idle,
          problem: nil
        }

        conv =
          MingaEditor.State.Conversation.new(
            "chat-ready",
            MingaEditor.Agent.UIState.new()
            |> MingaEditor.Agent.UIState.project_connection(conn)
          )
          |> MingaEditor.State.Conversation.attach(ready_pid)

        MingaEditor.State.Conversations.open(st, conv)
      end)

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
      )

      await_picker_fetch(editor)
      {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

      {idx_a, _i, _item} =
        Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "Model A"
        end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, pui.activation_offer.generation, idx_a}}}
      )

      assert home_empty_state(editor_state(editor)).provider_status == :connected
      assert home_empty_state(editor_state(editor)).model_label == "Model A"

      # Route A goes offline while Route B and the unrelated chat remain ready.
      offline = {:unavailable, :disconnected, "Start Route A daemon."}
      :ok = MingaAgent.InferenceRouteRegistry.report_status(registry, reporter_a, offline)
      {:ok, validated} = MingaAgent.InferenceRoute.Status.new(offline)

      send(
        editor.editor,
        {:minga_event, :inference_route_status_changed,
         %MingaAgent.InferenceRoute.StatusChangedEvent{
           route_id: "route_a",
           short_name: "Route A",
           status: validated
         }}
      )

      wait_until(editor, fn st ->
        home_empty_state(st).provider_status == :none
      end)

      assert home_empty_state(editor_state(editor)).model_label == ""
      assert MingaEditor.State.Launchpad.any_provider_ready?(editor_state(editor))

      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep route draft"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      state = editor_state(editor)
      assert state.workspace.launchpad.composer_text == "Keep route draft"
      assert state.shell_runtime.state.notice.message =~ "Start Route A daemon."

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
               state.shell_runtime.state.modal

      await_picker_fetch(editor)
      {:picker, %{picker_ui: pui2}} = editor_state(editor).shell_runtime.state.modal

      {idx_b, _i, _item} =
        Enum.find(pui2.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "Model B"
        end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, pui2.activation_offer.generation, idx_b}}}
      )

      assert home_empty_state(editor_state(editor)).provider_status == :connected
      assert home_empty_state(editor_state(editor)).model_label == "Model B"
      assert editor_state(editor).workspace.launchpad.composer_text == "Keep route draft"

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:"$gen_call", _from, {:start_session, start_opts}}
      assert Keyword.get(start_opts, :model_name) =~ "ms2_"
    end

    test "Home readiness refresh and Submit do not block while InferenceRouteRegistry persists a connection",
         ctx do
      registry = :"blocked_route_registry_#{System.unique_integer([:positive])}"
      start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry})

      model_a =
        MingaAgent.Test.FixtureInferenceRoute.model(id: "model-ets", display_name: "ETS Model")

      {:ok, reporter} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          [
            source: {:extension, :route_ets},
            id: "route_ets",
            module: MingaAgent.Test.FixtureInferenceRoute,
            display_name: "Route ETS"
          ],
          config: [models: [model_a]]
        )

      :ok = MingaAgent.InferenceRouteRegistry.report_status(registry, reporter, {:ready, "acct"})
      {:ok, entry} = MingaAgent.InferenceRouteRegistry.lookup(registry, "route_ets")

      editor =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_session_manager: self(),
          agent_provider_opts: [
            credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
            model_resolver_opts: [
              inference_routes: registry,
              models: [],
              providers: []
            ]
          ]
        )

      test_pid = self()

      blocker =
        Task.async(fn ->
          MingaAgent.InferenceRouteRegistry.commit_connection(
            registry,
            "route_ets",
            entry.registration,
            entry.models,
            {:ready, "acct"},
            fn ->
              send(test_pid, {:registry_blocked, self()})

              receive do
                :release_registry -> :ok
              end
            end
          )
        end)

      assert_receive {:registry_blocked, registry_pid}

      # Typing, FrameIntent, and Submit all complete promptly while the registry mailbox is blocked.
      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Nonblocking send"}}}
      )

      state = editor_state(editor)
      assert home_empty_state(state).provider_status == :connected

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:"$gen_call", _from, {:start_session, _opts}}

      send(registry_pid, :release_registry)
      assert :ok = Task.await(blocker)
    end

    @tag :no_project_fixture
    test "missing configured hosted or contributed model under an otherwise-ready provider reports :none, retains draft, and opens the model picker" do
      hosted =
        native_home_state(home_options(agent_model: "openai:gpt-missing"),
          credential_opts: [
            env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
            credentials_reader: fn _path -> {:ok, %{}} end
          ],
          model_resolver_opts:
            MingaAgent.Test.ModelSelectionFixture.resolver_opts(
              model_id: "gpt-6.1-sol",
              display_name: "GPT 6.1 Sol"
            )
        )

      # Missing contributed route model under a ready contributed route behaves identically.
      route_registry = :"missing_route_model_#{System.unique_integer([:positive])}"
      start_supervised!({MingaAgent.InferenceRouteRegistry, name: route_registry})

      model_a =
        MingaAgent.Test.FixtureInferenceRoute.model(
          id: "model-a",
          display_name: "Model A",
          reasoning_levels: ["off"]
        )

      {:ok, reporter} =
        MingaAgent.InferenceRouteRegistry.register(
          route_registry,
          [
            source: {:extension, :route_missing_model},
            id: "route_m",
            module: MingaAgent.Test.FixtureInferenceRoute,
            display_name: "Route M"
          ],
          config: [models: [model_a]]
        )

      :ok =
        MingaAgent.InferenceRouteRegistry.report_status(
          registry_or_name(route_registry),
          reporter,
          {:ready, "acct"}
        )

      route_home =
        native_home_state(home_options(agent_model: "route_m:model-missing"),
          credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
          model_resolver_opts: [inference_routes: route_registry, models: [], providers: []]
        )

      scheduler = command_scheduler()

      for {state, draft, model_id} <- [
            {hosted, "Keep stale hosted draft", "openai:gpt-missing"},
            {route_home, "Keep stale route draft", "route_m:model-missing"}
          ] do
        assert %{provider_status: :none, model_label: ""} = home_empty_state(state)
        assert Launchpad.any_provider_ready?(state)

        after_submit =
          %{state | effect_scheduler: scheduler}
          |> decoded_input(
            {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, draft}}
          )
          |> decoded_input({:gui_action, {:surface_action, 192, 1, "composer_submit", 0}})
          |> settle_home_picker(MingaEditor.UI.Picker.AgentModelSource)

        assert after_submit.workspace.launchpad.composer_text == draft
        assert NoticeWorkflow.message(after_submit) =~ model_id
        refute_received {:"$gen_call", _, {:start_session, _}}
      end
    end

    test "returning to Home displays Home's configured default instead of the previous chat's changed model and sends on it",
         ctx do
      test_pid = self()
      options = start_supervised!({Minga.Config.Options, name: nil})
      {:ok, _} = Minga.Config.Options.set(options, :agent_model, "openai:gpt-first")

      resolver_opts = [
        backend_spec: MingaAgent.ProviderPacks.Native.spec(),
        credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil),
        models: [
          native_test_model("gpt-first", "GPT First", ["low", "high"]),
          native_test_model("gpt-second", "GPT Second", ["low", "high"])
        ],
        providers: [%{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}]
      ]

      editor =
        open_home(ctx,
          options_server: options,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [
              env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
              credentials_reader: fn _path -> {:ok, %{}} end
            ],
            model_resolver_opts: resolver_opts,
            config: %MingaAgent.Config{tool_approval: :none},
            max_retries: 0,
            llm_client: fn model, _messages, _opts ->
              send(test_pid, {:llm_request, model.id})
              stream_text_reply("Reply from #{model.id}")
            end
          ]
        )

      assert home_empty_state(editor_state(editor)).model_label == "GPT First"

      # Send the first conversation on the configured default, then switch that conversation to GPT Second.
      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "First chat"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:llm_request, "gpt-first"}

      wait_until(editor, fn st ->
        st.shell_runtime.state.agent_surfaces.presentation.runtime.status == :idle
      end)

      send_keys_sync(editor, "<Space>mm")
      await_picker_fetch(editor)

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource} = pui}} =
               editor_state(editor).shell_runtime.state.modal

      {second_idx, _idx, _item} =
        Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "GPT Second"
        end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, pui.activation_offer.generation, second_idx}}}
      )

      assert {:picker,
              %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelLevelSource} = lpui}} =
               editor_state(editor).shell_runtime.state.modal

      {low_idx, _idx, _item} =
        Enum.find(lpui.activation_offer.items, fn {_id, _idx, item} -> item.id == "low" end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, lpui.activation_offer.generation, low_idx}}}
      )

      wait_until(editor, fn st ->
        st.workspace.agent_ui.panel.model_name == "GPT Second"
      end)

      # Returning to Home must show Home's choice (GPT First) and send the new chat with GPT First.
      send_keys_sync(editor, "<Space>ph")
      assert showing_home?(editor)
      assert home_empty_state(editor_state(editor)).model_label == "GPT First"

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Second chat"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:llm_request, "gpt-first"}
    end
  end

  defp registry_or_name(name), do: name

  defp retry_session_loop(test_pid) do
    receive do
      {:"$gen_call", from, {:composer_send, :prompt, text, _authored}} ->
        send(test_pid, {:unexpected_retry_send, text})
        GenServer.reply(from, :ok)
        retry_session_loop(test_pid)

      {:retry_fence, fence} ->
        send(test_pid, {:retry_fence_passed, fence})
        retry_session_loop(test_pid)
    end
  end

  defp reject_loop(test_pid) do
    receive do
      {:"$gen_call", from, {:composer_send, :prompt, text, _authored}} ->
        send(test_pid, {:rejected_send_prompt, text})
        GenServer.reply(from, {:error, :provider_not_ready})
        reject_loop(test_pid)

      {:"$gen_call", from, {:send_prompt, text}} ->
        send(test_pid, {:rejected_send_prompt, text})
        GenServer.reply(from, {:error, :provider_not_ready})
        reject_loop(test_pid)

      {:"$gen_cast", _msg} ->
        reject_loop(test_pid)
    end
  end

  defp home_empty_state(state) do
    state
    |> MingaEditor.Frontend.Emit.Context.from_editor_state()
    |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()
  end

  defp native_test_model(model_id, display_name, reasoning_options) do
    %{
      id: "openai/#{model_id}",
      provider: :openai,
      name: display_name,
      provider_model_id: model_id,
      aliases: [],
      deprecated: false,
      retired: false,
      catalog_only: false,
      modalities: %{"input" => ["text"], "output" => ["text"]},
      capabilities: %{
        "tools" => %{"enabled" => true},
        "streaming" => %{"text" => true}
      },
      limits: %{"context" => 200_000, "input" => nil, "output" => 8_192},
      execution: %{
        text: %{
          supported: true,
          family: "openai_chat_compatible",
          wire_protocol: "openai_chat",
          transport: "http",
          provider_model_id: model_id,
          base_url: "https://api.openai.example/v1",
          path: "/chat/completions"
        }
      },
      extra: %{"reasoning_options" => reasoning_options},
      cost: %{}
    }
  end

  defp stream_text_reply(text) do
    {:ok, metadata_handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{input_tokens: 1, output_tokens: 1}, finish_reason: :stop}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: [
         ReqLLM.StreamChunk.text(text),
         ReqLLM.StreamChunk.meta(%{finish_reason: :stop, terminal?: true})
       ],
       metadata_handle: metadata_handle,
       cancel: fn -> :ok end,
       model: %LLMDB.Model{provider: :openai, id: "gpt-second", model: "gpt-second"},
       context: ReqLLM.Context.new([])
     }}
  end

  describe "*home* row Act Menu (#6243)" do
    alias MingaEditor.Frontend.Capabilities
    alias MingaEditor.Handlers.GuiActionHandler
    alias MingaEditor.Shell.Traditional.ActMenu
    alias MingaEditor.Shell.Traditional.ActMenuWorkflow
    alias MingaEditor.UI.Prompt.ProjectRemoveConfirm

    defp with_macos_gui(state) do
      caps = %Capabilities{frontend_type: :native_gui, platform: :macos, semantic_ui: true}
      %{state | frontend: %{state.frontend | capabilities: caps}}
    end

    defp with_linux_gtk(state) do
      caps = Capabilities.for_backend(:gtk)
      %{state | frontend: %{state.frontend | capabilities: caps}}
    end

    defp menu_rows(state) do
      menu = ActMenuWorkflow.current(state)
      assert menu != nil
      model = ActMenu.model(menu)
      {model, model.lead ++ model.rows}
    end

    test "g. and Ctrl+. open the Project Act Menu on a focused recent project row, offering platform file-location actions on macOS and Linux GTK4",
         %{root: root} do
      second_project = Path.join(Minga.Test.TempDir.create!(), "second-proj")
      File.mkdir_p!(second_project)

      base =
        home_state(home: [place: :outside, projects: [root, second_project], recents: []])
        |> with_macos_gui()

      assert base.workspace.launchpad.focused_id == "project-1"

      # g. opens Project Act Menu on focused project-1
      via_g_dot = base |> decoded_keys(~c"g.")
      {model, rows} = menu_rows(via_g_dot)
      labels = Enum.map(rows, & &1.label)

      assert model.title == Path.basename(root)
      assert hd(model.lead).label == "Open project"
      assert "Copy path" in labels
      assert "Reveal in Finder" in labels
      assert "Open in Terminal" in labels
      last_row = Enum.at(rows, -1)
      assert last_row.label == "Remove from known projects"
      assert last_row.destructive?
      refute model.selected == last_row.id

      # Ctrl+. also opens the Project Act Menu
      via_ctrl_dot = decoded_input(base, {:key_press, ?., 0x02})
      {ctrl_model, _ctrl_rows} = menu_rows(via_ctrl_dot)
      assert ctrl_model.title == Path.basename(root)

      # Linux GTK offers Reveal in File Manager and Open in Terminal
      linux_state =
        base
        |> with_linux_gtk()
        |> decoded_keys(~c"g.")

      {_linux_model, linux_rows} = menu_rows(linux_state)
      linux_labels = Enum.map(linux_rows, & &1.label)
      assert "Open project" in linux_labels
      assert "Copy path" in linux_labels
      assert "Reveal in File Manager" in linux_labels
      assert "Open in Terminal" in linux_labels
      assert "Remove from known projects" in linux_labels
      refute "Reveal in Finder" in linux_labels
    end

    test "right-clicking a project row via surface_action_payload focuses it and confirming removal refreshes *home* live",
         %{root: root} do
      second_project = Path.join(Minga.Test.TempDir.create!(), "removable-proj")
      File.mkdir_p!(second_project)
      options = home_options(persist_known_projects: false, persist_recent_files: false)

      project_server =
        start_supervised!(
          {Minga.Project,
           name: nil, subscribe: false, command_frecency: %{}, options_server: options}
        )

      Minga.Project.add(project_server, root)
      Minga.Project.add(project_server, second_project)

      assert Enum.sort(Minga.Project.known_projects(project_server)) ==
               Enum.sort([root, second_project])

      state =
        home_state(
          home: [
            place: :outside,
            projects: [root, second_project],
            recents: [],
            composer_focused?: true
          ]
        )
        |> with_macos_gui()

      state = %{state | interaction: %{state.interaction | project_server: project_server}}

      # Right-click project-2 while composer is focused
      opened =
        GuiActionHandler.dispatch(
          state,
          {:surface_action_payload, 192, 1, "act_menu", 0, 0, "project-2"}
        )

      assert opened.workspace.launchpad.focused_id == "project-2"
      refute opened.workspace.launchpad.composer_focused?
      {model, rows} = menu_rows(opened)
      assert model.title == Path.basename(second_project)

      remove_row = Enum.find(rows, &(&1.label == "Remove from known projects"))
      assert remove_row.destructive?

      # Choose "Remove from known projects" -> opens y/n confirmation prompt
      prompted = ActMenuWorkflow.click(opened, model.id, remove_row.id, true)
      assert ActMenuWorkflow.current(prompted) == nil

      assert {:prompt,
              %{prompt_ui: %{handler: ProjectRemoveConfirm, context: %{path: ^second_project}}}} =
               prompted.shell_runtime.state.modal

      # Confirming removal refreshes *home* Recent Projects immediately without leaving *home*
      after_remove = ProjectRemoveConfirm.on_submit("y", prompted, %{path: second_project})
      assert HomeInput.showing_home?(after_remove)
      refute second_project in after_remove.workspace.launchpad.projects
      assert root in after_remove.workspace.launchpad.projects
      assert after_remove.workspace.launchpad.focused_id == "project-1"
      assert Minga.Project.known_projects(project_server) == [root]
    end

    test "File Act Menu on recent-* offers Open, Open in split, Pin/Unpin, Copy path, Copy relative path, and macOS Reveal",
         %{root: root} do
      state = file_home(root, recents: ["lib/a.ex"]) |> with_macos_gui()
      assert state.workspace.launchpad.focused_id == "recent-1"

      opened = decoded_keys(state, ~c"g.")
      {model, rows} = menu_rows(opened)
      labels = Enum.map(rows, & &1.label)

      assert model.title == "a.ex"
      assert hd(model.lead).label == "Open"
      assert "Open in split" in labels
      assert "Pin" in labels
      assert "Copy path" in labels
      assert "Copy relative path" in labels
      assert "Reveal in Finder" in labels

      # Pinning toggles to Unpin on reopen
      pin_row = Enum.find(rows, &(&1.label == "Pin"))
      pinned = ActMenuWorkflow.click(opened, model.id, pin_row.id, true)
      reopened = decoded_keys(pinned, ~c"g.")
      {_model2, rows2} = menu_rows(reopened)
      assert Enum.any?(rows2, &(&1.label == "Unpin"))

      # Copy relative path publishes notice
      copy_rel = Enum.find(rows2, &(&1.label == "Copy relative path"))

      copied =
        ActMenuWorkflow.click(
          reopened,
          ActMenu.model(ActMenuWorkflow.current(reopened)).id,
          copy_rel.id,
          true
        )

      assert copied.shell_runtime.state.notice.message == "Copied lib/a.ex"

      # Linux GTK offers Reveal in File Manager
      linux_opened = state |> with_linux_gtk() |> decoded_keys(~c"g.")
      {_lm, linux_rows} = menu_rows(linux_opened)
      linux_labels = Enum.map(linux_rows, & &1.label)
      assert "Reveal in File Manager" in linux_labels
      refute "Reveal in Finder" in linux_labels

      # Open in split creates a split and opens the file
      split_row = Enum.find(rows, &(&1.label == "Open in split"))
      after_split = ActMenuWorkflow.click(opened, model.id, split_row.id, true)

      assert Minga.Buffer.file_path(after_split.workspace.buffers.active) ==
               Path.join(root, "lib/a.ex")
    end

    test "Session Act Menu on task-* matches SessionsSidebarWorkflow including cross-project Review gating",
         %{root: root} do
      other_root = Path.join(Minga.Test.TempDir.create!(), "other-proj")
      File.mkdir_p!(other_root)
      {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)
      {:ok, canonical_other} = Minga.Project.Root.canonical_path(other_root)

      session_pid = spawn_link(fn -> Process.sleep(:infinity) end)
      other_pid = spawn_link(fn -> Process.sleep(:infinity) end)

      # Same-project unreviewed (:done) chat on Project Home
      now = System.os_time(:millisecond)

      same_tasks =
        MingaEditor.Agent.Tasks.new()
        |> MingaEditor.Agent.Tasks.follow(session_pid, now,
          session_id: "same-1",
          title: "Fix parser bug"
        )
        |> MingaEditor.Agent.Tasks.observe(session_pid, {:status_changed, :thinking}, now)
        |> MingaEditor.Agent.Tasks.observe(session_pid, {:status_changed, :idle}, now)

      same_conv =
        MingaEditor.State.Conversation.new("same-1", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(session_pid)
        |> Map.put(:project_root, canonical_root)

      project_state =
        file_home(root, recents: ["lib/a.ex"])
        |> Map.update!(:agent_connection, &%{&1 | tasks: same_tasks})
        |> Map.put(:conversations, %{"same-1" => same_conv})

      opened_same =
        GuiActionHandler.dispatch(
          project_state,
          {:surface_action_payload, 192, 1, "act_menu", 0, 0, "task-same-1"}
        )

      assert opened_same.workspace.launchpad.focused_id == "task-same-1"
      {same_model, same_rows} = menu_rows(opened_same)
      same_labels = Enum.map(same_rows, & &1.label)
      assert same_model.title == "Fix parser bug"
      assert hd(same_model.lead).label == "Open session"
      assert hd(same_model.lead).key == "↩"
      assert hd(same_model.lead).hint == ""
      assert "Open side by side" in same_labels
      assert "Open below" in same_labels
      assert "Review changes" in same_labels
      assert "Rename" in same_labels
      assert "Archive" in same_labels
      refute Enum.any?(same_labels, &String.starts_with?(&1, "Switch to "))

      # Cross-project unreviewed (:done) chat on Outside Home omits Review changes and offers Peek + Switch to <project>
      cross_tasks =
        MingaEditor.Agent.Tasks.new()
        |> MingaEditor.Agent.Tasks.follow(other_pid, now,
          session_id: "cross-1",
          title: "Refactor auth"
        )
        |> MingaEditor.Agent.Tasks.observe(other_pid, {:status_changed, :thinking}, now)
        |> MingaEditor.Agent.Tasks.observe(other_pid, {:status_changed, :idle}, now)

      cross_conv =
        MingaEditor.State.Conversation.new("cross-1", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(other_pid)
        |> Map.put(:project_root, canonical_other)

      outside_state =
        home_state(home: [place: :outside, projects: [other_root], recents: []])
        |> Map.update!(:agent_connection, &%{&1 | tasks: cross_tasks})
        |> Map.put(:conversations, %{"cross-1" => cross_conv})

      opened_cross =
        GuiActionHandler.dispatch(
          outside_state,
          {:surface_action_payload, 192, 1, "act_menu", 0, 0, "task-cross-1"}
        )

      {cross_model, cross_rows} = menu_rows(opened_cross)
      cross_labels = Enum.map(cross_rows, & &1.label)
      assert hd(cross_model.lead).label == "Peek read-only"
      assert hd(cross_model.lead).key == "↩"
      assert hd(cross_model.lead).hint == ""
      assert "Open side by side" in cross_labels
      assert "Open below" in cross_labels
      assert "Switch to #{Path.basename(other_root)}" in cross_labels
      assert "Rename" in cross_labels
      assert "Archive" in cross_labels
      refute "Review changes" in cross_labels
    end

    test "g., Ctrl+., and right-click on quick-action buttons and All sessions are no-ops",
         %{root: root} do
      state =
        home_state(home: [place: :outside, projects: [root], recents: []])
        |> with_macos_gui()

      # Right-click quick-action and All sessions -> no-op, focus unchanged
      for action_item <- [
            "action-project_new",
            "action-project_switch",
            "action-agent_session_history"
          ] do
        next =
          GuiActionHandler.dispatch(
            state,
            {:surface_action_payload, 192, 1, "act_menu", 0, 0, action_item}
          )

        assert ActMenuWorkflow.current(next) == nil
        assert next.workspace.launchpad.focused_id == "project-1"
      end

      # Focus All sessions via G (last item) and press g. and Ctrl+. -> no-op
      on_all_sessions = decoded_keys(state, ~c"G")
      assert on_all_sessions.workspace.launchpad.focused_id == "action-agent_session_history"

      after_g_dot = decoded_keys(on_all_sessions, ~c"g.")
      assert ActMenuWorkflow.current(after_g_dot) == nil
      refute after_g_dot.workspace.launchpad.pending_g?

      after_ctrl_dot = decoded_input(on_all_sessions, {:key_press, ?., 0x02})
      assert ActMenuWorkflow.current(after_ctrl_dot) == nil
    end

    test "choosing an action on a stale Home target reports stale and does not execute",
         %{root: root} do
      second_project = Path.join(Minga.Test.TempDir.create!(), "stale-proj")
      File.mkdir_p!(second_project)

      state =
        home_state(home: [place: :outside, projects: [root, second_project], recents: []])
        |> with_macos_gui()

      opened = decoded_keys(state, ~c"g.")
      {model, rows} = menu_rows(opened)
      remove_row = Enum.find(rows, &(&1.label == "Remove from known projects"))

      # Reorder projects underneath the open Act Menu so project-1 now points elsewhere
      reordered_home = %{opened.workspace.launchpad | projects: [second_project]}

      reordered = %{
        opened
        | workspace: SessionState.set_launchpad(opened.workspace, reordered_home)
      }

      after_stale = ActMenuWorkflow.click(reordered, model.id, remove_row.id, true)
      assert ActMenuWorkflow.current(after_stale) == nil
      assert after_stale.shell_runtime.state.modal == :none
      assert after_stale.shell_runtime.state.notice.message =~ "changed"

      # Replacing *home* with a buffer also makes a pending File Act Menu stale
      file_state = file_home(root, recents: ["lib/a.ex"]) |> with_macos_gui()
      file_opened = decoded_keys(file_state, ~c"g.")
      {file_model, file_rows} = menu_rows(file_opened)
      pin_row = Enum.find(file_rows, &(&1.label == "Pin"))

      replaced =
        MingaEditor.Commands.execute(
          file_opened,
          {:execute_ex_command, {:edit, Path.join(root, "lib/a.ex")}}
        )

      refute HomeInput.showing_home?(replaced)
      after_replaced = ActMenuWorkflow.click(replaced, file_model.id, pin_row.id, true)
      assert ActMenuWorkflow.current(after_replaced) == nil
      refute MingaEditor.State.Pins.pinned?(after_replaced.pins, Path.join(root, "lib/a.ex"))
      assert after_replaced.shell_runtime.state.notice.message =~ "changed"
    end

    test "protocol decoder rejects malformed surface_action_payload frames for Home act_menu" do
      alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI

      valid_payload =
        <<192::8, 1::64, 8::8, "act_menu", 0::64, 0::64, 9::16, "project-1">>

      assert {:ok, {:surface_action_payload, 192, 1, "act_menu", 0, 0, "project-1"}} =
               ProtocolGUI.decode_gui_action(0x8A, valid_payload)

      empty_payload =
        <<192::8, 1::64, 8::8, "act_menu", 0::64, 0::64, 0::16>>

      assert :error = ProtocolGUI.decode_gui_action(0x8A, empty_payload)

      nonzero_row =
        <<192::8, 1::64, 8::8, "act_menu", 1::64, 0::64, 9::16, "project-1">>

      assert :error = ProtocolGUI.decode_gui_action(0x8A, nonzero_row)
    end
  end
end
