defmodule MingaEditor.Frontend.ManagerTest do
  # Connected-mode tests use real OS ports, so this mixed module remains serialized.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Minga.Config.{Advice, Options}
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias Minga.RenderModel.UI.StructuredList
  alias Minga.RenderModel.UI.StructuredList.{Control, Row}
  alias Minga.Test.Call
  alias Minga.Test.EditorCase
  alias Minga.Test.ProcessTreeSignal
  alias MingaEditor.Frontend.Emit
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Frontend.Manager
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.Frontend.TerminalOverrides
  alias MingaEditor.GenerationSupervisor

  alias Minga.Extension.{CodeLease, InvocationContext, Panel, Publication}
  alias Minga.Frontend.Adapter.GUI.{Caches, PopoverCardEncoder, StructuredListEncoder}
  alias Minga.Keymap.{Active, ExtensionShortcuts}
  alias Minga.RenderModel.Cursor
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Text
  alias Minga.RenderModel.UI.ExtensionPanel.Panel, as: PanelModel
  alias MingaEditor.Agent.SemanticUI.Registry, as: SemanticUI
  alias MingaEditor.Extension.{NativeFocus, PanelOffers, Sidebar}
  alias MingaEditor.Extension.Sidebar.{Offers, View}
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.ExtensionShortcuts, as: ShortcutInput
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding

  alias MingaEditor.RenderModel.UI.{
    PopoverCardBuilder,
    SessionsSidebarBuilder,
    StructuredListBuilder
  }

  alias MingaEditor.RenderPipeline.{ComposedFrame, FrameIntent, TestHelpers}
  alias MingaEditor.Renderer.Caches, as: RenderCaches
  alias MingaEditor.Shell.Traditional.{HostsDrawerWorkflow, NoticeWorkflow}
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow, as: Sessions
  alias MingaEditor.State.Feedback

  @moduletag timeout: 60_000

  defp unique_name, do: :"port_mgr_#{:erlang.unique_integer([:positive])}"

  describe "startup" do
    test "starts disconnected when renderer binary is missing" do
      name = unique_name()
      start_manager(name)

      refute Manager.ready?(name)
      assert Manager.terminal_size(name) == nil
    end

    @tag :heavy
    @tag capture_log: true
    test "spawn mode opens renderer executable with tty env" do
      name = unique_name()

      renderer_path =
        Path.join(System.tmp_dir!(), "minga-renderer-#{System.unique_integer([:positive])}")

      File.write!(renderer_path, "")
      parent = self()

      on_exit(fn ->
        File.rm(renderer_path)
      end)

      capturing_opener = fn spec, opts ->
        send(parent, {:port_open_args, spec, opts})
        Port.open({:spawn, "cat 2>/dev/null"}, [:binary, {:packet, 4}])
      end

      start_supervised!(
        {Manager,
         name: name,
         renderer_path: renderer_path,
         port_opener: capturing_opener,
         tty_path: "/dev/tty",
         renderer_env: fn -> [] end,
         renderer_exit_timeout_ms: 0},
        id: name
      )

      assert_receive {:port_open_args, {:spawn_executable, ^renderer_path}, opts}
      assert :binary in opts
      assert :use_stdio in opts
      assert {:packet, 4} in opts
      assert {:env, [{~c"MINGA_TTY", ~c"/dev/tty"}]} in opts
    end

    test "the renderer is started with the terminal features the user forces" do
      name = unique_name()

      renderer_path =
        Path.join(System.tmp_dir!(), "minga-renderer-#{System.unique_integer([:positive])}")

      File.write!(renderer_path, "")
      parent = self()
      on_exit(fn -> File.rm(renderer_path) end)

      capturing_opener = fn _spec, opts ->
        send(parent, {:port_env, Keyword.fetch!(opts, :env)})
        Port.open({:spawn, "cat 2>/dev/null"}, [:binary, {:packet, 4}])
      end

      start_supervised!(
        {Manager,
         name: name,
         renderer_path: renderer_path,
         port_opener: capturing_opener,
         tty_path: "/dev/tty",
         renderer_env: fn ->
           TerminalOverrides.env(%{underline_color: :off, styled_underlines: :on})
         end,
         renderer_exit_timeout_ms: 0},
        id: name
      )

      assert_receive {:port_env, env}

      assert env == [
               {~c"MINGA_TTY", ~c"/dev/tty"},
               {~c"MINGA_TERMINAL_FEATURES", ~c"styled_underlines=on,underline_color=off"}
             ]
    end
  end

  test "native log packets reach Messages with GUI attribution and original severity" do
    previous_port_level = Options.get(:log_level_port)
    previous_logger_level = Logger.level()
    Options.set(:log_level_port, :debug)
    Logger.configure(level: :warning)
    Events.subscribe(:log_message)

    on_exit(fn ->
      Options.set(:log_level_port, previous_port_level)
      Logger.configure(level: previous_logger_level)
    end)

    {pid, port} = start_connected(unique_name())

    <<header::binary-size(7), 0, rest::binary>> =
      ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), 1)

    send_port_data(pid, port, <<header::binary, 1, rest::binary>>)
    tag = "gui-log-#{System.unique_integer([:positive])}"

    for {level, wire_level} <- Enum.with_index([:error, :warning, :info, :debug]) do
      text = "#{tag}-#{level}"
      expected = "[GUI/#{level}] #{text}"
      send_port_data(pid, port, <<0x60, wire_level, byte_size(text)::16, text::binary>>)

      assert_receive {:minga_event, :log_message,
                      %LogMessageEvent{text: ^expected, level: ^level}}

      assert MingaEditor.UI.Panel.MessageStore.parse_prefix(expected) == {level, :gui, text}
    end

    Options.set(:log_level_port, :warning)
    ignored = "#{tag}-filtered"
    send_port_data(pid, port, <<0x60, 3, byte_size(ignored)::16, ignored::binary>>)
    assert Manager.ready?(pid)
    filtered_entry = "[GUI/debug] #{ignored}"
    refute_received {:minga_event, :log_message, %LogMessageEvent{text: ^filtered_entry}}
  end

  describe "send_commands/2" do
    test "returns unwritable when no port is open" do
      name = unique_name()
      start_manager(name)

      assert :unwritable = Manager.send_commands(name, [])
      assert :unwritable = Manager.send_commands(name, [Protocol.encode_commit_frame(0)])
    end

    test "a frame with no port is refused without retention" do
      name = unique_name()
      start_manager(name)

      assert {:refused, :not_ready} = Manager.send_render_commands(name, frame_commands(1, 0, 1))
      assert {:refused, :not_ready} = Manager.send_commands(name, frame_commands(2, 0, 1))
      assert Manager.output_pressure(name).total_retained_bytes == 0
    end

    test "a frame after the transport disconnects is refused without a write" do
      name = unique_name()
      parent = self()

      commander = fn _port, batch, [:nosuspend] ->
        send(parent, {:port_command, batch})
        true
      end

      {pid, fake_port} = start_connected(name, port_commander: commander)
      mark_ready(name, pid, fake_port)
      send(pid, {fake_port, :eof})
      refute Manager.ready?(name)

      assert {:refused, :not_ready} = Manager.send_render_commands(name, frame_commands(1, 0, 1))
      refute_received {:port_command, _batch}
      assert Manager.output_pressure(name).total_retained_bytes == 0
    end

    test "a frame before ready is refused without a write or retention" do
      name = unique_name()
      parent = self()

      commander = fn _port, batch, [:nosuspend] ->
        send(parent, {:port_command, batch})
        true
      end

      {_pid, _fake_port} = start_connected(name, port_commander: commander)
      refute Manager.ready?(name)

      assert {:refused, :not_ready} =
               Manager.send_render_commands(name, frame_commands(1, 0, 1))

      refute_received {:port_command, _batch}
      pressure = Manager.output_pressure(name)
      assert pressure.current_frame_seq == nil
      assert pressure.total_retained_bytes == 0
    end

    test "a frame under output pressure after ready stays unwritable and is retained" do
      name = unique_name()

      {pid, fake_port} =
        start_connected(name,
          port_commander: fn _port, _batch, [:nosuspend] -> false end,
          output_retry_ms: 60_000,
          output_failure_ms: 60_000
        )

      mark_ready(name, pid, fake_port)

      assert :unwritable = Manager.send_render_commands(name, frame_commands(1, 0, 1))
      assert Manager.output_pressure(name).current_frame_seq == 1
    end
  end

  describe "send_lifecycle_command/2" do
    test "temporary backpressure rejects without retaining and permits correlated retry" do
      name = unique_name()
      parent = self()
      writable = start_supervised!({Agent, fn -> false end}, id: make_ref())

      commander = fn _port, batch, [:nosuspend] ->
        admitted? = Agent.get(writable, & &1)
        send(parent, {:lifecycle_attempt, admitted?, batch})
        admitted?
      end

      {_pid, _fake_port} = start_connected(name, port_commander: commander)
      response = Protocol.encode_application_quit_response(41, :needs_decision, 2, "", "")

      assert :unwritable = Manager.send_lifecycle_command(name, response)
      assert_receive {:lifecycle_attempt, false, ^response}
      assert Manager.output_pressure(name).control_batches == 0
      assert Manager.output_pressure(name).total_retained_bytes == 0

      Agent.update(writable, fn _ -> true end)
      assert :accepted = Manager.send_lifecycle_command(name, response)
      assert_receive {:lifecycle_attempt, true, ^response}
    end

    test "disconnected transport rejects without retaining lifecycle output" do
      name = unique_name()
      {pid, fake_port} = start_connected(name)
      response = Protocol.encode_application_quit_response(42, :proceeding, 0, "", "")

      send(pid, {fake_port, :eof})
      _ = Call.state(pid)

      assert :disconnected = Manager.send_lifecycle_command(name, response)
      assert Manager.output_pressure(name).control_batches == 0
      assert Manager.output_pressure(name).total_retained_bytes == 0
    end
  end

  test "alert withdrawals, including owner death, survive pressure without retaining required controls" do
    name = unique_name()
    parent = self()
    writable = start_supervised!({Agent, fn -> true end}, id: make_ref())
    second_owner = start_supervised!({Agent, fn -> nil end}, id: make_ref(), restart: :temporary)

    commander = fn _port, batch, [:nosuspend] ->
      admitted? = Agent.get(writable, & &1)
      send(parent, {:desktop_output, admitted?, batch})
      admitted?
    end

    {pid, fake_port} = start_connected(name, port_commander: commander, output_failure_ms: 0)

    desktop = fn kind, id, owner ->
      send(pid, {
        :minga_event,
        :agent_desktop_notification,
        %{kind: kind, id: id, owner: owner}
      })

      Protocol.encode_agent_desktop_notification(kind, id)
    end

    before_ready = desktop.(:needs_you, <<0::128>>, self())
    mark_ready(name, pid, fake_port)
    refute_received {:desktop_output, _, ^before_ready}

    for {id, owner} <- [{<<1::128>>, self()}, {<<2::128>>, second_owner}] do
      posted = desktop.(:needs_you, id, owner)
      assert_receive {:desktop_output, true, ^posted}
    end

    Agent.update(writable, fn _ -> false end)
    first_clear = desktop.(:withdrawn, <<1::128>>, self())
    second_clear = Protocol.encode_agent_desktop_notification(:withdrawn, <<2::128>>)
    Process.exit(second_owner, :kill)
    assert_receive {:desktop_output, false, ^second_clear}
    dropped_post = desktop.(:needs_you, <<3::128>>, self())
    assert_receive {:desktop_output, false, ^dropped_post}
    dropped_clear = desktop.(:withdrawn, <<3::128>>, self())
    assert Manager.output_pressure(name).control_batches == 0
    assert Manager.ready?(name)

    Agent.update(writable, fn _ -> true end)
    assert_receive {:desktop_output, true, ^first_clear}
    assert_receive {:desktop_output, true, ^second_clear}
    refute_received {:desktop_output, true, ^dropped_post}
    refute_received {:desktop_output, _, ^dropped_clear}
  end

  test "a new alert identity for a session that already has one withdraws the old alert and posts the new one" do
    name = unique_name()
    parent = self()

    commander = fn _port, batch, [:nosuspend] ->
      send(parent, {:desktop_output, batch})
      true
    end

    {pid, fake_port} = start_connected(name, port_commander: commander)
    mark_ready(name, pid, fake_port)

    desktop = fn kind, id ->
      send(pid, {:minga_event, :agent_desktop_notification, %{kind: kind, id: id, owner: parent}})
      Protocol.encode_agent_desktop_notification(kind, id)
    end

    first = desktop.(:desktop, <<1::128>>)
    assert_receive {:desktop_output, ^first}

    # The same identity again posts nothing more.
    duplicate = desktop.(:bell, <<1::128>>)
    # The editor restarted or reattached the session and lost the first identity.
    second = desktop.(:bell_and_desktop, <<2::128>>)
    withdrawn = Protocol.encode_agent_desktop_notification(:withdrawn, <<1::128>>)
    assert_receive {:desktop_output, ^withdrawn}
    assert_receive {:desktop_output, ^second}
    refute_received {:desktop_output, ^first}
    refute_received {:desktop_output, ^duplicate}

    # Withdrawing the new identity removes it.
    second_withdrawn = desktop.(:withdrawn, <<2::128>>)
    assert_receive {:desktop_output, ^second_withdrawn}
  end

  describe "subscription behavior" do
    test "subscribers receive decoded events" do
      name = unique_name()
      pid = start_manager(name)
      :ok = Manager.subscribe(name)

      send_port_data(pid, nil, <<0x01, ?h::32, 0::8, 1::32>>)

      assert_receive {:minga_input, {:key_press, ?h, 0, 1}}
    end

    test "drop_image_data prepares oversized PNGs off-Editor before broadcasting to subscribers" do
      name = unique_name()
      pid = start_manager(name)
      :ok = Manager.subscribe(name)

      retina = retina_png(1600, 1200)
      raw_size = byte_size(retina)
      assert raw_size > 5 * 1024 * 1024

      packet =
        <<Minga.Protocol.Opcodes.gui_action(),
          Minga.Protocol.Opcodes.gui_action_drop_image_data(), 55::32, 1, 9::16, "image/png",
          10::16, "retina.png", 7::16, "Preview", raw_size::32, retina::binary>>

      send_port_data(pid, nil, packet)

      assert_receive {:minga_input, {:gui_action, {:drop_image_data, 55, :transcript, meta}}}

      assert %{ref: ref, pending: true, display_name: "retina.png", source_label: "Preview"} =
               meta

      assert is_reference(ref)
      refute Map.has_key?(meta, :data)

      assert_receive {:minga_input, {:drop_image_prepared, ^ref, payload}}
      assert payload.display_name == "retina.png"
      assert payload.source_label == "Preview"
      assert {:ok, prepared} = payload.result
      assert prepared.resized?
      assert prepared.byte_size <= MingaAgent.ImageInput.max_bytes()
      assert byte_size(prepared.bytes) == prepared.byte_size
      refute Map.has_key?(payload, :data)

      bad = "BMnotanimage"

      bad_packet =
        <<Minga.Protocol.Opcodes.gui_action(),
          Minga.Protocol.Opcodes.gui_action_drop_image_data(), 56::32, 1, 9::16, "image/bmp",
          9::16, "notes.bmp", 0::16, byte_size(bad)::32, bad::binary>>

      send_port_data(pid, nil, bad_packet)

      assert_receive {:minga_input, {:gui_action, {:drop_image_data, 56, :transcript, bad_meta}}}

      assert %{ref: bad_ref, pending: true, display_name: "notes.bmp"} = bad_meta
      refute Map.has_key?(bad_meta, :data)

      assert_receive {:minga_input, {:drop_image_prepared, ^bad_ref, bad_payload}}
      assert bad_payload.display_name == "notes.bmp"
      assert bad_payload.result == {:error, :unsupported}
      refute Map.has_key?(bad_payload, :data)
    end

    test "native attachment refusal warnings publish as lifecycle messages bypassing port log filtering" do
      Minga.Events.subscribe(:log_message)
      on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)

      name = unique_name()
      pid = start_manager(name)
      :ok = Manager.subscribe(name)

      msg = "Not attached: huge.png is 26.0 MB, the limit is 25 MB"

      packet =
        <<Minga.Protocol.Opcodes.log_message(), 1::8, byte_size(msg)::16, msg::binary>>

      send_port_data(pid, nil, packet)

      expected_text = "[agent/warning] " <> msg

      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{
                        level: :warning,
                        subsystem: :agent,
                        text: ^expected_text,
                        lifecycle?: true
                      }}
    end

    test "reserved sidebar capacity is not delivered to input subscribers" do
      name = unique_name()
      pid = start_manager(name)
      :ok = Manager.subscribe(name)

      send_port_data(
        pid,
        nil,
        <<Minga.Protocol.Opcodes.sidebar_capacity(), 72::64, 44::64, 3::64, 2>>
      )

      send_port_data(pid, nil, <<0x01, ?h::32, 0::8, 1::32>>)

      assert_receive {:minga_input, {:key_press, ?h, 0, 1}}
      refute_received {:minga_input, {:sidebar_capacity, _, _, _, _}}
    end

    test "a key retains the acknowledged selection even if a selection-only frame settles next" do
      {pid, port} = start_connected(unique_name())
      :ok = Manager.subscribe(pid)
      mark_ready(pid, pid, port)
      assert_receive {:minga_input, {:ready, _, _, _, :new_connection}}

      first = drawer_binding(31, 1)
      selected = drawer_binding(31, 2)

      assert :accepted =
               Manager.send_render_commands(pid, frame_commands(41, 0, 6), nil, first)

      # A status originating on a retired endpoint or a different frame is not evidence.
      send_port_data(pid, make_ref(), <<0x0A, 6::32, 41::32>>)
      send_port_data(pid, port, <<0x0A, 6::32, 40::32>>)
      send_port_data(pid, port, <<0x01, 13::32, 0, 1::32>>)
      assert_receive {:minga_input, {:key_press, 13, 0, 1, nil, :unknown}}

      send_port_data(pid, port, <<0x0A, 6::32, 41::32>>)
      assert_receive {:minga_input, {:frame_applied, 6, 41}}

      assert :accepted =
               Manager.send_render_commands(pid, frame_commands(42, 41, 6), nil, selected)

      send_port_data(pid, port, <<0x01, 13::32, 0, 2::32>>)
      send_port_data(pid, port, <<0x0A, 6::32, 42::32>>)
      send_port_data(pid, port, <<0x01, 13::32, 0, 3::32>>)

      assert_receive {:minga_input, {:frame_applied, 6, 42}}
      assert_receive {:minga_input, {:key_press, 13, 0, 2, nil, ^first}}
      assert_receive {:minga_input, {:key_press, 13, 0, 3, nil, ^selected}}
      assert {:action, 31, "cancel", 1} = KeyBinding.intent(first, 13, 0)
      assert {:action, 31, "disconnect", 2} = KeyBinding.intent(selected, 13, 0)

      assert :accepted = Manager.send_render_commands(pid, frame_commands(43, 42, 6))
      send_port_data(pid, port, <<0x0A, 6::32, 43::32>>)
      send_port_data(pid, port, <<0x01, 13::32, 0, 4::32>>)
      assert_receive {:minga_input, {:key_press, 13, 0, 4, nil, ^selected}}

      assert :accepted =
               Manager.send_render_commands(pid, frame_commands(44, 43, 6), nil, :unowned)

      send_port_data(pid, port, <<0x0A, 6::32, 44::32>>)
      send_port_data(pid, port, <<0x01, 32::32, 0, 5::32>>)
      assert_receive {:minga_input, {:key_press, 32, 0, 5, nil, :unowned}}
    end

    test "a surviving Port can prove its displayed key target before Ready without returning render credit" do
      {pid, port} = start_connected(unique_name(), frame_ack_timeout_ms: 60_000)
      :ok = Manager.subscribe(pid)
      mark_ready(pid, pid, port)
      assert_receive {:minga_input, {:ready, _, _, _, :new_connection}}

      binding = drawer_binding(55, 2)

      assert :accepted =
               Manager.send_render_commands(pid, frame_commands(51, 0, 1), nil, binding)

      Manager.report_frame_timeout(pid, 1, 51)
      _ = Call.state(pid)
      assert %{pending_probe: :sent, pending_probe_epoch: epoch} = Call.state(pid)
      refute Manager.ready?(pid)

      send_port_data(pid, port, <<0x0A, 1::32, 51::32>>)
      send_port_data(pid, port, <<0x01, 13::32, 0, 1::32>>)
      assert_receive {:minga_input, {:key_press, 13, 0, 1, nil, ^binding}}
      refute_received {:minga_input, {:frame_applied, 1, 51}}

      assert %{in_flight: %{frame_seq: 51}, last_applied_frame_seq: 0} =
               Manager.output_pressure(pid)

      send_port_data(
        pid,
        port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), epoch)
      )

      assert_receive {:minga_input, {:ready, _, _, _, :in_place_reset}}
      send_port_data(pid, port, <<0x01, 13::32, 0, 2::32>>)
      assert_receive {:minga_input, {:key_press, 13, 0, 2, nil, ^binding}}
    end

    test "only an accepted frame binds the exact panel offered to the following GUI input" do
      {pid, port} = start_connected(unique_name())
      :ok = Manager.subscribe(pid)
      mark_ready(pid, pid, port)
      assert_receive {:minga_input, {:ready, _, _, _, :new_connection}}

      {:ok, host} =
        Minga.Extension.Publication.host(
          start_supervised!({Minga.Extension.Publication, name: nil})
        )

      alias MingaEditor.Agent.SemanticUI.Registry
      alias MingaEditor.Extension.PanelOffers
      alias MingaEditor.Handlers.GuiActionHandler

      entry = %{
        id: "release",
        surface: :dashboard_section,
        payload: [%Minga.RenderModel.UI.ExtensionPanel.Content.Text{text: "Ready"}],
        actions: [
          %{id: "select", label: "Select register", editor_action: {:select_register, "q"}}
        ]
      }

      assert :ok = Registry.register(host, :config, entry)

      captured =
        MingaEditor.RenderPipeline.TestHelpers.base_state(panel_publication: host)
        |> PanelOffers.capture()

      [card] =
        captured
        |> MingaEditor.Frontend.Emit.Context.from_editor_state()
        |> MingaEditor.RenderModel.UI.PopoverCardBuilder.build()
        |> Enum.filter(&(&1.surface_id == :extension_panel))

      binding = PanelOffers.frame_binding(captured)
      encoded = Minga.Frontend.Adapter.GUI.PopoverCardEncoder.encode_command(card)

      assert :accepted =
               Manager.send_render_commands(pid, frame_commands(42, 0, 7, encoded), binding)

      click = {:surface_action, 131, card.offer, "select", 0}
      opcode = Minga.Protocol.Opcodes.gui_action()
      simple = <<opcode, 0x89, 131, card.offer::64, 6, "select", 0::64>>
      payload = <<opcode, 0x8A, 131, card.offer::64, 6, "select", 0::64, 0::64, 0::16>>

      send_port_data(pid, port, <<0x0A, 7::32, 43::32>>)
      send_port_data(pid, port, simple)
      assert_receive {:minga_input, {:gui_action, ^click}}
      refute_received {:extension_panel_frame_applied, _}
      assert GuiActionHandler.dispatch(captured, click) == captured

      send_port_data(pid, port, <<0x0A, 7::32, 42::32>>)
      send_port_data(pid, port, payload)
      send_port_data(pid, port, simple)

      assert_receive ordered
                     when elem(ordered, 0) in [:extension_panel_frame_applied, :minga_input]

      assert ordered == {:extension_panel_frame_applied, binding}
      assert_receive {:minga_input, {:frame_applied, 7, 42}}
      presented = PanelOffers.frame_applied(captured, binding)

      assert_receive {:minga_input,
                      {:gui_action,
                       {:surface_action_payload, 131, _, "select", 0, 0, ""} = unoffered}}

      assert GuiActionHandler.dispatch(presented, unoffered) == presented
      assert_receive {:minga_input, {:gui_action, ^click}}

      assert MingaEditor.Editing.active_register(GuiActionHandler.dispatch(presented, click)) ==
               "q"

      assert :ok =
               Registry.register(host, {:bundle, :other}, %{
                 entry
                 | payload: [%Minga.RenderModel.UI.ExtensionPanel.Content.Text{text: "Other"}]
               })

      pending = PanelOffers.capture(presented)

      [sibling_card] =
        pending
        |> MingaEditor.Frontend.Emit.Context.from_editor_state()
        |> MingaEditor.RenderModel.UI.PopoverCardBuilder.build()
        |> Enum.filter(&(&1.surface_id == :extension_panel and &1.offer != card.offer))

      rejected_binding = PanelOffers.frame_binding(pending)
      sibling_encoded = Minga.Frontend.Adapter.GUI.PopoverCardEncoder.encode_command(sibling_card)

      assert :accepted =
               Manager.send_render_commands(
                 pid,
                 frame_commands(43, 42, 7, sibling_encoded),
                 rejected_binding
               )

      send_port_data(pid, port, <<0x0B, 7::32, 43::32, 42::32, 1, 1>>)
      assert_receive {:minga_input, {:frame_rejected, 7, 43, 42, _, _}}
      refute_received {:extension_panel_frame_applied, _}

      assert GuiActionHandler.dispatch(
               pending,
               {:surface_action, 131, sibling_card.offer, "select", 0}
             ) == pending

      assert MingaEditor.Editing.active_register(GuiActionHandler.dispatch(pending, click)) == "q"

      :ok = Registry.unregister(host, :config, "release")
      assert GuiActionHandler.dispatch(presented, click) == presented
    end

    test "request_keyframe is routed when correlated with live flight and observed publication" do
      name = unique_name()
      {pid, fake_port} = start_connected(name)
      :ok = Manager.subscribe(name)
      mark_ready(name, pid, fake_port)
      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      assert :accepted = Manager.send_render_commands(name, frame_commands(42, 0, 7))
      send_port_data(pid, fake_port, <<0x0A, 7::32, 42::32>>)
      assert_receive {:minga_input, {:frame_applied, 7, 42}}

      # Stale request when nothing is in flight or generation/base mismatches is dropped
      send_port_data(pid, fake_port, <<0x08, 42::32, 7::32>>)
      assert Manager.ready?(name)
      refute_received {:minga_input, {:request_keyframe, _, _}}

      assert :accepted = Manager.send_render_commands(name, frame_commands(43, 42, 7))
      send_port_data(pid, fake_port, <<0x08, 41::32, 7::32>>)
      send_port_data(pid, fake_port, <<0x08, 42::32, 6::32>>)
      assert Manager.ready?(name)
      refute_received {:minga_input, {:request_keyframe, _, _}}

      send_port_data(pid, fake_port, <<0x08, 42::32, 7::32>>)
      assert_receive {:minga_input, {:request_keyframe, 42, 7}}
    end

    test "request_keyframe correlates failed_generation while replacement is unwritten and clears on publication" do
      name = unique_name()
      writable = start_supervised!({Agent, fn -> true end})

      {pid, fake_port} =
        start_connected(name,
          port_commander: fn _port, _batch, [:nosuspend] -> Agent.get(writable, & &1) end,
          output_retry_ms: 60_000,
          output_failure_ms: 60_000
        )

      :ok = Manager.subscribe(name)
      mark_ready(name, pid, fake_port)
      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      assert :accepted = Manager.send_render_commands(name, frame_commands(42, 0, 7))
      send_port_data(pid, fake_port, <<0x0A, 7::32, 42::32>>)
      assert_receive {:minga_input, {:frame_applied, 7, 42}}

      # Rejection of (7, 43) at observed base 42 records failed_generation 7 and clears in_flight
      assert :accepted = Manager.send_render_commands(name, frame_commands(43, 42, 7))
      send_port_data(pid, fake_port, <<0x0B, 7::32, 43::32, 42::32, 1::8, 1::8>>)
      assert_receive {:minga_input, {:frame_rejected, 7, 43, 42, _, _}}

      # Queue replacement (8, 44) under Port backpressure so it stays unwritten in current
      Agent.update(writable, fn _ -> false end)
      assert :unwritable = Manager.send_render_commands(name, frame_commands(44, 0, 8))
      assert %{current_frame_seq: 44, in_flight: nil} = Manager.output_pressure(name)

      # Exact publication base correlates rejected generation 7 without settling queued credit; wrong base is stale
      send_port_data(pid, fake_port, <<0x08, 41::32, 7::32>>)
      assert Manager.ready?(name)
      refute_received {:minga_input, {:request_keyframe, _, _}}

      send_port_data(pid, fake_port, <<0x08, 42::32, 7::32>>)
      assert_receive {:minga_input, {:request_keyframe, 42, 7}}

      assert %{current_frame_seq: 44, in_flight: nil, last_applied_frame_seq: 42} =
               Manager.output_pressure(name)

      # Once recovery replaces it and applies, earlier failed_generation 7 is stale
      Agent.update(writable, fn _ -> true end)
      {recovery_gen, recovery_seq} = Manager.reserve_recovery_context(name)
      assert recovery_gen == 8
      assert recovery_seq == 44

      assert :accepted =
               Manager.send_render_commands(name, frame_commands(recovery_seq, 0, recovery_gen))

      send_port_data(pid, fake_port, <<0x08, 42::32, 7::32>>)
      assert_receive {:minga_input, {:request_keyframe, 42, 7}}

      send_port_data(pid, fake_port, <<0x0A, recovery_gen::32, recovery_seq::32>>)
      assert_receive {:minga_input, {:frame_applied, ^recovery_gen, ^recovery_seq}}

      next_seq = recovery_seq + 1

      assert :accepted =
               Manager.send_render_commands(
                 name,
                 frame_commands(next_seq, recovery_seq, recovery_gen)
               )

      send_port_data(pid, fake_port, <<0x08, recovery_seq::32, 7::32>>)
      assert Manager.ready?(name)
      refute_received {:minga_input, {:request_keyframe, _, _}}
    end

    test "terminal rejection keeps subsequent request_keyframe inert" do
      name = unique_name()
      {pid, fake_port} = start_connected(name)
      :ok = Manager.subscribe(name)
      mark_ready(name, pid, fake_port)
      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      assert :accepted = Manager.send_render_commands(name, frame_commands(42, 0, 7))
      send_port_data(pid, fake_port, <<0x0A, 7::32, 42::32>>)
      assert_receive {:minga_input, {:frame_applied, 7, 42}}

      assert :accepted = Manager.send_render_commands(name, frame_commands(43, 42, 7))
      send_port_data(pid, fake_port, <<0x0B, 7::32, 43::32, 42::32, 15::8, 4::8>>)

      assert_receive {:minga_input,
                      {:frame_rejected, 7, 43, 42, :resource_policy, :terminal_frontend_failure}}

      send_port_data(pid, fake_port, <<0x08, 42::32, 7::32>>)
      assert Manager.ready?(name)
      refute_received {:minga_input, {:request_keyframe, _, _}}
    end

    test "what a frontend said about itself reaches a subscriber that registers late, after its ready" do
      name = unique_name()
      pid = start_manager(name)

      # The frontend is ready, says it is in the background and reports its terminal before anyone listens.
      send_port_data(pid, nil, ready_packet(80, 24))
      send_port_data(pid, nil, <<0x13, 0>>)
      # true_color (1) detected (2)
      send_port_data(pid, nil, <<0x62, 4::16, 1, 1, 2, 1>>)
      assert Manager.ready?(name)

      :ok = Manager.subscribe(name)

      # They arrive in the frontend's order: ready first, because ready resets what the editor knew.
      assert_receive {:minga_input, first}
      assert_receive {:minga_input, second}
      assert_receive {:minga_input, third}

      assert first == {:ready, 80, 24, 0, :new_connection}
      assert second == {:frontend_foreground, :background}
      assert {:terminal_report, report} = third
      assert report.features == %{true_color: {:detected, :answered}}
    end

    test "a new ready forgets what the last connection said about itself" do
      name = unique_name()
      pid = start_manager(name)

      send_port_data(pid, nil, ready_packet(80, 24))
      send_port_data(pid, nil, <<0x13, 0>>)
      send_port_data(pid, nil, <<0x62, 4::16, 1, 1, 2, 1>>)
      send(pid, {nil, {:exit_status, 0}})
      send_port_data(pid, nil, ready_packet(100, 30))
      assert Manager.terminal_size(name) == {100, 30}

      :ok = Manager.subscribe(name)

      assert_receive {:minga_input, {:ready, 100, 30, 0, :new_connection}}
      refute_received {:minga_input, {:frontend_foreground, _status}}
      refute_received {:minga_input, {:terminal_report, _report}}
    end

    test "duplicate ready in spawn mode while already ready is ignored" do
      name = unique_name()
      pid = start_manager(name)
      :ok = Manager.subscribe(name)

      send_port_data(pid, nil, ready_packet(80, 24))
      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      send_port_data(pid, nil, ready_packet(120, 40))
      assert Manager.terminal_size(name) == {80, 24}
      refute_received {:minga_input, {:ready, _, _, _, _}}
    end

    test "a frontend that said nothing about itself replays only its ready" do
      name = unique_name()
      pid = start_manager(name)
      send_port_data(pid, nil, ready_packet(80, 24))
      assert Manager.ready?(name)

      :ok = Manager.subscribe(name)

      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}
      refute_received {:minga_input, {:frontend_foreground, _status}}
      refute_received {:minga_input, {:terminal_report, _report}}
    end

    test "duplicate subscriptions receive one copy of each event" do
      name = unique_name()
      pid = start_manager(name)
      :ok = Manager.subscribe(name)
      :ok = Manager.subscribe(name)

      send_port_data(pid, nil, ready_packet(80, 24))

      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}
      assert Manager.ready?(name)
      refute_received {:minga_input, {:ready, 80, 24, 0, _origin}}
    end
  end

  describe "event handling" do
    test "versioned ready with the matching protocol_version becomes ready" do
      name = unique_name()
      pid = start_manager(name)
      :ok = Manager.subscribe(name)

      ready = ready_packet(120, 40)
      send_port_data(pid, nil, ready)

      assert Manager.ready?(name)
      assert Manager.terminal_size(name) == {120, 40}
      assert_receive {:minga_input, {:ready, 120, 40, 0, :new_connection}}
    end

    test "previous protocol version frontend is rejected with protocol_error and never becomes ready" do
      name = unique_name()
      parent = self()

      commander = fn _port, batch, [:nosuspend] ->
        send(parent, {:port_command, batch})
        true
      end

      {pid, fake_port} = start_connected(name, port_commander: commander)
      :ok = Manager.subscribe(name)

      current = Minga.Protocol.Opcodes.protocol_version()
      previous = current - 1
      send_port_data(pid, fake_port, ready_packet(120, 40, previous))

      assert_receive {:port_command, <<0x18, msg_len::16, message::binary-size(msg_len)>>}
      assert message =~ "this frontend speaks protocol v#{previous}"
      assert message =~ "v#{current}"
      refute Manager.ready?(name)
      assert Manager.terminal_size(name) == nil
      refute_received {:minga_input, {:ready, 120, 40, 0, _origin}}
    end

    test "an admitted mismatch control revokes frames and invalidates their retry" do
      name = unique_name()
      parent = self()
      outcomes = start_supervised!({Agent, fn -> [false, true] end}, id: make_ref())

      commander = fn _port, batch, [:nosuspend] ->
        admitted? =
          Agent.get_and_update(outcomes, fn
            [outcome | rest] -> {outcome, rest}
            [] -> {true, []}
          end)

        send(parent, {:port_command, admitted?, batch})
        admitted?
      end

      {pid, fake_port} =
        start_connected(name,
          port_commander: commander,
          output_retry_ms: 60_000,
          output_failure_ms: 60_000
        )

      :ok = Manager.subscribe(name)
      mark_ready(name, pid, fake_port)
      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      old_frame_commands = frame_commands(1, 0, 1)
      old_frame_batch = IO.iodata_to_binary(old_frame_commands)
      assert :unwritable = Manager.send_render_commands(name, old_frame_commands)
      assert_receive {:port_command, false, ^old_frame_batch}
      old_retry_token = Call.state(pid).output_pressure.retry_token

      bad = Minga.Protocol.Opcodes.protocol_version() + 99
      ready = ready_packet(120, 40, bad)
      send_port_data(pid, fake_port, ready)

      refute Manager.ready?(name)
      assert_receive {:port_command, true, <<0x18, _::binary>> = protocol_error}
      assert protocol_error =~ "this frontend speaks protocol v#{bad}"
      refute_received {:minga_input, {:ready, 120, 40, 0, _origin}}

      pressure = Call.state(pid).output_pressure
      assert pressure.current == nil
      assert pressure.replacement == nil
      assert pressure.retry_token == nil
      assert pressure.frame_unwritable == nil

      later_frame_commands = frame_commands(2, 1, 1)
      later_frame_batch = IO.iodata_to_binary(later_frame_commands)

      assert {:refused, :not_ready} =
               Manager.send_render_commands(name, later_frame_commands)

      send(pid, {:retry_frontend_output, old_retry_token})
      _state = Call.state(pid)

      refute_received {:port_command, _admitted, ^old_frame_batch}
      refute_received {:port_command, _admitted, ^later_frame_batch}
      refute_received {:port_command, _admitted, _other_batch}
      refute_received {:minga_input, {:request_keyframe, _, _}}
    end

    test "a mismatch revokes an already retained frame before retrying its control" do
      name = unique_name()
      parent = self()
      writable = start_supervised!({Agent, fn -> false end}, id: make_ref())

      commander = fn _port, batch, [:nosuspend] ->
        admitted? = Agent.get(writable, & &1)
        send(parent, {:mismatch_output_attempt, admitted?, batch})
        admitted?
      end

      {pid, fake_port} =
        start_connected(name,
          port_commander: commander,
          output_retry_ms: 60_000,
          output_failure_ms: 60_000
        )

      :ok = Manager.subscribe(name)
      mark_ready(name, pid, fake_port)
      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      old_frame_commands = frame_commands(1, 0, 1)
      old_frame_batch = IO.iodata_to_binary(old_frame_commands)
      assert :unwritable = Manager.send_render_commands(name, old_frame_commands)
      assert_receive {:mismatch_output_attempt, false, ^old_frame_batch}

      old_pressure = Call.state(pid).output_pressure
      old_retry_token = old_pressure.retry_token
      assert {1, 1, _since} = old_pressure.frame_unwritable

      bad = Minga.Protocol.Opcodes.protocol_version() + 99
      send_port_data(pid, fake_port, ready_packet(120, 40, bad))
      refute Manager.ready?(name)

      assert_receive {:mismatch_output_attempt, false, <<0x18, _::binary>> = protocol_error}
      mismatch_pressure = Call.state(pid).output_pressure
      assert mismatch_pressure.current == nil
      assert mismatch_pressure.replacement == nil
      assert mismatch_pressure.retry_token == old_retry_token
      assert mismatch_pressure.frame_unwritable == nil

      later_frame_commands = frame_commands(2, 1, 1)
      later_frame_batch = IO.iodata_to_binary(later_frame_commands)

      assert {:refused, :not_ready} =
               Manager.send_render_commands(name, later_frame_commands)

      refute_received {:mismatch_output_attempt, _admitted, ^later_frame_batch}
      refute_received {:mismatch_output_attempt, _admitted, _other_batch}

      Agent.update(writable, fn _ -> true end)
      send(pid, {:retry_frontend_output, old_retry_token})
      _state = Call.state(pid)

      assert_received {:mismatch_output_attempt, true, ^protocol_error}
      refute_received {:mismatch_output_attempt, _admitted, ^old_frame_batch}
      refute_received {:mismatch_output_attempt, _admitted, ^later_frame_batch}
      refute_received {:minga_input, {:request_keyframe, _, _}}
      assert Manager.output_pressure(name).total_retained_bytes == 0
      refute Manager.ready?(name)
    end

    test "short unversioned ready is rejected without marking the frontend ready" do
      name = unique_name()
      pid = start_manager(name)
      :ok = Manager.subscribe(name)

      send_port_data(pid, nil, <<0x03, 120::16, 40::16>>)

      refute Manager.ready?(name)
      assert Manager.terminal_size(name) == nil
      refute_received {:minga_input, {:ready, 120, 40, 0, _origin}}
    end

    test "resize event updates terminal size" do
      name = unique_name()
      pid = start_manager(name)
      :ok = Manager.subscribe(name)

      send_port_data(pid, nil, <<0x02, 100::16, 50::16>>)

      assert Manager.terminal_size(name) == {100, 50}
      assert_receive {:minga_input, {:resize, 100, 50, 0}}
    end

    test "a frontend's text inset reaches the editor with its ready and every resize, and a late subscriber" do
      name = unique_name()
      pid = start_manager(name)
      :ok = Manager.subscribe(name)

      send_port_data(pid, nil, ready_packet(80, 24) <> <<3>>)
      assert_receive {:minga_input, {:ready, 80, 24, 3, :new_connection}}

      send_port_data(pid, nil, <<0x02, 100::16, 50::16, 2>>)
      assert_receive {:minga_input, {:resize, 100, 50, 2}}
      assert Manager.terminal_size(name) == {100, 50}

      :ok = Manager.subscribe(name)
      assert_receive {:minga_input, {:ready, 100, 50, 2, :new_connection}}
    end

    test "malformed event data is ignored without crashing" do
      name = unique_name()
      pid = start_manager(name)

      send_port_data(pid, nil, <<0xFF, 0x01>>)

      refute Manager.ready?(name)
    end

    test "port exit clears ready state" do
      name = unique_name()
      pid = start_manager(name)

      send_port_data(pid, nil, ready_packet(80, 24))
      assert Manager.ready?(name)

      send(pid, {nil, {:exit_status, 1}})

      refute Manager.ready?(name)
    end
  end

  describe "ready event replay on late subscribe" do
    test "late subscriber receives replayed ready event" do
      name = unique_name()
      pid = start_manager(name)

      send_port_data(pid, nil, ready_packet(80, 24))
      assert Manager.ready?(name)

      :ok = Manager.subscribe(name)

      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}
    end

    test "replayed ready uses current terminal size" do
      name = unique_name()
      pid = start_manager(name)

      send_port_data(pid, nil, ready_packet(80, 24))
      send_port_data(pid, nil, <<0x02, 120::16, 40::16>>)
      assert Manager.terminal_size(name) == {120, 40}

      :ok = Manager.subscribe(name)

      assert_receive {:minga_input, {:ready, 120, 40, 0, :new_connection}}
      refute_received {:minga_input, {:ready, 80, 24, 0, _origin}}
    end

    test "no spurious ready when port is not yet ready" do
      name = unique_name()
      start_manager(name)

      :ok = Manager.subscribe(name)

      refute_received {:minga_input, {:ready, _, _, _, _}}
    end

    @tag :heavy
    test "late subscriber in connected mode receives replayed ready" do
      name = unique_name()
      {pid, fake_port} = start_connected(name)

      send_port_data(
        pid,
        fake_port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), 1)
      )

      assert Manager.ready?(name)

      :ok = Manager.subscribe(name)

      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}
    end

    @tag :heavy
    test "no replay after port EOF clears ready state" do
      name = unique_name()
      {pid, fake_port} = start_connected(name)

      send_port_data(
        pid,
        fake_port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), 1)
      )

      assert Manager.ready?(name)
      send(pid, {fake_port, :eof})
      refute Manager.ready?(name)

      :ok = Manager.subscribe(name)

      refute_received {:minga_input, {:ready, _, _, _, _}}
    end
  end

  describe "output pressure" do
    test "a control-only stall past the former deadline drains exactly the controls still retained" do
      {pid, port, writable} = start_stalled_reader()
      :ok = Manager.subscribe(pid)
      assert_received {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      old_clipboard = ProtocolGUI.encode_clipboard_write("old", :general)
      clipboard = ProtocolGUI.encode_clipboard_write("latest", :general)
      find = ProtocolGUI.encode_clipboard_write("find", :find)

      assert :unwritable = Manager.send_commands(pid, [old_clipboard])
      assert_received {:output_attempt, ^port, false, ^old_clipboard}
      assert :unwritable = Manager.send_commands(pid, [find])
      assert :unwritable = Manager.send_commands(pid, [clipboard])

      requests =
        for id <- 1..19 do
          action = Protocol.encode_file_location_action(:reveal, "/project/#{id}.ex")
          result = Protocol.encode_drop_result(id, :opened, "Opened file #{id}")
          assert :unwritable = Manager.send_commands(pid, [action])
          assert :unwritable = Manager.send_commands(pid, [result])
          {action, result}
        end

      {actions, drop_results} = requests |> Enum.take(-16) |> Enum.unzip()
      retained = [clipboard, find] ++ actions ++ drop_results
      retained_bytes = IO.iodata_length(retained)

      age_output_stall(pid, 10_001)
      send(pid, {:retry_frontend_output, output_retry_token(pid)})

      assert %{
               control_batches: 34,
               control_bytes: ^retained_bytes,
               total_retained_bytes: ^retained_bytes
             } = Manager.output_pressure(pid)

      assert_received {:output_attempt, ^port, false, ^clipboard}
      refute_received {:output_attempt, ^port, _, _}
      refute_received {:minga_input, {:request_keyframe, _, _}}
      assert Manager.ready?(pid)

      Agent.update(writable, fn _ -> true end)
      send(pid, {:retry_frontend_output, output_retry_token(pid)})
      assert Manager.output_pressure(pid).total_retained_bytes == 0

      for expected <- retained do
        assert_received {:output_attempt, ^port, true, actual}
        assert actual == expected
      end

      refute_received {:output_attempt, ^port, _, _}
      assert Manager.ready?(pid)

      fresh = Protocol.encode_set_title("same connection")
      assert :accepted = Manager.send_commands(pid, [fresh])
      assert_received {:output_attempt, ^port, true, ^fresh}
    end

    test "a mixed stall past the former deadline writes controls before recovering the latest frame" do
      {pid, port, writable} = start_stalled_reader()
      :ok = Manager.subscribe(pid)
      assert_received {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      title = Protocol.encode_set_title("busy frontend")
      current = frame_commands(11, 0, 1)
      current_batch = IO.iodata_to_binary(current)
      assert :unwritable = Manager.send_render_commands(pid, current)
      assert_received {:output_attempt, ^port, false, ^current_batch}
      assert :unwritable = Manager.send_commands(pid, [title])

      for seq <- 12..40 do
        assert :unwritable =
                 Manager.send_render_commands(pid, frame_commands(seq, 11, 1, <<seq>>))
      end

      latest_payload = <<40>>
      latest = frame_commands(40, 11, 1, latest_payload)
      frame_bytes = IO.iodata_length(current) + IO.iodata_length(latest)
      total_bytes = frame_bytes + byte_size(title)

      age_output_stall(pid, 10_001)
      send(pid, {:retry_frontend_output, output_retry_token(pid)})

      assert %{
               current_frame_seq: 11,
               replacement_frame_seq: 40,
               retained_bytes: ^frame_bytes,
               control_batches: 1,
               total_retained_bytes: ^total_bytes
             } = Manager.output_pressure(pid)

      assert_received {:output_attempt, ^port, false, ^title}
      refute_received {:output_attempt, ^port, _, _}
      refute_received {:minga_input, {:request_keyframe, _, _}}
      assert Manager.ready?(pid)

      Agent.update(writable, fn _ -> fn batch -> batch == title end end)
      send(pid, {:retry_frontend_output, output_retry_token(pid)})
      assert Manager.output_pressure(pid).total_retained_bytes == 0

      assert_received event when elem(event, 0) in [:output_attempt, :minga_input]
      assert event == {:output_attempt, port, true, title}
      assert_received {:output_attempt, ^port, false, ^current_batch}
      assert_received {:minga_input, {:frame_write_expired, 1, 11}}
      refute_received {:output_attempt, ^port, _, _}
      assert Manager.ready?(pid)

      Agent.update(writable, fn _ -> true end)
      latest_keyframe = frame_commands(41, 0, 2, latest_payload)
      keyframe_batch = IO.iodata_to_binary(latest_keyframe)
      assert :accepted = Manager.send_render_commands(pid, latest_keyframe)
      assert_received {:output_attempt, ^port, true, ^keyframe_batch}
      send_port_data(pid, port, <<0x0A, 2::32, 41::32>>)
      assert_receive {:minga_input, {:frame_applied, 2, 41}}
    end

    test "a frame-only stall past the frame budget requests correlated recovery without disconnecting" do
      {pid, port, writable} = start_stalled_reader()
      :ok = Manager.subscribe(pid)
      assert_received {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      Agent.update(writable, fn _ -> true end)
      applied = frame_commands(10, 0, 7)
      applied_batch = IO.iodata_to_binary(applied)
      assert :accepted = Manager.send_render_commands(pid, applied)
      assert_received {:output_attempt, ^port, true, ^applied_batch}
      send_port_data(pid, port, <<0x0A, 7::32, 10::32>>)
      assert_receive {:minga_input, {:frame_applied, 7, 10}}

      Agent.update(writable, fn _ -> false end)
      blocked = frame_commands(11, 10, 7)
      blocked_batch = IO.iodata_to_binary(blocked)
      assert :unwritable = Manager.send_render_commands(pid, blocked)
      assert_received {:output_attempt, ^port, false, ^blocked_batch}
      assert :unwritable = Manager.send_render_commands(pid, frame_commands(12, 11, 7))
      assert Manager.output_pressure(pid).replacement_frame_seq == 12

      age_output_stall(pid, 51)
      retry_token = output_retry_token(pid)
      send(pid, {:retry_frontend_output, retry_token})
      assert %{minimum_ack_generation: 8, total_retained_bytes: 0} = Manager.output_pressure(pid)
      assert_received {:output_attempt, ^port, false, ^blocked_batch}
      assert_received {:minga_input, {:frame_write_expired, 7, 11}}
      refute_received {:output_attempt, ^port, _, _}

      Agent.update(writable, fn _ -> true end)
      send(pid, {:retry_frontend_output, retry_token})
      assert Manager.ready?(pid)
      refute_received {:minga_input, {:request_keyframe, _, _}}
      refute_received {:output_attempt, ^port, _, _}

      keyframe = frame_commands(13, 0, 8)
      keyframe_batch = IO.iodata_to_binary(keyframe)
      assert :accepted = Manager.send_render_commands(pid, keyframe)
      assert_received {:output_attempt, ^port, true, ^keyframe_batch}
    end

    test "replacing an expired or aged frame via reserve_recovery_context never pre-expires its replacement" do
      {pid, port, writable} = start_stalled_reader()
      :ok = Manager.subscribe(pid)
      assert_received {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      Agent.update(writable, fn _ -> true end)
      applied = frame_commands(10, 0, 7)
      applied_batch = IO.iodata_to_binary(applied)
      assert :accepted = Manager.send_render_commands(pid, applied)
      assert_received {:output_attempt, ^port, true, ^applied_batch}
      send_port_data(pid, port, <<0x0A, 7::32, 10::32>>)
      assert_receive {:minga_input, {:frame_applied, 7, 10}}

      Agent.update(writable, fn _ -> false end)
      stalled = frame_commands(11, 10, 7)
      stalled_batch = IO.iodata_to_binary(stalled)
      assert :unwritable = Manager.send_render_commands(pid, stalled)
      assert_received {:output_attempt, ^port, false, ^stalled_batch}

      age_output_stall(pid, 51)
      assert {8, 11} = Manager.reserve_recovery_context(pid)
      assert Call.state(pid).output_pressure.frame_unwritable == nil

      # Even if the replacement arrives before the Port turns writable, it starts its own fresh budget
      replacement = frame_commands(12, 0, 8)
      replacement_batch = IO.iodata_to_binary(replacement)
      assert :unwritable = Manager.send_render_commands(pid, replacement)
      assert_received {:output_attempt, ^port, false, ^replacement_batch}
      send(pid, {:retry_frontend_output, output_retry_token(pid)})
      _state = Call.state(pid)
      assert_received {:output_attempt, ^port, false, ^replacement_batch}
      refute_received {:minga_input, {:frame_write_expired, _, _}}

      # Once the Port becomes writable, even an aged current frame attempts write first and admits cleanly
      age_output_stall(pid, 51)
      Agent.update(writable, fn _ -> true end)
      send(pid, {:retry_frontend_output, output_retry_token(pid)})
      _state = Call.state(pid)
      assert_received {:output_attempt, ^port, true, ^replacement_batch}
      refute_received {:minga_input, {:frame_write_expired, _, _}}
    end

    test "control retries never advance or pre-expire a newly queued frame's unwritable clock" do
      {pid, port, writable} = start_stalled_reader()
      :ok = Manager.subscribe(pid)
      assert_received {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      Agent.update(writable, fn _ -> false end)
      title = Protocol.encode_set_title("busy")
      assert :unwritable = Manager.send_commands(pid, [title])
      assert_received {:output_attempt, ^port, false, ^title}
      assert Call.state(pid).output_pressure.frame_unwritable == nil

      send(pid, {:retry_frontend_output, output_retry_token(pid)})
      assert Call.state(pid).output_pressure.frame_unwritable == nil
      assert_received {:output_attempt, ^port, false, ^title}

      Agent.update(writable, fn _ -> true end)
      send(pid, {:retry_frontend_output, output_retry_token(pid)})
      assert Call.state(pid).output_pressure.controls == %{}
      assert_received {:output_attempt, ^port, true, ^title}

      Agent.update(writable, fn _ -> false end)
      fresh = frame_commands(20, 0, 1)
      fresh_batch = IO.iodata_to_binary(fresh)
      assert :unwritable = Manager.send_render_commands(pid, fresh)
      assert_received {:output_attempt, ^port, false, ^fresh_batch}
      send(pid, {:retry_frontend_output, output_retry_token(pid)})
      assert Manager.output_pressure(pid).current_frame_seq == 20
      assert_received {:output_attempt, ^port, false, ^fresh_batch}
      refute_received {:minga_input, {:frame_write_expired, _, _}}
    end

    test "a presentation operation is written now or reported unwritable, never delivered later" do
      name = unique_name()
      parent = self()
      writable = start_supervised!({Agent, fn -> false end}, id: make_ref())

      commander = fn _port, batch, [:nosuspend] ->
        admitted? = Agent.get(writable, & &1)
        send(parent, {:presentation_write, admitted?, batch})
        admitted?
      end

      {pid, fake_port} =
        start_connected(name, port_commander: commander, output_retry_ms: 60_000)

      mark_ready(name, pid, fake_port)
      operation = presentation_operation(17)

      # Unwritable now: the caller tells the IPC client the operation failed, so nothing is kept for later.
      assert :unwritable = Manager.send_commands(name, [operation])
      assert_received {:presentation_write, false, ^operation}
      assert Manager.output_pressure(name).control_batches == 0

      # Behind waiting output it is refused without a write, so it never jumps ahead of earlier output.
      title = Protocol.encode_set_title("waiting")
      assert :unwritable = Manager.send_commands(name, [title])
      assert_received {:presentation_write, false, ^title}
      later = presentation_operation(18)
      assert :unwritable = Manager.send_commands(name, [later])
      refute_received {:presentation_write, _, ^later}

      Agent.update(writable, fn _ -> true end)
      send(pid, {:retry_frontend_output, Call.state(pid).output_pressure.retry_token})
      assert_receive {:presentation_write, true, ^title}
      assert Manager.output_pressure(name).control_batches == 0
      refute_received {:presentation_write, true, ^operation}
      refute_received {:presentation_write, true, ^later}

      # Once the transport is writable it is written at once.
      assert :accepted = Manager.send_commands(name, [operation])
      assert_received {:presentation_write, true, ^operation}
    end

    for {port_option, notification, script} <- [
          {:eof, :eof, "head -c 5 >/dev/null"},
          {:exit_status, {:exit_status, 42}, "head -c 5 >/dev/null; exit 42"}
        ] do
      test "real #{port_option} disconnects a stalled reader and fences its pending retry" do
        parent = self()
        notification = unquote(Macro.escape(notification))
        open_script = script_port_opener(unquote(script), [])

        opener = fn spec, opts ->
          open_script.(spec, [unquote(port_option) | List.delete(opts, :eof)])
        end

        {pid, port, writable} = start_stalled_reader(opener)

        hook = fn
          parent, {:in, {^port, ^notification}}, _state ->
            send(parent, {:reader_disconnected, port})
            parent

          parent, _event, _state ->
            parent
        end

        :ok = :sys.install(pid, {hook, parent}, Call.timeout())

        title = Protocol.encode_set_title("waiting")
        assert :unwritable = Manager.send_commands(pid, [title])
        assert_received {:output_attempt, ^port, false, ^title}
        assert Manager.output_pressure(pid).control_batches == 1
        retry_token = output_retry_token(pid)
        assert is_reference(retry_token)

        # Let the real peer exit without consuming the retained write.
        assert Port.command(port, <<0>>, [:nosuspend])
        assert_receive {:reader_disconnected, ^port}
        refute Manager.ready?(pid)
        assert Manager.output_pressure(pid).total_retained_bytes == 0
        assert output_retry_token(pid) == nil

        Agent.update(writable, fn _ -> true end)
        send(pid, {:retry_frontend_output, retry_token})
        assert :disconnected = Manager.send_lifecycle_command(pid, title)
        refute_received {:output_attempt, ^port, _, _}
      end
    end

    test "future acknowledgements do not poison correlation for later admitted frames" do
      name = unique_name()
      {pid, fake_port} = start_connected(name)
      :ok = Manager.subscribe(name)
      mark_ready(name, pid, fake_port)

      assert :accepted = Manager.send_render_commands(name, frame_commands(10, 0, 1))
      send_port_data(pid, fake_port, <<0x0A, 1::32, 10::32>>)
      assert_receive {:minga_input, {:frame_applied, 1, 10}}

      send_port_data(pid, fake_port, <<0x0A, 1::32, 11::32>>)
      send_port_data(pid, fake_port, <<0x0A, 0xFFFFFFFF::32, 1::32>>)

      pressure = Manager.output_pressure(name)
      refute_received {:minga_input, {:frame_applied, _, _}}
      assert pressure.last_admitted_generation == 1
      assert pressure.last_admitted_frame_seq == 10
      assert pressure.last_applied_generation == 1
      assert pressure.last_applied_frame_seq == 10

      assert :accepted = Manager.send_render_commands(name, frame_commands(11, 10, 1))
      send_port_data(pid, fake_port, <<0x0A, 1::32, 11::32>>)
      assert_receive {:minga_input, {:frame_applied, 1, 11}}
    end

    test "recovery context reservations stay above applied connection watermarks" do
      name = unique_name()
      {pid, fake_port} = start_connected(name)
      :ok = Manager.subscribe(name)
      mark_ready(name, pid, fake_port)

      assert Manager.reserve_recovery_context(name) == {1, 1}
      assert Manager.reserve_recovery_context(name) == {2, 1}
      assert :accepted = Manager.send_render_commands(name, frame_commands(50, 0, 5))
      send_port_data(pid, fake_port, <<0x0A, 5::32, 50::32>>)
      assert_receive {:minga_input, {:frame_applied, 5, 50}}

      assert Manager.reserve_recovery_context(name) == {6, 51}
      send_port_data(pid, fake_port, <<0x0A, 5::32, 50::32>>)

      pressure = Manager.output_pressure(name)
      refute_received {:minga_input, {:frame_applied, 5, 50}}
      assert pressure.minimum_ack_generation == 6
      assert pressure.last_admitted_generation == 5
      assert pressure.last_applied_generation == 5
    end

    test "reservation fences writes in both mailbox orderings and revokes unwritable old frames" do
      name = unique_name()
      parent = self()
      writable = start_supervised!({Agent, fn -> true end}, id: make_ref())

      commander = fn _port, batch, [:nosuspend] ->
        admitted? = Agent.get(writable, & &1)
        send(parent, {:context_write, admitted?, batch})
        admitted?
      end

      {pid, fake_port} =
        start_connected(name,
          port_commander: commander,
          output_retry_ms: 60_000,
          output_failure_ms: 60_000
        )

      :ok = Manager.subscribe(name)
      mark_ready(name, pid, fake_port)
      assert Manager.reserve_recovery_context(name) == {1, 1}
      old_commands = frame_commands(80, 0, 1)
      old_batch = IO.iodata_to_binary(old_commands)
      assert :accepted = Manager.send_render_commands(name, old_commands)
      assert_receive {:context_write, true, ^old_batch}

      # While (1, 80) is in flight, newer frames wait silently in current without a Port write.
      retained_commands = frame_commands(81, 80, 1)
      assert :unwritable = Manager.send_render_commands(name, retained_commands)
      assert :unwritable = Manager.send_render_commands(name, frame_commands(82, 81, 1))
      refute_received {:context_write, _, _}

      # The admitted frame has not acknowledged: its sequence still fences the
      # replacement. Retained frames never crossed the wire and are revoked.
      assert Manager.reserve_recovery_context(name) == {2, 81}
      reserved = Call.state(pid).output_pressure
      assert reserved.current == nil
      assert reserved.replacement == nil
      assert reserved.last_admitted_frame_seq == 80
      assert reserved.last_applied_frame_seq == 0

      # An old-generation write ordered after reservation is rejected while the genuine
      # late acknowledgement for the already-admitted (1, 80) flight settles last_applied.
      assert :unwritable = Manager.send_render_commands(name, frame_commands(999, 0, 1))
      refute_received {:context_write, _, _}
      send_port_data(pid, fake_port, <<0x0A, 1::32, 80::32>>)
      assert_receive {:minga_input, {:frame_applied, 1, 80}}
      pressure = Call.state(pid).output_pressure
      assert pressure.in_flight == nil
      assert pressure.last_applied_generation == 1
      assert pressure.last_applied_frame_seq == 80

      # An unwritable frame attempted with free credit retains and gets revoked on reservation.
      Agent.update(writable, fn _ -> false end)
      blocked_commands = frame_commands(81, 0, 2)
      blocked_batch = IO.iodata_to_binary(blocked_commands)
      assert :unwritable = Manager.send_render_commands(name, blocked_commands)
      assert_receive {:context_write, false, ^blocked_batch}
      retry_token = Call.state(pid).output_pressure.retry_token
      assert is_reference(retry_token)
      assert Manager.reserve_recovery_context(name) == {3, 81}

      Agent.update(writable, fn _ -> true end)
      send(pid, {:retry_frontend_output, retry_token})
      _state = Call.state(pid)
      refute_received {:context_write, _, _}

      replacement_commands = frame_commands(81, 0, 3)
      replacement_batch = IO.iodata_to_binary(replacement_commands)
      assert :accepted = Manager.send_render_commands(name, replacement_commands)
      assert_receive {:context_write, true, ^replacement_batch}
      send_port_data(pid, fake_port, <<0x0A, 3::32, 81::32>>)
      assert_receive {:minga_input, {:frame_applied, 3, 81}}
      assert Manager.reserve_recovery_context(name) == {4, 82}
    end

    test "an unwritable font configuration is retained and retried before later frames" do
      name = unique_name()
      parent = self()
      writable = start_supervised!({Agent, fn -> false end}, id: make_ref())

      commander = fn _port, batch, [:nosuspend] ->
        admitted? = Agent.get(writable, & &1)
        send(parent, {:output_attempt, admitted?, batch})
        admitted?
      end

      {pid, fake_port} =
        start_connected(name,
          port_commander: commander,
          output_retry_ms: 20,
          output_failure_ms: 1_000
        )

      mark_ready(name, pid, fake_port)

      font_command = Protocol.encode_set_font("Fira Code", 15, true, :regular)
      frame_commands = frame_commands(10, 0, 1)
      frame_batch = IO.iodata_to_binary(frame_commands)

      assert :unwritable = Manager.send_commands(name, [font_command])
      assert_receive {:output_attempt, false, ^font_command}
      assert :unwritable = Manager.send_render_commands(name, frame_commands)

      pressure = Manager.output_pressure(name)
      assert pressure.control_batches == 1
      assert pressure.control_bytes == byte_size(font_command)
      assert pressure.current_bytes == byte_size(frame_batch)

      Agent.update(writable, fn _ -> true end)
      assert_receive {:output_attempt, true, first_admitted}
      assert_receive {:output_attempt, true, second_admitted}
      assert first_admitted == font_command
      assert second_admitted == frame_batch

      pressure = Manager.output_pressure(name)
      assert pressure.control_batches == 0
      assert pressure.control_bytes == 0
      assert pressure.current_bytes == 0
    end

    test "clipboard writes for distinct pasteboards are both retained and admitted" do
      name = unique_name()
      parent = self()
      writable = start_supervised!({Agent, fn -> false end}, id: make_ref())

      commander = fn _port, batch, [:nosuspend] ->
        admitted? = Agent.get(writable, & &1)
        send(parent, {:clipboard_attempt, admitted?, batch})
        admitted?
      end

      {_pid, _fake_port} =
        start_connected(name,
          port_commander: commander,
          output_retry_ms: 20,
          output_failure_ms: 1_000
        )

      general = ProtocolGUI.encode_clipboard_write("general", :general)
      find = ProtocolGUI.encode_clipboard_write("find", :find)

      assert :unwritable = Manager.send_commands(name, [general])
      assert_receive {:clipboard_attempt, false, ^general}
      assert :unwritable = Manager.send_commands(name, [find])
      assert Manager.output_pressure(name).control_batches == 2

      Agent.update(writable, fn _ -> true end)
      assert_receive {:clipboard_attempt, true, ^general}
      assert_receive {:clipboard_attempt, true, ^find}
      assert Manager.output_pressure(name).control_batches == 0
    end

    test "clipboard writes coalesce only within the same pasteboard" do
      name = unique_name()
      parent = self()
      writable = start_supervised!({Agent, fn -> false end}, id: make_ref())

      commander = fn _port, batch, [:nosuspend] ->
        admitted? = Agent.get(writable, & &1)
        send(parent, {:clipboard_attempt, admitted?, batch})
        admitted?
      end

      {_pid, _fake_port} =
        start_connected(name,
          port_commander: commander,
          output_retry_ms: 20,
          output_failure_ms: 1_000
        )

      old_general = ProtocolGUI.encode_clipboard_write("old", :general)
      latest_general = ProtocolGUI.encode_clipboard_write("latest", :general)
      find = ProtocolGUI.encode_clipboard_write("find", :find)

      assert :unwritable = Manager.send_commands(name, [old_general])
      assert_receive {:clipboard_attempt, false, ^old_general}
      assert :unwritable = Manager.send_commands(name, [find])
      assert :unwritable = Manager.send_commands(name, [latest_general])
      assert Manager.output_pressure(name).control_batches == 2

      Agent.update(writable, fn _ -> true end)
      assert_receive {:clipboard_attempt, true, ^latest_general}
      assert_receive {:clipboard_attempt, true, ^find}
      assert Manager.output_pressure(name).control_batches == 0
      refute_received {:clipboard_attempt, true, ^old_general}
    end

    test "an incompatible coalesced replacement triggers keyframe recovery instead of skipping its base" do
      name = unique_name()
      outcomes = start_supervised!({Agent, fn -> [false, true] end}, id: make_ref())

      commander = fn _port, _batch, [:nosuspend] ->
        Agent.get_and_update(outcomes, fn
          [outcome | rest] -> {outcome, rest}
          [] -> {true, []}
        end)
      end

      {pid, fake_port} =
        start_connected(name,
          port_commander: commander,
          output_retry_ms: 20,
          output_failure_ms: 1_000
        )

      :ok = Manager.subscribe(name)
      mark_ready(name, pid, fake_port)
      assert :unwritable = Manager.send_render_commands(name, frame_commands(10, 9, 1))
      assert :unwritable = Manager.send_render_commands(name, frame_commands(12, 11, 1))
      assert_receive {:minga_input, {:frame_write_expired, 1, 12}}

      pressure = Manager.output_pressure(name)
      assert pressure.minimum_ack_generation == 2
      assert pressure.retained_bytes == 0
    end

    @tag :heavy
    test "a frontend that stops reading retains at most two frames and keeps input responsive" do
      name = unique_name()
      parent = self()

      opener = fn _spec, _opts ->
        port = Port.open({:spawn, "sleep 10"}, [:binary, {:packet, 4}])
        send(parent, {:pressure_port, port})
        port
      end

      pid =
        start_supervised!(
          {Manager,
           name: name,
           renderer_path: "/nonexistent",
           port_mode: :connected,
           conn_epoch: 1,
           port_opener: opener,
           output_retry_ms: 1_000,
           output_failure_ms: 10_000},
          id: name
        )

      assert_receive {:pressure_port, port}
      :ok = Manager.subscribe(name)
      mark_ready(name, pid, port)
      payload = :binary.copy(<<0>>, 128 * 1_024)

      results =
        Enum.map(1..100, fn frame_seq ->
          Manager.send_render_commands(
            name,
            frame_commands(frame_seq, max(frame_seq - 1, 0), 1, payload)
          )
        end)

      assert :unwritable in results
      pressure = Manager.output_pressure(name)
      frame_bytes = IO.iodata_length(frame_commands(100, 99, 1, payload))
      assert pressure.current_bytes > 0
      assert pressure.replacement_bytes > 0
      assert pressure.retained_bytes <= frame_bytes * 2

      send_port_data(pid, port, <<0x02, 101::16, 51::16>>)
      assert_receive {:minga_input, {:resize, 101, 51, 0}}
      assert Manager.terminal_size(name) == {101, 51}

      {:message_queue_len, queue_len} = Process.info(pid, :message_queue_len)
      assert queue_len <= 1
    end
  end

  describe "transport failure lifecycle" do
    test "a real Port failure restarts the spawned manager and downstream children through rest-for-one" do
      renderer_path = temporary_renderer_path()
      name = unique_name()
      parent = self()

      opener = fn _spec, _opts ->
        port = Port.open({:spawn, "cat 2>/dev/null"}, [:binary, {:packet, 4}])
        send(parent, {:spawn_port_opened, port})
        port
      end

      commander = fn _port, _batch, [:nosuspend] -> false end

      manager_child =
        {Manager,
         name: name,
         renderer_path: renderer_path,
         port_opener: opener,
         port_commander: commander,
         output_retry_ms: 60_000}

      probe_child = %{
        id: :transport_failure_probe,
        start:
          {Agent, :start_link,
           [
             fn ->
               send(parent, {:probe_started, self()})
               :ready
             end
           ]}
      }

      {:ok, supervisor} =
        Supervisor.start_link([manager_child, probe_child], strategy: :rest_for_one)

      Process.unlink(supervisor)
      on_exit(fn -> stop_if_alive(supervisor) end)

      assert_receive {:spawn_port_opened, first_port}
      assert_receive {:probe_started, first_probe}
      first_manager = Process.whereis(name)
      manager_ref = Process.monitor(first_manager)

      assert :unwritable = Manager.send_commands(name, [Protocol.encode_set_title("title")])
      assert :erlang.exit(first_port, :epipe)
      assert_receive {:DOWN, ^manager_ref, :process, ^first_manager, :epipe}

      assert_receive {:spawn_port_opened, replacement_port}
      assert_receive {:probe_started, replacement_probe}
      replacement_manager = Process.whereis(name)

      assert replacement_manager != first_manager
      assert replacement_probe != first_probe
      mark_ready(name, replacement_manager, replacement_port)
      assert Agent.get(replacement_probe, & &1) == :ready
    end

    test "a failed spawn-mode restart terminates the supervising generation" do
      renderer_path = temporary_renderer_path()
      name = unique_name()
      opens = start_supervised!({Agent, fn -> 0 end}, id: make_ref())
      parent = self()

      opener = fn _spec, _opts ->
        case Agent.get_and_update(opens, fn count -> {count, count + 1} end) do
          0 ->
            port = Port.open({:spawn, "cat 2>/dev/null"}, [:binary, {:packet, 4}])
            send(parent, {:spawn_port_opened, port})
            port

          _restart ->
            raise "replacement transport unavailable"
        end
      end

      manager_child =
        {Manager,
         name: name,
         renderer_path: renderer_path,
         port_opener: opener,
         port_commander: fn _port, _batch, [:nosuspend] -> false end,
         output_retry_ms: 60_000}

      {:ok, supervisor} =
        Supervisor.start_link([manager_child],
          strategy: :rest_for_one,
          max_restarts: 1,
          max_seconds: 5
        )

      Process.unlink(supervisor)
      supervisor_ref = Process.monitor(supervisor)

      assert :unwritable = Manager.send_commands(name, [Protocol.encode_set_title("title")])
      assert_receive {:spawn_port_opened, port}
      assert :erlang.exit(port, :epipe)

      assert_receive {:DOWN, ^supervisor_ref, :process, ^supervisor, :shutdown}
      assert Agent.get(opens, & &1) >= 2
      assert Process.whereis(name) == nil
    end

    @tag :heavy
    test "a real renderer exit with failure stops the connected BEAM with failure status" do
      script = ~S'''
      Application.put_env(:minga, :start_editor, true)
      {:ok, _apps} = Application.ensure_all_started(:telemetry)

      parent = self()

      opener = fn _spec, _opts ->
        port =
          Port.open({:spawn_executable, "/bin/sh"}, [
            :binary, {:packet, 4}, :exit_status, {:args, ["-c", "head -c 5 >/dev/null; exit 42"]}
          ])
        send(parent, {:frontend_port, port})
        port
      end

      {:ok, manager} =
        MingaEditor.Frontend.Manager.start_link(
          name: :isolated_transport_failure_manager,
          renderer_path: "/nonexistent",
          port_mode: :connected,
          port_opener: opener,
          port_commander: fn _port, _batch, [:nosuspend] -> false end,
          output_retry_ms: 60_000
        )

      :unwritable =
        MingaEditor.Frontend.Manager.send_commands(manager, [
          MingaEditor.Frontend.Protocol.encode_set_title("waiting")
        ])

      receive do
        {:frontend_port, port} -> true = Port.command(port, <<0>>, [:nosuspend])
      after
        30_000 -> System.halt(98)
      end

      receive do
      after
        30_000 -> System.halt(99)
      end
      '''

      {output, status} = run_isolated_elixir(script)

      assert output =~ "Renderer: crashed (exit 42)"
      assert status == 1
    end
  end

  describe "renderer shutdown" do
    # Acknowledge the shutdown frame, but do not finish restoring until the test permits it.
    @restoring_renderer """
    exec 9>"$2"
    request=$(head -c 5 | od -An -tx1 | tr -d ' \\n')
    [ "$request" = "0000000114" ] || exit 3
    echo restoring >&9
    permit=$(head -c 5 | od -An -tx1 | tr -d ' \\n')
    [ "$permit" = "0000000147" ] || exit 4
    echo restored > "$1"
    """

    @stuck_renderer "cat >/dev/null"

    @tag :tmp_dir
    test "stopping the manager asks a spawned renderer to exit and waits for it", %{tmp_dir: dir} do
      marker = Path.join(dir, "restored")
      signal = ProcessTreeSignal.open!(dir)
      name = unique_name()
      guard_ms = Call.timeout()

      manager =
        start_supervised!(
          {Manager,
           name: name,
           renderer_path: temporary_renderer_path(),
           renderer_exit_timeout_ms: guard_ms,
           port_opener: script_port_opener(@restoring_renderer, [marker, signal.path])},
          id: name,
          restart: :temporary
        )

      assert_receive {:script_port, port}

      # The fixture carries only the shutdown and permit frames. Let the test observe the real Port exit status.
      Call.replace_state(manager, fn state ->
        Process.flag(:sensitive, false)
        state
      end)

      assert 1 = :erlang.trace(manager, true, [:receive, :procs])
      stopping = Task.async(fn -> GenServer.stop(manager, :normal, guard_ms) end)

      signal = ProcessTreeSignal.await_line(signal, "restoring")
      refute_receive {:trace, ^manager, :exit, _reason}, 20
      assert Port.command(port, "G")
      assert_receive {:trace, ^manager, :receive, {^port, {:exit_status, 0}}}
      assert_receive {:trace, ^manager, :exit, :normal}
      assert :ok = Task.await(stopping, guard_ms)
      assert ProcessTreeSignal.await_closed(signal) == ""

      assert File.read(marker) == {:ok, "restored\n"}
    end

    test "stopping the manager closes the port when the renderer does not exit in time" do
      name = unique_name()

      start_supervised!(
        {Manager,
         name: name,
         renderer_path: temporary_renderer_path(),
         port_opener: script_port_opener(@stuck_renderer, []),
         renderer_exit_timeout_ms: 50},
        id: name
      )

      assert_receive {:script_port, port}

      log =
        capture_log(fn ->
          {elapsed_us, :ok} = :timer.tc(fn -> stop_supervised(name) end)
          assert elapsed_us >= 50_000
          assert elapsed_us < 2_000_000
        end)

      assert log =~ "Renderer did not exit within 50ms"
      assert Port.info(port) == nil
    end

    test "a connected frontend is not asked to exit" do
      name = unique_name()
      parent = self()

      commander = fn port, batch, [:nosuspend] ->
        send(parent, {:port_command, batch})
        Port.command(port, batch, [:nosuspend])
      end

      {_pid, _port} =
        start_connected(name,
          port_opener: real_connected_port_opener(),
          port_commander: commander
        )

      :ok = stop_supervised(name)
      refute_received {:port_command, <<0x14>>}
    end
  end

  describe "unknown messages" do
    test "unknown messages are ignored" do
      name = unique_name()
      pid = start_manager(name)

      send(pid, :totally_unknown)

      refute Manager.ready?(name)
    end
  end

  describe "connected mode" do
    @describetag :heavy
    test "starts successfully in connected mode" do
      name = unique_name()
      {_pid, _fake_port} = start_connected(name)

      refute Manager.ready?(name)
    end

    test "connected mode opens the stdin socket in both directions with eof handling" do
      name = unique_name()
      test_pid = self()

      capturing_opener = fn spec, opts ->
        send(test_pid, {:port_open_args, spec, opts})

        Port.open(
          {:spawn, "sh -c 'exec 3>&1; exec cat >/dev/null 2>&1'"},
          [:binary, {:packet, 4}]
        )
      end

      start_supervised!(
        {Manager,
         name: name,
         renderer_path: "/nonexistent",
         port_mode: :connected,
         port_opener: capturing_opener},
        id: name
      )

      # Stdout stays an ordinary output the app logs, so stray prints cannot corrupt the protocol.
      assert_receive {:port_open_args, {:fd, 0, 0}, opts}
      assert :binary in opts
      assert {:packet, 4} in opts
      assert :eof in opts
    end

    test "protocol events work identically in connected mode" do
      name = unique_name()
      {pid, fake_port} = start_connected(name)
      :ok = Manager.subscribe(name)

      send_port_data(
        pid,
        fake_port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), 1)
      )

      assert Manager.ready?(name)
      assert Manager.terminal_size(name) == {80, 24}
      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      send_port_data(pid, fake_port, <<0x01, ?j::32, 0::8, 1::32>>)

      assert_receive {:minga_input, {:key_press, ?j, 0, 1, nil, :unknown}}
    end

    test "EOF on connected port clears ready state" do
      name = unique_name()
      {pid, fake_port} = start_connected(name)
      :ok = Manager.subscribe(name)

      send_port_data(
        pid,
        fake_port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), 1)
      )

      assert Manager.ready?(name)

      send(pid, {fake_port, :eof})

      refute Manager.ready?(name)
    end

    test "double EOF and send_commands after EOF are harmless" do
      name = unique_name()
      {pid, fake_port} = start_connected(name)

      send(pid, {fake_port, :eof})
      refute Manager.ready?(name)

      send(pid, {fake_port, :eof})
      assert :unwritable = Manager.send_commands(name, [Protocol.encode_commit_frame(0)])
    end

    test "send_commands returns accepted when connected" do
      name = unique_name()
      {_pid, _fake_port} = start_connected(name)

      assert :accepted = Manager.send_commands(name, [Protocol.encode_commit_frame(0)])
    end

    test "send_commands emits actual port write telemetry when connected" do
      name = unique_name()
      parent = self()
      handler_id = "manager-port-write-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:minga, :port, :write, :stop],
        fn _event, measurements, metadata, _config ->
          send(parent, {:port_write, measurements, metadata})
        end,
        nil
      )

      try do
        {_pid, _fake_port} = start_connected(name)
        assert_receive {:port_write, _, %{byte_count: 5}}
        command = Protocol.encode_commit_frame(0)

        assert :accepted = Manager.send_commands(name, [command])

        assert_receive {:port_write, %{duration: duration}, %{byte_count: byte_count}}

        assert duration >= 0
        assert byte_count == byte_size(command)
      after
        :telemetry.detach(handler_id)
      end
    end

    test "connected mode sends ResetProbe, ignores pre-ready statuses and mismatched Ready, and accepts matching Ready(epoch)" do
      name = unique_name()
      parent = self()

      commander = fn _port, batch, [:nosuspend] ->
        send(parent, {:connected_probe_batch, batch})
        true
      end

      pid =
        start_supervised!(
          {Manager,
           name: name,
           renderer_path: "/nonexistent",
           port_mode: :connected,
           port_opener: fake_port_opener(),
           port_commander: commander},
          id: name
        )

      assert_receive {:fake_port, fake_port}
      assert_receive {:connected_probe_batch, <<0x63, epoch::32>>}
      assert epoch > 0
      :ok = Manager.subscribe(name)

      # Pre-ready statuses (frame_applied, frame_rejected, window_ref_miss, request_keyframe) are dropped
      send_port_data(pid, fake_port, <<0x0A, 1::32, 10::32>>)
      send_port_data(pid, fake_port, <<0x0B, 1::32, 10::32, 0::32, 1, 1>>)
      send_port_data(pid, fake_port, <<0x0C, 1::32, 10::32, 0::32, 2::16>>)
      send_port_data(pid, fake_port, <<0x08, 0::32, 1::32>>)
      refute Manager.ready?(name)
      refute_received {:minga_input, _}

      # Un-epoched matching-version Ready and wrong-epoch Ready are dropped
      send_port_data(pid, fake_port, ready_packet(80, 24))

      send_port_data(
        pid,
        fake_port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), epoch + 1)
      )

      refute Manager.ready?(name)
      refute_received {:minga_input, {:ready, _, _, _, _}}

      # Incompatible-version Ready still receives protocol_error instead of hanging on the epoch guard
      bad_version = Minga.Protocol.Opcodes.protocol_version() + 99
      send_port_data(pid, fake_port, ready_packet(80, 24, bad_version))
      assert_receive {:connected_probe_batch, <<0x18, _::binary>> = protocol_error}
      assert protocol_error =~ "this frontend speaks protocol v#{bad_version}"
      refute Manager.ready?(name)

      # Matching Ready(epoch) completes handshake cleanly; duplicate Ready is ignored
      send_port_data(
        pid,
        fake_port,
        ready_packet(100, 30, Minga.Protocol.Opcodes.protocol_version(), epoch)
      )

      assert Manager.ready?(name)
      assert_receive {:minga_input, {:ready, 100, 30, 0, :new_connection}}

      send_port_data(
        pid,
        fake_port,
        ready_packet(120, 40, Minga.Protocol.Opcodes.protocol_version(), epoch)
      )

      assert Manager.terminal_size(name) == {100, 30}
      refute_received {:minga_input, {:ready, _, _, _, _}}
    end

    test "a queued result cancels a due probe, but a lost result writes it after retained controls" do
      name = unique_name()
      parent = self()
      writable = start_supervised!({Agent, fn -> true end}, id: make_ref())

      commander = fn _port, batch, [:nosuspend] ->
        admitted? = Agent.get(writable, & &1)
        send(parent, {:probe_fence_write, admitted?, batch})
        admitted?
      end

      {pid, fake_port} =
        start_supervised!(
          {Manager,
           name: name,
           renderer_path: "/nonexistent",
           port_mode: :connected,
           port_opener: fake_port_opener(),
           port_commander: commander,
           frame_ack_timeout_ms: 60_000,
           output_retry_ms: 60_000},
          id: name
        )
        |> then(fn manager_pid ->
          assert_receive {:fake_port, port}
          {manager_pid, port}
        end)

      assert_receive {:probe_fence_write, true, <<0x63, initial_epoch::32>>}
      :ok = Manager.subscribe(name)

      send_port_data(
        pid,
        fake_port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), initial_epoch)
      )

      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      # 1. Queue both messages before Manager handles either. The result may settle before the probe.
      assert :accepted = Manager.send_render_commands(name, frame_commands(10, 0, 1))
      assert_receive {:probe_fence_write, true, _}
      :ok = :sys.suspend(pid)
      Manager.report_frame_timeout(name, 1, 10)
      send_port_data(pid, fake_port, <<0x0A, 1::32, 10::32>>)
      :ok = :sys.resume(pid)
      assert_receive {:minga_input, {:frame_applied, 1, 10}}
      assert Call.state(pid).pending_probe == :none
      refute_received {:probe_fence_write, _, <<0x63, _::32>>}

      # 2. Let a written frame lose its result with a control already retained behind backpressure.
      assert :accepted = Manager.send_render_commands(name, frame_commands(11, 10, 1))
      assert_receive {:probe_fence_write, true, _}
      Agent.update(writable, fn _ -> false end)
      title = Protocol.encode_set_title("preserved across probe")
      assert :unwritable = Manager.send_commands(name, [title])
      assert_receive {:probe_fence_write, false, ^title}

      sha = String.duplicate("a", 64)
      image_bytes = :binary.copy(<<0x42>>, MingaEditor.Frontend.AssetChannel.chunk_bytes() + 5)

      :ok =
        Manager.sync_assets(name, MapSet.new([sha]), fn ^sha ->
          {:ok, {"image/png", image_bytes}}
        end)

      Manager.report_frame_timeout(name, 1, 11)
      # Two sequential state calls drain both the timeout cast and its self-sent probe callback.
      _ = Call.state(pid)
      next_state = Call.state(pid)
      refute next_state.ready
      assert next_state.pending_probe == :sent
      probe_epoch = next_state.pending_probe_epoch
      assert probe_epoch > initial_epoch
      refute_received {:probe_fence_write, true, ^title}

      # Drain only after the reset has fenced admission and retained both controls.
      Agent.update(writable, fn _ -> true end)
      send(pid, {:retry_frontend_output, output_retry_token(pid)})
      assert_receive {:probe_fence_write, true, first_write}
      assert first_write == title
      assert_receive {:probe_fence_write, true, second_write}
      assert <<0x63, ^probe_epoch::32>> = second_write

      asset_put = Minga.Protocol.Opcodes.asset_put()
      refute_received {:probe_fence_write, true, <<^asset_put, _::binary>>}

      # The ordinary recovery frame is fenced, without queuing a second probe.
      assert {:refused, :not_ready} =
               Manager.send_render_commands(name, frame_commands(12, 0, 2))

      refute_received {:probe_fence_write, true, <<0x63, _::32>>}

      # Stale pre-probe Ready is ignored.
      send_port_data(
        pid,
        fake_port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), initial_epoch)
      )

      refute Manager.ready?(name)

      # Matching Ready(probe_epoch) clears flight & last_applied and reopens readiness
      send_port_data(
        pid,
        fake_port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), probe_epoch)
      )

      assert Manager.ready?(name)
      assert_receive {:minga_input, {:ready, 80, 24, 0, :in_place_reset}}
      assert_receive {:probe_fence_write, true, <<^asset_put, _::binary>> = chunk1}
      assert_receive {:probe_fence_write, true, <<^asset_put, _::binary>> = chunk2}
      assert chunk1 =~ sha
      assert chunk2 =~ sha
      assert byte_size(chunk1) > byte_size(chunk2)

      :ok = Manager.subscribe(name)
      assert_receive {:minga_input, {:ready, 80, 24, 0, :in_place_reset}}

      pressure = Manager.output_pressure(name)
      assert pressure.in_flight == nil
      assert pressure.last_applied_frame_seq == 0

      assert :accepted = Manager.send_render_commands(name, frame_commands(13, 0, 3))
      assert_receive {:probe_fence_write, true, _}

      # 3. If admission runs before the deferred probe callback, it writes the only probe.
      :ok = :sys.suspend(pid)
      Manager.report_frame_timeout(name, 3, 13)
      request = :gen_server.send_request(pid, {:send_commands, frame_commands(14, 0, 4)})
      :ok = :sys.resume(pid)

      assert {:reply, {:refused, :not_ready}} =
               :gen_server.wait_response(
                 request,
                 Application.fetch_env!(:ex_unit, :assert_receive_timeout)
               )

      assert_receive {:probe_fence_write, true, <<0x63, next_epoch::32>>}
      assert next_epoch > probe_epoch
      refute Manager.ready?(name)
      refute_received {:probe_fence_write, true, <<0x63, _::32>>}
    end

    test "connected mode queues pre-subscribe input stamped at ingress and clears it on disconnect" do
      name = unique_name()
      {pid, fake_port} = start_connected(name)

      # Pre-subscribe key arrives before Ready and before any subscriber attaches.
      send_port_data(pid, fake_port, <<0x01, ?u::32, 0::8, 1::32>>)

      send_port_data(
        pid,
        fake_port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), 1)
      )

      assert Manager.ready?(name)

      :ok = Manager.subscribe(name)
      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}
      assert_receive {:minga_input, {:key_press, ?u, 0, 1, nil, :unknown}}

      # Disconnect discards queued pre-subscribe inputs instead of leaking them into a new port.
      pid2 =
        start_supervised!(
          {Manager,
           name: nil,
           renderer_path: "/nonexistent",
           port_mode: :connected,
           port_opener: fake_port_opener(),
           port_commander: fn _port, _batch, [:nosuspend] -> true end},
          id: make_ref()
        )

      assert_receive {:fake_port, fake_port2}
      send_port_data(pid2, fake_port2, <<0x01, ?x::32, 0::8, 9::32>>)
      send(pid2, {fake_port2, :eof})
      refute Manager.ready?(pid2)

      :ok = Manager.subscribe(pid2)
      refute_received {:minga_input, {:key_press, ?x, 0, 9, _, _}}
    end

    test "surviving connected restart handles the same key safely before and after first exact frame_applied" do
      for drawer_open? <- [false, true] do
        observer = self()

        commander = fn _port, batch, [:nosuspend] ->
          send(observer, {:rendered_batch, batch})
          true
        end

        name = unique_name()

        manager =
          start_supervised!(
            {Manager,
             name: name,
             renderer_path: "/nonexistent",
             port_mode: :connected,
             conn_epoch: 11,
             port_opener: fake_port_opener(),
             port_commander: commander},
            id: make_ref()
          )

        assert_receive {:fake_port, port}
        assert_receive {:rendered_batch, <<0x63, 11::32>>}

        keymap_id = make_ref()
        buffer_id = make_ref()
        gen_id = make_ref()
        keymap = start_supervised!({Active, name: nil}, id: keymap_id)
        buffer = start_supervised!({Minga.Buffer.Process, content: "base"}, id: buffer_id)
        Minga.Buffer.insert_text(buffer, "!")
        assert Minga.Buffer.content(buffer) == "!base"

        # Queue ?u before Ready arrives on the surviving connection: stamped :unknown and preserved for Editor.
        send_port_data(manager, port, <<0x01, ?u::32, 0::8, 1::32>>)

        generation =
          start_supervised!(
            {MingaEditor,
             name: nil,
             backend: :gui,
             port_manager: manager,
             keymap_server: keymap,
             buffer: buffer,
             editing_model: :vim,
             rendering: :disabled,
             redirect_console: false},
            id: gen_id
          )

        assert {:ok, editor} = GenerationSupervisor.editor_owner(generation)
        ctx = %{editor: editor}

        # Complete ResetProbe handshake; Ready alone must not promote input_drawer out of :unknown.
        send_port_data(
          manager,
          port,
          ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), 11)
        )

        # Wait until the pre-Ready ?u drains through Input.SnapshotDrawer(:unknown).
        state = await_card_key(ctx, 1)
        assert NoticeWorkflow.message(state) =~ "not accepted"
        assert Call.state(manager).input_drawer == :unknown
        assert Minga.Buffer.content(buffer) == "!base"

        # Unwitnessed Space cannot start a new leader sequence during :unknown; in-progress sequences keep priority.
        send_port_data(manager, port, <<0x01, ?\s::32, 0::8, 2::32>>)
        state = await_card_key(ctx, 2)
        assert NoticeWorkflow.message(state) =~ "not accepted"
        refute Minga.Editing.key_sequence_pending?(state)

        Call.replace_state(editor, &MingaEditor.Input.Router.dispatch(&1, ?\s, 0, :unowned))
        assert Minga.Editing.key_sequence_pending?(Call.state(editor))

        send_port_data(manager, port, <<0x01, ?g::32, 0x02::8, 3::32>>)
        state = await_card_key(ctx, 3)
        refute Minga.Editing.key_sequence_pending?(state)

        if drawer_open? do
          Call.replace_state(editor, fn s ->
            s = %{
              s
              | feedback:
                  Feedback.report_remote_upgrade_required(
                    %Feedback{},
                    "basement",
                    :version_mismatch
                  )
            }

            HostsDrawerWorkflow.open(s,
              nodes: [
                {"studio", :studio@test, :connected},
                {"basement", :basement@test, :upgrade_required}
              ],
              check_status?: false
            )
          end)
        end

        binding = snapshot_drawer_binding_for_test(editor, drawer_open?)

        assert :accepted =
                 Manager.send_render_commands(
                   manager,
                   frame_commands(20, 0, 2),
                   nil,
                   binding
                 )

        # Pointer actions carrying an explicit offer still work during :unknown.
        if drawer_open? do
          assert %KeyBinding{offer: offer} = binding

          send_port_data(
            manager,
            port,
            <<Minga.Protocol.Opcodes.gui_action(), 0x89, 8, offer::64, 11, "focus_query", 0::64>>
          )

          EditorCase.wait_until(ctx, fn s ->
            match?(%{query_active?: true}, HostsDrawerWorkflow.shown(s))
          end)

          Call.replace_state(editor, &HostsDrawerWorkflow.clear_filter/1)
        end

        # Rejected keyframe and stale generation/sequence acks must leave input_drawer :unknown.
        send_port_data(manager, port, <<0x0B, 2::32, 20::32, 0::32, 1, 1>>)
        send_port_data(manager, port, <<0x0A, 2::32, 20::32>>)

        replacement_binding = snapshot_drawer_binding_for_test(editor, drawer_open?)

        assert :accepted =
                 Manager.send_render_commands(
                   manager,
                   frame_commands(21, 0, 3),
                   nil,
                   replacement_binding
                 )

        send_port_data(manager, port, <<0x0A, 2::32, 21::32>>)
        send_port_data(manager, port, <<0x0A, 3::32, 20::32>>)
        _ = Call.state(manager)
        assert Call.state(manager).input_drawer == :unknown

        # A delta frame applied while recovery still needs a keyframe cannot assume unowned/drawer either.
        send_port_data(manager, port, <<0x01, ?u::32, 0::8, 4::32>>)
        state = await_card_key(ctx, 4)
        assert NoticeWorkflow.message(state) =~ "not accepted"
        assert Minga.Buffer.content(buffer) == "!base"

        # First exact matching keyframe frame_applied promotes display evidence.
        send_port_data(manager, port, <<0x0A, 3::32, 21::32>>)
        _ = Call.state(manager)

        if drawer_open? do
          assert %KeyBinding{} = Call.state(manager).input_drawer
        else
          assert Call.state(manager).input_drawer == :unowned
        end

        send_port_data(manager, port, <<0x01, ?u::32, 0::8, 5::32>>)
        state = await_card_key(ctx, 5)

        if drawer_open? do
          assert Minga.Buffer.content(buffer) == "!base"
          assert NoticeWorkflow.message(state) =~ "Copied upgrade command for basement"
        else
          assert Minga.Buffer.content(buffer) == "base"
        end

        stop_supervised!(gen_id)
        stop_supervised!(buffer_id)
        stop_supervised!(keymap_id)
      end
    end

    test "surviving Manager handles queued and pre-ack input safely across an Editor restart with and without a drawer" do
      for drawer_open? <- [false, true] do
        manager_name = unique_name()
        {manager, port} = start_connected(manager_name)
        mark_ready(manager, manager, port)

        keymap_id = make_ref()
        buffer1_id = make_ref()
        gen1_id = make_ref()

        keymap = start_supervised!({Active, name: nil}, id: keymap_id)
        buffer1 = start_supervised!({Minga.Buffer.Process, content: "base"}, id: buffer1_id)
        Minga.Buffer.insert_text(buffer1, "!")
        assert Minga.Buffer.content(buffer1) == "!base"

        gen1 =
          start_supervised!(
            {MingaEditor,
             name: nil,
             backend: :gui,
             port_manager: manager,
             keymap_server: keymap,
             buffer: buffer1,
             editing_model: :vim,
             rendering: :disabled,
             redirect_console: false},
            id: gen1_id
          )

        assert {:ok, editor1} = GenerationSupervisor.editor_owner(gen1)

        if drawer_open? do
          Call.replace_state(editor1, fn s ->
            s = %{
              s
              | feedback:
                  Feedback.report_remote_upgrade_required(
                    %Feedback{},
                    "basement",
                    :version_mismatch
                  )
            }

            HostsDrawerWorkflow.open(s,
              nodes: [
                {"studio", :studio@test, :connected},
                {"basement", :basement@test, :upgrade_required}
              ],
              check_status?: false
            )
          end)
        end

        binding = snapshot_drawer_binding_for_test(editor1, drawer_open?)

        assert :accepted =
                 Manager.send_render_commands(manager, frame_commands(30, 0, 1), nil, binding)

        send_port_data(manager, port, <<0x0A, 1::32, 30::32>>)
        _ = Call.state(manager)

        if drawer_open? do
          assert %KeyBinding{} = Call.state(manager).input_drawer
        else
          assert Call.state(manager).input_drawer == :unowned
        end

        # Stop the Editor while Manager keeps the surviving connection.
        # An unowned document frame carries no evidence across an Editor restart, so input_drawer drops to :unknown.
        stop_supervised!(gen1_id)
        _ = Call.state(manager)
        assert Call.state(manager).subscribers == []

        if drawer_open? do
          assert %KeyBinding{} = Call.state(manager).input_drawer
        else
          assert Call.state(manager).input_drawer == :unknown
        end

        # ?u pressed while the Editor is down is queued for replay without :unowned fallback.
        send_port_data(manager, port, <<0x01, ?u::32, 0::8, 1::32>>)

        buffer2_id = make_ref()
        gen2_id = make_ref()
        buffer2 = start_supervised!({Minga.Buffer.Process, content: "fresh"}, id: buffer2_id)
        Minga.Buffer.insert_text(buffer2, "!")
        assert Minga.Buffer.content(buffer2) == "!fresh"

        gen2 =
          start_supervised!(
            {MingaEditor,
             name: nil,
             backend: :gui,
             port_manager: manager,
             keymap_server: keymap,
             buffer: buffer2,
             editing_model: :vim,
             rendering: :disabled,
             redirect_console: false},
            id: gen2_id
          )

        assert {:ok, editor2} = GenerationSupervisor.editor_owner(gen2)
        ctx2 = %{editor: editor2}

        # Replacement Editor has no drawer open and a different buffer; queued ?u is refused explicitly.
        state2 = await_card_key(ctx2, 1)

        if drawer_open? do
          assert NoticeWorkflow.message(state2) =~ "no longer open"
        else
          assert NoticeWorkflow.message(state2) =~ "not accepted"
        end

        assert Minga.Buffer.content(buffer1) == "!base"
        assert Minga.Buffer.content(buffer2) == "!fresh"

        # A key pressed after subscribe but before the replacement Editor's first keyframe ACK is also refused.
        send_port_data(manager, port, <<0x01, ?u::32, 0::8, 2::32>>)
        state2 = await_card_key(ctx2, 2)
        assert NoticeWorkflow.message(state2) =~ "not accepted"
        assert Minga.Buffer.content(buffer2) == "!fresh"

        # Unwitnessed Space (:unknown) cannot start a new leader sequence before replacement ACK,
        # while a verified Normal-mode witness and sequences already in progress retain priority.
        send_port_data(manager, port, <<0x01, ?\s::32, 0::8, 3::32>>)
        state2 = await_card_key(ctx2, 3)

        if drawer_open? do
          assert Minga.Editing.key_sequence_pending?(state2)
        else
          assert NoticeWorkflow.message(state2) =~ "not accepted"
          refute Minga.Editing.key_sequence_pending?(state2)
          Call.replace_state(editor2, &MingaEditor.Input.Router.dispatch(&1, ?\s, 0, :unowned))
          assert Minga.Editing.key_sequence_pending?(Call.state(editor2))
        end

        send_port_data(manager, port, <<0x01, ?g::32, 0x02::8, 4::32>>)
        state2 = await_card_key(ctx2, 4)
        refute Minga.Editing.key_sequence_pending?(state2)

        # Rejected/stale/delta frames from the replacement Editor cannot promote :unknown to :unowned.
        assert :accepted =
                 Manager.send_render_commands(manager, frame_commands(31, 0, 2), nil, :unowned)

        send_port_data(manager, port, <<0x0B, 2::32, 31::32, 30::32, 1, 1>>)
        send_port_data(manager, port, <<0x0A, 1::32, 31::32>>)

        assert :accepted =
                 Manager.send_render_commands(manager, frame_commands(32, 30, 3), nil, :unowned)

        send_port_data(manager, port, <<0x0A, 3::32, 32::32>>)

        unless drawer_open? do
          assert Call.state(manager).input_drawer == :unknown
          send_port_data(manager, port, <<0x01, ?u::32, 0::8, 5::32>>)
          state2 = await_card_key(ctx2, 5)
          assert NoticeWorkflow.message(state2) =~ "not accepted"
          assert Minga.Buffer.content(buffer2) == "!fresh"
        end

        # Once the replacement Editor's first keyframe ACK arrives, ?u targets buffer2 normally.
        assert :accepted =
                 Manager.send_render_commands(manager, frame_commands(33, 0, 4), nil, :unowned)

        send_port_data(manager, port, <<0x0A, 4::32, 33::32>>)
        _ = Call.state(manager)
        assert Call.state(manager).input_drawer == :unowned

        send_port_data(manager, port, <<0x01, ?u::32, 0::8, 6::32>>)
        _state2 = await_card_key(ctx2, 6)
        assert Minga.Buffer.content(buffer1) == "!base"
        assert Minga.Buffer.content(buffer2) == "fresh"

        stop_supervised!(gen2_id)
        stop_supervised!(buffer2_id)
        stop_supervised!(buffer1_id)
        stop_supervised!(keymap_id)
        stop_supervised!(manager_name)
      end
    end

    test "surviving Manager refuses queued and pre-ack Ctrl+R across Editor restart with and without a drawer" do
      for drawer_open? <- [false, true] do
        manager_name = unique_name()
        {manager, port} = start_connected(manager_name)
        mark_ready(manager, manager, port)

        keymap_id = make_ref()
        buffer1_id = make_ref()
        gen1_id = make_ref()

        keymap = start_supervised!({Active, name: nil}, id: keymap_id)
        buffer1 = start_supervised!({Minga.Buffer.Process, content: "base"}, id: buffer1_id)
        Minga.Buffer.insert_text(buffer1, "!")
        :ok = Minga.Buffer.undo(buffer1)
        assert Minga.Buffer.content(buffer1) == "base"

        gen1 =
          start_supervised!(
            {MingaEditor,
             name: nil,
             backend: :gui,
             port_manager: manager,
             keymap_server: keymap,
             buffer: buffer1,
             editing_model: :vim,
             rendering: :disabled,
             redirect_console: false},
            id: gen1_id
          )

        assert {:ok, editor1} = GenerationSupervisor.editor_owner(gen1)

        if drawer_open? do
          Call.replace_state(editor1, fn s ->
            HostsDrawerWorkflow.open(s,
              nodes: [{"studio", :studio@test, :connected}],
              check_status?: false
            )
          end)
        end

        binding = snapshot_drawer_binding_for_test(editor1, drawer_open?)

        assert :accepted =
                 Manager.send_render_commands(manager, frame_commands(30, 0, 1), nil, binding)

        send_port_data(manager, port, <<0x0A, 1::32, 30::32>>)
        _ = Call.state(manager)

        stop_supervised!(gen1_id)
        _ = Call.state(manager)
        assert Call.state(manager).subscribers == []

        # Queue Ctrl+R while Editor is down.
        send_port_data(manager, port, <<0x01, ?r::32, 0x02::8, 1::32>>)

        buffer2_id = make_ref()
        gen2_id = make_ref()
        buffer2 = start_supervised!({Minga.Buffer.Process, content: "fresh"}, id: buffer2_id)
        Minga.Buffer.insert_text(buffer2, "!")
        :ok = Minga.Buffer.undo(buffer2)
        assert Minga.Buffer.content(buffer2) == "fresh"

        gen2 =
          start_supervised!(
            {MingaEditor,
             name: nil,
             backend: :gui,
             port_manager: manager,
             keymap_server: keymap,
             buffer: buffer2,
             editing_model: :vim,
             rendering: :disabled,
             redirect_console: false},
            id: gen2_id
          )

        assert {:ok, editor2} = GenerationSupervisor.editor_owner(gen2)
        ctx2 = %{editor: editor2}

        state2 = await_card_key(ctx2, 1)
        assert NoticeWorkflow.message(state2) =~ "not accepted"
        assert Minga.Buffer.content(buffer1) == "base"
        assert Minga.Buffer.content(buffer2) == "fresh"

        # Pre-ack Ctrl+R after subscribe is also refused.
        send_port_data(manager, port, <<0x01, ?r::32, 0x02::8, 2::32>>)
        state2 = await_card_key(ctx2, 2)
        assert NoticeWorkflow.message(state2) =~ "not accepted"
        assert Minga.Buffer.content(buffer2) == "fresh"

        # After the replacement Editor's first keyframe ACK, Ctrl+R redoes buffer2 normally.
        assert :accepted =
                 Manager.send_render_commands(manager, frame_commands(31, 0, 2), nil, :unowned)

        send_port_data(manager, port, <<0x0A, 2::32, 31::32>>)
        _ = Call.state(manager)

        send_port_data(manager, port, <<0x01, ?r::32, 0x02::8, 3::32>>)
        _state2 = await_card_key(ctx2, 3)
        assert Minga.Buffer.content(buffer2) == "!fresh"

        stop_supervised!(gen2_id)
        stop_supervised!(buffer2_id)
        stop_supervised!(buffer1_id)
        stop_supervised!(keymap_id)
        stop_supervised!(manager_name)
      end
    end

    test "surviving Manager refuses queued and pre-ack CUA text commits and paste until replacement keyframe ACK" do
      manager_name = unique_name()
      {manager, port} = start_connected(manager_name)
      mark_ready(manager, manager, port)

      keymap = start_supervised!({Active, name: nil}, id: make_ref())
      buffer1 = start_supervised!({Minga.Buffer.Process, content: "base"}, id: make_ref())
      gen1_id = make_ref()

      gen1 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer1,
           editing_model: :cua,
           rendering: :disabled,
           redirect_console: false},
          id: gen1_id
        )

      assert {:ok, _editor1} = GenerationSupervisor.editor_owner(gen1)

      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(30, 0, 1), nil, :unowned)

      send_port_data(manager, port, <<0x0A, 1::32, 30::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unowned

      stop_supervised!(gen1_id)
      _ = Call.state(manager)
      assert Call.state(manager).subscribers == []

      # Queue an ordered native text commit and a paste event while the Editor is down.
      commit_packet = fn text ->
        <<Minga.Protocol.Opcodes.gui_action(), Minga.Protocol.Opcodes.gui_action_text_commit(), 0,
          byte_size(text)::16, text::binary>>
      end

      send_port_data(manager, port, commit_packet.("hi"))
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.paste_event(), 2::16, "yo">>)

      buffer2 = start_supervised!({Minga.Buffer.Process, content: "fresh"}, id: make_ref())

      gen2 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer2,
           editing_model: :cua,
           rendering: :disabled,
           redirect_console: false},
          id: make_ref()
        )

      assert {:ok, editor2} = GenerationSupervisor.editor_owner(gen2)
      ctx2 = %{editor: editor2}

      # Drain queued inputs with an input_barrier and verify refusal + untouched replacement buffer.
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 1::32>>)
      state2 = await_card_key(ctx2, 1)
      assert NoticeWorkflow.message(state2) =~ "not accepted"
      assert Minga.Buffer.content(buffer1) == "base"
      assert Minga.Buffer.content(buffer2) == "fresh"

      # Pre-ack text commit after subscribe is also refused.
      send_port_data(manager, port, commit_packet.("pre"))
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 2::32>>)
      state2 = await_card_key(ctx2, 2)
      assert NoticeWorkflow.message(state2) =~ "not accepted"
      assert Minga.Buffer.content(buffer2) == "fresh"

      # Once the replacement Editor's first keyframe ACK arrives, text commits edit buffer2.
      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(31, 0, 2), nil, :unowned)

      send_port_data(manager, port, <<0x0A, 2::32, 31::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unowned

      send_port_data(manager, port, commit_packet.("ok"))
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 3::32>>)
      _state2 = await_card_key(ctx2, 3)
      assert Minga.Buffer.content(buffer2) == "okfresh"
    end

    test "surviving Manager fences document IME commits until replacement keyframe ACK" do
      manager_name = unique_name()
      {manager, port} = start_connected(manager_name)
      mark_ready(manager, manager, port)

      keymap = start_supervised!({Active, name: nil}, id: make_ref())
      buffer1 = start_supervised!({Minga.Buffer.Process, content: "base"}, id: make_ref())
      gen1_id = make_ref()

      gen1 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer1,
           editing_model: :cua,
           rendering: :disabled,
           redirect_console: false},
          id: gen1_id
        )

      assert {:ok, _editor1} = GenerationSupervisor.editor_owner(gen1)

      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(30, 0, 1), nil, :unowned)

      send_port_data(manager, port, <<0x0A, 1::32, 30::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unowned

      stop_supervised!(gen1_id)
      _ = Call.state(manager)
      assert Call.state(manager).subscribers == []
      assert Call.state(manager).input_drawer == :unknown

      doc_commit_packet = fn window_id, presentation_id, text ->
        <<Minga.Protocol.Opcodes.gui_action(), Minga.Protocol.Opcodes.gui_action_text_commit(), 1,
          window_id::16, presentation_id::64, byte_size(text)::16, text::binary>>
      end

      # Queue a document IME commit while the Editor is down; it must not disappear silently.
      send_port_data(manager, port, doc_commit_packet.(1, 1, "日本語"))
      assert [_queued] = Call.state(manager).pending_inputs

      buffer2 = start_supervised!({Minga.Buffer.Process, content: "fresh"}, id: make_ref())

      gen2 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer2,
           editing_model: :cua,
           rendering: :disabled,
           redirect_console: false},
          id: make_ref()
        )

      assert {:ok, editor2} = GenerationSupervisor.editor_owner(gen2)
      ctx2 = %{editor: editor2}

      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 1::32>>)
      state2 = await_card_key(ctx2, 1)
      assert NoticeWorkflow.message(state2) =~ "waiting for display focus after restart"
      assert Minga.Buffer.content(buffer1) == "base"
      assert Minga.Buffer.content(buffer2) == "fresh"

      # Pre-ack document IME commit after subscribe is also refused with an explicit notice.
      send_port_data(manager, port, doc_commit_packet.(1, 1, "日本語"))
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 2::32>>)
      state2 = await_card_key(ctx2, 2)
      assert NoticeWorkflow.message(state2) =~ "waiting for display focus after restart"
      assert Minga.Buffer.content(buffer2) == "fresh"

      # Once the replacement Editor acknowledges its first frame, stale document commits drop safely.
      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(31, 0, 2), nil, :unowned)

      send_port_data(manager, port, <<0x0A, 2::32, 31::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unowned

      send_port_data(manager, port, doc_commit_packet.(1, 1, "日本語"))
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 3::32>>)
      _state2 = await_card_key(ctx2, 3)
      assert Minga.Buffer.content(buffer2) == "fresh"
    end

    test "surviving Manager refuses queued and pre-ack Edit menu actions while keeping pointer actions out of queue" do
      manager_name = unique_name()
      {manager, port} = start_connected(manager_name)
      mark_ready(manager, manager, port)

      keymap = start_supervised!({Active, name: nil}, id: make_ref())
      buffer1 = start_supervised!({Minga.Buffer.Process, content: "base"}, id: make_ref())
      Minga.Buffer.insert_text(buffer1, "!")
      gen1_id = make_ref()

      gen1 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer1,
           editing_model: :vim,
           rendering: :disabled,
           redirect_console: false},
          id: gen1_id
        )

      assert {:ok, _editor1} = GenerationSupervisor.editor_owner(gen1)

      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(30, 0, 1), nil, :unowned)

      send_port_data(manager, port, <<0x0A, 1::32, 30::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unowned

      stop_supervised!(gen1_id)
      _ = Call.state(manager)
      assert Call.state(manager).subscribers == []
      assert Call.state(manager).input_drawer == :unknown

      execute_command_packet = fn cmd ->
        <<Minga.Protocol.Opcodes.gui_action(),
          Minga.Protocol.Opcodes.gui_action_execute_command(), byte_size(cmd)::16, cmd::binary>>
      end

      cut_packet =
        <<Minga.Protocol.Opcodes.gui_action(), Minga.Protocol.Opcodes.gui_action_cmd_cut()>>

      mouse_packet =
        <<Minga.Protocol.Opcodes.mouse_event(), 5::16-signed, 10::16-signed, 0x00, 0x00, 0x00, 1>>

      focus_window_packet =
        <<Minga.Protocol.Opcodes.gui_action(), Minga.Protocol.Opcodes.gui_action_focus_window(),
          1::32, 1::32>>

      # Queue Edit menu actions while Editor is down; pointer actions stay out of pending_inputs.
      send_port_data(manager, port, execute_command_packet.("undo"))
      send_port_data(manager, port, mouse_packet)
      send_port_data(manager, port, execute_command_packet.("paste_system_clipboard"))
      send_port_data(manager, port, focus_window_packet)
      send_port_data(manager, port, cut_packet)

      pending = Call.state(manager).pending_inputs

      assert [
               {:minga_input, {:gui_action, {:witnessed, :unknown, :cmd_cut}}},
               {:minga_input,
                {:gui_action,
                 {:witnessed, :unknown, {:execute_command, "paste_system_clipboard"}}}},
               {:minga_input, {:gui_action, {:witnessed, :unknown, {:execute_command, "undo"}}}}
             ] = pending

      buffer2 = start_supervised!({Minga.Buffer.Process, content: "fresh"}, id: make_ref())
      Minga.Buffer.insert_text(buffer2, "!")
      assert Minga.Buffer.content(buffer2) == "!fresh"

      gen2 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer2,
           editing_model: :vim,
           rendering: :disabled,
           redirect_console: false},
          id: make_ref()
        )

      assert {:ok, editor2} = GenerationSupervisor.editor_owner(gen2)
      ctx2 = %{editor: editor2}

      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 1::32>>)
      state2 = await_card_key(ctx2, 1)
      assert NoticeWorkflow.message(state2) =~ "waiting for display focus after restart"
      assert state2.interaction.clipboard_paste == nil
      assert Minga.Buffer.content(buffer1) == "!base"
      assert Minga.Buffer.content(buffer2) == "!fresh"

      # Pre-ack Edit -> Undo after replacement subscribe is also refused.
      send_port_data(manager, port, execute_command_packet.("undo"))
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 2::32>>)
      state2 = await_card_key(ctx2, 2)
      assert NoticeWorkflow.message(state2) =~ "waiting for display focus after restart"
      assert Minga.Buffer.content(buffer2) == "!fresh"

      # Once the replacement Editor acknowledges its first frame, Edit -> Undo works normally.
      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(31, 0, 2), nil, :unowned)

      send_port_data(manager, port, <<0x0A, 2::32, 31::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unowned

      send_port_data(manager, port, execute_command_packet.("undo"))
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 3::32>>)
      _state2 = await_card_key(ctx2, 3)
      assert Minga.Buffer.content(buffer2) == "fresh"
    end

    test "surviving Manager refuses queued drawer-witnessed Edit menu actions when replacement has no drawer" do
      manager_name = unique_name()
      {manager, port} = start_connected(manager_name)
      mark_ready(manager, manager, port)

      keymap = start_supervised!({Active, name: nil}, id: make_ref())
      buffer1 = start_supervised!({Minga.Buffer.Process, content: "base"}, id: make_ref())
      gen1_id = make_ref()

      gen1 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer1,
           editing_model: :vim,
           rendering: :disabled,
           redirect_console: false},
          id: gen1_id
        )

      assert {:ok, editor1} = GenerationSupervisor.editor_owner(gen1)

      Call.replace_state(editor1, fn s ->
        s = %{
          s
          | feedback:
              Feedback.report_remote_upgrade_required(
                %Feedback{},
                "basement",
                :version_mismatch
              )
        }

        HostsDrawerWorkflow.open(s,
          nodes: [
            {"studio", :studio@test, :connected},
            {"basement", :basement@test, :upgrade_required}
          ],
          check_status?: false
        )
      end)

      drawer_binding = snapshot_drawer_binding_for_test(editor1, true)
      assert %KeyBinding{} = drawer_binding

      assert :accepted =
               Manager.send_render_commands(
                 manager,
                 frame_commands(30, 0, 1),
                 nil,
                 drawer_binding
               )

      send_port_data(manager, port, <<0x0A, 1::32, 30::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == drawer_binding

      stop_supervised!(gen1_id)
      _ = Call.state(manager)
      assert Call.state(manager).subscribers == []

      execute_command_packet = fn cmd ->
        <<Minga.Protocol.Opcodes.gui_action(),
          Minga.Protocol.Opcodes.gui_action_execute_command(), byte_size(cmd)::16, cmd::binary>>
      end

      send_port_data(manager, port, execute_command_packet.("undo"))
      send_port_data(manager, port, execute_command_packet.("paste_system_clipboard"))

      buffer2 = start_supervised!({Minga.Buffer.Process, content: "fresh"}, id: make_ref())
      Minga.Buffer.insert_text(buffer2, "!")
      assert Minga.Buffer.content(buffer2) == "!fresh"

      gen2 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer2,
           editing_model: :vim,
           rendering: :disabled,
           redirect_console: false},
          id: make_ref()
        )

      assert {:ok, editor2} = GenerationSupervisor.editor_owner(gen2)
      ctx2 = %{editor: editor2}

      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 1::32>>)
      state2 = await_card_key(ctx2, 1)
      assert NoticeWorkflow.message(state2) =~ "drawer is no longer open"
      assert state2.interaction.clipboard_paste == nil
      assert Minga.Buffer.content(buffer2) == "!fresh"
    end

    test "surviving Manager refuses queued and pre-ack Hosts filter set_query until replacement drawer ACK" do
      manager_name = unique_name()
      {manager, port} = start_connected(manager_name)
      mark_ready(manager, manager, port)

      keymap = start_supervised!({Active, name: nil}, id: make_ref())
      buffer1 = start_supervised!({Minga.Buffer.Process, content: "base"}, id: make_ref())
      gen1_id = make_ref()

      gen1 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer1,
           editing_model: :vim,
           rendering: :disabled,
           redirect_console: false},
          id: gen1_id
        )

      assert {:ok, editor1} = GenerationSupervisor.editor_owner(gen1)

      Call.replace_state(editor1, fn s ->
        s = %{
          s
          | feedback:
              Feedback.report_remote_upgrade_required(
                %Feedback{},
                "basement",
                :version_mismatch
              )
        }

        HostsDrawerWorkflow.open(s,
          nodes: [
            {"studio", :studio@test, :connected},
            {"basement", :basement@test, :upgrade_required}
          ],
          check_status?: false
        )
        |> HostsDrawerWorkflow.focus_query()
        |> MingaEditor.Shell.Traditional.SnapshotDrawer.synchronize_filter()
      end)

      drawer_binding = snapshot_drawer_binding_for_test(editor1, true)

      filter_offer1 =
        Call.state(editor1)
        |> MingaEditor.Shell.Traditional.SnapshotDrawer.shown()
        |> Map.fetch!(:filter_offer)

      assert is_integer(filter_offer1)
      assert %KeyBinding{} = drawer_binding

      assert :accepted =
               Manager.send_render_commands(
                 manager,
                 frame_commands(30, 0, 1),
                 nil,
                 drawer_binding
               )

      send_port_data(manager, port, <<0x0A, 1::32, 30::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == drawer_binding

      stop_supervised!(gen1_id)
      _ = Call.state(manager)
      assert Call.state(manager).subscribers == []

      set_query_packet = fn offer, query ->
        <<Minga.Protocol.Opcodes.gui_action(),
          Minga.Protocol.Opcodes.gui_action_surface_action_payload(), 8, offer::64,
          byte_size("set_query")::8, "set_query", 0::64, 0::64, byte_size(query)::16,
          query::binary>>
      end

      send_port_data(manager, port, set_query_packet.(filter_offer1, "stu"))

      assert [{:minga_input, {:gui_action, {:witnessed, ^drawer_binding, _}}}] =
               Call.state(manager).pending_inputs

      buffer2 = start_supervised!({Minga.Buffer.Process, content: "fresh"}, id: make_ref())

      gen2 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer2,
           editing_model: :vim,
           rendering: :disabled,
           redirect_console: false},
          id: make_ref()
        )

      assert {:ok, editor2} = GenerationSupervisor.editor_owner(gen2)
      ctx2 = %{editor: editor2}

      # Open a replacement Hosts drawer before ACK; old filter query must be refused, not lost silently.
      Call.replace_state(editor2, fn s ->
        s = %{
          s
          | feedback:
              Feedback.report_remote_upgrade_required(
                %Feedback{},
                "basement",
                :version_mismatch
              )
        }

        HostsDrawerWorkflow.open(s,
          nodes: [
            {"studio", :studio@test, :connected},
            {"basement", :basement@test, :upgrade_required}
          ],
          check_status?: false
        )
        |> HostsDrawerWorkflow.focus_query()
        |> MingaEditor.Shell.Traditional.SnapshotDrawer.synchronize_filter()
      end)

      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 1::32>>)
      state2 = await_card_key(ctx2, 1)
      assert NoticeWorkflow.message(state2) =~ "drawer is no longer open"
      assert HostsDrawerWorkflow.shown(state2).query == ""

      # Pre-ack set_query after subscribe is also refused.
      send_port_data(manager, port, set_query_packet.(filter_offer1, "base"))
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 2::32>>)
      state2 = await_card_key(ctx2, 2)
      assert NoticeWorkflow.message(state2) =~ "drawer is no longer open"
      assert HostsDrawerWorkflow.shown(state2).query == ""

      # Once the replacement Hosts drawer is acknowledged, set_query filters normally.
      drawer_binding2 = snapshot_drawer_binding_for_test(editor2, true)

      filter_offer2 =
        state2
        |> MingaEditor.Shell.Traditional.SnapshotDrawer.shown()
        |> Map.fetch!(:filter_offer)

      assert is_integer(filter_offer2)

      assert :accepted =
               Manager.send_render_commands(
                 manager,
                 frame_commands(31, 0, 2),
                 nil,
                 drawer_binding2
               )

      send_port_data(manager, port, <<0x0A, 2::32, 31::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == drawer_binding2

      send_port_data(manager, port, set_query_packet.(filter_offer2, "bas"))
      send_port_data(manager, port, set_query_packet.(filter_offer2, "base"))
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 3::32>>)
      state2 = await_card_key(ctx2, 3)
      assert HostsDrawerWorkflow.shown(state2).query == "base"
    end

    test "surviving Manager fences native CUA Space gesture and raw Space packets until replacement keyframe ACK" do
      manager_name = unique_name()
      {manager, port} = start_connected(manager_name)
      mark_ready(manager, manager, port)

      keymap = start_supervised!({Active, name: nil}, id: make_ref())
      buffer1 = start_supervised!({Minga.Buffer.Process, content: "base"}, id: make_ref())
      gen1_id = make_ref()

      gen1 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer1,
           editing_model: :cua,
           rendering: :disabled,
           redirect_console: false},
          id: gen1_id
        )

      assert {:ok, _editor1} = GenerationSupervisor.editor_owner(gen1)

      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(30, 0, 1), nil, :unowned)

      send_port_data(manager, port, <<0x0A, 1::32, 30::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unowned

      stop_supervised!(gen1_id)
      _ = Call.state(manager)
      assert Call.state(manager).subscribers == []
      assert Call.state(manager).input_drawer == :unknown

      # Queue begin + tap Space gesture packets and a raw Space packet while the Editor is down.
      send_native_space(manager, port, [<<0>>, <<1>>])
      send_port_data(manager, port, <<0x01, ?\s::32, 0::8, 1::32>>)

      buffer2 = start_supervised!({Minga.Buffer.Process, content: "fresh"}, id: make_ref())

      gen2 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer2,
           editing_model: :cua,
           rendering: :disabled,
           redirect_console: false},
          id: make_ref()
        )

      assert {:ok, editor2} = GenerationSupervisor.editor_owner(gen2)
      ctx2 = %{editor: editor2}

      state2 = await_card_key(ctx2, 1)
      assert NoticeWorkflow.message(state2) =~ "waiting for display focus after restart"
      assert state2.interaction.native_space == nil
      assert Minga.Buffer.content(buffer1) == "base"
      assert Minga.Buffer.content(buffer2) == "fresh"

      # Pre-ack begin + tap and raw Space sent after replacement subscribe cannot capture owner or insert space.
      send_native_space(manager, port, [<<0>>, <<1>>])
      send_port_data(manager, port, <<0x01, ?\s::32, 0::8, 2::32>>)
      state2 = await_card_key(ctx2, 2)
      assert NoticeWorkflow.message(state2) =~ "waiting for display focus after restart"
      assert state2.interaction.native_space == nil
      assert Minga.Buffer.content(buffer2) == "fresh"

      # A pre-ack begin never arms a post-ack tap either.
      send_native_space(manager, port, [<<0>>])
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 3::32>>)
      state2 = await_card_key(ctx2, 3)
      assert state2.interaction.native_space == nil

      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(31, 0, 2), nil, :unowned)

      send_port_data(manager, port, <<0x0A, 2::32, 31::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unowned

      send_native_space(manager, port, [<<1>>])
      send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), 4::32>>)
      _state2 = await_card_key(ctx2, 4)
      assert Minga.Buffer.content(buffer2) == "fresh"

      # Once acknowledged, a fresh begin + tap or raw Space inserts a space normally.
      send_native_space(manager, port, [<<0>>, <<1>>])
      send_port_data(manager, port, <<0x01, ?\s::32, 0::8, 5::32>>)
      _state2 = await_card_key(ctx2, 5)
      assert Minga.Buffer.content(buffer2) == "  fresh"
    end

    test "surviving Manager refuses raw Space and colon from Vim Insert before replacement frame ACK" do
      manager_name = unique_name()
      {manager, port} = start_connected(manager_name)
      mark_ready(manager, manager, port)

      keymap = start_supervised!({Active, name: nil}, id: make_ref())
      buffer1 = start_supervised!({Minga.Buffer.Process, content: "base"}, id: make_ref())
      gen1_id = make_ref()

      gen1 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer1,
           editing_model: :vim,
           rendering: :disabled,
           redirect_console: false},
          id: gen1_id
        )

      assert {:ok, editor1} = GenerationSupervisor.editor_owner(gen1)

      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(30, 0, 1), nil, :unowned)

      send_port_data(manager, port, <<0x0A, 1::32, 30::32>>)
      _ = Call.state(manager)

      # Old document enters Vim Insert before restarting.
      send_port_data(manager, port, <<0x01, ?i::32, 0::8, 1::32>>)
      assert Minga.Editing.mode(await_card_key(%{editor: editor1}, 1)) == :insert

      stop_supervised!(gen1_id)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unknown

      buffer2 = start_supervised!({Minga.Buffer.Process, content: "fresh"}, id: make_ref())

      gen2 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer2,
           editing_model: :vim,
           rendering: :disabled,
           redirect_console: false},
          id: make_ref()
        )

      assert {:ok, editor2} = GenerationSupervisor.editor_owner(gen2)
      ctx2 = %{editor: editor2}

      # Raw Space and literal colon sent before replacement frame ACK cannot start leader or Ex.
      send_port_data(manager, port, <<0x01, ?\s::32, 0::8, 2::32>>)
      state2 = await_card_key(ctx2, 2)
      assert NoticeWorkflow.message(state2) =~ "waiting for display focus after restart"
      refute Minga.Editing.key_sequence_pending?(state2)

      send_port_data(manager, port, <<0x01, ?:::32, 0::8, 3::32>>)
      state2 = await_card_key(ctx2, 3)
      assert NoticeWorkflow.message(state2) =~ "waiting for display focus after restart"
      assert Minga.Editing.mode(state2) == :normal
      assert Minga.Buffer.content(buffer1) == "base"
      assert Minga.Buffer.content(buffer2) == "fresh"

      # After replacement ACK, colon opens Ex and an open command line accepts input even under :unknown.
      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(31, 0, 2), nil, :unowned)

      send_port_data(manager, port, <<0x0A, 2::32, 31::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unowned

      send_port_data(manager, port, <<0x01, ?:::32, 0::8, 4::32>>)
      cmd_state = await_card_key(ctx2, 4)
      assert Minga.Editing.mode(cmd_state) == :command

      typed = MingaEditor.Input.Router.dispatch(cmd_state, ?q, 0, :unknown)
      assert Minga.Editing.mode(typed) == :command
      assert typed.workspace.editing.mode_state.input == "q"

      # Reset back to Normal and verify Space starts the leader normally after ACK.
      esc = MingaEditor.Input.Router.dispatch(typed, 27, 0, :unowned)
      assert Minga.Editing.mode(esc) == :normal
      Call.replace_state(editor2, fn _ -> esc end)

      send_port_data(manager, port, <<0x01, ?\s::32, 0::8, 5::32>>)
      state2 = await_card_key(ctx2, 5)
      assert Minga.Editing.key_sequence_pending?(state2)
    end

    test "old Editor's in-flight keyframe ACK arriving after replacement subscribe cannot reopen input" do
      manager_name = unique_name()
      {manager, port} = start_connected(manager_name)
      mark_ready(manager, manager, port)

      keymap = start_supervised!({Active, name: nil}, id: make_ref())
      buffer1 = start_supervised!({Minga.Buffer.Process, content: "base"}, id: make_ref())
      Minga.Buffer.insert_text(buffer1, "!")

      gen1_id = make_ref()

      gen1 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer1,
           editing_model: :vim,
           rendering: :disabled,
           redirect_console: false},
          id: gen1_id
        )

      assert {:ok, _editor1} = GenerationSupervisor.editor_owner(gen1)

      # Leave gen1's keyframe (1, 30) in flight without acknowledging it before stopping gen1.
      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(30, 0, 1), nil, :unowned)

      stop_supervised!(gen1_id)
      _ = Call.state(manager)
      assert Call.state(manager).subscribers == []

      buffer2 = start_supervised!({Minga.Buffer.Process, content: "fresh"}, id: make_ref())
      Minga.Buffer.insert_text(buffer2, "!")
      assert Minga.Buffer.content(buffer2) == "!fresh"

      gen2 =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :gui,
           port_manager: manager,
           keymap_server: keymap,
           buffer: buffer2,
           editing_model: :vim,
           rendering: :disabled,
           redirect_console: false},
          id: make_ref()
        )

      assert {:ok, editor2} = GenerationSupervisor.editor_owner(gen2)
      ctx2 = %{editor: editor2}

      # Old Editor's ACK arrives after replacement Editor subscribed.
      send_port_data(manager, port, <<0x0A, 1::32, 30::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unknown

      # ?u is still refused until replacement Editor's own keyframe is acknowledged.
      send_port_data(manager, port, <<0x01, ?u::32, 0::8, 1::32>>)
      state2 = await_card_key(ctx2, 1)
      assert NoticeWorkflow.message(state2) =~ "not accepted"
      assert Minga.Buffer.content(buffer2) == "!fresh"

      assert :accepted =
               Manager.send_render_commands(manager, frame_commands(31, 0, 2), nil, :unowned)

      send_port_data(manager, port, <<0x0A, 2::32, 31::32>>)
      _ = Call.state(manager)
      assert Call.state(manager).input_drawer == :unowned

      send_port_data(manager, port, <<0x01, ?u::32, 0::8, 2::32>>)
      _state2 = await_card_key(ctx2, 2)
      assert Minga.Buffer.content(buffer2) == "fresh"
    end

    test "replay_pending_inputs never delivers a pre-subscribe queued key with :unowned" do
      renderer_path =
        Path.join(System.tmp_dir!(), "minga-gui-spawn-#{System.unique_integer([:positive])}")

      File.write!(renderer_path, "")
      on_exit(fn -> File.rm(renderer_path) end)

      fake_opener = fn _spec, _opts ->
        Port.open({:spawn, "cat 2>/dev/null"}, [:binary, {:packet, 4}])
      end

      manager =
        start_supervised!(
          {Manager,
           name: nil,
           backend: :gui,
           renderer_path: renderer_path,
           port_mode: :spawn,
           port_opener: fake_opener,
           port_commander: fn _port, _batch, [:nosuspend] -> true end,
           renderer_exit_timeout_ms: 0},
          id: make_ref()
        )

      port = Call.state(manager).port
      assert Call.state(manager).input_drawer == :unowned

      send_port_data(manager, port, <<0x01, ?u::32, 0::8, 1::32>>)

      assert [{:minga_input, {:key_press, ?u, 0, 1, nil, :unowned}}] =
               Call.state(manager).pending_inputs

      :ok = Manager.subscribe(manager)
      assert_receive {:minga_input, {:key_press, ?u, 0, 1, nil, :unknown}}
    end

    test "Manager-owned in_flight_frame_timeout fences a queued successor even without RendererServer timeouts" do
      name = unique_name()
      parent = self()

      commander = fn _port, batch, [:nosuspend] ->
        send(parent, {:manager_timeout_write, batch})
        true
      end

      pid =
        start_supervised!(
          {Manager,
           name: name,
           renderer_path: "/nonexistent",
           port_mode: :connected,
           port_opener: fake_port_opener(),
           port_commander: commander,
           frame_ack_timeout_ms: 25},
          id: name
        )

      assert_receive {:fake_port, fake_port}
      assert_receive {:manager_timeout_write, <<0x63, initial_epoch::32>>}
      :ok = Manager.subscribe(name)

      send_port_data(
        pid,
        fake_port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), initial_epoch)
      )

      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}}

      # Do not acknowledge the frame or report a timeout. The Manager must write the probe on its own.
      begin_frame = Minga.Protocol.Opcodes.begin_frame()
      assert :accepted = Manager.send_render_commands(name, frame_commands(10, 0, 1))
      assert_receive {:manager_timeout_write, <<^begin_frame, _::binary>>}
      assert_receive {:manager_timeout_write, <<0x63, probe_epoch::32>>}
      assert probe_epoch > initial_epoch

      # Even if a replacement Renderer queues a recovery keyframe without seeing the timeout,
      # Manager fences it until matching Ready(new_epoch).
      assert {:refused, :not_ready} =
               Manager.send_render_commands(name, frame_commands(11, 0, 2))

      refute_received {:manager_timeout_write, <<0x63, _::32>>}
      refute Manager.ready?(name)

      send_port_data(
        pid,
        fake_port,
        ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), probe_epoch)
      )

      assert Manager.ready?(name)
      assert_receive {:minga_input, {:ready, 80, 24, 0, :in_place_reset}}
      assert :accepted = Manager.send_render_commands(name, frame_commands(12, 0, 3))
    end
  end

  defp start_manager(name) do
    start_supervised!({Manager, name: name, renderer_path: "/nonexistent"}, id: name)
  end

  describe "acknowledged actions on sidebar surface 7" do
    test "stock Sessions reappears with a fresh offer after an independent extension withdraws" do
      {pid, port, state, origin} = sidebar_connection()
      stock = state |> Sessions.open(saved_sessions: []) |> View.capture()
      {stock, first_offer} = admit_sidebar_frame(pid, port, stock, {7, 41, 0})
      delayed_close = sidebar_packet(first_offer, "close", 0)

      publish_sidebar(origin, ["A"])

      assert :ok =
               InvocationContext.with_publication(origin.source, origin, fn ->
                 Sidebar.focus(origin.source, "outline")
               end)

      {extension, extension_offer} =
        admit_sidebar_frame(pid, port, View.capture(stock), {7, 42, 41})

      assert Sessions.state(extension).visible?
      assert dispatch_sidebar_packet(pid, port, extension, delayed_close) == extension

      withdrawn =
        dispatch_sidebar_packet(pid, port, extension, sidebar_packet(extension_offer, "close", 0))

      {restored, fresh_offer} = admit_sidebar_frame(pid, port, withdrawn, {7, 43, 42})
      refute fresh_offer == first_offer
      assert %{provider: :sessions} = restored.extension_surfaces.displayed_sidebar_offer
      assert dispatch_sidebar_packet(pid, port, restored, delayed_close) == restored

      closed =
        dispatch_sidebar_packet(pid, port, restored, sidebar_packet(fresh_offer, "close", 0))

      refute Sessions.state(closed).visible?
    end

    test "a stock filter query reaches the editor from a connected frontend" do
      {manager, port} = start_connected(unique_name())
      mark_ready(manager, manager, port)

      generation =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :headless,
           port_manager: manager,
           rendering: :disabled,
           redirect_console: false}
        )

      assert {:ok, editor} = GenerationSupervisor.editor_owner(generation)
      ctx = %{editor: editor}

      Call.replace_state(editor, fn state ->
        state
        |> Sessions.open(saved_sessions: [])
        |> Sessions.run(:sessions_filter, saved_sessions: [])
      end)

      offer = write_sidebar_frame(manager, EditorCase.editor_state(ctx), {7, 41, 0})
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)

      EditorCase.wait_until(ctx, fn state ->
        match?(
          %{provider: :sessions, offer: ^offer},
          state.extension_surfaces.displayed_sidebar_offer
        )
      end)

      send_port_data(manager, port, sidebar_query_packet(offer, "sidebar-probe"))

      state =
        EditorCase.wait_until(ctx, fn state ->
          Sessions.state(state).query == "sidebar-probe"
        end)

      assert %{empty: %{title: ~s(No sessions match "sidebar-probe".)}} =
               state
               |> FrameIntent.from_editor_state()
               |> Map.fetch!(:sessions_sidebar_slice)
               |> SessionsSidebarBuilder.build_from_slice(saved_sessions: [])
    end

    for {surface, other, focused_bits, other_bits} <-
          [
            {:rail, :card, {false, true}, {true, false}},
            {:card, :rail, {true, false}, {false, true}}
          ] do
      @tag :native_focus_return
      test "rapid native Escape on an acknowledged #{surface} retains focus while cancelling, then returns" do
        {manager, port, ctx, origin} = start_native_focus_editor()
        surface = unquote(surface)
        other = unquote(other)
        focused_bits = unquote(focused_bits)
        other_bits = unquote(other_bits)
        offer = publish_colliding_focus_surfaces(ctx.editor, origin)
        write_native_focus_frame(manager, EditorCase.editor_state(ctx), {7, 41, 0})
        send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
        await_native_focus_ack(ctx, offer)

        native_focus_packet(manager, port, surface, :enter, offer)
        card_key(manager, port, ?", 1)
        state = await_card_key(ctx, 1)
        assert state.workspace.editing.mode_state.pending == :register
        assert focus_frame(state, offer) == {1, focused_bits}

        observer = self()
        wait = park_card_input(ctx.editor)
        card_key(manager, port, 27, 2)
        await_parked_card_keys(ctx, wait, 1)

        Call.replace_state(ctx.editor, fn state ->
          Ordered.enqueue_action(state, fn intermediate ->
            send(observer, {:first_escape, intermediate})

            intermediate
          end)
        end)

        card_key(manager, port, 27, 3)
        await_parked_card_keys(ctx, wait, 3)

        state = EditorCase.editor_state(ctx)
        assert focus_frame(state, offer) == {1, focused_bits}

        send(ctx.editor, {:ordered_input_timeout, wait})
        assert_receive {:first_escape, intermediate}
        assert intermediate.workspace.editing.mode_state.pending == nil
        assert focus_frame(intermediate, offer) == {2, focused_bits}
        emit_focus_result(intermediate, 42, 2)
        send_port_data(manager, port, <<0x0A, 7::32, 42::32>>)

        state = await_card_key(ctx, 3)
        assert focus_frame(state, offer) == {3, {false, false}}
        emit_focus_result(state, 43, 3)
        send_port_data(manager, port, <<0x0A, 7::32, 43::32>>)
        assert %{visible?: true} = Sidebar.get(origin.host, "outline")
        refute_received {:sidebar_action, _, _}
        refute_received {:card_action, _, _}

        native_focus_packet(manager, port, surface, :leave, offer)
        native_focus_packet(manager, port, surface, :enter, offer)
        wait = park_card_input(ctx.editor)
        card_key(manager, port, 27, 4)
        await_parked_card_keys(ctx, wait, 1)

        # Same number, different surface. A teardown of the previous class must
        # not clear the current one, and its queued Escape cannot release it.
        native_focus_packet(manager, port, other, :enter, offer)
        native_focus_packet(manager, port, surface, :leave, offer)
        send(ctx.editor, {:ordered_input_timeout, wait})
        state = await_card_key(ctx, 4)
        assert focus_frame(state, offer) == {4, other_bits}

        card_key(manager, port, ?r, 5)
        await_card_key(ctx, 5)

        assert_native_refresh(other)

        wait = park_card_input(ctx.editor)
        card_key(manager, port, 27, 6)
        await_parked_card_keys(ctx, wait, 1)
        native_focus_packet(manager, port, other, :leave, offer)
        native_focus_packet(manager, port, other, :enter, offer)
        send(ctx.editor, {:ordered_input_timeout, wait})
        assert focus_frame(await_card_key(ctx, 6), offer) == {6, other_bits}

        card_key(manager, port, ?r, 7)
        await_card_key(ctx, 7)
        assert_native_refresh(other)
      end

      @tag :native_focus_return
      test "native Escape clears a Normal count and named register on a focused #{surface}" do
        {manager, port, ctx, origin} = start_native_focus_editor()
        surface = unquote(surface)
        focused_bits = unquote(focused_bits)
        offer = publish_colliding_focus_surfaces(ctx.editor, origin)
        write_native_focus_frame(manager, EditorCase.editor_state(ctx), {7, 41, 0})
        send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
        await_native_focus_ack(ctx, offer)

        native_focus_packet(manager, port, surface, :enter, offer)
        card_key(manager, port, ?3, 1)
        state = await_card_key(ctx, 1)
        buffer = state.workspace.buffers.active
        assert state.workspace.editing.mode_state.count == 3
        assert MingaEditor.Editing.active_register(state) == ""

        card_key(manager, port, 27, 2)
        state = await_card_key(ctx, 2)
        assert state.workspace.editing.mode_state.count == nil
        assert focus_frame(state, offer) == {2, focused_bits}
        assert Minga.Buffer.content(buffer) == "document"

        card_key(manager, port, 27, 3)
        state = await_card_key(ctx, 3)
        assert focus_frame(state, offer) == {3, {false, false}}
        card_key(manager, port, ?x, 4)
        await_card_key(ctx, 4)
        assert Minga.Buffer.content(buffer) == "ocument"

        native_focus_packet(manager, port, surface, :leave, offer)
        native_focus_packet(manager, port, surface, :enter, offer)
        card_key(manager, port, ?", 5)
        card_key(manager, port, ?a, 6)
        state = await_card_key(ctx, 6)
        assert state.workspace.editing.mode_state.count == nil
        assert state.workspace.editing.mode_state.pending == nil
        assert MingaEditor.Editing.active_register(state) == "a"

        card_key(manager, port, 27, 7)
        state = await_card_key(ctx, 7)
        assert MingaEditor.Editing.active_register(state) == ""
        assert focus_frame(state, offer) == {7, focused_bits}
        assert Minga.Buffer.content(buffer) == "ocument"

        card_key(manager, port, 27, 8)
        state = await_card_key(ctx, 8)
        assert focus_frame(state, offer) == {8, {false, false}}
        card_key(manager, port, ?x, 9)
        state = await_card_key(ctx, 9)
        assert Minga.Buffer.content(buffer) == "cument"
        assert MingaEditor.State.Registers.get(state.workspace.editing.reg, "a") == nil
        refute_received {:sidebar_action, _, _}
        refute_received {:card_action, _, _}
      end
    end

    for {model, leader_phase, first_key} <-
          [{:vim, <<1>>, {?h, 2}}, {:cua, <<4, ?h::32, 0>>, nil}] do
      @tag :native_focus_return
      test "native Space on a rail uses the scoped keymap instead of typing behind it in #{model}" do
        {manager, port, ctx, origin} = start_native_focus_editor(unquote(model))
        offer = publish_colliding_focus_surfaces(ctx.editor, origin)
        write_native_focus_frame(manager, EditorCase.editor_state(ctx), {7, 41, 0})
        send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
        state = await_native_focus_ack(ctx, offer)
        buffer = state.workspace.buffers.active

        native_focus_packet(manager, port, :rail, :enter, offer)
        card_key(manager, port, ?g, 1)
        native_rail_space(manager, port, <<0>>)
        native_rail_space(manager, port, <<1>>)
        assert_receive {:sidebar_action, "refresh", %{control_value: "Rail"}}
        refute_received {:sidebar_action, _, _}
        assert Minga.Buffer.content(buffer) == "document"

        native_rail_space(manager, port, <<0>>)
        native_rail_space(manager, port, unquote(leader_phase))

        case unquote(first_key) do
          {key, seq} -> card_key(manager, port, key, seq)
          nil -> :ok
        end

        EditorCase.wait_until(ctx, fn state ->
          state.shell_runtime.state.whichkey.prefix_keys == ["SPC", "h"]
        end)

        card_key(manager, port, ?k, 3)
        state = await_card_key(ctx, 3)
        assert state.workspace.editing.mode_state.describe_key != nil
        card_key(manager, port, ?r, 4)
        state = await_card_key(ctx, 4)
        assert Minga.Buffer.content(state.workspace.buffers.active) =~ "Description: Refresh rail"
        assert Minga.Buffer.content(buffer) == "document"
        assert NativeFocus.focused?(state, :rail, offer)
        refute_received {:sidebar_action, _, _}

        card_key(manager, port, ?r, 5)
        await_card_key(ctx, 5)
        assert_receive {:sidebar_action, "refresh", %{control_value: "Rail"}}
        refute_received {:sidebar_action, _, _}
      end
    end

    @tag :native_focus_return
    test "an entered rail retires card authority before ACK and cannot bind the Sessions provider" do
      {manager, port, ctx, origin} = start_native_focus_editor()
      offer = publish_colliding_focus_surfaces(ctx.editor, origin)

      # Present the card alone before admitting the rail carrying the same number.
      write_card_frame(manager, ctx.editor, {7, 41, 0})
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
      await_card_ack(ctx, offer)
      native_focus_packet(manager, port, :card, :enter, offer)
      card_key(manager, port, ?r, 1)
      assert_receive {:card_action, "refresh", "A"}

      wait = park_card_input(ctx.editor)
      card_key(manager, port, ?r, 2)
      await_parked_card_keys(ctx, wait, 1)

      write_native_focus_frame(manager, EditorCase.editor_state(ctx), {7, 42, 41})
      native_focus_packet(manager, port, :rail, :enter, offer)
      card_key(manager, port, ?r, 3)
      await_parked_card_keys(ctx, wait, 2)
      send(ctx.editor, {:ordered_input_timeout, wait})
      state = await_card_key(ctx, 3)
      assert state.workspace.editing.mode_state.pending == nil
      refute_received {:card_action, _, _}
      refute_received {:sidebar_action, _, _}

      send_port_data(manager, port, <<0x0A, 8::32, 42::32>>)
      wait = park_card_input(ctx.editor)
      card_key(manager, port, ?r, 4)
      card_key(manager, port, 27, 5)
      await_parked_card_keys(ctx, wait, 2)
      send_port_data(manager, port, <<0x0A, 7::32, 42::32>>)
      await_native_focus_ack(ctx, offer)
      send(ctx.editor, {:ordered_input_timeout, wait})
      state = await_card_key(ctx, 5)
      assert focus_frame(state, offer) == {5, {false, true}}
      refute_received {:sidebar_action, _, _}

      card_key(manager, port, ?r, 6)
      assert_receive {:sidebar_action, "refresh", %{control_value: "Rail"}}
      await_card_key(ctx, 6)

      InvocationContext.with_publication(origin.source, origin, fn ->
        assert :ok = Sidebar.set_visible(origin.source, "outline", false)
      end)

      state =
        Call.replace_state(ctx.editor, fn state ->
          state |> View.capture() |> Sessions.open(saved_sessions: [])
        end)

      %{offer: sessions_offer} =
        sessions =
        state
        |> FrameIntent.from_editor_state()
        |> Map.fetch!(:sessions_sidebar_slice)
        |> SessionsSidebarBuilder.build_from_slice(saved_sessions: [])

      {bytes, _cache} = StructuredListEncoder.encode([sessions], %Caches{})

      packets =
        [Protocol.encode_begin_frame(43, 42, 7) | bytes] ++ [Protocol.encode_commit_frame(43)]

      assert :accepted =
               Manager.send_render_commands(
                 manager,
                 packets,
                 PanelOffers.with_sessions_binding(PanelOffers.frame_binding(state), [sessions]),
                 :unchanged
               )

      send_port_data(manager, port, <<0x0A, 7::32, 43::32>>)

      EditorCase.wait_until(
        ctx,
        &match?(
          %{provider: :sessions, offer: ^sessions_offer},
          &1.extension_surfaces.displayed_sidebar_offer
        )
      )

      assert :ok =
               Active.bind(
                 state.interaction.keymap_server,
                 {:sessions_sidebar, :normal},
                 "r",
                 :find_file,
                 "Find file from Sessions"
               )

      native_focus_packet(manager, port, :rail, :enter, sessions_offer)
      card_key(manager, port, ?r, 7)
      state = await_card_key(ctx, 7)
      assert MingaEditor.FocusOwner.exclusive_modal(state) == :picker
      refute match?({:rail, _, _}, NativeFocus.occurrence(state))
      refute_received {:sidebar_action, _, _}
      refute_received {:card_action, _, _}

      card_key(manager, port, 27, 8)
      state = await_card_key(ctx, 8)
      assert Map.has_key?(state.extension_surfaces.displayed_panel_offers, offer)
      assert MingaEditor.FocusOwner.exclusive_modal(state) == :none
      native_focus_packet(manager, port, :card, :enter, offer)
      card_key(manager, port, ?r, 9)
      state = await_card_key(ctx, 9)
      assert {{:card, ^offer, _}, _} = state.extension_surfaces.native_focus
      assert MingaEditor.FocusOwner.exclusive_modal(state) == :none
      assert_receive {:card_action, "refresh", "A"}

      native_focus_packet(manager, port, :card, :leave, offer)
      wait = park_card_input(ctx.editor)
      publish_semantic_card(origin, "B2")
      pending_offer = write_card_frame(manager, ctx.editor, {7, 44, 43})["B2"]
      native_focus_packet(manager, port, :card, :enter, pending_offer)
      card_key(manager, port, ?r, 10)
      state = await_parked_card_keys(ctx, wait, 1)

      assert %{scope: {:semantic_panel, "status"}, witness: nil} =
               ShortcutInput.capture_key(state, {?r, 0})

      native_focus_packet(manager, port, :card, :leave, pending_offer)

      # A physical card observation without a known scope still cannot become a Sessions key.
      unknown_offer = pending_offer + 10_000
      native_focus_packet(manager, port, :card, :enter, unknown_offer)
      card_key(manager, port, ?r, 11)
      state = await_parked_card_keys(ctx, wait, 2)

      assert {:unbound_card, {:card, ^unknown_offer, _}} =
               ShortcutInput.capture_key(state, {?r, 0})

      native_focus_packet(manager, port, :card, :leave, unknown_offer)
      EditorCase.wait_until(ctx, &(NativeFocus.occurrence(&1) == nil))
      send(ctx.editor, {:ordered_input_timeout, wait})

      state = await_card_key(ctx, 11)
      refute Map.has_key?(state.extension_surfaces.displayed_panel_offers, pending_offer)
      assert state.workspace.editing.mode_state.pending == nil
      assert MingaEditor.FocusOwner.exclusive_modal(state) == :none
      refute_received {:card_action, _, _}
      refute_received {:sidebar_action, _, _}

      card_key(manager, port, ?r, 12)
      assert MingaEditor.FocusOwner.exclusive_modal(await_card_key(ctx, 12)) == :picker
    end

    @tag :native_focus_return
    test "a focused card dispatches its shortcut while the Tasks drawer stays open" do
      {manager, port, ctx, origin} = start_native_focus_editor()
      publish_card_pair(origin)
      offer = write_card_frame(manager, ctx.editor, {7, 41, 0})["A"]
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
      await_card_ack(ctx, offer)

      state =
        Call.replace_state(ctx.editor, &MingaEditor.Shell.Traditional.TasksDrawerWorkflow.open/1)

      assert MingaEditor.Shell.Traditional.TasksDrawerWorkflow.focused?(state)
      native_focus_packet(manager, port, :card, :enter, offer)
      card_key(manager, port, ?r, 1)

      state = await_card_key(ctx, 1)
      assert NativeFocus.focused?(state, :card, offer)
      assert MingaEditor.Shell.Traditional.TasksDrawerWorkflow.focused?(state)
      assert_receive {:card_action, "refresh", "A"}
      refute_received {:card_action, _, _}
    end

    @tag :native_focus_return
    test "Control-G cancels a focused card shortcut sequence before its suffix arrives" do
      {manager, port, ctx, origin} = start_native_focus_editor()
      publish_card_pair(origin)
      offer = write_card_frame(manager, ctx.editor, {7, 41, 0})["A"]
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
      state = await_card_ack(ctx, offer)
      keymap = state.interaction.keymap_server
      scope = {{:panel, "status"}, :normal}
      assert :ok = Active.bind(keymap, scope, "g x", :ordinary_refresh, "Refresh card")
      native_focus_packet(manager, port, :card, :enter, offer)

      card_key(manager, port, ?g, 1)
      assert await_card_key(ctx, 1).interaction.extension_shortcut_prefix != nil
      card_key(manager, port, ?g, 2, MingaEditor.Input.mod_ctrl())
      assert await_card_key(ctx, 2).interaction.extension_shortcut_prefix == nil
      card_key(manager, port, ?x, 3)
      await_card_key(ctx, 3)
      refute_received {:card_action, _, _}

      card_key(manager, port, ?g, 4)
      card_key(manager, port, ?x, 5)
      await_card_key(ctx, 5)
      assert_receive {:card_action, "refresh", "A"}
    end

    @tag :native_focus_return
    test "an unmatched focused Help suffix cannot restart a root binding" do
      {manager, port, ctx, origin} = start_native_focus_editor()
      publish_card_pair(origin)
      offer = write_card_frame(manager, ctx.editor, {7, 41, 0})["A"]
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
      state = await_card_ack(ctx, offer)
      keymap = state.interaction.keymap_server
      scope = {{:panel, "status"}, :normal}
      assert :ok = Active.bind(keymap, scope, "g q", :ordinary_refresh, "Refresh card")
      native_focus_packet(manager, port, :card, :enter, offer)
      EditorCase.wait_until(ctx, &NativeFocus.focused?(&1, :card, offer))

      card_key(manager, port, ?g, 1)
      card_key(manager, port, ?r, 2)
      await_card_key(ctx, 2)
      refute_received {:card_action, _, _}

      state = Call.replace_state(ctx.editor, &MingaEditor.Input.WhichKey.open/1)
      assert state.shell_runtime.state.whichkey.extension_scope != nil
      card_key(manager, port, ?g, 3)
      assert await_card_key(ctx, 3).shell_runtime.state.whichkey.parents != []
      card_key(manager, port, ?r, 4)
      assert await_card_key(ctx, 4).shell_runtime.state.whichkey.node == nil
      refute_received {:card_action, _, _}

      card_key(manager, port, ?r, 5)
      await_card_key(ctx, 5)
      assert_receive {:card_action, "refresh", "A"}
    end

    @tag :native_focus_return
    test "Escape from a trusted config right sidebar restores editing without closing it" do
      {manager, port, ctx, origin} = start_native_focus_editor()

      assert :ok =
               Sidebar.register(origin.host, :config,
                 id: "outline",
                 display_name: "Outline",
                 placement: :right
               )

      assert :ok =
               Sidebar.publish_snapshot(origin.host, :config, "outline", %{
                 rows: [%{id: "row", text: "Row"}]
               })

      assert :ok = Sidebar.focus(origin.host, :config, "outline")

      state = Call.replace_state(ctx.editor, &View.capture/1)
      rail = View.right_frame(state)
      emit_focus_result(state, 41, 0)
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)

      EditorCase.wait_until(
        ctx,
        &MingaEditor.Extension.Sidebar.Offers.extension_offer?(&1, rail.offer)
      )

      native_focus_packet(manager, port, :rail, :enter, rail.offer)
      card_key(manager, port, 27, 1)
      state = await_card_key(ctx, 1)
      emit_focus_result(state, 42, 1)
      send_port_data(manager, port, <<0x0A, 7::32, 42::32>>)
      native_focus_packet(manager, port, :rail, :leave, rail.offer)
      card_key(manager, port, ?r, 2)
      card_key(manager, port, ?X, 3)
      state = await_card_key(ctx, 3)

      assert Minga.Buffer.content(state.workspace.buffers.active) == "Xocument"

      assert %{visible?: true, source: :config, placement: :right} =
               Sidebar.get(origin.host, "outline")
    end

    @tag :native_focus_return
    test "native rail Escape restores document q and r even with a legacy-selected rail" do
      {manager, port, ctx, origin} = start_native_focus_editor()
      offer = publish_colliding_focus_surfaces(ctx.editor, origin, focus_rail?: true)
      write_native_focus_frame(manager, EditorCase.editor_state(ctx), {7, 41, 0})
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
      state = await_native_focus_ack(ctx, offer)
      assert %{focused?: true} = Sidebar.active_in_editor(state)

      native_focus_packet(manager, port, :rail, :enter, offer)
      card_key(manager, port, 27, 1)
      card_key(manager, port, ?q, 2)
      state = await_card_key(ctx, 2)
      assert state.workspace.editing.mode_state.pending == :macro_register
      assert focus_frame(state, offer) == {2, {false, false}}
      refute_received {:sidebar_action, _, _}

      card_key(manager, port, 27, 3)
      card_key(manager, port, ?r, 4)
      state = await_card_key(ctx, 4)
      assert state.workspace.editing.mode_state.pending == :replace
      card_key(manager, port, ?X, 5)
      state = await_card_key(ctx, 5)
      assert Minga.Buffer.content(state.workspace.buffers.active) == "Xocument"
      refute_received {:sidebar_action, _, _}

      InvocationContext.with_publication(origin.source, origin, fn ->
        assert :ok = Sidebar.focus(origin.source, "outline")
      end)

      EditorCase.wait_until(ctx, &(Offers.keyboard_witness(&1) != nil))
      card_key(manager, port, ?r, 6)
      await_card_key(ctx, 6)
      assert_received {:sidebar_action, "refresh", %{control_value: "Rail"}}
      refute_received {:sidebar_action, _, _}
    end

    @tag :native_focus_return
    test "old rail Space cannot edit the CUA document before native Escape return" do
      {manager, port, ctx, origin} = start_native_focus_editor(:cua)
      offer = publish_colliding_focus_surfaces(ctx.editor, origin)
      write_native_focus_frame(manager, EditorCase.editor_state(ctx), {7, 41, 0})
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
      state = await_native_focus_ack(ctx, offer)
      buffer = state.workspace.buffers.active

      native_focus_packet(manager, port, :rail, :enter, offer)
      send_native_space(manager, port, [<<0>>])
      input_barrier(manager, port, 1)
      assert await_card_key(ctx, 1).interaction.native_space.phase == :pending
      assert Minga.Buffer.content(buffer) == "document"

      card_key(manager, port, 27, 2)
      # No frame for the Escape result has reached GTK. Its old physical press,
      # a duplicate enter, and the other surface's same-number leave cannot hand off.
      send_native_space(manager, port, [<<2>>, <<3>>, <<1>>])
      native_focus_packet(manager, port, :card, :leave, offer)
      native_focus_packet(manager, port, :rail, :enter, offer)
      send_native_space(manager, port, [<<0>>, <<1>>, <<0>>, <<2>>, <<3>>, <<5>>])
      input_barrier(manager, port, 3)
      state = await_card_key(ctx, 3)
      assert focus_frame(state, offer) == {3, {false, false}}
      assert ShortcutInput.help_context(state) == nil
      assert Minga.Buffer.content(buffer) == "document"

      # Even if the exact leave arrives before Ordered drains, a Begin
      # admitted during the gap is not a document press.
      wait = park_card_input(ctx.editor)
      send_native_space(manager, port, [<<0>>, <<1>>])
      await_parked_card_keys(ctx, wait, 2)
      native_focus_packet(manager, port, :rail, :leave, offer)
      EditorCase.wait_until(ctx, &(NativeFocus.space_owner(&1) != :blocked))
      send(ctx.editor, {:ordered_input_timeout, wait})
      input_barrier(manager, port, 4)
      await_card_key(ctx, 4)
      assert Minga.Buffer.content(buffer) == "document"

      send_native_space(manager, port, [<<0>>, <<1>>])
      input_barrier(manager, port, 5)
      await_card_key(ctx, 5)
      assert Minga.Buffer.content(buffer) == " document"

      # Ordered can also see both presses before Escape has released focus.
      # The admitted rail Begin must still be rejected when it drains after Escape.
      native_focus_packet(manager, port, :rail, :enter, offer)
      EditorCase.wait_until(ctx, &NativeFocus.focused?(&1, :rail, offer))
      wait = park_card_input(ctx.editor)
      card_key(manager, port, 27, 6)
      send_native_space(manager, port, [<<0>>, <<1>>])
      await_parked_card_keys(ctx, wait, 3)
      send(ctx.editor, {:ordered_input_timeout, wait})
      input_barrier(manager, port, 7)
      state = await_card_key(ctx, 7)
      assert focus_frame(state, offer) == {7, {false, false}}
      assert Minga.Buffer.content(buffer) == " document"
      refute_received {:sidebar_action, _, _}
    end

    @tag :native_focus_return
    test "focused CUA Space repeats stay off the document while fresh rail and document input work" do
      {manager, port, ctx, origin} = start_native_focus_editor(:cua)
      offer = publish_colliding_focus_surfaces(ctx.editor, origin)
      write_native_focus_frame(manager, EditorCase.editor_state(ctx), {7, 41, 0})
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
      state = await_native_focus_ack(ctx, offer)
      buffer = state.workspace.buffers.active

      native_focus_packet(manager, port, :rail, :enter, offer)
      send_native_space(manager, port, [<<0>>, <<2>>])
      input_barrier(manager, port, 1)
      assert await_card_key(ctx, 1).interaction.native_space.phase == :repeating
      assert Minga.Buffer.content(buffer) == "document"

      send_native_space(manager, port, [<<3>>, <<5>>])
      input_barrier(manager, port, 2)
      await_card_key(ctx, 2)
      assert Minga.Buffer.content(buffer) == "document"

      card_key(manager, port, ?r, 3)
      await_card_key(ctx, 3)
      assert_receive {:sidebar_action, "refresh", %{control_value: "Rail"}}
      refute_received {:sidebar_action, _, _}

      send_native_space(manager, port, [<<0>>, <<2>>])
      card_key(manager, port, 27, 4)
      send_native_space(manager, port, [<<3>>, <<5>>])
      input_barrier(manager, port, 5)
      state = await_card_key(ctx, 5)
      assert focus_frame(state, offer) == {5, {false, false}}
      assert Minga.Buffer.content(buffer) == "document"

      native_focus_packet(manager, port, :rail, :leave, offer)
      send_native_space(manager, port, [<<0>>, <<2>>, <<3>>, <<5>>])
      input_barrier(manager, port, 6)
      await_card_key(ctx, 6)
      assert Minga.Buffer.content(buffer) == "   document"
      refute_received {:sidebar_action, _, _}
    end

    @tag :native_focus_return
    test "raw Shift-Space cannot type in CUA behind a reported rail but types after leave" do
      {manager, port, ctx, origin} = start_native_focus_editor(:cua)
      offer = publish_colliding_focus_surfaces(ctx.editor, origin)
      write_native_focus_frame(manager, EditorCase.editor_state(ctx), {7, 41, 0})
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
      state = await_native_focus_ack(ctx, offer)
      buffer = state.workspace.buffers.active

      native_focus_packet(manager, port, :rail, :enter, offer)
      card_key(manager, port, ?\s, 1, 1)
      await_card_key(ctx, 1)
      assert Minga.Buffer.content(buffer) == "document"

      card_key(manager, port, ?g, 2)
      send_native_space(manager, port, [<<0>>, <<1>>])
      assert_receive {:sidebar_action, "refresh", %{control_value: "Rail"}}
      refute_received {:sidebar_action, _, _}

      card_key(manager, port, 27, 3)
      await_card_key(ctx, 3)
      card_key(manager, port, ?\s, 4, 1)
      await_card_key(ctx, 4)
      assert Minga.Buffer.content(buffer) == "document"

      wait = park_card_input(ctx.editor)
      card_key(manager, port, ?\s, 5, 1)
      await_parked_card_keys(ctx, wait, 1)
      native_focus_packet(manager, port, :rail, :leave, offer)
      EditorCase.wait_until(ctx, &(NativeFocus.space_owner(&1) != :blocked))
      send(ctx.editor, {:ordered_input_timeout, wait})
      await_card_key(ctx, 5)
      assert Minga.Buffer.content(buffer) == "document"

      card_key(manager, port, ?\s, 6, 1)
      await_card_key(ctx, 6)
      assert Minga.Buffer.content(buffer) == " document"
      refute_received {:sidebar_action, _, _}
    end

    @tag :native_focus_return
    test "Space cannot reach a programmatically covered rail's picker until native leave" do
      {manager, port, ctx, origin} = start_native_focus_editor(:cua)
      offer = publish_colliding_focus_surfaces(ctx.editor, origin)
      write_native_focus_frame(manager, EditorCase.editor_state(ctx), {7, 41, 0})
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
      state = await_native_focus_ack(ctx, offer)
      buffer = state.workspace.buffers.active

      native_focus_packet(manager, port, :rail, :enter, offer)
      send_native_space(manager, port, [<<0>>])
      input_barrier(manager, port, 1)
      assert await_card_key(ctx, 1).interaction.native_space.phase == :pending

      state = Call.replace_state(ctx.editor, &MingaEditor.Commands.execute(&1, :find_file))
      assert MingaEditor.FocusOwner.exclusive_modal(state) == :picker
      query = EditorCase.picker_state(ctx).query

      send_native_space(manager, port, [<<1>>, <<0>>, <<4, ?a::32, 0>>, <<0>>, <<2>>, <<3>>])
      input_barrier(manager, port, 2)
      state = await_card_key(ctx, 2)
      refute NativeFocus.focused?(state, :rail, offer)
      assert ShortcutInput.help_context(state) == nil
      assert EditorCase.picker_state(ctx).query == query
      assert Minga.Buffer.content(buffer) == "document"

      native_focus_packet(manager, port, :rail, :leave, offer)
      send_native_space(manager, port, [<<0>>, <<4, ?a::32, 0>>])
      card_key(manager, port, ?\s, 3)
      await_card_key(ctx, 3)
      assert EditorCase.picker_state(ctx).query == query <> " a "
      assert Minga.Buffer.content(buffer) == "document"
      refute_received {:sidebar_action, _, _}
    end

    @tag :native_focus_return
    test "parked Space cannot move to a replacement rail or a refocus of the same offer" do
      {manager, port, ctx, origin} = start_native_focus_editor(:cua)
      offer = publish_colliding_focus_surfaces(ctx.editor, origin)
      write_native_focus_frame(manager, EditorCase.editor_state(ctx), {7, 41, 0})
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
      state = await_native_focus_ack(ctx, offer)
      buffer = state.workspace.buffers.active

      native_focus_packet(manager, port, :rail, :enter, offer)
      card_key(manager, port, 27, 1)
      await_card_key(ctx, 1)
      wait = park_card_input(ctx.editor)
      send_native_space(manager, port, [<<0>>, <<4, ?r::32, 0>>])
      await_parked_card_keys(ctx, wait, 2)

      publish_sidebar(origin, ["Different row"], "New rail", notify_on_close?: true)
      state = Call.replace_state(ctx.editor, &View.capture/1)
      replacement = state.extension_surfaces.sidebar_view.offer
      refute replacement == offer
      write_native_focus_frame(manager, state, {7, 42, 41})
      native_focus_packet(manager, port, :rail, :enter, replacement)
      native_focus_packet(manager, port, :rail, :leave, offer)
      send_port_data(manager, port, <<0x0A, 7::32, 42::32>>)

      EditorCase.wait_until(ctx, fn state ->
        match?({:rail, ^replacement, _}, NativeFocus.occurrence(state))
      end)

      send(ctx.editor, {:ordered_input_timeout, wait})
      input_barrier(manager, port, 2)
      await_card_key(ctx, 2)
      refute_received {:sidebar_action, _, _}
      assert Minga.Buffer.content(buffer) == "document"

      native_focus_packet(manager, port, :rail, :enter, replacement)
      send_native_space(manager, port, [<<0>>, <<4, ?r::32, 0>>])
      assert_receive {:sidebar_action, "refresh", %{control_value: "New rail"}}
      refute_received {:sidebar_action, _, _}

      input_barrier(manager, port, 3)
      state = await_card_key(ctx, 3)
      old_occurrence = NativeFocus.occurrence(state)
      wait = park_card_input(ctx.editor)
      send_native_space(manager, port, [<<0>>, <<4, ?r::32, 0>>])
      await_parked_card_keys(ctx, wait, 2)
      native_focus_packet(manager, port, :rail, :leave, replacement)
      native_focus_packet(manager, port, :rail, :enter, replacement)

      EditorCase.wait_until(ctx, fn state ->
        current = NativeFocus.occurrence(state)
        match?({:rail, ^replacement, _}, current) and current != old_occurrence
      end)

      send(ctx.editor, {:ordered_input_timeout, wait})
      input_barrier(manager, port, 4)
      await_card_key(ctx, 4)
      refute_received {:sidebar_action, _, _}
      assert Minga.Buffer.content(buffer) == "document"

      card_key(manager, port, ?g, 5)
      send_native_space(manager, port, [<<0>>, <<1>>])
      assert_receive {:sidebar_action, "refresh", %{control_value: "New rail"}}
      refute_received {:sidebar_action, _, _}
    end

    test "physical sidebar input uses the exact Manager ACK and cannot acquire it while queued" do
      {manager, port} = start_connected(unique_name())
      mark_ready(manager, manager, port)
      keymap = start_supervised!({Active, name: nil})

      generation =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :headless,
           port_manager: manager,
           keymap_server: keymap,
           rendering: :disabled,
           redirect_console: false}
        )

      assert {:ok, editor} = GenerationSupervisor.editor_owner(generation)
      ctx = %{editor: editor}
      state = EditorCase.editor_state(ctx)
      origin = publication_origin(state.extension_surfaces.panel_publication)
      mode = {{:sidebar, "outline"}, :normal}

      assert {:ok, regular, focused} =
               ExtensionShortcuts.compile([
                 {mode, "r", :outline_refresh, "Refresh outline", [sidebar_action: "refresh"]}
               ])

      assert :ok = Active.register_extension_bindings(keymap, origin.source, regular, focused)
      publish_sidebar(origin, ["A"], "A")

      assert :ok =
               InvocationContext.with_publication(origin.source, origin, fn ->
                 Sidebar.focus(origin.source, "outline")
               end)

      current = Call.replace_state(editor, &View.capture/1)
      first_offer = write_sidebar_frame(manager, current, {7, 41, 0})
      send_port_data(manager, port, <<0x0A, 7::32, 41::32>>)
      EditorCase.wait_until(ctx, &(Offers.keyboard_witness(&1) != nil))

      send_port_data(manager, port, <<0x01, ?r::32, 0::8, 1::32>>)
      assert_receive {:sidebar_action, "refresh", %{sidebar_id: "outline", control_value: "A"}}

      publish_sidebar(origin, ["B"], "B")
      staged = Call.replace_state(editor, &View.capture/1)
      replacement_offer = write_sidebar_frame(manager, staged, {7, 42, 41})
      refute replacement_offer == first_offer

      for {ack, seq} <- [{nil, 2}, {{8, 42}, 3}, {{7, 43}, 4}] do
        case ack do
          {generation, sequence} ->
            send_port_data(manager, port, <<0x0A, generation::32, sequence::32>>)

          nil ->
            :ok
        end

        send_port_data(manager, port, <<0x01, ?r::32, 0::8, seq::32>>)
        state = EditorCase.wait_until(ctx, &(&1.frontend.last_input_seq == seq))
        assert %{offer: ^first_offer} = state.extension_surfaces.displayed_sidebar_offer
        refute_received {:sidebar_action, _, _}
      end

      wait = {:navigation, make_ref()}

      Call.replace_state(editor, fn state ->
        Ordered.admit(state, {:input_barrier, 0}, fn _, ordered ->
          Ordered.await(ordered, wait, 30_000, fn editor, _reason -> editor end)
        end)
      end)

      send_port_data(manager, port, <<0x01, ?r::32, 0::8, 5::32>>)

      EditorCase.wait_until(ctx, fn state ->
        Ordered.waiting_for(state) == wait and
          :queue.len(state.interaction.ordered_input.queue) == 1
      end)

      send_port_data(manager, port, <<0x0A, 7::32, 42::32>>)

      EditorCase.wait_until(ctx, fn state ->
        match?(%{offer: ^replacement_offer}, state.extension_surfaces.displayed_sidebar_offer)
      end)

      send(editor, {:ordered_input_timeout, wait})
      EditorCase.wait_until(ctx, &(&1.frontend.last_input_seq == 5 and Ordered.idle?(&1)))
      refute_received {:sidebar_action, _, _}

      send_port_data(manager, port, <<0x01, ?r::32, 0::8, 6::32>>)
      assert_receive {:sidebar_action, "refresh", %{sidebar_id: "outline", control_value: "B"}}
      EditorCase.wait_until(ctx, &(&1.frontend.last_input_seq == 6))
      refute_received {:sidebar_action, _, _}
    end

    test "card focus observed through Manager retires the previous card before its replacement ACK" do
      {manager, port} = start_connected(unique_name())
      mark_ready(manager, manager, port)
      keymap = start_supervised!({Active, name: nil})
      buffer = start_supervised!({Minga.Buffer.Process, content: "document"})
      advice_table = unique_name()
      start_supervised!({Advice, name: advice_table})
      observer = self()

      assert :ok =
               Advice.register(advice_table, :before, :save, fn state ->
                 send(observer, :saved_from_global_key)
                 state
               end)

      generation =
        start_supervised!(
          {MingaEditor,
           name: nil,
           backend: :headless,
           port_manager: manager,
           keymap_server: keymap,
           advice_table: advice_table,
           buffer: buffer,
           editing_model: :vim,
           rendering: :disabled,
           redirect_console: false}
        )

      assert {:ok, editor} = GenerationSupervisor.editor_owner(generation)
      ctx = %{editor: editor}

      origin =
        publication_origin(EditorCase.editor_state(ctx).extension_surfaces.panel_publication)

      declarations =
        for {family, command} <- [panel: :ordinary_refresh, semantic_panel: :semantic_refresh],
            key <- ["r", "g r"] do
          {{{family, "status"}, :normal}, key, command, "Refresh card", [panel_action: "refresh"]}
        end

      assert {:ok, ordinary, focused} = ExtensionShortcuts.compile(declarations)
      assert :ok = Active.register_extension_bindings(keymap, origin.source, ordinary, focused)
      publish_card_pair(origin)

      offers = write_card_frame(manager, editor, {7, 51, 0})
      send_port_data(manager, port, <<0x0A, 7::32, 51::32>>)
      await_card_ack(ctx, offers["A"])

      card_focus_packet(manager, port, "enter", offers["A"])
      card_key(manager, port, ?r, 1)
      assert_receive {:card_action, "refresh", "A"}

      wait = park_card_input(editor)
      card_key(manager, port, ?r, 2)
      await_parked_card_keys(ctx, wait, 1)

      publish_semantic_card(origin, "B2")
      updated = write_card_frame(manager, editor, {7, 52, 51})
      assert updated["A"] == offers["A"]
      refute updated["B2"] == offers["B1"]
      card_focus_packet(manager, port, "enter", updated["B2"])
      card_key(manager, port, ?r, 3)
      await_parked_card_keys(ctx, wait, 2)

      send(editor, {:ordered_input_timeout, wait})
      await_card_key(ctx, 3)
      # A remains live, and B2 did not receive its ACK. Neither may act.
      refute_received {:card_action, _, _}

      publish_semantic_card(origin, "B3")
      projected = Call.replace_state(editor, &PanelOffers.capture/1) |> project_card_frame()
      refute Map.has_key?(projected, "B2")
      refute projected["B3"] == updated["B2"]

      # B3 has neither entered the Port nor received an ACK. The exact entered
      # B2 offer still reserves r even though latest projection no longer contains it.
      for {{generation, sequence}, input} <- [{{8, 52}, 4}, {{7, 53}, 5}] do
        send_port_data(manager, port, <<0x0A, generation::32, sequence::32>>)
        card_key(manager, port, ?r, input)
        state = await_card_key(ctx, input)
        assert Map.has_key?(state.extension_surfaces.displayed_panel_offers, offers["B1"])
        refute state.workspace.editing.mode_state.pending == :replace
        refute_received {:card_action, _, _}
      end

      card_key(manager, port, ?s, 6, MingaEditor.Input.mod_ctrl())
      state = await_card_key(ctx, 6)
      assert_received :saved_from_global_key
      assert ShortcutInput.help_context(state) == nil

      wait = park_card_input(editor)
      card_key(manager, port, ?r, 7)
      await_parked_card_keys(ctx, wait, 1)
      send_port_data(manager, port, <<0x0A, 7::32, 52::32>>)
      await_card_ack(ctx, updated["B2"])
      send(editor, {:ordered_input_timeout, wait})
      state = await_card_key(ctx, 7)
      refute state.workspace.editing.mode_state.pending == :replace
      refute_received {:card_action, _, _}

      # The exact B2 ACK establishes what displayed, not a lease on obsolete B2.
      card_key(manager, port, ?r, 8)
      state = await_card_key(ctx, 8)
      refute state.workspace.editing.mode_state.pending == :replace
      assert ShortcutInput.help_context(state) == nil
      refute_received {:card_action, _, _}

      card_key(manager, port, ?s, 9, MingaEditor.Input.mod_ctrl())
      await_card_key(ctx, 9)
      assert_received :saved_from_global_key

      # Native focus stays within the semantic card; its newly committed offer
      # still needs an enter and the exact ACK before fresh shortcuts can run.
      renewed = write_card_frame(manager, editor, {7, 53, 52})
      card_focus_packet(manager, port, "enter", renewed["B3"])
      card_focus_packet(manager, port, "leave", updated["B2"])
      card_key(manager, port, ?r, 10)
      state = await_card_key(ctx, 10)
      refute state.workspace.editing.mode_state.pending == :replace
      refute_received {:card_action, _, _}

      send_port_data(manager, port, <<0x0A, 7::32, 53::32>>)
      await_card_ack(ctx, renewed["B3"])
      card_key(manager, port, ?r, 11)
      await_card_key(ctx, 11)
      assert_received {:card_action, "refresh", "B3"}
      refute_received {:card_action, _, _}

      card_key(manager, port, ?g, 12)
      await_card_key(ctx, 12)
      publish_semantic_card(origin, "B4")
      rejected = write_card_frame(manager, editor, {7, 54, 53})
      card_focus_packet(manager, port, "enter", rejected["B4"])
      card_key(manager, port, ?r, 13)
      await_card_key(ctx, 13)
      refute_received {:card_action, _, _}

      # A rejection for a different flight cannot retire B4's classification.
      send_port_data(manager, port, <<0x0B, 8::32, 54::32, 53::32, 15, 4>>)
      card_key(manager, port, ?r, 14)
      state = await_card_key(ctx, 14)
      refute state.workspace.editing.mode_state.pending == :replace
      refute_received {:card_action, _, _}

      # Exact rejection retires the pending scope. A late ACK from that flight
      # cannot install a displayed binding, even if the same offer is projected.
      send_port_data(manager, port, <<0x0B, 7::32, 54::32, 53::32, 15, 4>>)
      send_port_data(manager, port, <<0x0A, 7::32, 54::32>>)
      card_key(manager, port, ?r, 15)
      state = await_card_key(ctx, 15)
      assert state.workspace.editing.mode_state.pending == :replace
      refute Map.has_key?(state.extension_surfaces.displayed_panel_offers, rejected["B4"])
      refute_received {:card_action, _, _}

      card_key(manager, port, 27, 16)
      await_card_key(ctx, 16)
      card_focus_packet(manager, port, "leave", rejected["B4"])
      admitted = write_card_frame(manager, editor, {8, 55, 0})
      card_focus_packet(manager, port, "enter", admitted["B4"])
      send_port_data(manager, port, <<0x0A, 8::32, 55::32>>)
      await_card_ack(ctx, admitted["B4"])
      card_key(manager, port, ?r, 17)
      await_card_key(ctx, 17)
      assert_received {:card_action, "refresh", "B4"}
      refute_received {:card_action, _, _}
    end

    test "a wrong frame result cannot replace the acknowledged provider in either switch direction" do
      {pid, port, state, origin} = sidebar_connection()

      stock =
        state
        |> Sessions.open(saved_sessions: [])
        |> Sessions.run(:sessions_filter, saved_sessions: [])

      {stock, stock_offer} = admit_sidebar_frame(pid, port, stock, {7, 41, 0})

      stock_close = sidebar_packet(stock_offer, "close", 0)
      stock_query = sidebar_query_packet(stock_offer, "from stock")

      publish_sidebar(origin, ["A", "B"])

      assert :ok =
               InvocationContext.with_publication(origin.source, origin, fn ->
                 Sidebar.focus(origin.source, "outline")
               end)

      extension = View.capture(stock)
      extension_offer = write_sidebar_frame(pid, extension, {7, 42, 41})
      refute extension_offer == stock_offer

      for {wrong_generation, wrong_sequence} <- [{8, 42}, {7, 43}] do
        send_port_data(pid, port, <<0x0A, wrong_generation::32, wrong_sequence::32>>)

        stale =
          dispatch_sidebar_packet(
            pid,
            port,
            extension,
            sidebar_query_packet(extension_offer, "unacknowledged")
          )

        assert stale == extension
        refute_received {:extension_panel_frame_applied, _}
        refute_received {:sidebar_action, _, _}
      end

      extension = acknowledge_sidebar_frame(pid, port, extension, {7, 42})
      assert dispatch_sidebar_packet(pid, port, extension, stock_close) == extension
      assert dispatch_sidebar_packet(pid, port, extension, stock_query) == extension
      refute_received {:sidebar_action, _, _}

      extension =
        dispatch_sidebar_packet(
          pid,
          port,
          extension,
          sidebar_query_packet(extension_offer, "fresh extension")
        )

      assert_received {:sidebar_action, "set_query", %{payload: "fresh extension"}}
      refute_received {:sidebar_action, _, _}

      stock = View.capture(Sessions.open(extension, saved_sessions: []))
      {stock, current_stock_offer} = admit_sidebar_frame(pid, port, stock, {7, 43, 42})
      assert current_stock_offer not in [stock_offer, extension_offer]

      assert dispatch_sidebar_packet(
               pid,
               port,
               stock,
               sidebar_packet(extension_offer, "close", 0)
             ) == stock

      assert dispatch_sidebar_packet(
               pid,
               port,
               stock,
               sidebar_query_packet(extension_offer, "retired")
             ) == stock

      refute_received {:sidebar_action, _, _}

      closed =
        dispatch_sidebar_packet(pid, port, stock, sidebar_packet(current_stock_offer, "close", 0))

      refute Sessions.state(closed).visible?
      assert %{visible?: true} = Sidebar.get(origin.host, "outline")
    end

    for {exit_action, remaining_query} <- [{"finish_filter", "second"}, {"clear_filter", ""}] do
      test "stock filter alias survives a rejected update and retires on #{exit_action}" do
        {pid, port, state, _origin} = sidebar_connection()

        open =
          state
          |> Sessions.open(saved_sessions: [])
          |> Sessions.run(:sessions_filter, saved_sessions: [])

        {open, first_offer} = admit_sidebar_frame(pid, port, open, {7, 41, 0})
        held = sidebar_query_packet(first_offer, "second")

        editing =
          dispatch_sidebar_packet(pid, port, open, sidebar_query_packet(first_offer, "first"))

        assert %{query: "first", filter_offer: ^first_offer} = Sessions.state(editing)

        rejected_offer = write_sidebar_frame(pid, editing, {7, 42, 41})
        refute rejected_offer == first_offer
        send_port_data(pid, port, <<0x0B, 7::32, 42::32, 41::32, 1, 1>>)
        assert_receive {:minga_input, {:frame_rejected, 7, 42, 41, _, _}}
        refute_received {:extension_panel_frame_applied, _}

        editing = dispatch_sidebar_packet(pid, port, editing, held)
        assert %{query: "second", filter_offer: ^first_offer} = Sessions.state(editing)

        {editing, current_offer} = admit_sidebar_frame(pid, port, editing, {8, 43, 0})
        refute current_offer in [first_offer, rejected_offer]

        assert dispatch_sidebar_packet(
                 pid,
                 port,
                 editing,
                 sidebar_packet(first_offer, "close", 0)
               ) == editing

        covered =
          MingaEditor.PickerUI.open(editing, MingaEditor.UI.Picker.SidebarSource, %{
            entries: Sidebar.all(editing),
            active: Sidebar.active_in_editor(editing)
          })

        queued = sidebar_query_packet(first_offer, "covered")
        assert dispatch_sidebar_packet(pid, port, covered, queued) == covered
        editing = MingaEditor.PickerUI.close(covered)

        exited =
          dispatch_sidebar_packet(
            pid,
            port,
            editing,
            sidebar_packet(first_offer, unquote(exit_action), 0)
          )

        assert %{
                 visible?: true,
                 query: unquote(remaining_query),
                 filter_open?: false,
                 filter_offer: nil
               } =
                 Sessions.state(exited)

        assert dispatch_sidebar_packet(pid, port, exited, held) == exited
      end
    end

    test "reorder and reopen retire old row targets, and only displayed controls can act" do
      {pid, port, state, origin} = sidebar_connection()
      publish_sidebar(origin, ["A", "B"])
      {first, old_offer} = admit_sidebar_frame(pid, port, View.capture(state), {7, 41, 0})
      delayed = sidebar_packet(old_offer, "visit", 1)

      publish_sidebar(origin, ["B", "A"])

      {reordered, current_offer} =
        admit_sidebar_frame(pid, port, View.capture(first), {7, 42, 41})

      refute current_offer == old_offer
      assert dispatch_sidebar_packet(pid, port, reordered, delayed) == reordered

      for invalid <- [
            sidebar_packet(current_offer, "disabled", 1),
            sidebar_packet(current_offer, "row_only", 0),
            sidebar_packet(current_offer, "header_only", 1),
            sidebar_packet(current_offer, "visit", 3),
            sidebar_query_packet(current_offer, "text", 1, 0),
            sidebar_query_packet(current_offer, "text", 0, 1)
          ] do
        assert dispatch_sidebar_packet(pid, port, reordered, invalid) == reordered
      end

      refute_received {:sidebar_action, _, _}

      assert :ok =
               InvocationContext.with_publication(origin.source, origin, fn ->
                 :ok = Sidebar.set_visible(origin.source, "outline", false)
                 Sidebar.set_visible(origin.source, "outline", true)
               end)

      {reopened, reopened_offer} =
        admit_sidebar_frame(pid, port, View.capture(reordered), {7, 43, 42})

      assert reopened_offer not in [old_offer, current_offer]

      assert dispatch_sidebar_packet(
               pid,
               port,
               reopened,
               sidebar_packet(current_offer, "visit", 1)
             ) == reopened

      refute_received {:sidebar_action, _, _}

      reopened =
        dispatch_sidebar_packet(pid, port, reopened, sidebar_packet(reopened_offer, "visit", 1))

      assert_received {:sidebar_action, "visit", %{item_id: "B", row_id: 1}}

      row_closed =
        dispatch_sidebar_packet(pid, port, reopened, sidebar_packet(reopened_offer, "close", 1))

      assert_received {:sidebar_action, "close", %{item_id: "B", row_id: 1}}
      assert %{visible?: true} = Sidebar.get(origin.host, "outline")

      closed =
        dispatch_sidebar_packet(pid, port, row_closed, sidebar_packet(reopened_offer, "close", 0))

      refute_received {:sidebar_action, "close", %{row_id: 0}}
      assert Sidebar.active_in_editor(closed) == nil
    end

    test "a split footer must name the selection in the acknowledged frame" do
      {pid, port, state, origin} = sidebar_connection()
      publish_sidebar(origin, ["A", "B"])

      assert :ok =
               InvocationContext.with_publication(origin.source, origin, fn ->
                 Sidebar.publish_snapshot(origin.source, "outline", %{
                   rows: [%{id: "A", text: "A"}, %{id: "B", text: "B"}],
                   selected_id: "B",
                   controls: [
                     %{kind: :footer, action_id: "open_split_menu", label: "Open in split"}
                   ]
                 })
               end)

      {state, offer} = admit_sidebar_frame(pid, port, View.capture(state), {7, 41, 0})

      assert dispatch_sidebar_packet(
               pid,
               port,
               state,
               sidebar_packet(offer, "open_split_menu", 0)
             ) == state

      refute_received {:sidebar_action, "open_split_menu", _}
      dispatch_sidebar_packet(pid, port, state, sidebar_packet(offer, "open_split_menu", 2))
      assert_received {:sidebar_action, "open_split_menu", %{item_id: "B", row_id: 2}}
    end

    test "assigning an advice slot retires a previously acknowledged provider offer" do
      {pid, port, state, origin} = sidebar_connection()
      publish_sidebar(origin, ["A", "B"])
      {prior, first_offer} = admit_sidebar_frame(pid, port, View.capture(state), {7, 41, 0})
      assert %{advice_slot: "outline"} = prior.extension_surfaces.displayed_sidebar_offer

      assert :ok = Sidebar.replace(origin.host, "sessions", "outline")

      assert dispatch_sidebar_packet(pid, port, prior, sidebar_packet(first_offer, "visit", 1)) ==
               prior

      refute_received {:sidebar_action, _, _}

      {current, current_offer} = admit_sidebar_frame(pid, port, View.capture(prior), {7, 42, 41})
      refute current_offer == first_offer
      assert %{advice_slot: "sessions"} = current.extension_surfaces.displayed_sidebar_offer
      dispatch_sidebar_packet(pid, port, current, sidebar_packet(current_offer, "visit", 1))
      assert_received {:sidebar_action, "visit", %{item_id: "A"}}
    end
  end

  @doc false
  @spec observe_sidebar_action(MingaEditor.State.t(), String.t(), map(), pid()) ::
          MingaEditor.State.t()
  def observe_sidebar_action(state, action, context, receiver) do
    send(receiver, {:sidebar_action, action, context})
    state
  end

  defp sidebar_connection do
    {pid, port} = start_connected(unique_name())
    :ok = Manager.subscribe(pid)
    mark_ready(pid, pid, port)
    assert_receive {:minga_input, {:ready, _, _, _, :new_connection}}

    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))
    {pid, port, TestHelpers.base_state(panel_publication: host), publication_origin(host)}
  end

  defp publication_origin(host) do
    admission = start_supervised!({CodeLease, name: nil})
    source = {:extension, :native_sidebar_admission_test}
    {:ok, origin} = CodeLease.prepare_publication(source, [__MODULE__], host, server: admission)
    :ok = CodeLease.activate_source(source, [__MODULE__], server: admission)
    origin
  end

  @spec observe_card_action(MingaEditor.State.t(), String.t(), map(), pid()) ::
          MingaEditor.State.t()
  def observe_card_action(state, action, %{payload: %{marker: marker}}, observer) do
    send(observer, {:card_action, action, marker})
    state
  end

  defp publish_card_pair(origin) do
    {:extension, name} = origin.source
    observer = self()

    InvocationContext.with_publication(origin.source, origin, fn ->
      assert :ok =
               Panel.set(name, "status", %{
                 title: "A",
                 position: :bottom,
                 action_handler: {__MODULE__, :observe_card_action, [observer]},
                 actions: [card_action("A")]
               })

      assert :ok =
               SemanticUI.register(origin.source, %{
                 id: "status",
                 surface: :panel,
                 payload: semantic_card("B1"),
                 action_handler: {__MODULE__, :observe_card_action, [observer]},
                 actions: [card_action("B1")]
               })
    end)
  end

  defp publish_semantic_card(origin, marker) do
    InvocationContext.with_publication(origin.source, origin, fn ->
      assert :ok =
               SemanticUI.publish(origin.source, {:panel, "status"}, semantic_card(marker), [
                 card_action(marker)
               ])
    end)
  end

  defp semantic_card(marker) do
    %PanelModel{
      extension: "Focus test",
      panel_id: "status",
      title: marker,
      position: :right,
      visible?: true,
      size: {:percent, 24},
      content: [%Text{text: marker}]
    }
  end

  defp card_action(marker),
    do: %{id: "refresh", label: "Refresh", payload: %{marker: marker}}

  defp write_card_frame(manager, editor, {generation, sequence, base}) do
    state = Call.replace_state(editor, &PanelOffers.capture/1)

    cards = projected_card_models(state)

    {encoded, _cache} = PopoverCardEncoder.encode(cards, %Caches{})

    packets = [
      Protocol.encode_begin_frame(sequence, base, generation)
      | :lists.append([encoded, [Protocol.encode_commit_frame(sequence)]])
    ]

    assert :accepted =
             Manager.send_render_commands(
               manager,
               packets,
               PanelOffers.frame_binding(state),
               no_snapshot_drawer(base)
             )

    Map.new(cards, &{&1.title, &1.offer})
  end

  defp project_card_frame(state),
    do: state |> projected_card_models() |> Map.new(&{&1.title, &1.offer})

  defp projected_card_models(state) do
    state
    |> Context.from_editor_state()
    |> PopoverCardBuilder.build()
    |> Enum.filter(&(&1.surface_id == :extension_panel))
  end

  defp start_native_focus_editor(editing_model \\ :vim) do
    observer = self()

    commander = fn _port, batch, [:nosuspend] ->
      if match?(<<0x10, _::binary>>, batch), do: send(observer, {:native_focus_frame, batch})
      true
    end

    {manager, port} = start_connected(unique_name(), port_commander: commander)
    mark_ready(manager, manager, port)
    keymap = start_supervised!({Active, name: nil})
    buffer = start_supervised!({Minga.Buffer.Process, content: "document"})

    generation =
      start_supervised!(
        {MingaEditor,
         name: nil,
         backend: :headless,
         port_manager: manager,
         keymap_server: keymap,
         buffer: buffer,
         editing_model: editing_model,
         rendering: :disabled,
         redirect_console: false}
      )

    assert {:ok, editor} = GenerationSupervisor.editor_owner(generation)
    ctx = %{editor: editor}
    origin = publication_origin(EditorCase.editor_state(ctx).extension_surfaces.panel_publication)

    assert {:ok, regular, focused} =
             ExtensionShortcuts.compile([
               {{{:panel, "status"}, :normal}, "r", :ordinary_refresh, "Refresh card",
                [panel_action: "refresh"]},
               {{{:semantic_panel, "status"}, :normal}, "r", :semantic_refresh,
                "Refresh semantic card", [panel_action: "refresh"]},
               {{{:sidebar, "outline"}, :normal}, "r", :rail_refresh, "Refresh rail",
                [sidebar_action: "refresh"]},
               {{{:sidebar, "outline"}, :normal}, "q", :rail_close, "Close rail",
                [sidebar_action: "close"]},
               {{{:sidebar, "outline"}, :normal}, "g SPC", :rail_refresh, "Refresh rail",
                [sidebar_action: "refresh"]}
             ])

    assert :ok = Active.register_extension_bindings(keymap, origin.source, regular, focused)
    {manager, port, ctx, origin}
  end

  defp publish_colliding_focus_surfaces(editor, origin, opts \\ []) do
    publish_card_pair(origin)
    publish_sidebar(origin, ["Row"], "Rail", notify_on_close?: true)

    if Keyword.get(opts, :focus_rail?) do
      InvocationContext.with_publication(origin.source, origin, fn ->
        assert :ok = Sidebar.focus(origin.source, "outline")
      end)
    end

    state =
      Call.replace_state(editor, fn state ->
        state |> PanelOffers.capture() |> View.capture()
      end)

    offer = Enum.find(projected_card_models(state), &(&1.title == "A")).offer

    Call.replace_state(editor, fn state ->
      view = state.extension_surfaces.sidebar_view
      target = %{view.offered | offer: offer}
      MingaEditor.State.install_sidebar_view(state, %{view | offer: offer, offered: target})
    end)

    offer
  end

  defp write_native_focus_frame(manager, state, {generation, sequence, base}) do
    ctx = Context.from_editor_state(state)
    cards = PopoverCardBuilder.build(ctx)
    lists = StructuredListBuilder.build_extension_sidebars(ctx)
    {cards, _} = PopoverCardEncoder.encode(cards, %Caches{})
    {lists, _} = StructuredListEncoder.encode(lists, %Caches{})

    packets = [
      Protocol.encode_begin_frame(sequence, base, generation)
      | :lists.append([
          cards,
          lists,
          [Protocol.encode_commit_frame(sequence, ctx.intent.frame.last_input_seq)]
        ])
    ]

    assert :accepted =
             Manager.send_render_commands(
               manager,
               packets,
               ctx.intent.frame.extension_panel_binding,
               no_snapshot_drawer(base)
             )
  end

  # A keyframe clears resident drawers. A delta that omits surface 8 leaves them alone.
  defp no_snapshot_drawer(0), do: :unowned
  defp no_snapshot_drawer(_base), do: :unchanged

  defp snapshot_drawer_binding_for_test(_editor, false), do: :unowned

  defp snapshot_drawer_binding_for_test(editor, true) do
    state = Call.state(editor)
    ctx = Context.from_editor_state(state)
    drawer = HostsDrawerWorkflow.shown(state)
    list = StructuredListBuilder.build_hosts(drawer, true)

    KeyBinding.project(
      [list],
      ctx.intent.frame.snapshot_key_policy,
      ctx.intent.frame.snapshot_key_mode
    )
  end

  defp await_native_focus_ack(ctx, offer) do
    EditorCase.wait_until(ctx, fn state ->
      Map.has_key?(state.extension_surfaces.displayed_panel_offers, offer) and
        match?(
          %{provider: :extension, offer: ^offer},
          state.extension_surfaces.displayed_sidebar_offer
        )
    end)
  end

  defp focus_frame(state, offer) do
    ctx = Context.from_editor_state(state)

    card =
      Enum.find(
        PopoverCardBuilder.build(ctx),
        &(&1.offer == offer and &1.surface_id == :extension_panel)
      )

    [rail] = StructuredListBuilder.build_extension_sidebars(ctx)
    assert rail.offer == offer
    {ctx.intent.frame.last_input_seq, {card.focused?, rail.focused?}}
  end

  defp emit_focus_result(state, frame_seq, input_seq) do
    ctx = %{Context.from_editor_state(state) | frame_seq: frame_seq}
    frame = ComposedFrame.new([], Cursor.new(0, 0, :block))

    assert {_caches, _font, :accepted} =
             Emit.emit(frame, ctx, nil, %RenderCaches{recovery_generation: 7}, 0)

    assert_receive {:native_focus_frame, <<0x10, ^frame_seq::32, _::binary>> = packet}

    assert binary_part(packet, byte_size(packet) - 9, 9) ==
             Protocol.encode_commit_frame(frame_seq, input_seq)
  end

  defp assert_native_refresh(surface) do
    case surface do
      :card -> assert_received {:card_action, "refresh", "A"}
      :rail -> assert_received {:sidebar_action, "refresh", %{control_value: "Rail"}}
    end

    refute_received {:card_action, _, _}
    refute_received {:sidebar_action, _, _}
  end

  defp native_focus_packet(manager, port, surface, edge, offer) do
    verb = if surface == :rail, do: "rail_" <> Atom.to_string(edge), else: Atom.to_string(edge)

    send_port_data(
      manager,
      port,
      <<0x07, 0x89, 199, offer::64, byte_size(verb), verb::binary, 0::64>>
    )
  end

  defp input_barrier(manager, port, seq),
    do: send_port_data(manager, port, <<Minga.Protocol.Opcodes.input_barrier(), seq::32>>)

  defp send_native_space(manager, port, phases),
    do: Enum.each(phases, &native_rail_space(manager, port, &1))

  defp native_rail_space(manager, port, phase),
    do:
      send_port_data(
        manager,
        port,
        <<0x07, Minga.Protocol.Opcodes.gui_action_space_leader_gesture(), phase::binary>>
      )

  defp card_focus_packet(manager, port, verb, offer),
    do: send_port_data(manager, port, <<0x07, 0x89, 199, offer::64, 5, verb::binary, 0::64>>)

  defp card_key(manager, port, key, sequence, mods \\ 0),
    do: send_port_data(manager, port, <<0x01, key::32, mods::8, sequence::32>>)

  defp await_card_ack(ctx, offer) do
    EditorCase.wait_until(ctx, &Map.has_key?(&1.extension_surfaces.displayed_panel_offers, offer))
  end

  defp await_card_key(ctx, input) do
    EditorCase.wait_until(ctx, &(&1.frontend.last_input_seq == input and Ordered.idle?(&1)))
  end

  defp park_card_input(editor) do
    wait = {:navigation, make_ref()}
    abandon = fn editor, _reason -> editor end

    Call.replace_state(editor, fn state ->
      Ordered.admit(state, {:input_barrier, 0}, fn _, ordered ->
        Ordered.await(ordered, wait, 30_000, abandon)
      end)
    end)

    wait
  end

  defp await_parked_card_keys(ctx, wait, count) do
    EditorCase.wait_until(ctx, fn state ->
      Ordered.waiting_for(state) == wait and
        :queue.len(state.interaction.ordered_input.queue) == count
    end)
  end

  defp publish_sidebar(origin, rows, refresh \\ nil, opts \\ []) do
    actions = [
      %{kind: :row_action, action_id: "disabled", label: "Disabled", disabled?: true},
      %{kind: :row_action, action_id: "close", label: "Close row"},
      %{kind: :footer, action_id: "header_only", label: "Wrong placement"}
    ]

    controls = [
      %{kind: :filter, action_id: "set_query", label: "Filter", active?: true},
      %{kind: :row_action, action_id: "row_only", label: "Wrong placement"}
    ]

    controls =
      if refresh,
        do: [%{action_id: "refresh", label: "Refresh", value: refresh} | controls],
        else: controls

    snapshot = %{rows: Enum.map(rows, &%{id: &1, text: &1, actions: actions}), controls: controls}

    assert :ok =
             InvocationContext.with_publication(origin.source, origin, fn ->
               case Publication.sidebar(origin.host, "outline") do
                 nil ->
                   Sidebar.register(origin.source, %{
                     id: "outline",
                     display_name: "Outline",
                     visible?: true,
                     notify_on_close?: Keyword.get(opts, :notify_on_close?, false),
                     action_handler: {__MODULE__, :observe_sidebar_action, [self()]},
                     snapshot: snapshot
                   })

                 _registered ->
                   Sidebar.publish_snapshot(origin.source, "outline", snapshot)
               end
             end)
  end

  defp admit_sidebar_frame(pid, port, state, {generation, sequence, _base} = frame) do
    offer = write_sidebar_frame(pid, state, frame)
    {acknowledge_sidebar_frame(pid, port, state, {generation, sequence}), offer}
  end

  defp write_sidebar_frame(pid, state, {generation, sequence, base}) do
    frame = FrameIntent.from_editor_state(state)

    model =
      case frame.sessions_sidebar_slice do
        nil -> StructuredListBuilder.build_extension_sidebar(frame.active_left_sidebar)
        slice -> SessionsSidebarBuilder.build_from_slice(slice, saved_sessions: [])
      end

    {encoded, _cache} = StructuredListEncoder.encode(model, %Caches{})
    binding = PanelOffers.with_sessions_binding(frame.extension_panel_binding, [model])

    packets = [
      Protocol.encode_begin_frame(sequence, base, generation),
      encoded,
      Protocol.encode_commit_frame(sequence)
    ]

    assert :accepted =
             Manager.send_render_commands(pid, packets, binding, no_snapshot_drawer(base))

    model.offer
  end

  defp acknowledge_sidebar_frame(pid, port, state, {generation, sequence}) do
    send_port_data(pid, port, <<0x0A, generation::32, sequence::32>>)

    assert_receive next when elem(next, 0) in [:extension_panel_frame_applied, :minga_input]
    assert {:extension_panel_frame_applied, binding} = next
    assert_receive {:minga_input, {:frame_applied, ^generation, ^sequence}}
    PanelOffers.frame_applied(state, binding)
  end

  defp dispatch_sidebar_packet(pid, port, state, packet) do
    send_port_data(pid, port, packet)
    assert_receive {:minga_input, {:gui_action, action}}
    GuiActionHandler.dispatch(state, action)
  end

  defp sidebar_packet(offer, id, row) do
    <<Minga.Protocol.Opcodes.gui_action(), 0x89, 7, offer::64, byte_size(id), id::binary,
      row::64>>
  end

  defp sidebar_query_packet(offer, payload, row \\ 0, aux \\ 0) do
    <<Minga.Protocol.Opcodes.gui_action(), 0x8A, 7, offer::64, 9, "set_query", row::64, aux::64,
      byte_size(payload)::16, payload::binary>>
  end

  defp send_port_data(pid, port, payload) do
    send(pid, {port, {:data, payload}})
  end

  defp mark_ready(server, pid, port, epoch \\ 1) do
    send_port_data(
      pid,
      port,
      ready_packet(80, 24, Minga.Protocol.Opcodes.protocol_version(), epoch)
    )

    assert Manager.ready?(server)
  end

  defp ready_packet(
         width,
         height,
         version \\ Minga.Protocol.Opcodes.protocol_version(),
         conn_epoch \\ nil
       ) do
    capabilities = <<0, 2, 1, 0, 0, 0, 1, 1, 64 * 1024 * 1024::32, 0::32, 0::32>>

    case conn_epoch do
      nil ->
        <<0x03, width::16, height::16, 2, 20, capabilities::binary, version::16>>

      epoch ->
        <<0x03, width::16, height::16, 2, 20, capabilities::binary, version::16, 0::8, epoch::32>>
    end
  end

  defp admit_probe(commander) do
    fn port, batch, opts ->
      case batch do
        <<0x63, _epoch::32>> -> true
        _ -> commander.(port, batch, opts)
      end
    end
  end

  # Tests that supply their own writes and packets only need an endpoint identity.
  defp fake_port_opener do
    test_pid = self()

    fn _spec, _opts ->
      endpoint = make_ref()
      send(test_pid, {:fake_port, endpoint})
      endpoint
    end
  end

  defp real_connected_port_opener do
    test_pid = self()

    fn _spec, _opts ->
      port =
        Port.open(
          {:spawn, "sh -c 'exec 3>&1; exec cat >/dev/null 2>&1'"},
          [:binary, {:packet, 4}]
        )

      send(test_pid, {:fake_port, port})
      port
    end
  end

  defp drawer_binding(offer, selected) do
    KeyBinding.project(
      [
        %StructuredList{
          surface_id: :snapshot_drawer,
          offer: offer,
          focused?: true,
          selected_id: selected,
          rows: [
            %Row{
              id: 1,
              title: "First",
              actions: [%Control{kind: :row_action, label: "Cancel", action_id: "cancel"}]
            },
            %Row{
              id: 2,
              title: "Second",
              actions: [%Control{kind: :row_action, label: "Disconnect", action_id: "disconnect"}]
            }
          ]
        }
      ],
      {:first_action, %{}},
      :normal
    )
  end

  defp start_connected(name, extra_opts \\ []) do
    {opener, extra_opts} = Keyword.pop_lazy(extra_opts, :port_opener, &fake_port_opener/0)
    accepted = fn _port, _batch, [:nosuspend] -> true end
    wrapped_opts = Keyword.update(extra_opts, :port_commander, accepted, &admit_probe/1)

    opts =
      [
        name: name,
        renderer_path: "/nonexistent",
        port_mode: :connected,
        conn_epoch: 1,
        port_opener: opener
      ] ++ wrapped_opts

    pid = start_supervised!({Manager, opts}, id: name)

    assert_receive {:fake_port, fake_port}
    {pid, fake_port}
  end

  defp start_stalled_reader(opener \\ fake_port_opener()) do
    parent = self()
    writable = start_supervised!({Agent, fn -> false end}, id: make_ref())

    commander =
      admit_probe(fn port, batch, [:nosuspend] ->
        admitted? =
          case Agent.get(writable, & &1) do
            fun when is_function(fun, 1) -> fun.(batch)
            value -> value
          end

        send(parent, {:output_attempt, port, admitted?, batch})
        admitted?
      end)

    pid =
      start_supervised!(
        {Manager,
         name: nil,
         renderer_path: "/nonexistent",
         port_mode: :connected,
         conn_epoch: 1,
         port_opener: opener,
         port_commander: commander,
         output_retry_ms: 60_000},
        id: make_ref()
      )

    port = Call.state(pid).port
    mark_ready(pid, pid, port)
    {pid, port, writable}
  end

  # Age the recorded stall and drive the correlated retry directly, rather than sleeping through a deadline.
  defp age_output_stall(pid, elapsed_ms) do
    since = System.monotonic_time(:millisecond) - elapsed_ms

    Call.replace_state(pid, fn state ->
      update_in(state.output_pressure.frame_unwritable, fn
        {generation, frame_seq, previous} when is_integer(previous) ->
          {generation, frame_seq, since}

        nil ->
          nil
      end)
    end)
  end

  defp output_retry_token(pid), do: Call.state(pid).output_pressure.retry_token

  defp frame_commands(frame_seq, base_frame_seq, generation, payload \\ <<>>) do
    [
      Protocol.encode_begin_frame(frame_seq, base_frame_seq, generation),
      <<0x70, payload::binary>>,
      Protocol.encode_commit_frame(frame_seq)
    ]
  end

  defp presentation_operation(operation_id) do
    <<Minga.Protocol.Opcodes.presentation_operation(), operation_id::unsigned-64, 18::unsigned-64,
      3::16, 44::32, 1>>
  end

  # Opens a real spawned port with the manager's options, running `script` as
  # the renderer. The script's positional parameters are `args`.
  defp script_port_opener(script, args) do
    parent = self()

    fn _spec, opts ->
      port =
        Port.open({:spawn_executable, "/bin/sh"}, [{:args, ["-c", script, "sh" | args]} | opts])

      send(parent, {:script_port, port})
      port
    end
  end

  defp temporary_renderer_path do
    path = Path.join(System.tmp_dir!(), "minga-renderer-#{System.unique_integer([:positive])}")
    File.write!(path, "")
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp stop_if_alive(pid) do
    if Process.alive?(pid), do: Supervisor.stop(pid)
  end

  defp run_isolated_elixir(script) do
    elixir = System.find_executable("elixir") || raise "elixir executable not found"

    code_path_args =
      :code.get_path()
      |> Enum.flat_map(fn path -> ["-pa", List.to_string(path)] end)

    System.cmd(elixir, ["--erl", "+S 1:1" | code_path_args] ++ ["-e", script],
      stderr_to_stdout: true
    )
  end

  defp retina_png(width, height) do
    row_bytes = width * 3

    scanlines =
      for _y <- 0..(height - 1), into: <<>> do
        <<0, :crypto.strong_rand_bytes(row_bytes)::binary>>
      end

    ihdr = <<width::32, height::32, 8, 2, 0, 0, 0>>
    idat = :zlib.compress(scanlines)

    <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> <>
      png_chunk("IHDR", ihdr) <>
      png_chunk("IDAT", idat) <>
      png_chunk("IEND", <<>>)
  end

  defp png_chunk(type, data) do
    crc = :erlang.crc32([type, data])
    <<byte_size(data)::32, type::binary-size(4), data::binary, crc::32>>
  end
end
