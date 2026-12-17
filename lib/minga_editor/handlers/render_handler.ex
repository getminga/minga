defmodule MingaEditor.Handlers.RenderHandler do
  @moduledoc "Focused render scheduling handler with navigation-flash observation."

  alias Minga.Buffer
  alias Minga.Config
  alias Minga.Telemetry
  alias MingaEditor.Renderer
  alias MingaEditor.Renderer.RenderReceipt
  alias MingaEditor.Shell.Workflow
  alias MingaEditor.Shell.Traditional.FlashesWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.State, as: EditorState

  @type state :: EditorState.t()

  @doc "Handles a matching debounced render delivery and rejects stale timer identities."
  @spec handle_debounced_render(
          state(),
          MingaEditor.State.RenderCorrelation.timer_identity()
        ) :: state()
  def handle_debounced_render(state, timer_identity) do
    case MingaEditor.State.RenderCorrelation.deliver(
           state.render.render_correlation,
           timer_identity
         ) do
      {:current, correlation} ->
        state = %{
          state
          | render: MingaEditor.State.Render.accept_correlation(state.render, correlation)
        }

        state
        |> maybe_trigger_nav_flash()
        |> Renderer.render_or_async()

      {:stale, _correlation} ->
        state
    end
  end

  @doc """
  Handles renderer writeback after an async frame completes.

  Narrows the merge to renderer-owned fields only.
  """
  @spec handle_render_done(state(), RenderReceipt.t()) :: state()
  def handle_render_done(state, receipt) do
    emit_render_done_hop(receipt)
    state = Workflow.ensure_available(state)
    before_windows = state.workspace.windows.map

    {state, result} =
      EditorState.integrate_renderer_receipt(state, receipt, fn ->
        window_anchors = Map.new(before_windows, fn {id, win} -> {id, win.anchor_sequence} end)

        RenderReceipt.read_buffer_revisions(receipt, window_anchors, fn buffer ->
          not InFileReview.rejecting_buffer?(state, buffer)
        end)
      end)

    log_receipt_result(result, state, receipt)
    follow_residence_promotion(state, before_windows, result, receipt)
  end

  # A frame that armed a window for residence is promoted by the next one (#2679, #4689). The follow-up goes through
  # the debounced scheduler, so it joins a render already pending, and the renderer coalesces it with any newer
  # intent such as the next step of a resize burst. A stale receipt asks for nothing: the newer frame reports itself.
  @spec follow_residence_promotion(
          state(),
          %{optional(MingaEditor.Window.id()) => MingaEditor.Window.t()},
          EditorState.render_receipt_result(),
          MingaEditor.Renderer.RenderReceipt.t()
        ) :: state()
  defp follow_residence_promotion(state, before_windows, :applied, receipt) do
    if receipt.residence_promotion? or observation_needs_rerender?(before_windows, state, receipt),
      do: MingaEditor.schedule_render(state, 16),
      else: state
  end

  defp follow_residence_promotion(state, _before_windows, _result, _receipt), do: state

  @spec observation_needs_rerender?(
          %{optional(MingaEditor.Window.id()) => MingaEditor.Window.t()},
          state(),
          MingaEditor.Renderer.RenderReceipt.t()
        ) :: boolean()
  defp observation_needs_rerender?(before_windows, state, %{window_observations: observations}) do
    after_windows = state.workspace.windows.map

    Enum.any?(observations, fn {id, obs} ->
      before_win = Map.get(before_windows, id)
      after_win = Map.get(after_windows, id)
      window_observation_needs_rerender?(before_win, after_win, obs)
    end)
  end

  defp window_observation_needs_rerender?(
         %MingaEditor.Window{} = before_win,
         %MingaEditor.Window{} = after_win,
         obs
       ) do
    rebased_ahead? =
      obs.snapshot_applied? and is_integer(after_win.anchor_sequence) and
        after_win.anchor_sequence > obs.buffer_sequence and
        after_win.viewport != before_win.viewport

    fenced_stale_wheel? =
      obs.snapshot_applied? and before_win.wheel_gen > obs.wheel_gen and
        before_win.last_wheel_auth_seq < obs.authoritative_scroll_seq and
        after_win.last_wheel_auth_seq >= obs.authoritative_scroll_seq

    rebased_ahead? or fenced_stale_wheel?
  end

  defp window_observation_needs_rerender?(_before, _after, _obs), do: false

  @spec log_receipt_result(
          EditorState.render_receipt_result(),
          state(),
          MingaEditor.Renderer.RenderReceipt.t()
        ) :: :ok
  defp log_receipt_result(:applied, _state, _receipt), do: :ok

  defp log_receipt_result({:stale, reason}, state, receipt) do
    Minga.Log.debug(:render, fn ->
      "Dropping stale renderer receipt reason=#{reason} frame=#{receipt.frame_seq} shell=#{inspect(receipt.shell_id)} identity=#{inspect(receipt.shell_identity)} active_shell=#{inspect(MingaEditor.Shell.Runtime.id(state.shell_runtime))}"
    end)
  end

  @doc "Observes cursor movement and replaces or cancels the navigation flash."
  @spec maybe_trigger_nav_flash(state()) :: state()
  def maybe_trigger_nav_flash(%{workspace: %{buffers: %{active: nil}}} = state), do: state

  def maybe_trigger_nav_flash(state) do
    buffer = state.workspace.buffers.active

    if InFileReview.rejecting_buffer?(state, buffer) do
      state
    else
      {current_line, _col} = Buffer.cursor(buffer)
      state = detect_jump(state, current_line)
      %{state | render: MingaEditor.State.Render.observe_cursor_line(state.render, current_line)}
    end
  end

  @spec emit_render_done_hop(map()) :: :ok
  defp emit_render_done_hop(%{render_sent_at: sent_at}),
    do: Telemetry.hop_latency(:render_done, sent_at)

  defp emit_render_done_hop(_writeback), do: :ok

  @spec detect_jump(state(), non_neg_integer()) :: state()
  defp detect_jump(%{render: %{last_cursor_line: nil}} = state, _current_line), do: state

  defp detect_jump(state, current_line) do
    delta = abs(current_line - state.render.last_cursor_line)

    if delta >= Config.get(:nav_flash_threshold) and Config.get(:nav_flash) do
      FlashesWorkflow.replace_nav(state, current_line)
    else
      FlashesWorkflow.cancel_nav(state)
    end
  end
end
