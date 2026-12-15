defmodule MingaEditor.Frontend.ConnectedManagerTest do
  # The real connected supervision test owns the named editor runtime and :port_mode setting.
  use ExUnit.Case, async: false

  alias Minga.Protocol.Opcodes
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Manager
  alias MingaEditor.Frontend.Manager.ConnectedTransport
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Renderer.Server, as: Renderer

  @reset_probe Opcodes.reset_probe()
  @ready Opcodes.ready()
  @applied Opcodes.frame_applied()
  @rejected Opcodes.frame_rejected()
  @ref_miss Opcodes.window_ref_miss()
  @request_keyframe Opcodes.request_keyframe()
  @paste Opcodes.paste_event()
  @key Opcodes.key_press()
  @begin_frame Opcodes.begin_frame()

  @tag :tmp_dir
  test "a supervised Manager restart sends a new keyframe of the late-opened dirty workspace", %{
    tmp_dir: dir
  } do
    old_mode = Application.fetch_env(:minga, :port_mode)
    Application.put_env(:minga, :port_mode, :connected)

    on_exit(fn ->
      case old_mode do
        {:ok, mode} -> Application.put_env(:minga, :port_mode, mode)
        :error -> Application.delete_env(:minga, :port_mode)
      end
    end)

    {peer, _transport} = connected_socket(ConnectedTransport)
    options = start_supervised!({Minga.Config.Options, name: nil})
    :ok = send_packet(peer, ready(80))

    start_supervised!(
      {MingaEditor.Supervisor,
       backend: :gui, mcp_server: :off, options_server: options, redirect_console: false}
    )

    editor = Process.whereis(MingaEditor)
    renderer = Process.whereis(Renderer)
    manager = Process.whereis(Manager)

    assert <<@begin_frame, old_seq::32, 0::32, old_gen::32, _::binary>> = receive_frame(peer)

    # Leave that frame unacknowledged so recovery must use its captured Manager.
    path = Path.join(dir, "live.txt")
    File.write!(path, "opened after launch\n")
    :ok = MingaEditor.open_file(editor, path)
    :ok = Minga.API.insert("unsavedmarker", editor)
    expected = {:ok, "unsavedmarkeropened after launch\n"}
    assert Minga.API.content(editor) == expected

    ref = Process.monitor(manager)
    Process.exit(manager, :kill)
    assert_receive {:DOWN, ^ref, :process, ^manager, :killed}
    assert <<@reset_probe, epoch::64>> = receive_command(peer, @reset_probe)
    replacement = Process.whereis(Manager)
    assert is_pid(replacement) and replacement != manager
    refute Manager.ready?(replacement)
    assert Process.whereis(MingaEditor) == editor
    assert Process.whereis(Renderer) == renderer

    assert :stale = Renderer.request_recovery(renderer, old_gen, 0)
    assert :unavailable = Manager.reserve_recovery_context(manager)

    assert {:refused, :not_ready} =
             Manager.send_render_commands(manager, [
               Protocol.encode_begin_frame(old_seq + 1, 0, old_gen),
               Protocol.encode_commit_frame(old_seq + 1)
             ])

    assert Manager.output_pressure(replacement).minimum_ack_generation == 0

    send(editor, {:connected_frontend, manager, {:ready, 1, 1, 0, %Capabilities{}}})
    assert Minga.API.content(editor) == expected
    :ok = send_packet(peer, ready(100) <> <<0, epoch::64>>)

    assert <<@begin_frame, frame_seq::32, 0::32, generation::32, _::binary>> =
             frame =
             receive_frame(peer)

    assert frame_seq > old_seq
    assert :binary.match(frame, "unsavedmarker") != :nomatch
    :ok = send_packet(peer, <<@applied, generation::32, frame_seq::32>>)

    assert HandledObserver.await(renderer, fn state ->
             state.caches.recovery_generation == generation and
               state.caches.last_acknowledged_frame_seq == frame_seq
           end)

    assert Minga.API.content(editor) == expected
    assert File.read!(path) == "opened after launch\n"
  end

  test "a surviving pipe retains partial packets and admits statuses only after the newest Ready" do
    {peer, transport} = connected_socket()
    :ok = send_packet(peer, ready(80))
    first = start_manager(transport)
    :ok = Manager.subscribe(first)
    assert_receive {:minga_input, {:ready, 80, 24, 0}}

    # More bytes than the socket can queue fit only once the Port has read
    # the length prefix and some of the body. Withhold the rest until after
    # death, so the packet exists on both sides of the Manager boundary.
    text = :binary.copy("a", 60_000)
    packet = <<@paste, byte_size(text)::16, text::binary>>
    <<partial::binary-size(32_768), rest::binary>> = packet
    assert :ok = :socket.send(peer, <<byte_size(packet)::32, partial::binary>>, Call.timeout())

    :ok = stop_supervised!(Manager)
    caller = self()
    attempts = :atomics.new(1, [])

    commander = fn port, batch, opts ->
      if :atomics.add_get(attempts, 1, 1) == 1 do
        send(caller, {:probe_delayed, batch})
        false
      else
        Port.command(port, batch, opts)
      end
    end

    second = start_manager(transport, port_commander: commander, output_retry_ms: 60_000)
    assert_receive {:probe_delayed, <<@reset_probe, earlier_epoch::64>>}
    :ok = Manager.subscribe(second)
    assert :ok = :socket.send(peer, rest, Call.timeout())
    assert_receive {:minga_input, {:paste_event, ^text}}

    # A matching reply is inert until the probe has actually been admitted.
    :ok = send_packet(peer, ready(91) <> <<0, earlier_epoch::64>>)
    :ok = send_packet(peer, <<@key, ?j::32, 0, 1::32>>)
    assert_receive {:minga_input, {:key_press, ?j, 0, 1}}
    refute Manager.ready?(second)
    refute_received {:minga_input, _}

    send(second, {:retry_frontend_output, Call.state(second).output_pressure.retry_token})
    assert <<@reset_probe, ^earlier_epoch::64>> = receive_packet(peer)

    # Start the actual reply to that probe on the pipe while its Manager
    # still owns it. Its remaining bytes arrive after the replacement probes.
    earlier_reply = ready(92) <> <<0, earlier_epoch::64>>

    <<reply_start::binary-size(6), reply_end::binary>> =
      <<byte_size(earlier_reply)::32, earlier_reply::binary>>

    assert :ok = :socket.send(peer, reply_start, Call.timeout())
    :ok = stop_supervised!(Manager)
    third = start_manager(transport)
    assert <<@reset_probe, epoch::64>> = receive_packet(peer)
    assert epoch > earlier_epoch
    :ok = Manager.subscribe(third)

    assert :ok = :socket.send(peer, reply_end, Call.timeout())
    :ok = send_packet(peer, ready(90))
    :ok = send_packet(peer, <<@applied, 1::32, 1::32>>)
    :ok = send_packet(peer, <<@rejected, 1::32, 1::32, 0::32, 1, 0>>)
    :ok = send_packet(peer, <<@ref_miss, 1::32, 1::32, 0::32, 2::16>>)
    :ok = send_packet(peer, <<@request_keyframe, 0::32, 1::32>>)
    :ok = send_packet(peer, <<@key, ?j::32, 0, 1::32>>)
    assert_receive {:minga_input, {:key_press, ?j, 0, 1}}
    refute_received {:minga_input, _}

    commands = [Protocol.encode_begin_frame(1, 0, 1), Protocol.encode_commit_frame(1)]
    assert {:refused, :not_ready} = Manager.send_render_commands(third, commands)

    :ok = send_packet(peer, ready(100) <> <<3, epoch::64>>)
    assert_receive {:minga_input, {:ready, 100, 24, 3}}
    assert :accepted = Manager.send_render_commands(third, commands)
    assert receive_packet(peer) == IO.iodata_to_binary(commands)

    :ok = send_packet(peer, ready(121) <> <<0, epoch::64>>)
    :ok = send_packet(peer, <<@applied, 1::32, 1::32>>)
    assert_receive {:minga_input, {:frame_applied, 1, 1}}
    refute_received {:minga_input, _}
    assert Manager.terminal_size(third) == {100, 24}
  end

  test "EOF during the attachment gap ends the connection instead of probing it" do
    {peer, transport} = connected_socket()
    manager = start_manager(transport)
    :ok = Manager.subscribe(manager)
    :ok = send_packet(peer, ready(80))
    assert_receive {:minga_input, {:ready, 80, 24, 0}}
    :ok = stop_supervised!(Manager)

    :erlang.trace(transport, true, [:receive])
    assert :ok = :socket.shutdown(peer, :write)
    assert_receive {:trace, ^transport, :receive, {port, :eof}} when is_port(port)
    :erlang.trace(transport, false, [:receive])

    replacement = start_manager(transport)
    refute Manager.ready?(replacement)

    assert :disconnected =
             Manager.send_lifecycle_command(replacement, Protocol.encode_set_title("not written"))
  end

  defp start_manager(transport, options \\ []) do
    start_supervised!(
      {Manager,
       [name: nil, renderer_path: "", port_mode: :connected, connected_transport: transport] ++
         options}
    )
  end

  defp connected_socket(name \\ nil) do
    path = Path.join(System.tmp_dir!(), "minga-port-#{System.unique_integer([:positive])}")
    {:ok, listener} = :socket.open(:local, :stream)
    :ok = :socket.bind(listener, %{family: :local, path: path})
    :ok = :socket.listen(listener)
    {:ok, peer} = :socket.open(:local, :stream)
    :ok = :socket.setopt(peer, :socket, :sndbuf, 4_096)
    :ok = :socket.connect(peer, %{family: :local, path: path})
    {:ok, endpoint} = :socket.accept(listener)
    :ok = :socket.close(listener)
    File.rm!(path)
    {:ok, fd} = :socket.getopt(endpoint, :otp, :fd)

    transport =
      start_supervised!(
        {ConnectedTransport,
         name: name, port_opener: fn {:fd, 0, 1}, opts -> Port.open({:fd, fd, fd}, opts) end}
      )

    {peer, transport}
  end

  defp send_packet(peer, data),
    do: :socket.send(peer, <<byte_size(data)::32, data::binary>>, Call.timeout())

  defp receive_packet(peer) do
    assert {:ok, <<length::32>>} = :socket.recv(peer, 4, Call.timeout())
    assert {:ok, data} = :socket.recv(peer, length, Call.timeout())
    data
  end

  defp receive_frame(peer), do: receive_command(peer, @begin_frame)

  defp receive_command(peer, opcode) do
    case receive_packet(peer) do
      <<^opcode, _::binary>> = command -> command
      _other -> receive_command(peer, opcode)
    end
  end

  defp ready(cols) do
    version = Opcodes.protocol_version()
    <<@ready, cols::16, 24::16, 1, 7, 1, 2, 1, 0, 1, 0, 1, version::16>>
  end
end
