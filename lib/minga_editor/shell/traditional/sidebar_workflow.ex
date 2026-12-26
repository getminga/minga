defmodule MingaEditor.Shell.Traditional.SidebarWorkflow do
  @moduledoc """
  Effect boundary for Traditional sidebar selection and built-in surfaces.

  Registry synchronization, logging, and timer cancellation stay here. The
  immutable sidebar and Observatory transitions remain in their value owners.
  """

  alias Minga.Log
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.FileTree.Feature, as: FileTreeFeature
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Observatory
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Sidebar.BuiltinSurfaces
  alias MingaEditor.State, as: EditorState

  @type state :: EditorState.t()

  @doc "Returns the selected Traditional sidebar id."
  @spec active_id(state()) :: String.t() | nil
  def active_id(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}}),
    do: TraditionalState.sidebar_active_id(shell_state)

  def active_id(%EditorState{}), do: nil

  @doc "Selects a native sidebar and synchronizes registry focus."
  @spec select(state(), String.t() | nil) :: state()
  def select(%EditorState{} = state, id) when is_binary(id) or is_nil(id) do
    was_sessions_focused? =
      match?(
        %Runtime{state: %TraditionalState{}},
        state.shell_runtime
      ) and TraditionalState.sessions_sidebar_focused?(state.shell_runtime.state)

    state =
      if id == "observatory" and active_id(state) != "observatory" and observatory_visible?(state) do
        refresh_observatory_offer(state)
      else
        state
      end

    sync_file_tree_sidebar(state)
    updated = update(state, &TraditionalState.select_sidebar(&1, id))

    if was_sessions_focused? and id != "sessions" do
      sessions = TraditionalState.sessions_sidebar(updated.shell_runtime.state)
      badge = MingaEditor.RenderModel.UI.SessionsSidebarBuilder.needs_you_count(updated)

      _ =
        BuiltinSurfaces.sync_sessions(
          sessions.visible?,
          sessions.focused?,
          badge,
          Sidebar.table_for(updated)
        )
    end

    sync_active_sidebar(updated, id)
    updated
  end

  @doc "Issues a fresh offer identity for an already-visible Observatory sidebar."
  @spec refresh_observatory_offer(state()) :: state()
  def refresh_observatory_offer(%EditorState{} = state),
    do: update(state, &TraditionalState.refresh_observatory_offer/1)

  @doc "Returns whether the Traditional Observatory is visible."
  @spec observatory_visible?(state()) :: boolean()
  def observatory_visible?(%EditorState{
        shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}
      }),
      do: TraditionalState.observatory_visible?(shell_state)

  def observatory_visible?(%EditorState{}), do: false

  @doc "Returns the Observatory owner when Traditional is active."
  @spec observatory(state()) :: Observatory.t() | nil
  def observatory(%EditorState{
        shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}
      }),
      do: TraditionalState.observatory(shell_state)

  def observatory(%EditorState{}), do: nil

  @doc "Opens or replaces Observatory after the caller creates its first timer."
  @spec open_observatory(state(), Observatory.timer() | nil) :: state()
  def open_observatory(%EditorState{} = state, timer) do
    case observatory(state) do
      %Observatory{} = observatory -> cancel_timer(Observatory.timer(observatory))
      nil -> :ok
    end

    sync_observatory_sidebar(state, true)
    update(state, &TraditionalState.open_observatory(&1, timer))
  end

  @doc "Closes Observatory, cancelling its timer, unsubscribing from SystemObserver, and invalidating in-flight work."
  @spec close_observatory(state()) :: state()
  def close_observatory(%EditorState{} = state) do
    case observatory(state) do
      %Observatory{} = observatory -> cancel_timer(Observatory.timer(observatory))
      nil -> :ok
    end

    unsubscribe_observatory()
    sync_observatory_sidebar(state, false)
    update(state, &TraditionalState.close_observatory/1)
  end

  @doc "Replaces Observatory data without changing refresh correlation."
  @spec replace_observatory_data(state(), MingaEditor.Observatory.Data.t() | nil) :: state()
  def replace_observatory_data(%EditorState{} = state, data),
    do: update(state, &TraditionalState.replace_observatory_data(&1, data))

  @doc "Shows or dismisses an Observatory inspection float."
  @spec inspect_observatory(state(), MingaEditor.Observatory.Inspection.t() | nil) :: state()
  def inspect_observatory(%EditorState{} = state, inspection),
    do: update(state, &TraditionalState.inspect_observatory(&1, inspection))

  @doc "Toggles expansion for an Observatory supervisor node."
  @spec toggle_observatory_node(state(), pid()) :: state()
  def toggle_observatory_node(%EditorState{} = state, pid) when is_pid(pid),
    do: update(state, &TraditionalState.toggle_observatory_node(&1, pid))

  @doc "Selects an Observatory process node without changing its offer."
  @spec select_observatory_node(state(), pid()) :: state()
  def select_observatory_node(%EditorState{} = state, pid) when is_pid(pid),
    do: update(state, &TraditionalState.select_observatory_node(&1, pid))

  @doc "Expires a matching refresh token and returns whether collection should start."
  @spec expire_observatory_refresh(state(), reference()) :: {:collect | :stale, state()}
  def expire_observatory_refresh(%EditorState{} = state, token) do
    transition_with_result(state, &TraditionalState.expire_observatory_refresh(&1, token))
  end

  @doc "Returns whether an Observatory collection token is still current."
  @spec observatory_collection_current?(state(), reference()) :: boolean()
  def observatory_collection_current?(%EditorState{} = state, token) do
    case observatory(state) do
      %Observatory{} = observatory -> Observatory.collecting?(observatory, token)
      nil -> false
    end
  end

  @doc "Completes a matching collection and installs the caller-created next timer."
  @spec complete_observatory_refresh(
          state(),
          reference(),
          MingaEditor.Observatory.Data.t(),
          Observatory.timer()
        ) :: {:accepted | :stale, state()}
  def complete_observatory_refresh(%EditorState{} = state, token, data, next_timer) do
    case transition_with_result(
           state,
           &TraditionalState.complete_observatory_refresh(&1, token, data, next_timer)
         ) do
      {:accepted, new_state} ->
        {:accepted, new_state}

      {:stale, new_state} ->
        {timer, _next_token} = next_timer
        cancel_timer(timer)
        {:stale, new_state}
    end
  end

  @spec update(state(), (TraditionalState.t() -> TraditionalState.t())) :: state()
  defp update(%EditorState{} = state, transition) do
    shell_state = state.shell_runtime |> Runtime.state() |> transition.()

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
  end

  @spec transition_with_result(
          state(),
          (TraditionalState.t() -> {term(), TraditionalState.t()})
        ) :: {term(), state()}
  defp transition_with_result(%EditorState{} = state, transition) do
    case Runtime.state(state.shell_runtime) do
      %TraditionalState{} = shell_state ->
        {result, shell_state} = transition.(shell_state)

        {result,
         %{
           state
           | shell_runtime:
               MingaEditor.Shell.Runtime.install_traditional_state(
                 state.shell_runtime,
                 shell_state
               )
         }}

      _extension_state ->
        {:stale, state}
    end
  end

  @spec sync_file_tree_sidebar(state()) :: :ok
  defp sync_file_tree_sidebar(state) do
    case FileTreeFeature.sync_sidebar(
           state.workspace.file_tree,
           state.extension_surfaces.sidebar_registry
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Log.warning(:editor, "File Tree sidebar sync failed: #{inspect(reason)}")
    end
  end

  @spec sync_active_sidebar(state(), String.t() | nil) :: :ok
  defp sync_active_sidebar(state, id) do
    case MingaEditor.Extension.Sidebar.focus_left(state.extension_surfaces.sidebar_registry, id) do
      :ok -> :ok
      {:error, reason} -> Log.warning(:editor, "Sidebar focus sync failed: #{inspect(reason)}")
    end
  end

  @spec sync_observatory_sidebar(state(), boolean()) :: :ok
  defp sync_observatory_sidebar(state, visible?) do
    case BuiltinSurfaces.sync_observatory(visible?, state.extension_surfaces.sidebar_registry) do
      :ok ->
        :ok

      {:error, reason} ->
        Log.warning(:editor, "Observatory sidebar sync failed: #{inspect(reason)}")
    end
  end

  @spec unsubscribe_observatory() :: :ok
  defp unsubscribe_observatory do
    Minga.SystemObserver.unsubscribe()
  catch
    :exit, _ -> :ok
  end

  @spec cancel_timer(reference() | nil) :: :ok
  defp cancel_timer(nil), do: :ok

  defp cancel_timer(timer) when is_reference(timer) do
    Process.cancel_timer(timer)
    :ok
  end
end
