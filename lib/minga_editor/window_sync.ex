defmodule MingaEditor.WindowSync do
  @moduledoc """
  Boundary helper that synchronizes a pane's `Window` scroll anchors and inactive cursor with its buffer's committed edit history (`SyncPaneToBuf`).

  Because `MingaEditor.Window` and `MingaEditor.Session.State` are kept free of process calls by the state-ownership checks, callers performing jumps, folds, wheels, resizes, splits, or buffer switches call this module first so unseen edits in `ChangeLog` are stepped once and marked on `anchor_sequence`.
  """

  alias Minga.Buffer
  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.RenderSnapshot
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @doc "Stamps the buffer's current edit sequence onto a freshly attached or switched window."
  @spec attach_window(Window.t()) :: Window.t()
  def attach_window(%Window{content: {:buffer, buf}} = window) when is_pid(buf) do
    case safe_sync_revision(buf) do
      {_ver, seq} ->
        window
        |> Window.sync_anchor_sequence(seq)
        |> maybe_remember_initial_cursor(seq)

      :unavailable ->
        window
    end
  end

  def attach_window(%Window{} = window), do: window

  @doc "Steps unseen edits from `window.anchor_sequence` up to the buffer's live edit sequence."
  @spec sync_window(Window.t(), boolean()) :: Window.t()
  def sync_window(%Window{content: {:buffer, buf}} = window, active?) when is_pid(buf) do
    case safe_sync_revision(buf) do
      {_ver, seq} -> sync_window_to_sequence(window, seq, active?, buf)
      :unavailable -> window
    end
  end

  def sync_window(%Window{} = window, _active?), do: window

  @doc "Steps unseen edits up to an already-known `target_sequence` without redundant revision queries."
  @spec sync_window_to_sequence(
          Window.t(),
          ChangeLog.sequence(),
          boolean(),
          pid()
        ) :: Window.t()
  def sync_window_to_sequence(
        %Window{anchor_sequence: nil} = window,
        target_sequence,
        _active?,
        _buf
      )
      when is_integer(target_sequence) and target_sequence >= 0 do
    window
    |> Window.sync_anchor_sequence(target_sequence)
    |> maybe_remember_initial_cursor(target_sequence)
  end

  def sync_window_to_sequence(
        %Window{anchor_sequence: seen} = window,
        target_sequence,
        _active?,
        _buf
      )
      when is_integer(seen) and is_integer(target_sequence) and seen >= target_sequence,
      do: window

  def sync_window_to_sequence(
        %Window{anchor_sequence: seen} = window,
        _target_seq,
        active?,
        buf
      )
      when is_integer(seen) and is_pid(buf) do
    case safe_bounded_changes_since(buf, seen) do
      {:ok, seq, entries} ->
        Window.step_changes(window, entries, active?, seq, nil, not active?)

      {:reset_required, seq} ->
        last_line = safe_last_text_line(buf)
        Window.step_changes(window, :reset_required, active?, seq, last_line, not active?)

      :unavailable ->
        window
    end
  end

  @doc "Synchronizes one window inside a `Windows` struct if it shows a buffer."
  @spec sync_windows_entry(Windows.t(), Window.id()) :: Windows.t()
  def sync_windows_entry(%Windows{active: active} = windows, id) do
    case Windows.fetch(windows, id) do
      {:ok, %Window{content: {:buffer, _}} = window} ->
        synced = sync_window(window, id == active)
        if synced == window, do: windows, else: Windows.replace_window(windows, id, synced)

      _ ->
        windows
    end
  end

  @doc "Synchronizes every window in `windows` showing `buffer`."
  @spec sync_buffer_windows(Windows.t(), pid()) :: Windows.t()
  def sync_buffer_windows(%Windows{active: active, map: map} = windows, buffer)
      when is_pid(buffer) do
    updated =
      Enum.reduce(map, map, fn
        {id, %Window{content: {:buffer, ^buffer}} = window}, acc ->
          synced = sync_window(window, id == active)
          if synced == window, do: acc, else: Map.put(acc, id, synced)

        _, acc ->
          acc
      end)

    if updated == map, do: windows, else: Windows.set_map(windows, updated)
  end

  @doc "Synchronizes the active window inside a workspace struct."
  @spec sync_workspace_active_window(SessionState.t()) :: SessionState.t()
  def sync_workspace_active_window(%SessionState{windows: windows} = workspace) do
    synced_windows = sync_windows_entry(windows, windows.active)

    if synced_windows == windows do
      workspace
    else
      SessionState.set_windows(workspace, synced_windows)
    end
  end

  @doc "Synchronizes the active window inside editor state."
  @spec sync_active_window(map()) :: map()
  def sync_active_window(%{workspace: %SessionState{} = workspace} = state) do
    case SessionState.active_window_struct(workspace) do
      %Window{content: {:buffer, buffer}} ->
        if InFileReview.rejecting_buffer?(state, buffer),
          do: state,
          else: sync_active_workspace(state, workspace)

      _non_buffer ->
        state
    end
  end

  def sync_active_window(state), do: state

  @spec sync_active_workspace(map(), SessionState.t()) :: map()
  defp sync_active_workspace(state, workspace) do
    synced = sync_workspace_active_window(workspace)
    if synced == workspace, do: state, else: %{state | workspace: synced}
  end

  @doc "Synchronizes every buffer window in the workspace before a layout or resize pass."
  @spec sync_all_windows(map()) :: map()
  def sync_all_windows(%{workspace: %SessionState{windows: windows} = workspace} = state) do
    updated =
      Enum.reduce(windows.map, windows.map, fn
        {id, %Window{content: {:buffer, buffer}} = window}, acc ->
          synced =
            if InFileReview.rejecting_buffer?(state, buffer),
              do: window,
              else: sync_window(window, id == windows.active)

          if synced == window, do: acc, else: Map.put(acc, id, synced)

        _, acc ->
          acc
      end)

    if updated == windows.map do
      state
    else
      %{state | workspace: SessionState.set_windows(workspace, Windows.set_map(windows, updated))}
    end
  end

  def sync_all_windows(state), do: state

  @spec maybe_remember_initial_cursor(Window.t(), ChangeLog.sequence()) :: Window.t()
  defp maybe_remember_initial_cursor(%Window{cursor_sequence: nil} = window, seq),
    do: Window.remember_cursor(window, {window.cursor, seq})

  defp maybe_remember_initial_cursor(%Window{} = window, _seq), do: window

  @spec safe_sync_revision(pid()) :: {non_neg_integer(), ChangeLog.sequence()} | :unavailable
  defp safe_sync_revision(buf) do
    Buffer.sync_revision(buf)
  catch
    :exit, _ -> :unavailable
  end

  @spec safe_bounded_changes_since(pid(), ChangeLog.sequence()) ::
          {:ok, ChangeLog.sequence(), [ChangeLog.bounded_delta()]}
          | {:reset_required, ChangeLog.sequence()}
          | :unavailable
  defp safe_bounded_changes_since(buf, seen) do
    Buffer.bounded_changes_since(buf, seen)
  catch
    :exit, _ -> :unavailable
  end

  @spec safe_last_text_line(pid()) :: non_neg_integer() | nil
  defp safe_last_text_line(buf) do
    buf |> Buffer.render_snapshot(0, 0) |> RenderSnapshot.last_text_line()
  catch
    :exit, _ -> nil
  end
end
