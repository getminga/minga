defmodule MingaEditor.Frontend.Manager do
  @moduledoc """
  GenServer that manages the frontend renderer Port.

  Operates in two modes depending on the `MINGA_PORT_MODE` env var:

  - **Spawn mode** (default): BEAM is the parent process. Port.Manager
    spawns the GUI/TUI binary as a child via `Port.open({:spawn_executable, ...})`.
    Used in development and standalone TUI releases.

  - **Connected mode** (`MINGA_PORT_MODE=connected`): BEAM is a child of
    the GUI process. The GUI passes one end of a socketpair as our stdin,
    and Port.Manager opens `{:fd, 0, 0}` to read and write the protocol on
    it instead of spawning a child. Stdout and stderr stay ordinary outputs
    the GUI drains into its log, so nothing the VM prints can corrupt a frame.
    Used when launching from `Minga.app` (Finder, Spotlight, Dock).

  Both modes use identical `{:packet, 4}` framing. The protocol layer (event decoding, render commands, subscriber broadcasting) is the same.

  In spawn mode the manager owns the renderer process. When the manager stops, including during `System.stop/1`, it sends `renderer_shutdown` and waits, bounded by `:renderer_exit_timeout_ms`, for the renderer to restore the terminal and exit. The VM therefore never exits while the renderer is still leaving the alternate screen. If the renderer does not exit in time, the manager closes the Port; the renderer also restores the terminal on stdin EOF.

  Output admission always uses `Port.command/3` with `:nosuspend`. An unwritable transport is back-pressure: the macOS frontend hands one packet at a time to its main thread and stops reading while that thread is busy, so a full pipe means the frontend is behind, not gone. The manager retains one current frame, one latest coalesced replacement, the latest control batch per resource, and up to 16 file location actions and 16 drop results in order. A presentation operation is never retained: its caller reports an unwritable write to the IPC client as a failed operation, so it is written now or not at all. A frame-only interval that reaches `:output_failure_ms` (50 ms) drops the retained frames and requests correlated keyframe recovery. Retained controls carry effects a later frame does not repeat, so they keep waiting without a deadline, with frames coalescing behind them. A pipe that is actually closed reaches the manager as `:exit_status`, `:eof`, or a Port exit, not as an unwritable write. Synchronous admission calls keep frame binaries out of the manager mailbox while leaving the process free to receive frontend input between attempts.

  Subscribers register via `subscribe/1` and receive messages as:

      {:minga_input, event}

  Input events are defined in `MingaEditor.Frontend.Protocol`. Accepted
  handshakes report `{:ready, width, height, text_inset, origin}` as described
  by `MingaEditor.Frontend.Adapter`.
  """

  use GenServer

  @behaviour MingaEditor.Frontend.Adapter

  alias Minga.Protocol.Opcodes
  alias Minga.Telemetry
  alias Minga.Telemetry.StartupTimer
  alias MingaAgent.ImageInput
  alias MingaEditor.Extension.NativeFocus
  alias MingaEditor.Frontend.Manager.OutputHandler
  alias MingaEditor.Frontend.Manager.OutputPressure
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.TerminalOverrides
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding

  @typedoc "Renderer backend."
  @type backend :: MingaEditor.Frontend.Resolve.backend()

  @typedoc "Non-suspending frontend transport admission result."
  @type admission :: :accepted | :unwritable

  @typedoc "Admission result for a batch that may be a frame transaction; see `MingaEditor.Frontend.Adapter.frame_admission/0`."
  @type frame_admission :: admission() | {:refused, :not_ready}
  @type lifecycle_admission :: :accepted | :unwritable | :disconnected

  @typedoc "One recovery reservation: fresh generation and next usable wire sequence."
  @type recovery_context :: OutputPressure.recovery_context()

  # Bounded wait for a spawned renderer to restore the terminal and exit. It stays
  # below the default worker shutdown timeout (5 s) so the supervisor never kills
  # the manager while it waits.
  @renderer_exit_timeout_ms 2_000
  @max_pending_inputs 64

  @typedoc "Options for starting the port manager."
  @type start_opt ::
          {:name, GenServer.name() | nil}
          | {:renderer_path, String.t()}
          | {:backend, backend()}
          | {:port_mode, MingaEditor.Frontend.Manager.State.port_mode()}
          | {:port_opener, (term(), [term()] -> port())}
          | {:port_commander, MingaEditor.Frontend.Manager.State.port_commander()}
          | {:command_observer, ([binary()] -> term())}
          | {:output_retry_ms, pos_integer()}
          | {:output_failure_ms, non_neg_integer()}
          | {:frame_ack_timeout_ms, pos_integer()}
          | {:conn_epoch, pos_integer()}
          | {:tty_path, String.t() | nil}
          | {:renderer_env, (-> [{charlist(), charlist()}])}
          | {:renderer_exit_timeout_ms, non_neg_integer()}

  alias MingaEditor.Frontend.Manager.State, as: PortState

  @typedoc "Internal state."
  @type state :: PortState.t()

  # ── Client API ──

  @doc "Starts the port manager."
  @impl MingaEditor.Frontend.Adapter
  @spec start_link([start_opt()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Attempts non-suspending admission of encoded commands to the renderer."
  @impl MingaEditor.Frontend.Adapter
  @spec send_commands(GenServer.server() | nil, [binary()]) :: frame_admission()
  def send_commands(server \\ __MODULE__, commands)
  def send_commands(nil, commands) when is_list(commands), do: :unwritable

  def send_commands(server, commands) when is_list(commands) do
    GenServer.call(server, {:send_commands, commands}, :infinity)
  end

  @doc "Reconciles live content-addressed asset references and paces chunked `asset_put` delivery one chunk per tick."
  @spec sync_assets(
          GenServer.server() | nil,
          MapSet.t(String.t()),
          (String.t() -> {:ok, MingaEditor.Frontend.AssetChannel.payload()} | :error)
        ) :: :ok
  def sync_assets(server \\ __MODULE__, referenced, fetch)
  def sync_assets(nil, _referenced, _fetch), do: :ok

  def sync_assets(server, %MapSet{} = referenced, fetch) when is_function(fetch, 1) do
    GenServer.cast(server, {:sync_assets, referenced, fetch})
  end

  @doc "Reconciles live session image assets without blocking Manager or Editor on ArtifactStore reads."
  @spec sync_session_assets(
          [%{sha256: String.t(), media_type: String.t(), reference: term()}],
          pid() | nil
        ) :: :ok
  def sync_session_assets(images, session),
    do: sync_session_assets(__MODULE__, images, session, nil)

  @doc "Reconciles live session image assets without blocking Manager or Editor on ArtifactStore reads."
  @spec sync_session_assets(
          GenServer.server() | nil,
          [%{sha256: String.t(), media_type: String.t(), reference: term()}],
          pid() | nil
        ) :: :ok
  def sync_session_assets(server, images, session),
    do: sync_session_assets(server, images, session, nil)

  @doc "Reconciles live session image assets with an optional remote driver without blocking Manager or Editor."
  @spec sync_session_assets(
          GenServer.server() | nil,
          [%{sha256: String.t(), media_type: String.t(), reference: term()}],
          pid() | nil,
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
        ) :: :ok
  def sync_session_assets(nil, _images, _session, _driver), do: :ok

  def sync_session_assets(server, images, session, driver) when is_list(images) do
    GenServer.cast(server, {:sync_session_assets, images, session, driver})
  end

  @doc "Admits or retains inline-object asset bindings and reconciles session assets atomically."
  @spec sync_inline_object_assets(
          binary() | nil,
          [%{sha256: String.t(), media_type: String.t(), reference: term()}],
          pid() | nil
        ) :: :accepted | :retained | :unwritable
  def sync_inline_object_assets(cmd, images, session),
    do: sync_inline_object_assets(__MODULE__, cmd, images, session, nil)

  @doc "Admits or retains inline-object asset bindings and reconciles session assets atomically."
  @spec sync_inline_object_assets(
          GenServer.server() | nil,
          binary() | nil,
          [%{sha256: String.t(), media_type: String.t(), reference: term()}],
          pid() | nil
        ) :: :accepted | :retained | :unwritable
  def sync_inline_object_assets(server, cmd, images, session),
    do: sync_inline_object_assets(server, cmd, images, session, nil)

  @doc "Admits or retains inline-object asset bindings and reconciles session assets atomically with an optional remote driver."
  @spec sync_inline_object_assets(
          GenServer.server() | nil,
          binary() | nil,
          [%{sha256: String.t(), media_type: String.t(), reference: term()}],
          pid() | nil,
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
        ) :: :accepted | :retained | :unwritable
  def sync_inline_object_assets(nil, _cmd, _images, _session, _driver), do: :unwritable

  def sync_inline_object_assets(server, cmd, images, session, driver)
      when (is_nil(cmd) or is_binary(cmd)) and is_list(images) do
    GenServer.call(
      server,
      {:sync_inline_object_assets, cmd, images, session, driver},
      :infinity
    )
  end

  @doc "Attempts one lifecycle command without retaining it after rejection."
  @spec send_lifecycle_command(GenServer.server() | nil, binary()) :: lifecycle_admission()
  def send_lifecycle_command(server \\ __MODULE__, command)
  def send_lifecycle_command(nil, command) when is_binary(command), do: :disconnected

  def send_lifecycle_command(server, command) when is_binary(command) do
    GenServer.call(server, {:send_lifecycle_command, command}, :infinity)
  catch
    :exit, _reason -> :disconnected
  end

  @doc """
  Like `send_commands/2` but stamps the synchronous admission request with a monotonic send time. The receiver emits a `[:minga, :render, :hop_latency]` (`hop: :send_commands`) sample measuring the Renderer.Server to Port.Manager scheduling delay. Used only for the per-frame render batch on the keystroke path. A `nil` server means no frontend can receive the frame, so the batch is refused with `{:refused, :not_ready}`.
  """
  @spec send_render_commands(
          GenServer.server() | nil,
          [binary()],
          MingaEditor.Extension.PanelOffers.frame_binding(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.frame_binding()
        ) :: frame_admission()
  def send_render_commands(server, commands, panel_binding \\ nil, drawer_binding \\ :unchanged)

  def send_render_commands(nil, commands, _panel_binding, _drawer_binding) when is_list(commands),
    do: {:refused, :not_ready}

  def send_render_commands(server, commands, panel_binding, drawer_binding)
      when is_list(commands) do
    sent_at = System.monotonic_time(:microsecond)

    GenServer.call(
      server,
      {:send_render_commands, commands, sent_at, panel_binding, drawer_binding},
      :infinity
    )
  end

  @doc "Returns bounded output-pressure diagnostics."
  @spec output_pressure(GenServer.server()) :: OutputPressure.stats()
  def output_pressure(server \\ __MODULE__), do: GenServer.call(server, :output_pressure)

  @doc """
  Atomically reserves `{generation, next_frame_seq}` for the live connection.

  The sequence floor exceeds every admitted or applied wire sequence. The same
  reservation revokes retained old frames and fences later old-generation writes
  and acknowledgements; the renderer remains the sole per-frame sequence writer.
  """
  @spec reserve_recovery_context(GenServer.server()) :: recovery_context()
  def reserve_recovery_context(server \\ __MODULE__),
    do: GenServer.call(server, :reserve_recovery_context)

  @doc "Reports that an acknowledged frame lease timed out before its frontend result arrived."
  @spec report_frame_timeout(GenServer.server(), non_neg_integer(), non_neg_integer()) :: :ok
  def report_frame_timeout(server \\ __MODULE__, generation, frame_seq)
      when is_integer(generation) and generation >= 0 and is_integer(frame_seq) and frame_seq >= 0 do
    GenServer.cast(server, {:report_frame_timeout, generation, frame_seq})
  end

  @doc "Subscribes the calling process to receive input events."
  @impl MingaEditor.Frontend.Adapter
  @spec subscribe(GenServer.server()) :: :ok
  def subscribe(server \\ __MODULE__) do
    GenServer.call(server, {:subscribe, self()})
  end

  @doc "Returns the terminal size as `{width, height}`, or nil if not yet ready."
  @impl MingaEditor.Frontend.Adapter
  @spec terminal_size(GenServer.server()) :: {pos_integer(), pos_integer()} | nil
  def terminal_size(server \\ __MODULE__) do
    GenServer.call(server, :terminal_size)
  end

  @doc "Returns whether the renderer has sent its ready signal."
  @impl MingaEditor.Frontend.Adapter
  @spec ready?(GenServer.server()) :: boolean()
  def ready?(server \\ __MODULE__) do
    GenServer.call(server, :ready?)
  end

  @doc "Returns the frontend's reported capabilities."
  @impl MingaEditor.Frontend.Adapter
  @spec capabilities(GenServer.server()) :: MingaEditor.Frontend.Capabilities.t()
  def capabilities(server \\ __MODULE__) do
    GenServer.call(server, :capabilities)
  end

  # ── Server Callbacks ──

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    StartupTimer.mark(:frontend_port_spawn)

    # Trap exits so supervisor shutdown runs terminate/2, which asks the
    # spawned renderer to exit before the VM does.
    Process.flag(:trap_exit, true)

    # Keep raw inbound Port frames (including onboarding credentials) out of
    # OTP crash reports and sys:get_status dumps.
    Process.flag(:sensitive, true)

    # Port.Manager sends large binary render commands every frame.
    # Frequent full sweeps reclaim binary refs promptly.
    Process.flag(:fullsweep_after, 20)

    port_mode = Keyword.get(opts, :port_mode, Application.get_env(:minga, :port_mode, :spawn))
    renderer_path = Keyword.fetch!(opts, :renderer_path)
    port_opener = Keyword.get(opts, :port_opener, &Port.open/2)
    tty_path = Keyword.get(opts, :tty_path)

    state = %PortState{
      renderer_path: renderer_path,
      port_mode: port_mode,
      tty_path: tty_path,
      output_pressure: OutputPressure.new(),
      port_commander: Keyword.get(opts, :port_commander, &Port.command/3),
      command_observer: Keyword.get(opts, :command_observer),
      output_retry_ms: Keyword.get(opts, :output_retry_ms, 2),
      output_failure_ms: Keyword.get(opts, :output_failure_ms, 50),
      frame_ack_timeout_ms: Keyword.get(opts, :frame_ack_timeout_ms, 5_000),
      renderer_exit_timeout_ms:
        Keyword.get(opts, :renderer_exit_timeout_ms, @renderer_exit_timeout_ms),
      renderer_env: Keyword.get(opts, :renderer_env, &TerminalOverrides.launch_env/0),
      conn_epoch: Keyword.get(opts, :conn_epoch, 0)
    }

    result = {:ok, start_port(state, port_opener, opts[:backend])}

    # The editor authorizes each needs-you alert; the frontend delivers its selected presentation.
    if Keyword.get(opts, :backend) in [:gui, :gtk] do
      Minga.Events.subscribe(:agent_desktop_notification)
    end

    StartupTimer.mark(:frontend_port_ready)
    result
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), state()) :: {:reply, term(), state()}
  def handle_call({:subscribe, pid}, _from, state) do
    Process.monitor(pid)
    subscribers = [pid | state.subscribers] |> Enum.uniq()

    editor_epoch =
      if state.subscribers == [], do: state.editor_epoch + 1, else: state.editor_epoch

    new_state = %{state | subscribers: subscribers, editor_epoch: editor_epoch}

    # Replay the ready event to late subscribers. In connected mode
    # (GUI frontend), the frontend may send the ready event before any
    # subscriber registers. The event gets broadcast to an empty list
    # and is lost. Replaying it here ensures the Editor always receives
    # the initial dimensions and capabilities regardless of startup
    # ordering.
    #
    # What the frontend said about itself after ready follows it, in the same order. A frontend says these things
    # once (its place when it changes, its terminal report when it settles), so a subscriber that registers late,
    # or an Editor that restarts, would otherwise never learn them.
    case new_state do
      %{ready: true, terminal_size: {width, height}, text_inset: text_inset} ->
        send(pid, {:minga_input, {:ready, width, height, text_inset, new_state.ready_origin}})
        replay_connection_reports(pid, new_state)

      _ ->
        :ok
    end

    new_state = replay_pending_inputs(pid, new_state)

    {:reply, :ok, new_state}
  end

  def handle_call(:terminal_size, _from, state) do
    {:reply, state.terminal_size, state}
  end

  def handle_call(:ready?, _from, state) do
    {:reply, state.ready, state}
  end

  def handle_call(:capabilities, _from, state) do
    {:reply, state.capabilities, state}
  end

  def handle_call(:output_pressure, _from, state) do
    {:reply, OutputPressure.stats(state.output_pressure), state}
  end

  def handle_call(:reserve_recovery_context, _from, state) do
    {context, output_pressure} =
      OutputPressure.reserve_recovery_context(state.output_pressure)

    {:reply, context, %{state | output_pressure: output_pressure}}
  end

  def handle_call({:send_commands, commands}, _from, state) do
    {admission, state} = OutputHandler.admit_commands(state, commands)
    {:reply, admission, state}
  end

  def handle_call({:send_lifecycle_command, command}, _from, state) do
    {admission, state} = OutputHandler.admit_lifecycle_command(state, command)
    {:reply, admission, state}
  end

  def handle_call(
        {:send_render_commands, commands, sent_at, panel_binding, drawer_binding},
        _from,
        state
      ) do
    Telemetry.hop_latency(:send_commands, sent_at)
    commands = MingaEditor.SidebarCapacity.attach(commands, panel_binding)
    if state.command_observer, do: state.command_observer.(commands)

    {admission, state} =
      OutputHandler.admit_commands(state, commands, panel_binding, drawer_binding)

    {:reply, admission, state}
  end

  def handle_call({:sync_inline_object_assets, cmd, images, session}, from, state) do
    handle_call({:sync_inline_object_assets, cmd, images, session, nil}, from, state)
  end

  def handle_call({:sync_inline_object_assets, cmd, images, session, driver}, _from, state) do
    case admit_inline_object_binding(state, cmd) do
      {:unwritable, next_state} ->
        {:reply, :unwritable, next_state}

      {admission, next_state} ->
        {:reply, admission, reconcile_session_assets(next_state, images, session, driver)}
    end
  end

  @op_gui_action Opcodes.gui_action()
  @gui_action_drop_files Opcodes.gui_action_drop_files()
  @gui_action_drop_image_data Opcodes.gui_action_drop_image_data()
  @gui_action_onboarding_api_key_save Opcodes.gui_action_onboarding_api_key_save()
  @gui_action_onboarding_gateway_update Opcodes.gui_action_onboarding_gateway_update()

  @impl true
  @spec format_status(map()) :: map()
  def format_status(status) do
    status = status |> Map.replace(:log, :redacted) |> redact_status_queue()

    if marker = port_redaction(Map.get(status, :message)) do
      status
      |> Map.replace(:message, marker)
      |> Map.replace(:reason, :redacted)
    else
      status
    end
  end

  @spec redact_status_queue(map()) :: map()
  defp redact_status_queue(%{queue: queue} = status) when is_list(queue) do
    redacted =
      Enum.map(queue, fn msg ->
        port_redaction(msg) || msg
      end)

    Map.put(status, :queue, redacted)
  end

  defp redact_status_queue(status), do: status

  @spec port_redaction(term()) :: atom() | nil
  defp port_redaction(
         {_port, {:data, <<@op_gui_action, @gui_action_drop_files, _id::32, 2, _::binary>>}}
       ),
       do: :redacted_home_drop_frame

  defp port_redaction({:minga_input, {:gui_action, {:drop_files, _, {:home, _}, _}}}),
    do: :redacted_home_drop_frame

  defp port_redaction(
         {_port, {:data, <<@op_gui_action, @gui_action_drop_image_data, _::binary>>}}
       ),
       do: :redacted_image_data_drop_frame

  defp port_redaction({:minga_input, {:gui_action, {:drop_image_data, _, _, _}}}),
    do: :redacted_image_data_drop_frame

  defp port_redaction({:drop_image_prepared, _, _}),
    do: :redacted_image_data_drop_frame

  defp port_redaction({:minga_input, {:drop_image_prepared, _, _}}),
    do: :redacted_image_data_drop_frame

  defp port_redaction(message) do
    if sensitive_port_message?(message), do: :redacted_credential_frame
  end

  @spec sensitive_port_message?(term()) :: boolean()
  defp sensitive_port_message?(
         {_port, {:data, <<@op_gui_action, @gui_action_onboarding_api_key_save, _rest::binary>>}}
       ),
       do: true

  defp sensitive_port_message?(
         {_port,
          {:data, <<@op_gui_action, @gui_action_onboarding_gateway_update, 2::8, _rest::binary>>}}
       ),
       do: true

  defp sensitive_port_message?({:minga_input, {:gui_action, {:onboarding_api_key_save, _, _}}}),
    do: true

  defp sensitive_port_message?(
         {:minga_input, {:gui_action, {:onboarding_gateway_update, {:set_token, _}}}}
       ),
       do: true

  defp sensitive_port_message?(_message), do: false

  @impl true
  @spec handle_cast(term(), state()) :: {:noreply, state()}
  def handle_cast({:report_frame_timeout, generation, frame_seq}, state) do
    {:noreply, OutputHandler.report_frame_timeout(state, generation, frame_seq)}
  end

  def handle_cast({:sync_assets, referenced, fetch}, state) do
    {channel, release_commands} =
      MingaEditor.Frontend.AssetChannel.reconcile(state.asset_channel, referenced, fetch)

    state = %{state | asset_channel: channel}

    state =
      case release_commands do
        [] ->
          state

        commands ->
          {_admission, next_state} = OutputHandler.admit_commands(state, commands)
          next_state
      end

    if MingaEditor.Frontend.AssetChannel.pending_count(state.asset_channel) > 0 do
      send(self(), :send_next_asset_chunk)
    end

    {:noreply, state}
  end

  def handle_cast({:sync_session_assets, images, session}, state) do
    {:noreply, reconcile_session_assets(state, images, session, nil)}
  end

  def handle_cast({:sync_session_assets, images, session, driver}, state) do
    {:noreply, reconcile_session_assets(state, images, session, driver)}
  end

  @impl true
  @spec handle_info(term(), state()) :: {:noreply, state()} | {:stop, term(), state()}
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    case data |> Protocol.decode_event() |> with_text_inset() do
      {:ok, event} ->
        handle_decoded_event(event, state)

      {:error, reason} ->
        opcode =
          case data do
            <<op, _rest::binary>> -> "0x" <> Integer.to_string(op, 16)
            <<>> -> "none"
          end

        Minga.Log.warning(
          :port,
          "Failed to decode event: #{inspect(reason)}, opcode: #{opcode}, bytes: #{byte_size(data)}"
        )

        {:noreply, state}
    end
  end

  def handle_info({:minga_event, :agent_desktop_notification, notification}, state) do
    {:noreply,
     MingaEditor.Frontend.Manager.AgentNotifications.send_notification(state, notification)}
  end

  def handle_info(:retry_agent_notification_withdrawals, state) do
    {:noreply, MingaEditor.Frontend.Manager.AgentNotifications.retry_withdrawals(state)}
  end

  def handle_info({:retry_frontend_output, token}, state) do
    {:noreply, OutputHandler.retry(state, token)}
  end

  def handle_info({:in_flight_frame_timeout, token, generation, frame_seq}, state) do
    {:noreply, OutputHandler.in_flight_timeout(state, token, generation, frame_seq)}
  end

  def handle_info({:write_due_reset_probe, epoch, generation, frame_seq}, state) do
    {:noreply, OutputHandler.write_due_reset_probe(state, epoch, generation, frame_seq)}
  end

  def handle_info({:drop_image_prepared, ref, prepared_payload}, state) do
    broadcast(state.subscribers, {:minga_input, {:drop_image_prepared, ref, prepared_payload}})
    {:noreply, state}
  end

  def handle_info({:asset_bytes_loaded, _load_ref, sha256, media_type, bytes}, state) do
    handle_info({:asset_bytes_loaded, sha256, media_type, bytes}, state)
  end

  def handle_info({:asset_bytes_loaded, sha256, media_type, bytes}, state) do
    was_empty? = MingaEditor.Frontend.AssetChannel.pending_count(state.asset_channel) == 0

    {channel, enqueued?} =
      MingaEditor.Frontend.AssetChannel.enqueue_loaded(
        state.asset_channel,
        sha256,
        media_type,
        bytes
      )

    if enqueued? and was_empty? do
      send(self(), :send_next_asset_chunk)
    end

    {:noreply, %{state | asset_channel: channel}}
  end

  def handle_info({:asset_bytes_failed, load_ref, sha256}, state) do
    channel =
      MingaEditor.Frontend.AssetChannel.mark_load_failed(state.asset_channel, sha256, load_ref)

    {:noreply, %{state | asset_channel: channel}}
  end

  def handle_info({:asset_bytes_failed, sha256}, state) do
    channel = MingaEditor.Frontend.AssetChannel.mark_load_failed(state.asset_channel, sha256)
    {:noreply, %{state | asset_channel: channel}}
  end

  def handle_info(:send_next_asset_chunk, state) do
    case MingaEditor.Frontend.AssetChannel.peek_chunk(state.asset_channel) do
      :empty ->
        {:noreply, state}

      {:ok, command} ->
        send_peeked_asset_chunk(state, command)
    end
  end

  def handle_info({port, {:exit_status, 0}}, %{port: port} = state) do
    Minga.Log.info(:port, "Renderer: exited normally")
    maybe_stop_system(0)
    {:noreply, OutputHandler.disconnect(state)}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Minga.Log.error(:port, "Renderer: crashed (exit #{status})")
    maybe_stop_system(1)
    {:noreply, OutputHandler.disconnect(state)}
  end

  # In connected mode ({:fd, 0, 0}), EOF on the stdin socket means the GUI parent closed its end or exited.
  # Shut down cleanly, same as a normal exit in spawn mode.
  def handle_info({port, :eof}, %{port: port} = state) do
    Minga.Log.info(:port, "GUI parent disconnected (stdin EOF)")
    maybe_stop_system(0)
    {:noreply, OutputHandler.disconnect(state)}
  end

  # Trapping exits turns the Port's exit signal into a message. A normal close
  # follows `:exit_status` or `:eof`, which own the lifecycle. Any other reason
  # is a Port failure and stops the manager, as the untrapped link did.
  def handle_info({:EXIT, port, :normal}, %{port: port} = state), do: {:noreply, state}

  def handle_info({:EXIT, port, reason}, %{port: port} = state),
    do: {:stop, reason, OutputHandler.disconnect(state)}

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    state = MingaEditor.Frontend.Manager.AgentNotifications.owner_down(state, pid, ref)
    had_subscriber? = Enum.member?(state.subscribers, pid)
    subscribers = Enum.reject(state.subscribers, &(&1 == pid))
    dropped_last? = had_subscriber? and subscribers == []

    editor_epoch = if dropped_last?, do: state.editor_epoch + 1, else: state.editor_epoch

    {input_drawer, input_frame, input_drawer_epoch} =
      if dropped_last? and state.input_drawer == :unowned do
        {:unknown, nil, nil}
      else
        {state.input_drawer, state.input_frame, state.input_drawer_epoch}
      end

    {:noreply,
     %{
       state
       | subscribers: subscribers,
         editor_epoch: editor_epoch,
         input_drawer: input_drawer,
         input_frame: input_frame,
         input_drawer_epoch: input_drawer_epoch
     }}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @spec admit_inline_object_binding(state(), binary() | nil) ::
          {:accepted | :retained | :unwritable, state()}
  defp admit_inline_object_binding(%{port: nil} = state, _cmd), do: {:unwritable, state}
  defp admit_inline_object_binding(state, nil), do: {:accepted, state}

  defp admit_inline_object_binding(state, cmd) when is_binary(cmd) do
    case OutputHandler.admit_commands(state, [cmd]) do
      {:accepted, next_state} -> {:accepted, next_state}
      {:unwritable, next_state} -> {:retained, next_state}
    end
  end

  @spec reconcile_session_assets(
          state(),
          [map()],
          pid() | nil,
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
        ) :: state()
  defp reconcile_session_assets(state, images, session, driver) do
    by_sha = Map.new(images, fn img -> {img.sha256, img} end)
    referenced = by_sha |> Map.keys() |> MapSet.new()
    source_key = asset_source_key(session, driver)

    {channel, missing, release_commands} =
      MingaEditor.Frontend.AssetChannel.plan_async_with_source(
        state.asset_channel,
        referenced,
        source_key
      )

    state = %{state | asset_channel: channel}

    state =
      case release_commands do
        [] ->
          state

        commands ->
          {_admission, next_state} = OutputHandler.admit_commands(state, commands)
          next_state
      end

    manager = self()

    Enum.reduce(missing, state, fn {sha256, load_ref}, acc ->
      case {session, Map.get(by_sha, sha256)} do
        {pid, %{media_type: media_type, reference: reference}} when is_pid(pid) ->
          start_asset_reader(manager, load_ref, pid, sha256, media_type, reference, driver)
          acc

        _unavailable ->
          %{
            acc
            | asset_channel:
                MingaEditor.Frontend.AssetChannel.mark_load_failed(
                  acc.asset_channel,
                  sha256,
                  load_ref
                )
          }
      end
    end)
  end

  @spec asset_source_key(pid() | nil, MingaEditor.Remote.SessionClient.Attachment.t() | nil) ::
          {pid(), pid() | nil} | nil
  defp asset_source_key(pid, %MingaEditor.Remote.SessionClient.Attachment{pid: driver_pid})
       when is_pid(pid),
       do: {pid, driver_pid}

  defp asset_source_key(pid, _driver) when is_pid(pid), do: {pid, nil}
  defp asset_source_key(_session, _driver), do: nil

  @spec send_peeked_asset_chunk(state(), binary()) :: {:noreply, state()}
  defp send_peeked_asset_chunk(state, command) do
    case OutputHandler.admit_asset_chunk(state, command) do
      {:accepted, next_state} ->
        channel = MingaEditor.Frontend.AssetChannel.drop_chunk(next_state.asset_channel)

        if MingaEditor.Frontend.AssetChannel.pending_count(channel) > 0 do
          Process.send_after(self(), :send_next_asset_chunk, 4)
        end

        {:noreply, %{next_state | asset_channel: channel}}

      {:unwritable, next_state} ->
        if next_state.port != nil and next_state.ready do
          Process.send_after(self(), :send_next_asset_chunk, 8)
        end

        {:noreply, next_state}
    end
  end

  @spec start_asset_reader(
          pid(),
          reference(),
          pid(),
          String.t(),
          String.t(),
          term(),
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
        ) :: :ok
  defp start_asset_reader(manager, load_ref, session, sha256, media_type, reference, driver) do
    reader = fn ->
      send(manager, read_asset_bytes(load_ref, session, sha256, media_type, reference, driver))
    end

    case Process.whereis(Minga.Eval.TaskSupervisor) do
      nil ->
        {:ok, _pid} = Task.start(reader)

      supervisor ->
        case Task.Supervisor.start_child(supervisor, reader) do
          {:ok, _pid} -> :ok
          {:error, _reason} -> send(manager, {:asset_bytes_failed, load_ref, sha256})
        end
    end

    :ok
  catch
    :exit, _reason ->
      send(manager, {:asset_bytes_failed, load_ref, sha256})
      :ok
  end

  @spec read_asset_bytes(
          reference(),
          pid(),
          String.t(),
          String.t(),
          term(),
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
        ) :: tuple()
  defp read_asset_bytes(load_ref, session, sha256, media_type, reference, driver)
       when node(session) != node() do
    case MingaEditor.Remote.SessionClient.read_image_bytes(session, reference, driver) do
      {:ok, bytes} -> {:asset_bytes_loaded, load_ref, sha256, media_type, bytes}
      _error -> {:asset_bytes_failed, load_ref, sha256}
    end
  catch
    :exit, _reason -> {:asset_bytes_failed, load_ref, sha256}
  end

  defp read_asset_bytes(load_ref, session, sha256, media_type, reference, _driver) do
    # minga:allow-blocking — runs in an async asset-reader task, never on Editor or Manager
    with {:ok, store} <- MingaAgent.Session.artifact_store(session),
         {:ok, bytes} <- MingaAgent.DraftAttachment.read_bytes(store, reference) do
      {:asset_bytes_loaded, load_ref, sha256, media_type, bytes}
    else
      _error -> {:asset_bytes_failed, load_ref, sha256}
    end
  catch
    :exit, _reason -> {:asset_bytes_failed, load_ref, sha256}
  end

  @impl true
  @spec terminate(term(), state()) :: :ok
  def terminate(_reason, state), do: stop_renderer(state)

  # ── Private ──

  # A spawned renderer must restore the terminal before the VM exits. If the VM
  # exits first, the launcher returns while the renderer is still writing the
  # restore sequence: a shell prints its prompt on the alternate screen, and when
  # the launcher is the terminal's session leader the kernel revokes the
  # terminal, so the late restore write is lost. Ask the renderer to exit, wait
  # for it, then close the Port. Connected mode does not own the frontend
  # process, so it has nothing to stop.
  @spec stop_renderer(state()) :: :ok
  # A frontend that draws no gutter margins sends ready and resize without a text inset, which means 0.
  @spec with_text_inset({:ok, Protocol.input_event()} | {:error, :malformed | :unknown_opcode}) ::
          {:ok, term()} | {:error, :malformed | :unknown_opcode}
  defp with_text_inset({:ok, {:ready, width, height, caps, protocol_version}}),
    do: {:ok, {:ready, width, height, caps, protocol_version, 0, nil}}

  defp with_text_inset({:ok, {:ready, width, height, caps, protocol_version, text_inset}}),
    do: {:ok, {:ready, width, height, caps, protocol_version, text_inset, nil}}

  defp with_text_inset(
         {:ok, {:ready, width, height, caps, protocol_version, text_inset, conn_epoch}}
       ),
       do: {:ok, {:ready, width, height, caps, protocol_version, text_inset, conn_epoch}}

  defp with_text_inset({:ok, {:resize, width, height}}), do: {:ok, {:resize, width, height, 0}}
  defp with_text_inset(decoded), do: decoded

  defp stop_renderer(%{port_mode: :spawn, port: port} = state) when is_port(port) do
    case OutputHandler.admit_final_command(state, Protocol.encode_renderer_shutdown()) do
      :accepted -> await_renderer_exit(port, state.renderer_exit_timeout_ms)
      :unwritable -> :ok
    end

    close_port(port)
  end

  defp stop_renderer(_state), do: :ok

  @spec await_renderer_exit(port(), non_neg_integer()) :: :ok
  defp await_renderer_exit(port, timeout_ms) do
    receive do
      {^port, {:exit_status, _status}} -> :ok
      {:EXIT, ^port, _reason} -> :ok
    after
      timeout_ms ->
        Minga.Log.warning(
          :port,
          "Renderer did not exit within #{timeout_ms}ms of renderer_shutdown; closing its port"
        )
    end
  end

  # The Port is already closed when the renderer exited first.
  @spec close_port(port()) :: :ok
  defp close_port(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec start_port(state(), fun(), backend() | nil) :: state()
  defp start_port(%{port_mode: :connected} = state, port_opener, _backend) do
    # Connected mode: the GUI parent passed one end of a socketpair as stdin.
    # Read and write the protocol on fd 0 only, with the same {:packet, 4}
    # framing used in spawn mode. Stdout is not the protocol, because Mix,
    # Hex, extensions and the VM itself can print to it at any time, and one
    # stray byte there would be read as a frame length.
    epoch = if state.conn_epoch > 0, do: state.conn_epoch, else: next_conn_epoch()
    port = port_opener.({:fd, 0, 0}, [:binary, {:packet, 4}, :eof])

    probed_state = %{
      state
      | port: port,
        ready: false,
        conn_epoch: epoch,
        pending_probe: :sent,
        pending_probe_epoch: epoch,
        input_drawer: :unknown,
        input_frame: nil
    }

    {_admission, updated_state} =
      OutputHandler.write_control(probed_state, Protocol.encode_reset_probe(epoch))

    updated_state
  end

  defp start_port(state, port_opener, backend) do
    # Spawn mode: we're the parent. Launch the GUI binary as a child process.
    if File.exists?(state.renderer_path) do
      # The environment is built at each start, so a restarted renderer gets the current `:terminal_features`.
      # Connected mode has no such moment: something else started the frontend.
      env = tty_env(state.tty_path) ++ state.renderer_env.()

      # A terminal attach can spawn the executable inside Minga.app. That
      # renderer serves this core over stdio; it must not boot another one.
      args = if backend == :gui, do: [{:args, [~c"--minga-stdio-renderer"]}], else: []

      port =
        port_opener.(
          {:spawn_executable, state.renderer_path},
          [:binary, :exit_status, {:packet, 4}, :use_stdio, {:env, env} | args]
        )

      input_drawer = if backend in [:gui, :gtk], do: :unowned, else: :legacy
      %{state | port: port, input_drawer: input_drawer, input_frame: nil}
    else
      state
    end
  end

  @spec tty_env(String.t() | nil) :: [{charlist(), charlist()}]
  defp tty_env(nil), do: []
  defp tty_env(path) when is_binary(path), do: [{~c"MINGA_TTY", String.to_charlist(path)}]

  @doc """
  Builds a `/dev/` path from the tty name returned by `ps -o tty=`.

  The format varies by OS and version:
  - macOS long form: `"ttys008"` → `"/dev/ttys008"`
  - macOS short form: `"s003"` → `"/dev/ttys003"`
  - Linux: `"pts/3"` → `"/dev/pts/3"`

  Checks if `/dev/{name}` exists first (handles long form and Linux).
  Falls back to `/dev/tty{name}` for short forms.

  Returns `nil` when the process has no controlling terminal. `ps -o tty=`
  reports this as all question marks: `"??"` on macOS, `"?"` on Linux. Without
  this guard we would build a bogus path like `/dev/tty?`, which the Go renderer
  cannot open and crashes on. Returning `nil` lets the renderer fall back to
  `/dev/tty`.
  """
  @spec tty_path_for(String.t()) :: String.t() | nil
  def tty_path_for(tty_name) do
    if no_controlling_tty?(tty_name) do
      nil
    else
      path = "/dev/#{tty_name}"

      if File.exists?(path) do
        path
      else
        "/dev/tty#{tty_name}"
      end
    end
  end

  @spec no_controlling_tty?(String.t()) :: boolean()
  defp no_controlling_tty?(tty_name) do
    trimmed = String.trim(tty_name)
    trimmed == "" or trimmed == String.duplicate("?", String.length(trimmed))
  end

  @spec log_renderer_message(String.t(), Minga.Log.subsystem(), String.t()) :: :ok
  # Attachment size refusals from native frontends must always reach *Messages*
  # even when :log_level_port or :log_level_gui filters ordinary port warnings.
  defp log_renderer_message("WARN", _subsystem, "Not attached:" <> _ = text),
    do: Minga.Log.message(:warning, :agent, text)

  defp log_renderer_message("ERR", subsystem, text), do: Minga.Log.error(subsystem, text)
  defp log_renderer_message("WARN", subsystem, text), do: Minga.Log.warning(subsystem, text)
  defp log_renderer_message("DEBUG", subsystem, text), do: Minga.Log.debug(subsystem, text)
  defp log_renderer_message(_level, subsystem, text), do: Minga.Log.info(subsystem, text)

  # Handle a `ready` handshake that carries the frontend's compiled-in
  # protocol_version. Only an exact match proceeds: a mismatch (including 0, a
  # frontend built before this mechanism) means the frontend was built against a
  # different wire contract, so the BEAM sends an explicit `protocol_error` and
  # does NOT mark it ready. This way the BEAM never streams frames the frontend
  # cannot decode (silent desync); the frontend displays the error and the
  # operator rebuilds it with `mix protocol.gen`.
  defguardp is_native_editing_action(action)
            when action in [:cmd_copy, :cmd_cut] or
                   (is_tuple(action) and tuple_size(action) == 2 and
                      ((elem(action, 0) == :execute_command and
                          elem(action, 1) in [
                            "paste_system_clipboard",
                            "paste_before",
                            "paste_after",
                            "undo",
                            "redo",
                            "select_all"
                          ]) or
                         elem(action, 0) in [
                           :search_replace,
                           :search_replace_all,
                           :space_leader_gesture
                         ])) or
                   (is_tuple(action) and tuple_size(action) == 7 and
                      elem(action, 0) == :surface_action_payload and elem(action, 1) == 8 and
                      elem(action, 3) == "set_query" and elem(action, 4) == 0 and
                      elem(action, 5) == 0)

  @spec handle_decoded_event(term(), state()) :: {:noreply, state()}
  defp handle_decoded_event(
         {:ready, width, height, caps, protocol_version, text_inset, event_epoch},
         state
       ) do
    handle_ready(state, {width, height, text_inset}, caps, protocol_version, event_epoch)
  end

  defp handle_decoded_event({:capabilities_updated, caps}, state) do
    new_state = %{state | capabilities: caps}
    broadcast(new_state.subscribers, {:minga_input, {:capabilities_updated, caps}})
    {:noreply, new_state}
  end

  defp handle_decoded_event({:frontend_foreground, status}, state) do
    new_state = %{state | foreground: status}
    broadcast(new_state.subscribers, {:minga_input, {:frontend_foreground, status}})
    {:noreply, new_state}
  end

  defp handle_decoded_event({:terminal_report, report}, state) do
    new_state = %{state | terminal_report: report}
    broadcast(new_state.subscribers, {:minga_input, {:terminal_report, report}})
    {:noreply, new_state}
  end

  defp handle_decoded_event({:resize, width, height, text_inset}, state) do
    {:noreply, resize(state, width, height, text_inset)}
  end

  defp handle_decoded_event({:sidebar_capacity, token, epoch, _, _} = sample, state) do
    if state.ready and
         match?(
           {:sidebar_layout, {^token, ^epoch}, _},
           state.output_pressure.displayed_panel_version
         ) do
      broadcast(state.subscribers, {:minga_input, sample})
    end

    {:noreply, state}
  end

  defp handle_decoded_event(
         {:frame_applied, generation, frame_seq} = event,
         %{ready: true} = state
       ) do
    {:noreply, OutputHandler.frame_applied(state, event, generation, frame_seq)}
  end

  defp handle_decoded_event({:frame_applied, generation, frame_seq}, state) do
    {:noreply, OutputHandler.observe_probe_drawer_ack(state, generation, frame_seq)}
  end

  defp handle_decoded_event(
         {:frame_rejected, generation, frame_seq, last_applied, _reason, disposition} = event,
         %{ready: true} = state
       ) do
    {:noreply,
     OutputHandler.frame_rejected(
       state,
       event,
       generation,
       frame_seq,
       last_applied,
       disposition
     )}
  end

  defp handle_decoded_event({:frame_rejected, _, _, _, _, _}, state),
    do: {:noreply, state}

  defp handle_decoded_event(
         {:window_ref_miss, generation, frame_seq, last_applied, _window_id} = event,
         %{ready: true} = state
       ) do
    {:noreply, OutputHandler.window_ref_miss(state, event, generation, frame_seq, last_applied)}
  end

  defp handle_decoded_event({:window_ref_miss, _, _, _, _}, state),
    do: {:noreply, state}

  defp handle_decoded_event(
         {:request_keyframe, last_applied, failed_generation} = event,
         %{ready: true} = state
       ) do
    {:noreply, OutputHandler.request_keyframe(state, event, failed_generation, last_applied)}
  end

  defp handle_decoded_event({:request_keyframe, _, _}, state),
    do: {:noreply, state}

  defp handle_decoded_event({:log_message, level, text}, state) do
    subsystem = if state.capabilities.frontend_type == :native_gui, do: :gui, else: :port
    log_renderer_message(level, subsystem, text)
    {:noreply, state}
  end

  defp handle_decoded_event({:key_press, cp, mods, seq}, %{input_drawer: displayed} = state)
       when displayed != :legacy do
    {:noreply, deliver_or_queue_input(state, {:key_press, cp, mods, seq, nil, displayed})}
  end

  defp handle_decoded_event(
         {:key_press, cp, mods, seq, offer},
         %{input_drawer: displayed} = state
       )
       when displayed != :legacy do
    {:noreply, deliver_or_queue_input(state, {:key_press, cp, mods, seq, offer, displayed})}
  end

  defp handle_decoded_event({:paste_event, text}, %{input_drawer: displayed} = state)
       when displayed != :legacy do
    {:noreply, deliver_or_queue_input(state, {:paste_event, text, displayed})}
  end

  defp handle_decoded_event(
         {:gui_action, {:text_commit, :ordered, text}},
         %{input_drawer: displayed} = state
       )
       when displayed != :legacy do
    {:noreply,
     deliver_or_queue_input(state, {:gui_action, {:text_commit, {:ordered, displayed}, text}})}
  end

  defp handle_decoded_event(
         {:gui_action, {:text_commit, {:document, window_id, presentation_id}, text}},
         %{input_drawer: displayed} = state
       )
       when displayed != :legacy do
    {:noreply,
     deliver_or_queue_input(
       state,
       {:gui_action, {:text_commit, {:document, window_id, presentation_id, displayed}, text}}
     )}
  end

  defp handle_decoded_event(
         {:gui_action, action},
         %{input_drawer: displayed} = state
       )
       when displayed != :legacy and is_native_editing_action(action) do
    {:noreply, deliver_or_queue_input(state, {:gui_action, {:witnessed, displayed, action}})}
  end

  defp handle_decoded_event(
         {:gui_action, {:extension_focus, surface, :enter, offer}},
         %{output_pressure: %{in_flight: in_flight}} = state
       )
       when in_flight != nil do
    %{generation: generation, frame_seq: seq, panel_binding: binding} = in_flight

    pending =
      NativeFocus.in_flight(
        MingaEditor.SidebarCapacity.unwrap(binding),
        {generation, seq},
        surface,
        offer
      )

    broadcast(
      state.subscribers,
      {:minga_input, {:extension_focus_enter, surface, offer, pending}}
    )

    {:noreply, state}
  end

  defp handle_decoded_event(
         {:gui_action, {:drop_image_data, drop_id, target, image_data}},
         state
       ) do
    ref = make_ref()
    metadata = ImageInput.pending_metadata(ref, image_data)

    broadcast(
      state.subscribers,
      {:minga_input, {:gui_action, {:drop_image_data, drop_id, target, metadata}}}
    )

    start_drop_image_preparer(self(), ref, image_data)
    {:noreply, state}
  end

  defp handle_decoded_event(event, state) do
    broadcast(state.subscribers, {:minga_input, seal_onboarding_credentials(event)})
    {:noreply, state}
  end

  @spec start_drop_image_preparer(pid(), reference(), ImageInput.raw_payload()) :: :ok
  defp start_drop_image_preparer(manager, ref, image_data) do
    preparer = fn ->
      prepared = ImageInput.prepare_raw(image_data)
      send(manager, {:drop_image_prepared, ref, prepared})
    end

    case Process.whereis(Minga.Eval.TaskSupervisor) do
      nil ->
        {:ok, _pid} = Task.start(preparer)

      supervisor ->
        case Task.Supervisor.start_child(supervisor, preparer) do
          {:ok, _pid} ->
            :ok

          {:error, _reason} ->
            fallback = %{
              display_name: ImageInput.raw_display_name(image_data),
              suggested_name: image_data.suggested_name,
              media_type: image_data.media_type,
              source_label: image_data.source_label,
              result: {:error, {:unreadable, "image preparation could not start"}}
            }

            send(manager, {:drop_image_prepared, ref, fallback})
        end
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  @spec seal_onboarding_credentials(term()) :: term()
  defp seal_onboarding_credentials({:gui_action, {:onboarding_api_key_save, provider_id, key}})
       when is_binary(key) do
    {:gui_action, {:onboarding_api_key_save, provider_id, MingaAgent.Credentials.Secret.new(key)}}
  end

  defp seal_onboarding_credentials(
         {:gui_action, {:onboarding_gateway_update, {:set_token, token}}}
       )
       when is_binary(token) and token != "" do
    {:gui_action,
     {:onboarding_gateway_update, {:set_token, MingaAgent.Credentials.Secret.new(token)}}}
  end

  defp seal_onboarding_credentials(event), do: event

  @spec handle_ready(
          state(),
          {pos_integer(), pos_integer(), Protocol.text_inset()},
          MingaEditor.Frontend.Capabilities.t(),
          non_neg_integer(),
          non_neg_integer() | nil
        ) :: {:noreply, state()}
  defp handle_ready(state, {width, height, text_inset}, caps, protocol_version, event_epoch) do
    expected = Minga.Protocol.Opcodes.protocol_version()

    cond do
      protocol_version != expected ->
        reject_protocol_mismatch(state, expected, protocol_version)

      is_integer(state.pending_probe_epoch) and event_epoch != state.pending_probe_epoch ->
        {:noreply, state}

      state.ready ->
        {:noreply, state}

      true ->
        cleared_state = OutputHandler.clear_in_flight_timer(state)

        new_state =
          %{
            cleared_state
            | ready: true,
              pending_probe: :none,
              pending_probe_epoch: nil,
              terminal_size: {width, height},
              text_inset: text_inset,
              capabilities: caps,
              foreground: nil,
              terminal_report: nil,
              output_pressure:
                OutputPressure.reset_connection_state(
                  cleared_state.output_pressure,
                  cleared_state.ready_origin
                )
          }
          |> OutputHandler.drain()

        broadcast(
          new_state.subscribers,
          {:minga_input, {:ready, width, height, text_inset, new_state.ready_origin}}
        )

        if MingaEditor.Frontend.AssetChannel.pending_count(new_state.asset_channel) > 0 do
          send(self(), :send_next_asset_chunk)
        end

        {:noreply, new_state}
    end
  end

  @spec resize(state(), pos_integer(), pos_integer(), Protocol.text_inset()) :: state()
  defp resize(state, width, height, text_inset) do
    new_state = %{state | terminal_size: {width, height}, text_inset: text_inset}
    broadcast(new_state.subscribers, {:minga_input, {:resize, width, height, text_inset}})
    new_state
  end

  @spec replay_connection_reports(pid(), state()) :: :ok
  defp replay_connection_reports(pid, state) do
    if state.foreground, do: send(pid, {:minga_input, {:frontend_foreground, state.foreground}})

    if state.terminal_report,
      do: send(pid, {:minga_input, {:terminal_report, state.terminal_report}})

    :ok
  end

  @spec reject_protocol_mismatch(state(), non_neg_integer(), non_neg_integer()) ::
          {:noreply, state()}
  defp reject_protocol_mismatch(state, expected, actual) do
    message =
      "Protocol version mismatch: this frontend speaks protocol v#{actual} but the editor " <>
        "speaks v#{expected}. Rebuild the frontend (mix protocol.gen) to match the editor."

    Minga.Log.error(:port, message)

    reject_protocol_mismatch_output(state, Protocol.encode_protocol_error(message))
  end

  @spec reject_protocol_mismatch_output(state(), binary()) :: {:noreply, state()}
  defp reject_protocol_mismatch_output(%{port: nil} = state, _command),
    do: {:noreply, %{state | ready: false}}

  defp reject_protocol_mismatch_output(state, command) do
    output_pressure = OutputPressure.revoke_frames(state.output_pressure)
    state = %{state | ready: false, output_pressure: output_pressure}

    {_admission, updated_state} = OutputHandler.write_control(state, command)
    {:noreply, updated_state}
  end

  @spec next_conn_epoch() :: pos_integer()
  defp next_conn_epoch do
    seq = System.unique_integer([:monotonic, :positive])
    rem(seq - 1, 0xFFFF_FFFF) + 1
  end

  @spec deliver_or_queue_input(state(), term()) :: state()
  defp deliver_or_queue_input(%{subscribers: [], input_drawer: displayed} = state, payload)
       when displayed != :legacy do
    pending = [{:minga_input, payload} | Enum.take(state.pending_inputs, @max_pending_inputs - 1)]
    %{state | pending_inputs: pending}
  end

  defp deliver_or_queue_input(state, payload) do
    msg =
      transform_input_witness(
        {:minga_input, payload},
        &KeyBinding.for_editor_epoch(&1, state.input_drawer_epoch, state.editor_epoch)
      )

    broadcast(state.subscribers, msg)
    state
  end

  @spec replay_pending_inputs(pid(), state()) :: state()
  defp replay_pending_inputs(_pid, %{pending_inputs: []} = state), do: state

  defp replay_pending_inputs(pid, state) do
    state.pending_inputs
    |> Enum.reverse()
    |> Enum.each(fn msg ->
      send(
        pid,
        transform_input_witness(msg, fn witness ->
          sanitize_witness(witness, state.input_drawer_epoch, state.editor_epoch)
        end)
      )
    end)

    %{state | pending_inputs: []}
  end

  @spec transform_input_witness(
          term(),
          (KeyBinding.displayed() -> KeyBinding.displayed())
        ) :: term()
  defp transform_input_witness({:minga_input, {:key_press, cp, mods, seq, offer, witness}}, fun) do
    {:minga_input, {:key_press, cp, mods, seq, offer, fun.(witness)}}
  end

  defp transform_input_witness({:minga_input, {:paste_event, text, witness}}, fun) do
    {:minga_input, {:paste_event, text, fun.(witness)}}
  end

  defp transform_input_witness(
         {:minga_input, {:gui_action, {:text_commit, {:ordered, witness}, text}}},
         fun
       ) do
    {:minga_input, {:gui_action, {:text_commit, {:ordered, fun.(witness)}, text}}}
  end

  defp transform_input_witness(
         {:minga_input, {:gui_action, {:text_commit, {:document, w, p, witness}, text}}},
         fun
       ) do
    {:minga_input, {:gui_action, {:text_commit, {:document, w, p, fun.(witness)}, text}}}
  end

  defp transform_input_witness({:minga_input, {:gui_action, {:witnessed, witness, action}}}, fun) do
    {:minga_input, {:gui_action, {:witnessed, fun.(witness), action}}}
  end

  defp transform_input_witness(msg, _fun), do: msg

  @spec sanitize_witness(KeyBinding.displayed(), non_neg_integer() | nil, non_neg_integer()) ::
          KeyBinding.displayed()
  defp sanitize_witness(:unowned, _drawer_epoch, _epoch), do: :unknown

  defp sanitize_witness(witness, drawer_epoch, epoch),
    do: KeyBinding.for_editor_epoch(witness, drawer_epoch, epoch)

  @spec broadcast([pid()], term()) :: :ok
  defp broadcast(subscribers, message) do
    Enum.each(subscribers, &send(&1, message))
  end

  @spec maybe_stop_system(non_neg_integer()) :: :ok
  defp maybe_stop_system(code) do
    if Application.get_env(:minga, :start_editor) do
      System.stop(code)
    end

    :ok
  end
end
