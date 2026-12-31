defmodule MingaEditor.Frontend.Emit do
  @moduledoc """
  Stage 7: Emit.

  Encodes the composed frame as semantic render-model protocol commands, then handles shared title and window-background side channels.
  """

  alias Minga.Frontend.Adapter.GUI.Caches, as: AdapterCaches
  alias MingaEditor.RenderModel.Builder, as: RenderModelBuilder
  alias MingaEditor.RenderPipeline.Chrome
  alias MingaEditor.RenderPipeline.ComposedFrame
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.ResourcePolicy
  alias MingaEditor.Renderer.Caches
  alias MingaEditor.UI.FontRegistry
  alias Minga.Telemetry

  @typedoc "Emit context containing only the data emit needs."
  @type ctx :: Context.t()

  @typedoc "Local refusal or frontend admission of one frame batch."
  @type frame_admission ::
          MingaEditor.Frontend.Adapter.frame_admission()
          | {:refused, :frame_byte_limit | {:encoding_error, Exception.t()}}

  @doc """
  Converts the frame to semantic protocol command binaries and sends them to the frontend port.

  Also sends title and window background color when they change
  (side-channel writes). Returns updated caches, the renderer-owned font
  registry, and the frame admission. An encoding error or a packet over the
  advertised byte limit is refused locally without a write.
  """
  @spec emit(ComposedFrame.t(), ctx(), Chrome.t() | nil, Caches.t()) ::
          {Caches.t(), FontRegistry.t(), frame_admission()}
  def emit(frame, ctx, chrome \\ nil, caches \\ %Caches{}) do
    base =
      frame_base(caches, ctx.intent.frame.force_keyframe?, ctx.acknowledgement_required?, fn id ->
        Enum.any?(frame.windows, &(&1.window_id == id))
      end)

    emit(frame, ctx, chrome, caches, base)
  end

  @doc "Selects the eligible base before any resident pane can omit its full rows."
  @spec frame_base(Caches.t(), boolean(), boolean(), (non_neg_integer() -> boolean())) ::
          non_neg_integer()
  def frame_base(_caches, true, _acknowledgement_required?, _present?), do: 0

  def frame_base(caches, false, acknowledgement_required?, present?) do
    base =
      if acknowledgement_required?,
        do: caches.last_acknowledged_frame_seq,
        else: caches.last_emitted_frame_seq

    if base == 0 or AdapterCaches.windows_removed?(caches.adapter_gui_caches, present?),
      do: 0,
      else: base
  end

  @doc "Emits a frame with the same base used to build its pane models."
  @spec emit(ComposedFrame.t(), ctx(), Chrome.t() | nil, Caches.t(), non_neg_integer()) ::
          {Caches.t(), FontRegistry.t(), frame_admission()}
  def emit(frame, ctx, chrome, caches, base_frame_seq) do
    {next_caches, font_registry, admission, _surface_cache} =
      emit_cached(frame, ctx, chrome, caches, base_frame_seq)

    {next_caches, font_registry, admission}
  end

  @doc "Emits a frame and returns the updated shared `SurfaceCache` alongside per-frontend caches."
  @spec emit_cached(ComposedFrame.t(), ctx(), Chrome.t() | nil, Caches.t(), non_neg_integer()) ::
          {Caches.t(), FontRegistry.t(), frame_admission(), MingaEditor.Renderer.SurfaceCache.t()}
  def emit_cached(frame, ctx, chrome, caches, base_frame_seq) do
    {render_model, surface_cache} =
      Telemetry.span([:minga, :render, :ui_model_build], %{}, fn ->
        RenderModelBuilder.build_cached(frame, ctx, chrome)
      end)

    frame_seq = frame_seq(ctx)
    keyframe? = base_frame_seq == 0

    adapter_caches = if keyframe?, do: AdapterCaches.new(), else: caches.adapter_gui_caches

    with {:ok, encoded_frame} <- encode_adapter_frame(render_model, adapter_caches),
         {:ok, commands} <-
           encode_frame_commands(
             encoded_frame,
             adapter_caches,
             ctx,
             frame_seq,
             base_frame_seq,
             caches.recovery_generation
           ) do
      {next_caches, font_registry, admission} =
        emit_encoded_frame(
          commands,
          encoded_frame.caches,
          render_model,
          ctx,
          caches,
          frame_seq,
          keyframe?
        )

      {next_caches, font_registry, admission, surface_cache}
    else
      {:error, error} ->
        {caches, ctx.font_registry, {:refused, {:encoding_error, error}}, surface_cache}
    end
  end

  @spec encode_adapter_frame(Minga.RenderModel.t(), AdapterCaches.t()) ::
          {:ok, Minga.Frontend.Adapter.GUI.EncodedFrame.t()} | {:error, Exception.t()}
  defp encode_adapter_frame(render_model, adapter_caches) do
    Telemetry.span_with_stop_metadata([:minga, :render, :adapter_encode], %{}, fn ->
      case Minga.Frontend.Adapter.GUI.encode_checked(render_model, adapter_caches) do
        {:ok, encoded_frame} ->
          {{:ok, encoded_frame}, adapter_encode_metadata(encoded_frame.metrics)}

        {:error, error} ->
          {{:error, error}, %{encoding_error: true}}
      end
    end)
  end

  @spec encode_frame_commands(
          Minga.Frontend.Adapter.GUI.EncodedFrame.t(),
          AdapterCaches.t(),
          ctx(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {:ok, [binary()]} | {:error, Exception.t()}
  defp encode_frame_commands(
         encoded_frame,
         adapter_caches,
         ctx,
         frame_seq,
         base_frame_seq,
         generation
       ) do
    {focus_commands, chrome_commands} = focus_owner_commands(encoded_frame, adapter_caches)

    surface_layout_command =
      Minga.Frontend.Adapter.GUI.SurfaceLayoutEncoder.encode_command(ctx.surface_placements)

    commands =
      [Protocol.encode_begin_frame(frame_seq, base_frame_seq, generation)] ++
        presentation_target_commands(ctx) ++
        font_registration_commands(ctx.font_registry) ++
        focus_commands ++
        encoded_frame.metal_commands ++
        chrome_commands ++
        [
          surface_layout_command,
          Protocol.encode_commit_frame(frame_seq, ctx.intent.frame.last_input_seq)
        ]

    {:ok, commands}
  rescue
    error in [Minga.Protocol.EncodingError, Minga.Frontend.Adapter.GUI.EncodingError] ->
      {:error, error}
  end

  @spec emit_encoded_frame(
          [binary()],
          AdapterCaches.t(),
          Minga.RenderModel.t(),
          ctx(),
          Caches.t(),
          non_neg_integer(),
          boolean()
        ) :: {Caches.t(), FontRegistry.t(), frame_admission()}
  defp emit_encoded_frame(
         commands,
         adapter_caches,
         render_model,
         ctx,
         caches,
         frame_seq,
         keyframe?
       ) do
    byte_count = IO.iodata_length(commands)
    input_seq = ctx.intent.frame.last_input_seq
    policy = ctx.intent.frame.capabilities.resource_policy

    Telemetry.span(
      [:minga, :render, :emit_prepare],
      %{byte_count: byte_count, input_seq: input_seq, frame_seq: frame_seq, keyframe?: keyframe?},
      fn ->
        if ResourcePolicy.frame_bytes_exceeded?(policy, byte_count) do
          {caches, ctx.font_registry, {:refused, :frame_byte_limit}}
        else
          port_manager = ctx.intent.frame.port_manager

          admission =
            MingaEditor.Frontend.send_render_commands(
              port_manager,
              commands,
              MingaEditor.Extension.PanelOffers.with_sessions_binding(
                ctx.intent.frame.extension_panel_binding,
                render_model.ui.structured_lists
              ),
              MingaEditor.Input.SnapshotDrawer.KeyBinding.project(
                render_model.ui.structured_lists,
                ctx.intent.frame.snapshot_key_policy,
                ctx.intent.frame.snapshot_key_mode
              )
            )

          caches = record_emitted_frame(caches, adapter_caches, ctx, frame_seq, keyframe?)
          caches = send_title(render_model, port_manager, caches)
          caches = send_window_bg(render_model, port_manager, caches)
          font_registry = FontRegistry.mark_registered(ctx.font_registry)
          caches = send_link_cursor(ctx, port_manager, caches)
          caches = send_inline_object_assets(ctx, render_model, port_manager, caches)
          {caches, font_registry, admission}
        end
      end
    )
  end

  @spec record_emitted_frame(Caches.t(), AdapterCaches.t(), ctx(), non_neg_integer(), boolean()) ::
          Caches.t()
  defp record_emitted_frame(caches, adapter_caches, ctx, frame_seq, keyframe?) do
    caches =
      if keyframe? do
        Minga.Log.debug(:render, "Emitting complete keyframe #{frame_seq}")

        # A keyframe re-establishes the frontend from scratch, so resend
        # the side channels as well (#2219).
        %{
          caches
          | last_title: nil,
            last_window_bg: nil,
            last_link_cursor: nil,
            last_inline_object_assets: nil
        }
      else
        caches
      end

    caches = %{
      caches
      | adapter_gui_caches: adapter_caches,
        last_emitted_frame_seq: frame_seq,
        last_frame_keyframe?: keyframe?
    }

    if ctx.acknowledgement_required?,
      do: caches,
      else: Caches.acknowledge_frame(caches, frame_seq, caches.recovery_generation)
  end

  # Ownership is chrome state, but must precede window content on the wire.
  # Unchanged frames avoid even walking the chrome list.
  @spec focus_owner_commands(Minga.Frontend.Adapter.GUI.EncodedFrame.t(), AdapterCaches.t()) ::
          {[binary()], [binary()]}
  defp focus_owner_commands(
         %{caches: %{last_focus_owner_fp: fp}, chrome_commands: commands},
         %{last_focus_owner_fp: fp}
       ),
       do: {[], commands}

  defp focus_owner_commands(%{chrome_commands: commands}, _caches),
    do: take_focus_owner_command(commands)

  @spec take_focus_owner_command([binary()]) :: {[binary()], [binary()]}
  defp take_focus_owner_command([]), do: {[], []}
  defp take_focus_owner_command([<<0xAA, _::binary>> = owner | rest]), do: {[owner], rest}

  defp take_focus_owner_command([command | rest]) do
    {owner, remaining} = take_focus_owner_command(rest)
    {owner, [command | remaining]}
  end

  @spec presentation_target_commands(ctx()) :: [binary()]
  defp presentation_target_commands(%{intent: %{frame: %{presentation_target: nil}}}), do: []

  defp presentation_target_commands(%{intent: %{frame: %{presentation_target: target}}} = ctx) do
    [Protocol.encode_presentation_target(target, target_revision(ctx))]
  end

  @spec target_revision(ctx()) :: non_neg_integer()
  defp target_revision(%{intent: %{revision: revision}}), do: revision

  # The async render path threads Renderer.Server's monotonic seq through the
  # context; sync/headless paths leave it nil, so we mint a fresh monotonic value
  # to keep frame_seq strictly advancing per emit on every path.
  @spec frame_seq(ctx()) :: non_neg_integer()
  defp frame_seq(%{frame_seq: seq}) when is_integer(seq) and seq >= 0, do: seq
  defp frame_seq(_ctx), do: System.unique_integer([:positive, :monotonic])

  @spec adapter_encode_metadata(Minga.Frontend.Adapter.GUI.EncodedFrame.metrics()) :: map()
  defp adapter_encode_metadata(metrics) do
    window_metrics = metrics.window

    %{
      window_row_bytes: window_metrics.row_bytes,
      window_overlay_bytes: window_metrics.overlay_bytes,
      window_gutter_bytes: window_metrics.gutter_bytes,
      window_annotation_bytes: window_metrics.annotation_bytes,
      window_metadata_bytes: window_metrics.metadata_bytes,
      metal_ui_bytes: metrics.metal_ui_bytes,
      chrome_bytes: metrics.chrome_bytes
    }
  end

  # ── Font registry context (shared) ───────────────────────────────────────

  @spec font_registration_commands(FontRegistry.t()) :: [binary()]
  defp font_registration_commands(%FontRegistry{} = registry) do
    registry
    |> FontRegistry.pending_registrations()
    |> Enum.map(fn {font_id, family} -> Protocol.encode_register_font(font_id, family) end)
  end

  # ── Side-channel writes (shared) ─────────────────────────────────────────

  @spec send_title(Minga.RenderModel.t() | ctx(), GenServer.server() | nil, Caches.t()) ::
          Caches.t()
  defp send_title(%Minga.RenderModel{title: title}, port_manager, caches) do
    if title != caches.last_title do
      case MingaEditor.Frontend.set_title(port_manager, title) do
        :accepted -> %{caches | last_title: title}
        :unwritable -> caches
      end
    else
      caches
    end
  end

  @spec send_window_bg(Minga.RenderModel.t() | ctx(), GenServer.server() | nil, Caches.t()) ::
          Caches.t()
  defp send_window_bg(%Minga.RenderModel{window_bg: bg}, port_manager, caches) do
    if bg != caches.last_window_bg do
      case MingaEditor.Frontend.set_window_bg(port_manager, bg) do
        :accepted -> %{caches | last_window_bg: bg}
        :unwritable -> caches
      end
    else
      caches
    end
  end

  # Edge-triggered out-of-band cursor hint for the Cmd/Ctrl+hover link preview
  # (#2630). Mirrors send_title/send_window_bg: only emits when the navigable
  # state flips, so an unchanged preview never re-sends. GUI-only by construction
  # (ctx.link_cursor is gated on gui? when the context is built).
  @spec send_link_cursor(ctx(), GenServer.server() | nil, Caches.t()) :: Caches.t()
  defp send_link_cursor(%{gui?: true, link_cursor: active}, port_manager, caches) do
    if active != caches.last_link_cursor do
      case MingaEditor.Frontend.set_link_cursor(port_manager, active) do
        :accepted -> %{caches | last_link_cursor: active}
        :unwritable -> caches
      end
    else
      caches
    end
  end

  defp send_link_cursor(_ctx, _port_manager, caches), do: caches

  @spec send_inline_object_assets(
          ctx(),
          Minga.RenderModel.t(),
          GenServer.server() | nil,
          Caches.t()
        ) :: Caches.t()
  defp send_inline_object_assets(%{gui?: true} = ctx, render_model, port_manager, caches)
       when port_manager != nil do
    {entries, live_images, session} = collect_inline_object_assets(ctx, render_model)

    {sync_session, remote_driver, asset_sync_key} =
      inline_asset_sync_target(ctx, live_images, session)

    if skip_inline_object_asset_sync?(entries, live_images, asset_sync_key, caches) do
      caches
    else
      cmd = inline_object_binding_cmd(entries, caches.last_inline_object_assets)

      case MingaEditor.Frontend.sync_inline_object_assets(
             port_manager,
             cmd,
             live_images,
             sync_session,
             remote_driver
           ) do
        result when result in [:accepted, :retained] ->
          %{caches | last_inline_object_assets: entries, last_synced_assets: asset_sync_key}

        :unwritable ->
          caches
      end
    end
  end

  defp send_inline_object_assets(_ctx, _render_model, _port_manager, caches), do: caches

  @spec collect_inline_object_assets(ctx(), Minga.RenderModel.t()) ::
          {[Minga.Frontend.Adapter.GUI.AssetEncoder.object_asset()], [map()], pid() | nil}
  defp collect_inline_object_assets(ctx, render_model) do
    {entries, composer_images, draft_session} = composer_inline_object_assets(ctx)
    transcript_images = transcript_asset_descriptors(render_model)
    queue_images = queue_asset_descriptors(render_model, ctx)
    live_images = Enum.uniq_by(composer_images ++ transcript_images ++ queue_images, & &1.sha256)
    {entries, live_images, draft_session || active_agent_session(ctx)}
  end

  @spec inline_asset_sync_target(ctx(), [map()], pid() | nil) ::
          {pid() | nil, MingaEditor.Remote.SessionClient.Attachment.t() | nil,
           {[String.t()], pid() | nil, pid() | nil}}
  defp inline_asset_sync_target(ctx, live_images, session) do
    remote_driver = matching_remote_driver(ctx.intent.frame.active_remote_driver, session)
    driver_pid = if remote_driver, do: remote_driver.pid, else: nil
    remote_disconnected? = is_pid(session) and node(session) != node() and is_nil(remote_driver)
    sync_session = if remote_disconnected?, do: nil, else: session
    asset_sync_key = {Enum.map(live_images, & &1.sha256), session, driver_pid}
    {sync_session, remote_driver, asset_sync_key}
  end

  @spec skip_inline_object_asset_sync?(
          [Minga.Frontend.Adapter.GUI.AssetEncoder.object_asset()],
          [map()],
          {[String.t()], pid() | nil, pid() | nil},
          Caches.t()
        ) :: boolean()
  defp skip_inline_object_asset_sync?(entries, live_images, asset_sync_key, caches) do
    had_assets? = match?({[_ | _], _, _}, caches.last_synced_assets)

    (entries == [] and live_images == [] and not had_assets? and
       caches.last_inline_object_assets in [nil, []]) or
      (entries == caches.last_inline_object_assets and asset_sync_key == caches.last_synced_assets)
  end

  @spec matching_remote_driver(
          MingaEditor.Remote.SessionClient.Attachment.t() | nil,
          pid() | nil
        ) :: MingaEditor.Remote.SessionClient.Attachment.t() | nil
  defp matching_remote_driver(
         %MingaEditor.Remote.SessionClient.Attachment{session: session} = driver,
         session
       )
       when is_pid(session) and node(session) != node(),
       do: driver

  defp matching_remote_driver(_driver, _session), do: nil

  @spec inline_object_binding_cmd(
          [Minga.Frontend.Adapter.GUI.AssetEncoder.object_asset()],
          term()
        ) :: binary() | nil
  defp inline_object_binding_cmd(entries, last_entries) do
    if entries != last_entries do
      Minga.Frontend.Adapter.GUI.AssetEncoder.encode_inline_object_assets(
        MingaEditor.Agent.View.PromptRenderWindow.prompt_window_id(),
        entries
      )
    end
  end

  @spec active_agent_session(ctx()) :: pid() | nil
  defp active_agent_session(%{workspace: %{agent_ui: %{connection: %{target: %{session: pid}}}}})
       when is_pid(pid),
       do: pid

  defp active_agent_session(_ctx), do: nil

  @spec transcript_asset_descriptors(Minga.RenderModel.t()) :: [map()]
  defp transcript_asset_descriptors(%{
         ui: %{agent_chat: %{visible?: true, resident_messages: msgs}}
       })
       when is_list(msgs) do
    for msg <- msgs,
        attachments <- [user_attachments_from_message(msg)],
        %{sha256: sha256, media_type: media_type, reference: ref} = att <- attachments,
        is_binary(sha256) and sha256 != "",
        is_binary(media_type),
        ref != nil,
        Map.get(att, :available?, true) == true do
      %{sha256: sha256, media_type: media_type, reference: ref}
    end
  end

  defp transcript_asset_descriptors(_render_model), do: []

  @spec user_attachments_from_message(term()) :: [map()]
  defp user_attachments_from_message({id, body, _presentation}) when is_integer(id),
    do: user_attachments_from_message(body)

  defp user_attachments_from_message({id, body}) when is_integer(id),
    do: user_attachments_from_message(body)

  defp user_attachments_from_message({:user, _text, atts}) when is_list(atts), do: atts
  defp user_attachments_from_message({:user, _text, atts, :sent_now}) when is_list(atts), do: atts
  defp user_attachments_from_message(_other), do: []

  @spec queue_asset_descriptors(Minga.RenderModel.t(), ctx()) :: [map()]
  defp queue_asset_descriptors(
         %{ui: %{agent_queue: %{visible?: true}}},
         %{workspace: %{agent_ui: %{queue: %{contents: contents}}}}
       )
       when is_map(contents) do
    pending = Map.get(contents, :pending, [])
    removed = Map.get(contents, :removed, [])

    for entry <- pending ++ removed,
        %{sha256: sha256, media_type: media_type, reference: ref} = img <-
          Map.get(entry, :images, []),
        is_binary(sha256) and sha256 != "",
        is_binary(media_type),
        ref != nil,
        Map.get(img, :available?, true) == true do
      %{sha256: sha256, media_type: media_type, reference: ref}
    end
  end

  defp queue_asset_descriptors(_render_model, _ctx), do: []

  @spec composer_inline_object_assets(ctx()) ::
          {[Minga.Frontend.Adapter.GUI.AssetEncoder.object_asset()], [map()], pid() | nil}
  defp composer_inline_object_assets(%{
         prompt: %{window: %{rows: rows}},
         workspace: %{agent_ui: agent_ui}
       })
       when is_map(agent_ui) do
    case agent_ui do
      %{panel: %{draft_images: images}} when images != nil ->
        {entries, live_images} = build_composer_asset_entries(rows, images)

        session =
          case Map.get(agent_ui, :draft_save) do
            %MingaEditor.Agent.DraftSave{target: {pid, _id}} when is_pid(pid) -> pid
            _none -> nil
          end

        {entries, live_images, session}

      _no_images ->
        {[], [], nil}
    end
  end

  defp composer_inline_object_assets(_ctx), do: {[], [], nil}

  @spec build_composer_asset_entries([term()], MingaAgent.DraftImages.t()) ::
          {[Minga.Frontend.Adapter.GUI.AssetEncoder.object_asset()], [map()]}
  defp build_composer_asset_entries(rows, images) do
    live_ids =
      rows
      |> Enum.flat_map(& &1.inline_objects)
      |> Enum.filter(&(&1.kind == :image))
      |> Enum.map(& &1.object_id)
      |> Enum.uniq()
      |> Enum.sort()

    {entries, live_images} =
      Enum.reduce(live_ids, {[], []}, fn object_id, {entries_acc, images_acc} ->
        case MingaAgent.DraftImages.fetch(images, object_id) do
          {:ok, image} ->
            entry = %{
              object_id: object_id,
              sha256: image.sha256,
              media_type: image.media_type,
              byte_size: image.byte_size,
              filename: image.name
            }

            descriptor = %{
              sha256: image.sha256,
              media_type: image.media_type,
              reference: image.reference
            }

            {[entry | entries_acc], [descriptor | images_acc]}

          :error ->
            {entries_acc, images_acc}
        end
      end)

    {Enum.reverse(entries), Enum.reverse(live_images)}
  end
end
