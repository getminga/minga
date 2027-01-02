defmodule MingaEditor.Agent.CommandHelpTest do
  @moduledoc false
  use MingaAgent.Test.PrefixSessionCase, async: false

  @moduletag :share_null_journal
  @moduletag :share_artifact_runtime
  @moduletag :share_builtin_tool_registry

  alias Minga.Buffer
  alias Minga.Command
  alias Minga.Command.Registry
  alias Minga.Config.Loader
  alias Minga.Config.Options
  alias Minga.Keymap.Active
  alias Minga.LiveDefinition.{Admission, Source}
  alias Minga.Session.Layout
  alias Minga.Session.Pane
  alias Minga.Session.Snapshot
  alias Minga.Test.EditorCase
  alias MingaAgent.Session
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.CommandHelp, as: EditorCommandHelp
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.Help
  alias MingaEditor.Agent.UIState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.SessionRestore
  alias MingaEditor.Frontend.Emit.Context, as: EmitContext
  alias MingaEditor.Help.CommandFacts
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.PickerBuilder
  alias MingaEditor.Session.Capture
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.State
  alias MingaEditor.State.{Buffers, FileTree, Windows}
  alias MingaEditor.Window

  @formatting_query "What handles formatting here, and how can I run something around it without losing the original behavior?"
  @advice "Minga.Config.advise/3"

  test "the original editor's registry and pane supply the command facts after focus changes" do
    a = editor(:command_help_registry_a, "/project/a", ["one.ex", "two.txt"])
    b = editor(:command_help_registry_b, "/project/b", ["three.txt"])
    first = CommandFacts.capture(a)
    other = CommandFacts.capture(b)

    register(a, :review_fixture, "Inspect the first workspace", :user)
    register(b, :review_fixture, "Inspect the second workspace", :user)

    assert :ok =
             Active.bind(
               a.interaction.keymap_server,
               :normal,
               "SPC m z",
               :review_fixture,
               "Inspect",
               filetype: :elixir
             )

    assert :ok =
             Active.bind(
               b.interaction.keymap_server,
               :normal,
               "SPC z",
               :review_fixture,
               "Inspect"
             )

    assert [%{description: "Inspect the first workspace", keys: ["SPC m z"]}] =
             exact(a, first, "review_fixture")

    assert [%{description: "Inspect the second workspace", keys: ["SPC z"]}] =
             exact(b, other, "review_fixture")

    assert {:error, :no_subject} = CommandFacts.read(b, first, :agent)

    focused = %{a | workspace: Workspace.focus_window(a.workspace, 2, nil)}

    assert [%{description: "Inspect the first workspace", keys: ["SPC m z"]}] =
             exact(focused, first, "review_fixture")

    window = a.workspace.windows.map[1]
    replacement = Window.show_buffer(window, focused.workspace.buffers.active)
    reused = %{focused | workspace: Workspace.replace_window(focused.workspace, 1, replacement)}
    assert {:error, :no_subject} = CommandFacts.read(reused, first, :agent)
    assert {:error, :no_subject} = CommandFacts.read(focused, nil, :agent)
    refute_received :command_help_invoked
  end

  test "shared registry filters by admitted project and approval before text matching or exact lookup" do
    a = editor(:command_help_shared, "/project/a", ["one.ex"])

    b = %{
      a
      | workspace: Workspace.set_file_tree(a.workspace, %FileTree{project_root: "/project/b"})
    }

    a_origin = CommandFacts.capture(a)
    b_origin = CommandFacts.capture(b)
    register(a, :review_first, "Review an approved change", {:project, "/project/a"})
    register(a, :review_second, "Review a separate change", {:project, "/project/b"})
    register(a, :review_hidden, "/private/disposable SENTINEL_BUFFER", :user, false)
    register(a, :review_unknown, "Unknown provenance", :unknown)

    assert {:ok, %{commands: a_rows}} = CommandFacts.read(a, a_origin, :agent)
    assert {:ok, %{commands: b_rows}} = CommandFacts.read(b, b_origin, :agent)

    assert [
             %{
               id: "command:review_first",
               origin: "Project config",
               keys: [],
               eligibility: :eligible
             }
           ] = Enum.filter(a_rows, &String.starts_with?(&1.id, "command:review_"))

    assert [%{id: "command:review_second"}] =
             Enum.filter(b_rows, &String.starts_with?(&1.id, "command:review_"))

    assert [] = exact(a, a_origin, "review_second")
    assert [] = exact(a, a_origin, "review_hidden")
    assert [] = exact(a, a_origin, "review_unknown")
    assert [] = exact(a, a_origin, "a_command_id_that_has_never_existed")

    assert {:ok, %{commands: [%{description: "/private/disposable SENTINEL_BUFFER"}]}} =
             CommandFacts.read(a, a_origin, :native, {:name, "review_hidden"})

    assert [original] = exact(a, a_origin, "review_first")
    :ok = Registry.unregister(a.interaction.command_registry, :review_first)
    register(a, :review_first, "Review an approved change", {:project, "/project/a"})
    assert [replacement] = exact(a, a_origin, "review_first")
    assert original.registration != replacement.registration
    refute_received :command_help_invoked
  end

  test "scope precedes buffer eligibility and effective keys reflect the selected mode" do
    editor = editor(:command_help_scope, "/project/a", ["one.ex"])

    register(editor, :review_scoped, "Review details", :user, true,
      requires_buffer: true,
      scope: :agent
    )

    assert :ok =
             Active.bind(
               editor.interaction.keymap_server,
               :normal,
               "SPC z",
               :review_scoped,
               "Review"
             )

    assert [%{keys: ["SPC z"], eligibility: {:unavailable, :wrong_scope}}] =
             exact(editor, CommandFacts.capture(editor), "review_scoped")

    windows = Windows.new({:leaf, 1}, 1, 2, %{1 => Window.new_empty_state(1, 40, 110)})

    empty = %{
      editor
      | workspace:
          editor.workspace |> Workspace.set_windows(windows) |> Workspace.set_buffers(%Buffers{})
    }

    assert [%{eligibility: {:unavailable, :wrong_scope}}] =
             exact(empty, CommandFacts.capture(empty), "review_scoped")

    agent = %{empty | workspace: Workspace.set_keymap_scope(empty.workspace, :agent)}

    assert [%{eligibility: {:unavailable, :no_buffer}}] =
             exact(agent, CommandFacts.capture(agent), "review_scoped")

    refute_received :command_help_invoked
  end

  test "a conversation opened from a known empty pane keeps that context until the pane is replaced" do
    state = editor(:command_help_empty, "/project/a", ["one.ex"])
    buffer_window = state.workspace.windows.map[1]
    empty_window = Window.new_empty_state(1, 40, 110)
    buffers = Buffers.set_active_override(state.workspace.buffers, nil)

    workspace =
      state.workspace
      |> Workspace.replace_window(1, empty_window)
      |> Workspace.set_buffers(buffers)

    state = %{state | workspace: workspace}
    register(state, :review_empty, "Review the open file", :user, true, requires_buffer: true)
    origin = EditorCommandHelp.start_origin(state)
    id = "empty-launcher"

    opened =
      state
      |> Conversations.open(Conversation.new(id, UIState.new(), origin.project))
      |> Conversations.open_in_split(id)
      |> EditorCommandHelp.record_start_origin(id, origin)

    refute Map.has_key?(opened.workspace.windows.map, 1)
    assert {empty, nil} = EditorCommandHelp.capture(opened, id, [])
    assert [%{eligibility: {:unavailable, :no_buffer}}] = exact(opened, empty, "review_empty")

    windows = Windows.add_window(opened.workspace.windows, buffer_window)
    replaced = %{opened | workspace: Workspace.set_windows(opened.workspace, windows)}
    assert {:error, :no_subject} = CommandFacts.read(replaced, empty, :agent)
  end

  @tag :tmp_dir
  test "Help follows trusted reloads in the same conversation and withholds unsettled facts",
       %{
         tmp_dir: home
       } = context do
    profile = Path.join(home, "minga")
    File.mkdir_p!(profile)
    config = Path.join(profile, "config.exs")

    session =
      start_live_session(context,
        each_prompt?: true,
        tool_calls: [{"minga_help", %{"query" => @formatting_query}, "formatting-help"}]
      )

    {live_editor, _id, keys} = attached_editor(context, session, :command_help_format_reload)
    state = editor(:command_help_reload_keys, "/project/reload", ["one.ex"])
    options = start_supervised!({Options, name: nil})
    File.write!(config, reload_source("Before reloading", true, formatting: "SPC h v"))

    loader =
      start_supervised!(
        {Loader,
         name: :command_help_reload,
         config_home: home,
         keymap_server: keys,
         options_server: options}
      )

    state = %{
      state
      | interaction: %{
          state.interaction
          | command_registry: Registry,
            config_loader: loader,
            keymap_server: keys
        }
    }

    :sys.replace_state(live_editor, fn live ->
      %{live | interaction: %{live.interaction | config_loader: loader}}
    end)

    context = {live_editor, :active}

    assert {:ok, %{"status" => "entry", "text" => advice}} =
             MingaEditor.help_lookup(@advice <> "#usage", context)

    assert advice =~ ":around"
    assert advice =~ ":override"
    assert :ok = Session.send_prompt(session, @formatting_query)
    assert_receive {:transport_request, 2, first_messages, _opts}
    first = tool_text(first_messages, "formatting-help")
    assert first =~ "command:format_buffer"
    assert first =~ "Built-in"
    assert first =~ "Scope: "
    assert first =~ "SPC h v"
    assert first =~ "Eligible in this context"
    assert first =~ @advice
    assert first =~ "does not verify existing advice or overrides"
    await_live_turn(session)

    origin = CommandFacts.capture(state)

    assert [%{description: "Before reloading", origin: "User config", keys: ["SPC h z"]}] =
             exact(state, origin, "review_reload")

    assert {before, :verified} = Loader.command_generation(loader)

    File.write!(config, reload_source("Unsettled new command", true, pause?: true))
    owner = self()

    loading =
      Task.async(fn ->
        Process.put(:command_help_reload_test_owner, owner)
        Loader.reload_outcome(loader, :same)
      end)

    assert_receive {:paused_command_reload, worker}
    assert {during, :reloading} = Loader.command_generation(loader)
    assert before != during

    assert {:error, :reload_in_progress} =
             CommandFacts.read(state, origin, :agent, {:name, "review_reload"})

    help = Help.execute(state, {:describe_command_named, "review_reload"})
    text = Buffer.content(help.workspace.buffers.help)
    assert text =~ "could not be verified while configuration is reloading"
    refute text =~ "Unknown command"
    describe = help_picker(state, :describe_command, "review_reload")
    assert describe.visible? and describe.query == "review_reload"
    assert describe.title =~ "configuration is reloading"
    assert describe.items == []

    apropos = help_picker(state, :apropos, "Minga.API.content/1")
    assert apropos.title =~ "configuration is reloading"
    assert [%{label: "Minga.API.content/1"}] = apropos.items
    send(worker, :fail_reload)

    assert {:evaluated, {:error, _}, _, _} = Task.await(loading)
    assert {^during, :partial} = Loader.command_generation(loader)

    assert {:ok, %{description: "Unsettled new command"}} =
             Registry.lookup(Registry, :review_reload)

    assert {:error, :partial_config} = CommandFacts.read(state, origin, :agent)

    assert help_picker(state, :describe_command, "review_reload").title =~
             "configuration load failed"

    File.write!(config, reload_source("Recovered command", false, formatting: "SPC h w"))
    assert {:evaluated, :ok, nil, nil} = Loader.reload_outcome(loader, :same)
    assert {recovered, :verified} = Loader.command_generation(loader)
    assert recovered != during

    assert :ok = Session.send_prompt(session, @formatting_query)
    assert_receive {:transport_request, 4, updated_messages, _opts}
    updated = tool_text(updated_messages, "formatting-help")
    assert updated =~ "command:format_buffer"
    assert updated =~ "SPC h w"
    refute updated =~ "SPC h v"
    assert updated =~ @advice

    assert {:ok, %{"status" => "entry", "text" => ^advice}} =
             MingaEditor.help_lookup(@advice <> "#usage", context)

    assert {:ok, %{"text" => shortcut}} = MingaEditor.help_lookup("SPC h w", context)
    assert shortcut =~ "command:format_buffer"

    assert {:ok, %{"status" => "unavailable", "text" => missing_pane}} =
             MingaEditor.help_lookup("command:format_buffer", {live_editor, {:window, 999}})

    refute missing_pane =~ "SPC h w"
    await_live_turn(session)

    assert [%{description: "Recovered command", keys: [], eligibility: :eligible}] =
             exact(state, origin, "review_reload")

    assert {:rejected, _} = Loader.reload_outcome(loader, :same, <<0::256>>)
    assert {_new, :verified} = Loader.command_generation(loader)
    assert [%{description: "Recovered command"}] = exact(state, origin, "review_reload")

    File.write!(config, "use Minga.Config\n")
    assert {:evaluated, :ok, nil, nil} = Loader.reload_outcome(loader, :same)
    assert [] = exact(state, origin, "review_reload")
  end

  defp help_picker(state, command, query) do
    state
    |> Help.execute(command)
    |> PickerUI.append_query(query)
    |> EmitContext.from_editor_state()
    |> PickerBuilder.build()
  end

  test "Visual filetype keys and Agent scope prefixes use their effective layer" do
    state = editor(:command_help_layers, "/project/layers", ["one.ex"])
    keys = state.interaction.keymap_server
    register(state, :review_global_key, "Review globally", :user)
    register(state, :review_override_key, "Review by filetype", :user)
    assert :ok = Active.bind(keys, :visual, "g z", :review_global_key, "Review globally")

    assert :ok =
             Active.bind(keys, :visual, "g z", :review_override_key, "Review by filetype",
               filetype: :elixir
             )

    visual = %{
      state
      | workspace:
          Workspace.transition_mode(
            state.workspace,
            :visual,
            Minga.Mode.VisualState.new(:char, {0, 0}, nil)
          )
    }

    assert [%{keys: []}] = exact(visual, CommandFacts.capture(visual), "review_global_key")
    assert [%{keys: ["g z"]}] = exact(visual, CommandFacts.capture(visual), "review_override_key")

    assert :ok =
             Active.bind(keys, {:agent, :normal}, "g z", :review_override_key, "Review by scope")

    assert :ok =
             Active.bind(
               keys,
               {:agent, :normal},
               "g C-s",
               :review_override_key,
               "Review by scope"
             )

    scoped = %{state | workspace: Workspace.set_keymap_scope(state.workspace, :agent)}

    assert [%{keys: ["g C-s", "g z"]}] =
             exact(scoped, CommandFacts.capture(scoped), "review_override_key")

    refute_received :command_help_invoked
  end

  test "Talk navigation, interrupt and global bindings intercept keys before Vim" do
    state = editor(:command_help_input_route, "/project/routing", ["sample.ex"])
    state = %{state | interaction: %{state.interaction | command_registry: Registry}}
    keymap = state.interaction.keymap_server
    assert :ok = Active.bind(keymap, :normal, "SPC h C-g", :delete_chars_at, "Delete a character")
    assert :ok = Active.bind(keymap, :normal, "SPC h C-s", :delete_chars_at, "Delete a character")
    assert :ok = Active.bind(keymap, :normal, "SPC h C-q", :delete_chars_at, "Delete a character")
    assert :ok = Active.bind(keymap, :normal, "SPC h z", :delete_chars_at, "Delete a character")

    assert [%{keys: ["SPC h z", "s", "x"]}] =
             exact(state, CommandFacts.capture(state), "delete_chars_at")

    assert [%{keys: save_keys}] = exact(state, CommandFacts.capture(state), "save")
    assert "C-s" in save_keys

    id = "talk-navigation"

    talk =
      state
      |> Conversations.open(Conversation.new(id, UIState.new()))
      |> Conversations.open_in_split(id)
      |> AgentCommands.scope_unfocus_input()

    assert Conversations.focused_id(talk) == id
    assert talk.workspace.editing.mode == :normal
    assert [%{keys: ["SPC h z"]}] = exact(talk, CommandFacts.capture(talk), "delete_chars_at")
  end

  test "CUA Help includes the Left key that the document dispatcher uses" do
    state = editor(:command_help_cua, "/project/routing", ["sample.ex"])

    state = %{
      state
      | interaction: %{state.interaction | editing_model: :cua, command_registry: Registry}
    }

    buffer = state.workspace.buffers.active
    :ok = Buffer.insert_text(buffer, "sample")
    :ok = Buffer.move_to(buffer, {0, 3})

    assert [%{keys: ["←"]}] = exact(state, CommandFacts.capture(state), "move_left")
    assert {:handled, _} = MingaEditor.Input.CUA.Dispatch.handle_key(state, 57_350, 0)
    assert Buffer.cursor(buffer) == {0, 2}
  end

  defp reload_source(description, binding?, opts) do
    lines = [
      "use Minga.Config",
      "command(:review_reload, #{inspect(description)}, [agent_help: true], fn -> :ok end)"
    ]

    binding = if binding?, do: [~S|bind(:normal, "SPC h z", :review_reload, "Review")|], else: []

    formatting =
      case opts[:formatting] do
        nil -> []
        key -> ["bind(:normal, #{inspect(key)}, :format_buffer, \"Format buffer\")"]
      end

    pause =
      if opts[:pause?] do
        [
          "send(Process.get(:command_help_reload_test_owner), {:paused_command_reload, self()})",
          ~s(receive do :fail_reload -> raise "disposable reload error" end)
        ]
      else
        []
      end

    Enum.join(lines ++ binding ++ formatting ++ pause, "\n")
  end

  test "native Help receives the current command facts on its first turn and after a rebind",
       context do
    command = "command:review_live"

    session =
      start_live_session(context,
        each_prompt?: true,
        tool_calls: [{"minga_help", %{"query" => command}, "review-help"}]
      )

    {editor, id, keymap} = attached_editor(context, session, :command_help_native)

    assert :ok = Active.bind(keymap, :normal, "SPC h z", :review_live, "Review the selected file")

    focused =
      :sys.replace_state(editor, fn state ->
        state |> Conversations.open_in_split(id) |> MingaEditor.Commands.Agent.scope_focus_input()
      end)

    assert focused.workspace.editing.mode == :insert
    assert focused.workspace.keymap_scope == :agent
    assert :ok = Session.send_prompt(session, "Find the editor command")
    assert_receive {:transport_request, 1, _first, first_opts}
    assert_receive {:transport_request, 2, messages, next_opts}
    text = tool_text(messages, "review-help")
    assert text =~ command
    assert text =~ "Review the selected file"
    assert text =~ "User config"
    assert text =~ "Scope: \"any\""
    assert text =~ "SPC h z"
    assert text =~ "Eligible in this context"
    assert text =~ @advice
    assert first_opts[:tools] == next_opts[:tools]
    refute text =~ context.project
    refute_received :command_help_invoked

    assert :ok = Active.unbind(keymap, :normal, "SPC h z")
    assert :ok = Active.bind(keymap, :normal, "SPC h y", :review_live, "Review again")

    :sys.replace_state(editor, fn state ->
      register(state, :review_live, "Review the current file again", :user)
      state
    end)

    await_live_turn(session)
    assert :ok = Session.send_prompt(session, "Check the effective shortcut again")
    assert_receive {:transport_request, 3, _prompt, opts}
    assert_receive {:transport_request, 4, messages, _opts}
    assert opts[:tools] == first_opts[:tools]
    updated = tool_text(messages, "review-help")
    assert updated =~ "Review the current file again"
    assert updated =~ "SPC h y"
    assert updated =~ @advice
    refute updated =~ "SPC h z"

    assert :ok = Active.unbind(keymap, :normal, "SPC h y")
    await_live_turn(session)
    assert :ok = Session.send_prompt(session, "Check again with the binding removed")
    assert_receive {:transport_request, 5, _prompt, _opts}
    assert_receive {:transport_request, 6, messages, _opts}
    assert tool_text(messages, "review-help") =~ "Effective keys: unbound"

    :sys.replace_state(editor, &Conversations.close(&1, id))
    await_live_turn(session)
    assert :ok = Session.send_prompt(session, "Check the command from the detached conversation")
    assert_receive {:transport_request, 7, _prompt, _opts}
    assert_receive {:transport_request, 8, messages, _opts}
    detached = tool_text(messages, "review-help")
    assert detached =~ "No attached editor pane"
    refute detached =~ "Review the current file again"
    refute_received :command_help_invoked
  end

  test "native final retention checks the registration and keymap after the worker verified them",
       context do
    session =
      start_live_session(context,
        tool_calls: [{"minga_help", %{"query" => "command:review_live"}, "retention-help"}]
      )

    {_editor, _id, keymap} = attached_editor(context, session, :command_help_retention)
    assert :ok = Active.bind(keymap, :normal, "SPC h z", :review_live, "Review the selected file")
    owner = self()

    after_verification = fn
      state,
      {:in, {:"$gen_call", _from, {:complete_tool_effect, _, _, "retention-help", _, _, _}}},
      _extra ->
        :ok = Active.unbind(keymap, :normal, "SPC h z")
        send(owner, :changed_key_at_retention)
        state

      state, _event, _extra ->
        state
    end

    assert :ok = :sys.install(session, {:change_after_verification, after_verification, nil})
    assert :ok = Session.send_prompt(session, "Inspect the command")
    assert_receive {:transport_request, 2, messages, _opts}
    assert_received :changed_key_at_retention
    text = tool_text(messages, "retention-help")
    assert text =~ "could not be verified"
    refute text =~ "Review the selected file"
    refute text =~ "SPC h z"
  end

  test "native final retention honors Stop before the Session processes the Stop message",
       context do
    session =
      start_session(context,
        tool_calls: [{"minga_help", %{"query" => "command:review_live"}, "stopped-help"}],
        session_opts: [start_job_owner?: false]
      )

    {_editor, id, keymap} = attached_editor(context, session, :command_help_stopped)
    assert :ok = Active.bind(keymap, :normal, "SPC h z", :review_live, "Review the selected file")
    owner = self()
    timeout = Application.fetch_env!(:ex_unit, :assert_receive_timeout)

    at_settlement = fn
      state,
      {:in, {:"$gen_call", _from, {:complete_tool_effect, request, _, "stopped-help", _, _, _}}},
      _extra ->
        send(owner, {:settling_help, request})

        receive do
          :finish_help_settlement -> state
        after
          timeout -> raise "test did not release command Help settlement"
        end

      state, _event, _extra ->
        state
    end

    assert :ok = :sys.install(session, {:stop_before_help_settlement, at_settlement, nil})
    assert :ok = Session.send_prompt(session, "Inspect the command")
    assert_receive {:settling_help, request}
    stop = Session.request_stop_turn(session, {id, request})
    send(session, :finish_help_settlement)
    assert {:reply, :ok} = :gen_server.wait_response(stop, timeout)

    saved = saved_tool_result(context, session, "stopped-help")
    text = Enum.map_join(saved.content, "", & &1.text)
    assert text =~ "could not be verified"
    refute text =~ "Review the selected file"
    refute text =~ "SPC h z"
  end

  test "a subscribed background child cannot inherit the editor grant", context do
    session =
      start_live_session(context,
        session_opts: [background_subagent: true],
        tool_calls: [{"minga_help", %{"query" => "command:review_live"}, "child-help"}]
      )

    {_editor, _id, _keymap} = attached_editor(context, session, :command_help_child)
    assert %{command_help: nil} = :sys.get_state(session)
    assert :ok = Session.send_prompt(session, "Find the command")
    assert_receive {:transport_request, 2, messages, _opts}
    assert tool_text(messages, "child-help") =~ "No attached editor pane"
    refute tool_text(messages, "child-help") =~ "Review the selected file"
  end

  test "editor death revokes the grant and restoring a saved launcher issues a new one",
       context do
    session =
      start_live_session(context,
        each_prompt?: true,
        tool_calls: [{"minga_help", %{"query" => "command:review_live"}, "restart-help"}]
      )

    {old_editor, id, keymap} = attached_editor(context, session, :command_help_restart)
    assert %{command_help: {old_grant, _}} = :sys.get_state(session)
    snapshot = capture_launcher(context, old_editor, id)
    monitor = Process.monitor(old_editor)
    stop_supervised!({:command_help_editor, :command_help_restart})
    assert_receive {:DOWN, ^monitor, :process, ^old_editor, _}
    refute MingaAgent.CommandHelp.active?(old_grant)

    assert :ok = Session.send_prompt(session, "Look up the command while the editor is closed")
    assert_receive {:transport_request, 2, messages, _opts}
    assert tool_text(messages, "restart-help") =~ "No attached editor pane"
    await_live_turn(session)

    %{editor: editor} = start_editor(context, :command_help_restart, keymap)
    assert editor != old_editor
    assert :ok = Session.send_prompt(session, "Look up the command in the unassociated editor")
    assert_receive {:transport_request, 4, messages, _opts}
    assert tool_text(messages, "restart-help") =~ "No attached editor pane"
    await_live_turn(session)

    root = Session.working_folder(session) |> WorkingFolder.root()

    :sys.replace_state(editor, fn state ->
      conversation = Conversation.new(id, UIState.new(), root) |> Conversation.attach(session)

      SessionRestore.resume(state, %{
        snapshot: snapshot,
        conversations: %{{id, nil} => {conversation, {:local, nil}}},
        recovered: [],
        held_back: [],
        waiting_elsewhere: 0,
        waiting_projects: [],
        lost_review_marks: 0
      })
    end)

    assert %{command_help: {new_grant, _}} = :sys.get_state(session)
    assert new_grant.editor == editor
    assert new_grant.generation != old_grant.generation
    assert :ok = Session.send_prompt(session, "Look up the command from its restored pane")
    assert_receive {:transport_request, 6, messages, _opts}
    assert tool_text(messages, "restart-help") =~ "Review the selected file"
  end

  defp capture_launcher(context, editor, id) do
    File.write!(Path.join(context.project, "review.ex"), "Sample file")
    other_file = Path.join(context.project, "replacement.ex")
    File.write!(other_file, "Replacement file")
    other_buffer = start_supervised!({Buffer, file_path: other_file}, id: :replacement_launcher)
    owner = self()

    :sys.replace_state(editor, fn state ->
      launcher = state.workspace.windows.active
      state = Conversations.open_in_split(state, id)
      valid = Capture.snapshot(state)
      old_window = state.workspace.windows.map[launcher]
      replacement = Window.show_buffer(old_window, other_buffer)
      workspace = Workspace.replace_window(state.workspace, launcher, replacement)

      invalid =
        %{state | workspace: workspace}
        |> BufferRegistry.add_background_buffer(other_buffer)
        |> Capture.snapshot()

      send(owner, {:captured_launchers, valid, invalid})
      state
    end)

    assert_receive {:captured_launchers, valid, invalid}
    assert {:ok, reloaded} = valid |> Snapshot.to_map() |> Snapshot.from_map()

    assert %Pane{help_launcher: true} =
             Enum.find(Layout.panes(reloaded.layout), &(&1.session_id == id))

    assert %Pane{help_launcher: false, launcher_pane: launcher} =
             Enum.find(Layout.panes(invalid.layout), &(&1.session_id == id))

    assert is_integer(launcher)
    reloaded
  end

  test "a delayed command result is discarded after a registration or attachment changes",
       context do
    session = start_live_session(context, tool_call?: false)
    {editor, id, keymap} = attached_editor(context, session, :command_help_delayed)
    assert :ok = Active.bind(keymap, :normal, "SPC h z", :review_live, "Review the selected file")

    assert %{command_help: {%MingaAgent.CommandHelp{generation: generation}, _}} =
             :sys.get_state(session)

    target = {:name, "review_live"}

    assert {:ok, [%{id: "command:review_live"}], receipt} =
             editor_call(editor, session, generation, {:read, target})

    :sys.replace_state(editor, fn state ->
      registry = state.interaction.command_registry
      :ok = Registry.unregister(registry, :review_live)
      register(state, :review_live, "Review the selected file", :user)
      state
    end)

    assert {:error, :unverified} =
             editor_call(editor, session, generation, {:verify, target, receipt})

    assert {:ok, [_], receipt} = editor_call(editor, session, generation, {:read, target})
    assert :ok = Active.bind(keymap, :normal, "SPC h z", :review_live, "Review the selected file")

    assert {:error, :unverified} =
             editor_call(editor, session, generation, {:verify, target, receipt})

    assert {:ok, [_], receipt} = editor_call(editor, session, generation, {:read, target})

    :sys.replace_state(editor, &EditorCommandHelp.detach(&1, id))

    assert {:error, :no_subject} =
             editor_call(editor, session, generation, {:verify, target, receipt})
  end

  test "the originating and a fresh conversation follow the live check revision", context do
    Minga.Test.ReviewTrialCase.with_private_vm(__ENV__.file, context.line, fn ->
      label = "Review destructive migration statements"
      topic = "destructive migration statements"

      options = [
        each_prompt?: true,
        tool_calls: [{"minga_help", %{"query" => topic}, "trial-help"}]
      ]

      origin = start_live_session(context, options)
      {editor, id, _keymap} = attached_editor(context, origin, :command_help_review_check)
      root = WorkingFolder.root(Session.working_folder(origin))
      source = Path.join(root, "trial.ex")
      declaration = Path.join(root, "trial.review.json")
      write_review_check(source, "DROP")

      File.write!(
        declaration,
        JSON.encode!(%{
          kind: "buffer_check",
          command: "migration_check",
          description: label,
          files: ["trial.ex"],
          modules: ["Elixir.Minga.LiveDefinition.Units.TrialHelp"],
          entry: ["Elixir.Minga.LiveDefinition.Units.TrialHelp", "check", 1]
        })
      )

      :sys.replace_state(editor, fn state ->
        scope = %{
          editor: self(),
          workspace: root,
          session: origin,
          origin: "Saved source inspected in a Minga conversation",
          attachment: {id, state.conversations[id].command_help_grant}
        }

        assert {:ok, %{ref: ref}} = Admission.inspect_source(scope, declaration)
        assert :ok = Admission.authorize(ref)
        state
      end)

      first = await_trial(editor, root, nil)
      fresh = start_live_session(%{context | suffix: {context.suffix, :fresh}}, options)
      attach_trial_session(editor, fresh)
      assert_trial_help([origin, fresh], label, first.revision)

      updated_source = write_review_check(source, "TRUNCATE")

      update_trial(editor, fn -> Admission.saved(source, Source.digest(updated_source)) end)
      corrected = await_trial(editor, root, first.epoch)
      refute corrected.revision == first.revision
      assert_trial_help([origin, fresh], label, corrected.revision)

      update_trial(editor, fn -> Admission.restore(first.unit) end)
      restored = await_trial(editor, root, corrected.epoch)
      assert restored.revision == first.revision
      assert_trial_help([origin, fresh], label, restored.revision)

      update_trial(editor, fn -> Admission.revoke(first.unit) end)

      for session <- [origin, fresh],
          do: refute(ask_trial_help(session) =~ "Open Execute command")
    end)
  end

  defp write_review_check(path, needle) do
    source = """
    defmodule Minga.LiveDefinition.Units.TrialHelp do
      def check(_text), do: {:ok, "#{needle}", []}
    end
    """

    File.write!(path, source)
    source
  end

  defp attach_trial_session(editor, session) do
    id = Session.session_id(session)
    folder = Session.working_folder(session)

    :sys.replace_state(editor, fn state ->
      conversation = Conversation.new(id, UIState.new(), WorkingFolder.root(folder))
      state = Conversations.open(state, Conversation.attach(conversation, session))
      state = EditorCommandHelp.record_start_origin(state, id, CommandFacts.capture(state))
      origin = EditorCommandHelp.capture(state, id, provider_opts: [working_folder: folder])
      EditorCommandHelp.bind(state, id, origin)
    end)
  end

  defp update_trial(editor, update) do
    :sys.replace_state(editor, fn state ->
      assert :ok = update.()
      state
    end)
  end

  defp await_trial(editor, root, previous_epoch) do
    parent = self()
    ref = make_ref()

    EditorCase.wait_until(%{editor: editor}, fn _state ->
      :sys.replace_state(editor, fn state ->
        send(parent, {ref, Admission.offers(root)})
        state
      end)

      receive do
        {^ref, [%{epoch: epoch} = offer]} when epoch != previous_epoch ->
          send(parent, {:live_trial, ref, offer})
          true

        {^ref, _other} ->
          false
      end
    end)

    assert_receive {:live_trial, ^ref, offer}
    offer
  end

  defp assert_trial_help(sessions, label, revision) do
    for session <- sessions do
      facts = ask_trial_help(session)
      assert facts =~ label
      assert facts =~ "this editor and workspace"
      assert facts =~ "Saved source inspected in a Minga conversation"
      assert facts =~ "Open Execute command and select"
      assert facts =~ String.slice(Base.encode16(revision, case: :lower), 0, 12)
    end
  end

  defp ask_trial_help(session) do
    assert :ok =
             Session.send_prompt(session, "Find the check for destructive migration statements")

    assert_receive {:transport_request, _, _prompt, _opts}
    assert_receive {:transport_request, _, messages, _opts}
    await_live_turn(session)
    tool_text(messages, "trial-help")
  end

  defp editor_call(editor, session, generation, request) do
    GenServer.call(editor, {:read_attached_command_help, session, generation, self(), request})
  end

  defp tool_text(messages, id) do
    message =
      messages |> Enum.reverse() |> Enum.find(&(&1.role == :tool and &1.tool_call_id == id))

    Enum.map_join(message.content, "", & &1.text)
  end

  defp attached_editor(context, session, name) do
    start_supervised!({Registry, name: name}, id: name)
    keymap = start_supervised!({Active, name: nil}, id: {name, :keys})
    id = Session.session_id(session)
    folder = Session.working_folder(session)
    root = WorkingFolder.root(folder)

    %{editor: editor} = start_editor(context, name, keymap)

    owner = self()

    state =
      :sys.replace_state(editor, fn state ->
        command = %Command{
          name: :review_live,
          description: "Review the selected file",
          agent_help: true,
          requires_buffer: true,
          execute: fn next ->
            send(owner, :command_help_invoked)
            next
          end
        }

        :ok = Registry.register_command(name, :config, command, :user)
        conversation = Conversation.new(id, UIState.new(), root) |> Conversation.attach(session)
        state = Conversations.open(state, conversation)
        state = EditorCommandHelp.record_start_origin(state, id, CommandFacts.capture(state))
        origin = EditorCommandHelp.capture(state, id, provider_opts: [working_folder: folder])
        EditorCommandHelp.bind(state, id, origin)
      end)

    assert state.conversations[id].command_help_grant
    {editor, id, keymap}
  end

  defp start_editor(context, name, keymap) do
    EditorCase.start_editor("Sample file",
      name: :"#{name}_editor",
      child_id: {:command_help_editor, name},
      backend: :tui,
      rendering: :disabled,
      project_root: context.project,
      file_path: Path.join(context.project, "review.ex"),
      command_registry: name,
      keymap_server: keymap
    )
  end

  defp exact(state, origin, name) do
    assert {:ok, %{commands: commands}} = CommandFacts.read(state, origin, :agent, {:name, name})
    commands
  end

  defp register(state, name, description, visibility, approved? \\ true, opts \\ []) do
    owner = self()

    command = %Command{
      name: name,
      description: description,
      agent_help: approved?,
      requires_buffer: Keyword.get(opts, :requires_buffer, false),
      scope: Keyword.get(opts, :scope),
      execute: fn state ->
        send(owner, :command_help_invoked)
        state
      end
    }

    assert :ok =
             Registry.register_command(
               state.interaction.command_registry,
               :config,
               command,
               visibility
             )
  end

  defp editor(name, root, files) do
    start_supervised!({Registry, name: name}, id: name)
    keymap = start_supervised!({Active, name: nil}, id: {name, :keys})

    pids =
      for file <- files do
        start_supervised!({Buffer, content: "", file_path: file}, id: {name, file})
      end

    windows =
      pids
      |> Enum.with_index(1)
      |> Map.new(fn {pid, id} -> {id, Window.new(id, pid, 40, 110)} end)

    %State{
      frontend: %State.Frontend{port_manager: nil},
      workspace: %Workspace{
        buffers: %Buffers{list: pids, active: hd(pids)},
        windows: Windows.new({:leaf, 1}, 1, length(pids) + 1, windows),
        file_tree: %FileTree{project_root: root}
      },
      interaction: %State.Interaction{command_registry: name, keymap_server: keymap}
    }
  end
end
