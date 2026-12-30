defmodule MingaEditor.Renderer do
  @moduledoc """
  Buffer and UI rendering for the editor.

  This module is the public API for rendering. It delegates to
  `RenderPipeline`, which runs Layout, Scroll, Content, Agent content,
  Chrome, Compose, and Emit in order.

  Every rendering path uses `Renderer.Server` as the persistent owner of window caches, resident content, and frontend acknowledgement state. The Editor submits typed, cache-free intents and applies only focused editor-owned receipts.

  Sub-modules handle focused rendering concerns:

  * `Renderer.Gutter`          — gutter geometry helpers
  * `Renderer.Composition`     — line content styling (conceals, virtual text, invisible chars)
  * `Renderer.SearchHighlight` — search/substitute highlight overlays
  * `Renderer.Regions`         — region definition commands
  """

  alias Minga.LSP.SyncServer, as: LspSyncServer
  alias MingaEditor.Agent.Arrival
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.Renderer.RenderReceipt
  alias MingaEditor.Renderer.StaleIntentError
  alias MingaEditor.Renderer.Submission
  alias MingaEditor.Renderer.Server, as: RendererServer
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Render, as: RenderState

  @typedoc "Internal editor state."
  @type state :: EditorState.t()

  @typedoc "Line number display style."
  @type line_number_style :: :hybrid | :absolute | :relative | :none

  @type visual_selection :: MingaEditor.Renderer.Context.visual_selection()

  @doc """
  Renders the current editor state and returns updated state.

  Persistent render state remains in `Renderer.Server`. The returned editor state contains only editor-owned observations from the focused render receipt.
  """
  @spec render(state()) :: state()
  def render(%EditorState{frontend: %{rendering: :disabled}} = state), do: state

  def render(state) do
    state =
      state
      |> MingaEditor.Extension.Sidebar.View.capture()
      |> MingaEditor.Shell.Workflow.ensure_available()

    MingaEditor.Shell.Runtime.module(state.shell_runtime).render(state)
  end

  @doc """
  Pushes a typed, cache-free render submission to `Renderer.Server` for asynchronous rendering. The focused receipt later updates only editor-owned layout, focus, and interaction observations.

  Headless and other synchronous paths use a persistent unnamed `Renderer.Server`, so they preserve the same renderer-owned state boundary without copying caches into the Editor.

  Every event that changes what is on screen ends in a frame. Synchronize buffer visibility with the parser pool and language server coordinator before deciding whether to defer the frame.
  """
  @spec render_or_async(state()) :: state()
  def render_or_async(
        %EditorState{frontend: %{rendering: :disabled}, render: %{deferred_ready: nil}} = state
      ),
      do: state

  def render_or_async(state) do
    state =
      state
      |> MingaEditor.Extension.Sidebar.View.capture()
      |> MingaEditor.HighlightSync.sync_visible()
      |> sync_lsp_visibility()

    cond do
      InFileReview.rejecting_visible_file?(state) ->
        state

      state.render.deferred_ready != nil ->
        {origin, render} = RenderState.take_deferred_ready(state.render)

        %{state | render: render}
        |> MingaEditor.refresh_gui_config_state()
        |> submit_ready_frame(origin)
        |> MingaEditor.finish_frontend_ready()

      Arrival.defer_frame?(state) ->
        state

      true ->
        submit_frame(state)
    end
  end

  @doc "Replays the current visibility to a restarted language server coordinator."
  @spec resync_lsp_visibility(state(), pid()) :: state()
  def resync_lsp_visibility(%EditorState{frontend: %{backend: :headless}} = state, _coordinator),
    do: state

  def resync_lsp_visibility(state, coordinator) do
    visible = SessionState.visible_source_buffers(state.workspace)
    LspSyncServer.set_visible_buffers(visible, coordinator)
    %{state | lsp: LSPState.record_visible_buffers(state.lsp, visible)}
  end

  @spec sync_lsp_visibility(state()) :: state()
  defp sync_lsp_visibility(%EditorState{frontend: %{backend: :headless}} = state), do: state

  defp sync_lsp_visibility(state) do
    visible = SessionState.visible_source_buffers(state.workspace)

    if visible == state.lsp.visible_buffers do
      state
    else
      LspSyncServer.set_visible_buffers(visible, state.lsp.sync_server)
      %{state | lsp: LSPState.record_visible_buffers(state.lsp, visible)}
    end
  end

  @spec submit_frame(state()) :: state()
  defp submit_frame(%EditorState{frontend: %{backend: :headless}} = state), do: render(state)

  defp submit_frame(%EditorState{render: %{renderer: pid}} = state) when is_pid(pid) do
    state =
      state
      |> MingaEditor.Extension.Sidebar.View.capture()
      |> MingaEditor.Shell.Workflow.ensure_available()

    if async_render?(state) do
      {state, revision} = EditorState.submit_render_intent(state)
      {keyframe?, state} = EditorState.take_keyframe_request(state)
      {state, submission} = prepare_submission(state, revision)
      seq = System.unique_integer([:positive, :monotonic])

      if keyframe? do
        RendererServer.cast_recovery(pid, :keyframe, submission, seq)
      else
        RendererServer.cast_snapshot(pid, submission, seq)
      end

      state
    else
      render_synchronously_or_reset(state, pid)
    end
  end

  defp submit_frame(state), do: render(state)

  @doc """
  Resets frame bases when a frontend becomes ready.

  The live renderer retires the old frame credit and starts a fresh keyframe
  generation. An in-place reset keeps the rejection of an unchanged intent.
  The editor does not wait for the live renderer mailbox.
  """
  @spec frontend_ready(state(), MingaEditor.Frontend.Adapter.ready_origin()) :: state()
  def frontend_ready(state, origin) do
    render_or_async(%{state | render: RenderState.defer_ready(state.render, origin)})
  end

  @spec submit_ready_frame(state(), MingaEditor.Frontend.Adapter.ready_origin()) :: state()
  defp submit_ready_frame(%EditorState{frontend: %{rendering: :disabled}} = state, _origin),
    do: state

  defp submit_ready_frame(%EditorState{frontend: %{backend: :headless}} = state, :new_connection) do
    {state, renderer} = ensure_synchronous_renderer(state)
    {state, revision} = EditorState.submit_render_intent(state)
    {_keyframe?, state} = EditorState.take_keyframe_request(state)
    {state, submission} = prepare_submission(state, revision)
    seq = System.unique_integer([:positive, :monotonic])

    case RendererServer.reset_sync(renderer, submission, seq) do
      {:ok, receipt} -> integrate_synchronous_receipt(state, receipt)
      {:error, error} -> log_synchronous_error(state, seq, error)
    end
  end

  defp submit_ready_frame(%EditorState{render: %{renderer: pid}} = state, origin)
       when is_pid(pid) do
    state =
      state
      |> MingaEditor.Extension.Sidebar.View.capture()
      |> MingaEditor.Shell.Workflow.ensure_available()

    if origin == :in_place_reset or async_render?(state) do
      {state, revision} = EditorState.submit_render_intent(state)
      {_keyframe?, state} = EditorState.take_keyframe_request(state)
      {state, submission} = prepare_submission(state, revision)
      seq = System.unique_integer([:positive, :monotonic])
      RendererServer.cast_recovery(pid, origin, submission, seq)
      state
    else
      render(state)
    end
  end

  defp submit_ready_frame(state, _origin), do: render(state)

  @spec render_synchronously_or_reset(state(), pid()) :: state()
  defp render_synchronously_or_reset(state, renderer) do
    case EditorState.take_keyframe_request(state) do
      {false, state} ->
        continue_synchronous_render(state, renderer, RendererServer.rendering?(renderer))

      {true, state} ->
        {state, revision} = EditorState.submit_render_intent(state)
        {state, submission} = prepare_submission(state, revision)
        seq = System.unique_integer([:positive, :monotonic])
        :ok = RendererServer.reset_keyframe(renderer, submission, seq)
        state
    end
  end

  @spec continue_synchronous_render(state(), pid(), boolean()) :: state()
  defp continue_synchronous_render(state, renderer, true) do
    {state, revision} = EditorState.submit_render_intent(state)
    {state, submission} = prepare_submission(state, revision)
    seq = System.unique_integer([:positive, :monotonic])
    RendererServer.cast_snapshot(renderer, submission, seq)
    state
  end

  defp continue_synchronous_render(state, _renderer, false), do: render(state)

  @spec async_render?(state()) :: boolean()
  defp async_render?(state),
    do: MingaEditor.Shell.Runtime.module(state.shell_runtime).async_render?(state)

  @doc """
  Runs the full render pipeline (content, chrome, compose, emit).

  Called by Shell.Traditional.render for normal buffer rendering.
  """
  @spec render_buffer(state()) :: state()
  def render_buffer(%EditorState{frontend: %{backend: backend}, render: %{renderer: nil}} = state)
      when backend != :headless do
    Minga.Log.warning(:render, "Skipped non-headless render without Renderer.Server")
    state
  end

  @max_stale_intent_retries 3

  def render_buffer(state) do
    {state, renderer} = ensure_synchronous_renderer(state)
    {keyframe?, state} = EditorState.take_keyframe_request(state)
    run_render_buffer(state, renderer, keyframe?, 0)
  end

  @spec run_render_buffer(state(), pid(), boolean(), non_neg_integer()) :: state()
  defp run_render_buffer(state, renderer, keyframe?, retry_count) do
    {state, revision} = EditorState.submit_render_intent(state)
    seq = System.unique_integer([:positive, :monotonic])
    {state, submission} = prepare_submission(state, revision)

    case dispatch_render_buffer(renderer, submission, seq, keyframe?, state.frontend.backend) do
      :async ->
        state

      {:ok, receipt} ->
        integrate_synchronous_receipt(state, receipt)

      {:error, %StaleIntentError{}} when retry_count < @max_stale_intent_retries ->
        state = SessionsSidebarWorkflow.rebind_if_catalog_stale(state)
        run_render_buffer(state, renderer, keyframe?, retry_count + 1)

      {:error, error} ->
        log_synchronous_error(state, seq, error)
    end
  end

  @spec dispatch_render_buffer(
          pid(),
          Submission.t(),
          non_neg_integer(),
          boolean(),
          EditorState.backend()
        ) ::
          :async
          | {:ok, MingaEditor.Renderer.RenderReceipt.t()}
          | {:error, Exception.t()}
  defp dispatch_render_buffer(renderer, submission, seq, true, :headless),
    do: RendererServer.reset_keyframe_sync(renderer, submission, seq)

  defp dispatch_render_buffer(renderer, submission, seq, true, _backend) do
    RendererServer.cast_recovery(renderer, :keyframe, submission, seq)
    :async
  end

  defp dispatch_render_buffer(renderer, submission, seq, false, :headless),
    do: RendererServer.render_sync(renderer, submission, seq)

  defp dispatch_render_buffer(renderer, submission, seq, false, _backend) do
    RendererServer.cast_snapshot(renderer, submission, seq)
    :async
  end

  @spec prepare_submission(state(), non_neg_integer()) :: {state(), Submission.t()}
  defp prepare_submission(state, revision) do
    state = MingaEditor.refresh_gui_leader_menu(state)
    now_ms = frame_time_ms(state.render)
    state = SessionsSidebarWorkflow.rebind_if_catalog_stale(state, now: now_ms)
    state = MingaEditor.Extension.PanelOffers.capture(state)
    intent = Intent.from_editor_state(state, revision, now_ms)

    {render, submission} =
      MingaEditor.State.Render.prepare_submission(
        state.render,
        intent,
        state.lsp.semantic_token_revisions
      )

    {%{state | render: render}, submission}
  end

  @spec frame_time_ms(RenderState.t()) :: integer()
  defp frame_time_ms(%RenderState{clock_ms: nil}), do: System.os_time(:millisecond)
  defp frame_time_ms(%RenderState{clock_ms: clock}), do: clock.()

  @spec ensure_synchronous_renderer(state()) :: {state(), pid()}
  defp ensure_synchronous_renderer(%EditorState{render: %{renderer: renderer}} = state)
       when is_pid(renderer),
       do: {state, renderer}

  defp ensure_synchronous_renderer(%EditorState{frontend: %{backend: :headless}} = state) do
    {:ok, renderer} =
      RendererServer.start_link(name: nil, editor_pid: nil, require_ack?: false)

    reader = RendererServer.text_interaction_reader(renderer)

    {%{
       state
       | render: MingaEditor.State.Render.connect_renderer(state.render, renderer, reader)
     }, renderer}
  end

  # A synchronous frame runs inside the editor's own render, so a frame that armed a window for residence asks
  # the editor for its follow-up by message rather than rendering again from inside this one (#4689).
  @spec integrate_synchronous_receipt(state(), RenderReceipt.t()) :: state()
  defp integrate_synchronous_receipt(state, receipt) do
    if receipt.residence_promotion?, do: send(self(), :residence_promotion)
    revisions = RenderReceipt.read_buffer_revisions(receipt)
    EditorState.integrate_synchronous_renderer_receipt(state, receipt, revisions)
  end

  @spec log_synchronous_error(state(), non_neg_integer(), Exception.t()) :: state()
  defp log_synchronous_error(state, seq, error) do
    Minga.Log.warning(
      :render,
      "Synchronous renderer submission requested sequence #{seq} dropped: #{Exception.message(error)}"
    )

    state
  end
end
