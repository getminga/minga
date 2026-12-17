defmodule MingaEditor.Renderer.WindowObservation do
  @moduledoc "Bounded renderer-to-editor viewport and buffer revision observation."

  alias Minga.Buffer
  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.RenderRevision
  alias Minga.Buffer.RenderSnapshot
  alias MingaEditor.FoldMap
  alias MingaEditor.Renderer.RenderWindow
  alias MingaEditor.Renderer.WindowCache
  alias MingaEditor.Viewport

  @enforce_keys [:buffer, :buffer_version, :buffer_sequence, :revision_handle, :viewport]
  defstruct @enforce_keys ++
              [
                authoritative_scroll_seq: 0,
                cursor_follow_reanchored?: false,
                editor_content_epoch: nil,
                content_epoch: nil,
                fold_map: nil,
                fold_generation: nil,
                cursor: nil,
                geometry_gen: nil,
                scroll_detach_cursor: nil,
                scroll_echo_anchor: nil,
                reattached?: false,
                stale_pre_reanchor?: false,
                wheel_gen: 0,
                snapshot_applied?: false
              ]

  @type changes_slice ::
          {ChangeLog.sequence(),
           {:ok, ChangeLog.sequence(), [ChangeLog.bounded_delta()]} | :reset_required,
           non_neg_integer() | nil}

  @type t :: %__MODULE__{
          buffer: pid(),
          buffer_version: non_neg_integer(),
          buffer_sequence: ChangeLog.sequence(),
          revision_handle: RenderRevision.t(),
          viewport: Viewport.t(),
          authoritative_scroll_seq: non_neg_integer(),
          cursor_follow_reanchored?: boolean(),
          editor_content_epoch: non_neg_integer() | nil,
          content_epoch: non_neg_integer() | nil,
          fold_map: FoldMap.t() | nil,
          fold_generation: non_neg_integer() | nil,
          cursor: Buffer.position() | nil,
          geometry_gen: non_neg_integer() | nil,
          scroll_detach_cursor: Buffer.position() | nil,
          scroll_echo_anchor: Viewport.scroll_anchor() | nil,
          reattached?: boolean(),
          stale_pre_reanchor?: boolean(),
          wheel_gen: non_neg_integer(),
          snapshot_applied?: boolean()
        }

  @type revision_read ::
          {RenderRevision.t(), ChangeLog.sequence()}
          | {RenderRevision.t(), ChangeLog.sequence(), Buffer.position() | nil,
             changes_slice() | nil}
          | :unavailable
  @type revision_reads :: %{optional(pid()) => revision_read()}

  @doc "Captures the editor-owned fields observed while rendering one buffer window."
  @spec from_window(RenderWindow.t()) :: t() | nil
  def from_window(
        %RenderWindow{
          content: {:buffer, buffer},
          render_cache: %WindowCache{
            identity_buffer: buffer,
            viewport_revision: {handle, sequence, version, _display_inputs},
            scroll_reanchor_auth_seq: reanchor_auth_seq,
            content_epoch: cache_content_epoch
          },
          viewport: %Viewport{} = viewport
        } = render_window
      )
      when is_pid(buffer) do
    auth_seq = reanchor_auth_seq || render_window.authoritative_scroll_seq

    %__MODULE__{
      buffer: buffer,
      buffer_version: version,
      buffer_sequence: sequence,
      revision_handle: handle,
      viewport: viewport,
      authoritative_scroll_seq: auth_seq,
      cursor_follow_reanchored?: is_integer(reanchor_auth_seq),
      editor_content_epoch: render_window.editor_content_epoch,
      content_epoch: cache_content_epoch,
      fold_map: render_window.fold_map,
      fold_generation: render_window.fold_generation,
      cursor: render_window.cursor,
      geometry_gen: render_window.geometry_gen,
      scroll_detach_cursor: render_window.scroll_detach_cursor,
      scroll_echo_anchor: render_window.scroll_echo_anchor,
      reattached?: render_window.reattached?,
      stale_pre_reanchor?: render_window.stale_pre_reanchor?,
      wheel_gen: render_window.wheel_gen,
      snapshot_applied?: true
    }
  end

  def from_window(%RenderWindow{}), do: nil

  @type display_source ::
          {pid(), RenderRevision.t(), ChangeLog.sequence(), RenderSnapshot.display_inputs()}

  @doc "Returns the buffer inputs observed by the rendered window, without any row data."
  @spec display_source(RenderWindow.t()) :: display_source() | nil
  def display_source(%RenderWindow{
        content: {:buffer, buffer},
        render_cache: %WindowCache{
          identity_buffer: buffer,
          viewport_revision: {handle, sequence, _, inputs}
        }
      }),
      do: {buffer, handle, sequence, inputs}

  def display_source(%RenderWindow{}), do: nil

  @doc "Reads each observed buffer once, retaining the exact handle used for the read."
  @spec read_revisions(
          %{optional(RenderWindow.id()) => t()},
          %{optional(RenderWindow.id()) => ChangeLog.sequence() | nil},
          (pid() -> boolean())
        ) :: revision_reads()
  def read_revisions(observations, window_anchors \\ %{}, readable? \\ fn _buffer -> true end) do
    by_buffer =
      Enum.group_by(observations, fn {_id, %__MODULE__{buffer: buffer}} -> buffer end)

    Enum.reduce(by_buffer, %{}, fn {buffer, entries}, revisions ->
      if readable?.(buffer) do
        [{_id, %__MODULE__{revision_handle: handle}} | _] = entries
        Map.put(revisions, buffer, read_buffer_revision(handle, buffer, entries, window_anchors))
      else
        revisions
      end
    end)
  end

  @spec read_buffer_revision(
          RenderRevision.t(),
          pid(),
          [{RenderWindow.id(), t()}],
          %{optional(RenderWindow.id()) => ChangeLog.sequence() | nil}
        ) :: revision_read()
  defp read_buffer_revision(handle, buffer, entries, window_anchors) do
    case RenderRevision.read(handle, buffer) do
      {:ok, sequence} ->
        if Enum.any?(entries, fn {_id, obs} -> obs.snapshot_applied? end) do
          read_rich_revision(handle, buffer, sequence, entries, window_anchors)
        else
          {handle, sequence}
        end

      :unavailable ->
        :unavailable
    end
  end

  @spec read_rich_revision(
          RenderRevision.t(),
          pid(),
          ChangeLog.sequence(),
          [{RenderWindow.id(), t()}],
          %{optional(RenderWindow.id()) => ChangeLog.sequence() | nil}
        ) :: revision_read()
  defp read_rich_revision(handle, buffer, sequence, entries, window_anchors) do
    {live_cursor, cur_seq} = safe_cursor_checkpoint(buffer, sequence)

    min_from = min_post_sequence(entries, window_anchors, cur_seq)

    slice =
      if is_integer(min_from) and min_from < cur_seq do
        read_bounded_slice(buffer, min_from)
      end

    {handle, effective_seq(cur_seq, slice), live_cursor, slice}
  end

  @spec min_post_sequence(
          [{RenderWindow.id(), t()}],
          %{optional(RenderWindow.id()) => ChangeLog.sequence() | nil},
          ChangeLog.sequence()
        ) :: ChangeLog.sequence() | nil
  defp min_post_sequence(entries, window_anchors, cur_seq) do
    entries
    |> Enum.flat_map(fn {id, obs} -> window_post_sequences(id, obs, window_anchors, cur_seq) end)
    |> Enum.min(fn -> nil end)
  end

  @spec window_post_sequences(
          RenderWindow.id(),
          t(),
          %{optional(RenderWindow.id()) => ChangeLog.sequence() | nil},
          ChangeLog.sequence()
        ) :: [ChangeLog.sequence()]
  defp window_post_sequences(
         _id,
         %__MODULE__{snapshot_applied?: false},
         _window_anchors,
         _cur_seq
       ),
       do: []

  defp window_post_sequences(id, obs, window_anchors, cur_seq) do
    win_seq = Map.get(window_anchors, id)
    obs_dirty? = obs.cursor_follow_reanchored? or obs.reattached? or obs.stale_pre_reanchor?

    obs_list =
      if obs.buffer_sequence < cur_seq and obs_dirty?, do: [obs.buffer_sequence], else: []

    win_needed? =
      is_integer(win_seq) and win_seq < cur_seq and (obs_dirty? or obs.buffer_sequence == cur_seq)

    if win_needed?, do: [win_seq | obs_list], else: obs_list
  end

  @spec read_bounded_slice(pid(), ChangeLog.sequence()) :: changes_slice() | nil
  defp read_bounded_slice(buffer, from_seq) do
    case Buffer.bounded_changes_since(buffer, from_seq) do
      {:ok, end_seq, entries} ->
        {from_seq, {:ok, end_seq, entries}, nil}

      {:reset_required, _end_seq} ->
        {from_seq, :reset_required, safe_last_text_line(buffer)}
    end
  catch
    :exit, _ -> nil
  end

  @spec effective_seq(ChangeLog.sequence(), changes_slice() | nil) :: ChangeLog.sequence()
  defp effective_seq(cur_seq, {_from, {:ok, end_seq, _entries}, _last}),
    do: max(cur_seq, end_seq)

  defp effective_seq(cur_seq, _slice), do: cur_seq

  @spec safe_cursor_checkpoint(pid(), ChangeLog.sequence()) ::
          {Buffer.position() | nil, ChangeLog.sequence()}
  defp safe_cursor_checkpoint(buffer, fallback_seq) do
    case Buffer.cursor_checkpoint(buffer) do
      {pos, seq} -> {pos, max(seq, fallback_seq)}
    end
  catch
    :exit, _ -> {nil, fallback_seq}
  end

  @spec safe_last_text_line(pid()) :: non_neg_integer() | nil
  defp safe_last_text_line(buffer) do
    buffer |> Buffer.render_snapshot(0, 0) |> RenderSnapshot.last_text_line()
  catch
    :exit, _ -> nil
  end
end
