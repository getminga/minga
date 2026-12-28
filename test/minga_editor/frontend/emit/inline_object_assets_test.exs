defmodule MingaEditor.Frontend.Emit.InlineObjectAssetsTest do
  @moduledoc """
  Regression coverage for inline-object asset lifecycle across Emit and Manager (#5298).

  Covers:
  - Closing a composer window forces a keyframe while still releasing previously synced assets.
  - A binding retained under output pressure still triggers the async asset load and delivers `asset_put` once output becomes writable, without a second render.
  """

  use ExUnit.Case, async: true

  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.Window, as: RenderWindow
  alias Minga.RenderModel.Window.InlineObject
  alias Minga.RenderModel.Window.Row, as: RenderRow
  alias Minga.RenderModel.Window.Span, as: RenderSpan
  alias Minga.Test.Call
  alias MingaAgent.ArtifactRuntimeCase
  alias MingaAgent.ArtifactStores
  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftImages.Image
  alias MingaEditor.Agent.DraftSave
  alias MingaEditor.Agent.View.PromptRenderWindow
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Emit
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Frontend.Manager
  alias MingaEditor.Renderer.Caches
  alias MingaEditor.State.Frontend

  import MingaEditor.RenderPipeline.TestHelpers

  @op_asset_put Opcodes.asset_put()
  @op_asset_release Opcodes.asset_release()
  @op_inline_object_assets Opcodes.gui_inline_object_assets()
  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "inline-object-pixels">>

  defmodule StubSession do
    use GenServer

    @spec start_link(GenServer.server()) :: GenServer.on_start()
    def start_link(store), do: GenServer.start_link(__MODULE__, store)

    @impl true
    def init(store), do: {:ok, store}

    @impl true
    def handle_call(:artifact_store, _from, store), do: {:reply, {:ok, store}, store}
  end

  setup do
    {manager, writable} = start_ready_manager()
    {session, record_id, reference, images, object_id} = capture_image_fixture()

    %{
      manager: manager,
      writable: writable,
      session: session,
      record_id: record_id,
      reference: reference,
      images: images,
      object_id: object_id
    }
  end

  test "closing a composer forces a keyframe and still releases its image assets", ctx_data do
    %{
      manager: manager,
      session: session,
      record_id: record_id,
      reference: reference,
      images: images,
      object_id: object_id
    } = ctx_data

    composer_win_id = PromptRenderWindow.prompt_window_id()
    inline_obj = inline_object(object_id)

    frame_with_composer =
      build_frame(manager, [buffer_window(1), composer_window(composer_win_id)])

    ctx_with_composer =
      emit_context(manager, %{
        prompt: %{window: %{rows: [%{inline_objects: [inline_obj]}]}},
        agent_ui: %{
          panel: %{draft_images: images},
          draft_save: %DraftSave{
            target: {session, record_id},
            buffer: self(),
            request: {:ready, 1, nil}
          }
        },
        frame_seq: 1
      })

    {caches1, _font, _admission} =
      Emit.emit(frame_with_composer, ctx_with_composer, nil, %Caches{})

    assert_receive {:port_written, <<@op_inline_object_assets, _::binary>> = bind_cmd}
    assert bind_cmd =~ reference.sha256
    assert_receive {:port_written, <<@op_asset_put, _::binary>> = put_cmd}
    assert put_cmd =~ reference.sha256
    assert put_cmd =~ @png
    assert caches1.last_synced_assets == {[reference.sha256], session}

    # Removing the composer window triggers windows_removed?/2, forcing a keyframe automatically.
    frame_without_composer = build_frame(manager, [buffer_window(1)])
    ctx_without_composer = emit_context(manager, %{prompt: nil, agent_ui: nil, frame_seq: 2})

    {caches2, _font, _admission} =
      Emit.emit(frame_without_composer, ctx_without_composer, nil, caches1)

    assert caches2.last_frame_keyframe?
    assert caches2.last_synced_assets == {[], nil}

    assert_receive {:port_written, <<@op_inline_object_assets, _::binary>> = clear_cmd}
    assert <<@op_inline_object_assets, _len::16, ^composer_win_id::16, 0::16>> = clear_cmd

    assert_receive {:port_written, <<@op_asset_release, _::binary>> = release_cmd}
    assert release_cmd =~ reference.sha256

    # A subsequent empty keyframe does not resend empty bindings or another release.
    ctx_empty_keyframe =
      emit_context(manager, %{prompt: nil, agent_ui: nil, frame_seq: 3, force_keyframe?: true})

    {_caches3, _font, _admission} =
      Emit.emit(frame_without_composer, ctx_empty_keyframe, nil, caches2)

    refute_receive {:port_written, <<@op_inline_object_assets, _::binary>>}, 100
    refute_receive {:port_written, <<@op_asset_release, _::binary>>}, 100
  end

  test "a binding retained under output pressure delivers image bytes without a second render",
       ctx_data do
    %{
      manager: manager,
      writable: writable,
      session: session,
      record_id: record_id,
      reference: reference,
      images: images,
      object_id: object_id
    } = ctx_data

    Agent.update(writable, fn _ -> false end)

    composer_win_id = PromptRenderWindow.prompt_window_id()
    inline_obj = inline_object(object_id)
    frame = build_frame(manager, [buffer_window(1), composer_window(composer_win_id)])

    ctx =
      emit_context(manager, %{
        prompt: %{window: %{rows: [%{inline_objects: [inline_obj]}]}},
        agent_ui: %{
          panel: %{draft_images: images},
          draft_save: %DraftSave{
            target: {session, record_id},
            buffer: self(),
            request: {:ready, 1, nil}
          }
        },
        frame_seq: 1
      })

    {caches, _font, _admission} = Emit.emit(frame, ctx, nil, %Caches{})
    assert caches.last_synced_assets == {[reference.sha256], session}
    refute_receive {:port_written, <<@op_inline_object_assets, _::binary>>}, 50
    refute_receive {:port_written, <<@op_asset_put, _::binary>>}, 50

    # Once output becomes writable, Manager drains the retained binding and delivers asset_put with no second Emit.
    Agent.update(writable, fn _ -> true end)

    assert_receive {:port_written, <<@op_inline_object_assets, _::binary>> = bind_cmd}
    assert bind_cmd =~ reference.sha256
    assert_receive {:port_written, <<@op_asset_put, _::binary>> = put_cmd}
    assert put_cmd =~ reference.sha256
    assert put_cmd =~ @png
  end

  test "same-connection recovery preserves the asset tracker and still releases on composer close",
       ctx_data do
    %{
      manager: manager,
      session: session,
      record_id: record_id,
      reference: reference,
      images: images,
      object_id: object_id
    } = ctx_data

    composer_win_id = PromptRenderWindow.prompt_window_id()
    inline_obj = inline_object(object_id)

    frame_with_composer =
      build_frame(manager, [buffer_window(1), composer_window(composer_win_id)])

    ctx_with_composer =
      emit_context(manager, %{
        prompt: %{window: %{rows: [%{inline_objects: [inline_obj]}]}},
        agent_ui: %{
          panel: %{draft_images: images},
          draft_save: %DraftSave{
            target: {session, record_id},
            buffer: self(),
            request: {:ready, 1, nil}
          }
        },
        frame_seq: 1
      })

    {caches1, _font, _admission} =
      Emit.emit(frame_with_composer, ctx_with_composer, nil, %Caches{})

    assert_receive {:port_written, <<@op_inline_object_assets, _::binary>>}
    assert_receive {:port_written, <<@op_asset_put, _::binary>>}

    # Same-connection recovery bumps the render generation while keeping the frontend connection open.
    {_generation, next_frame_seq} = Manager.reserve_recovery_context(manager)

    ctx_recovered =
      emit_context(manager, %{
        prompt: %{window: %{rows: [%{inline_objects: [inline_obj]}]}},
        agent_ui: %{
          panel: %{draft_images: images},
          draft_save: %DraftSave{
            target: {session, record_id},
            buffer: self(),
            request: {:ready, 1, nil}
          }
        },
        frame_seq: next_frame_seq,
        force_keyframe?: true
      })

    {caches2, _font, _admission} =
      Emit.emit(frame_with_composer, ctx_recovered, nil, caches1)

    # Binding re-emits on the keyframe, but asset_put is not re-sent because the connection stayed open.
    assert_receive {:port_written, <<@op_inline_object_assets, _::binary>>}
    refute_receive {:port_written, <<@op_asset_put, _::binary>>}, 100

    # Closing the composer after recovery must still emit asset_release.
    frame_without_composer = build_frame(manager, [buffer_window(1)])

    ctx_without_composer =
      emit_context(manager, %{prompt: nil, agent_ui: nil, frame_seq: next_frame_seq + 1})

    {_caches3, _font, _admission} =
      Emit.emit(frame_without_composer, ctx_without_composer, nil, caches2)

    assert_receive {:port_written, <<@op_inline_object_assets, _::binary>> = clear_cmd}
    assert <<@op_inline_object_assets, _len::16, ^composer_win_id::16, 0::16>> = clear_cmd
    assert_receive {:port_written, <<@op_asset_release, _::binary>> = release_cmd}
    assert release_cmd =~ reference.sha256
  end

  defp start_ready_manager do
    test_pid = self()
    writable = start_supervised!({Agent, fn -> true end}, id: make_ref())

    opener = fn _spec, _opts ->
      endpoint = make_ref()
      send(test_pid, {:fake_port, endpoint})
      endpoint
    end

    commander = fn
      _port, <<0x63, _epoch::32>>, [:nosuspend] ->
        true

      _port, batch, [:nosuspend] ->
        write_if_writable(writable, test_pid, batch)
    end

    name = :"inline_assets_mgr_#{System.unique_integer([:positive])}"

    pid =
      start_supervised!(
        {Manager,
         name: name,
         renderer_path: "/nonexistent",
         port_mode: :connected,
         conn_epoch: 1,
         port_opener: opener,
         port_commander: commander,
         output_retry_ms: 5},
        id: name
      )

    assert_receive {:fake_port, port}
    capabilities = <<0, 2, 1, 0, 0, 0, 1, 1, 64 * 1024 * 1024::32, 0::32, 0::32>>
    version = Opcodes.protocol_version()
    ready = <<0x03, 80::16, 24::16, 2, 20, capabilities::binary, version::16, 0::8, 1::32>>
    send(pid, {port, {:data, ready}})
    assert Manager.ready?(pid)
    assert Call.state(pid).ready

    {pid, writable}
  end

  defp write_if_writable(writable, test_pid, batch) do
    if Agent.get(writable, & &1) do
      send(test_pid, {:port_written, batch})
      true
    else
      false
    end
  end

  defp capture_image_fixture do
    runtime = ArtifactRuntimeCase.start_temporary_artifact_runtime()
    record_id = "inline-assets-#{System.unique_integer([:positive])}"
    {:ok, store} = ArtifactStores.ensure_record(record_id, runtime)
    {:ok, reference, _key} = DraftAttachment.capture_bytes(store, @png, "image/png")
    session = start_supervised!({StubSession, store}, id: make_ref())

    {[object_id], images} = DraftImages.reserve(DraftImages.new(), 1)
    images = DraftImages.put(images, object_id, Image.new(1, reference, "shot.png"))
    {session, record_id, reference, images, object_id}
  end

  defp inline_object(object_id) do
    %InlineObject{
      start_col: 0,
      end_col: 10,
      kind: :image,
      object_id: object_id,
      label: "[Image 1]",
      accessibility_label: "Image 1, shot.png"
    }
  end

  defp buffer_window(window_id) do
    %RenderWindow{
      window_id: window_id,
      content_kind: :buffer,
      rect: {0, 0, 80, 20},
      rows: [
        %RenderRow{
          row_id: RenderRow.stable_id(:normal, 0),
          row_type: :normal,
          buf_line: 0,
          text: "buffer",
          spans: [%RenderSpan{start_col: 0, end_col: 6, fg: 0xBBC2CF, bg: 0x282C34, attrs: 0}]
        }
      ],
      cursor_row: 0,
      cursor_col: 0,
      cursor_shape: :block
    }
  end

  defp composer_window(window_id) do
    %RenderWindow{
      window_id: window_id,
      content_kind: :buffer,
      rect: {0, 20, 80, 4},
      rows: [],
      cursor_row: 0,
      cursor_col: 0,
      cursor_shape: :beam
    }
  end

  defp build_frame(manager, windows) do
    frame = build_frame_with_window(base_state(port_manager: manager), viewport_top: 0)
    %{frame | windows: windows}
  end

  defp emit_context(manager, opts) do
    state = base_state(port_manager: manager)
    %Frontend{} = frontend = state.frontend

    state = %{
      state
      | frontend: %Frontend{
          frontend
          | capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true}
        }
    }

    ctx = Context.from_editor_state(state)

    frame_intent = %{
      ctx.intent.frame
      | port_manager: manager,
        force_keyframe?: Map.get(opts, :force_keyframe?, false)
    }

    workspace = %{ctx.workspace | agent_ui: Map.get(opts, :agent_ui)}

    %{
      ctx
      | intent: %{ctx.intent | frame: frame_intent},
        workspace: workspace,
        prompt: Map.get(opts, :prompt),
        frame_seq: Map.fetch!(opts, :frame_seq),
        gui?: true,
        acknowledgement_required?: false
    }
  end
end
