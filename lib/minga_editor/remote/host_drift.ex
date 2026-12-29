defmodule MingaEditor.Remote.HostDrift do
  @moduledoc """
  Coordinates remote host version-drift detection, `:upgrade_required` modeline problems, and `:remote_auto_upgrade` policy transitions in Editor state.
  """

  alias Minga.Config.Options
  alias Minga.Distribution.ConnectionManager
  alias Minga.Remote.Bootstrap
  alias MingaEditor.Effects.RemoteStatusCheck
  alias MingaEditor.Effects.RemoteUpgrade
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.HostsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.UI.Picker.RemoteServerSource

  @doc "Terminal upgrade guidance for an incompatible host whose distribution lease has closed."
  @spec terminal_upgrade_command(String.t(), Feedback.remote_package_info() | nil) ::
          String.t() | nil
  def terminal_upgrade_command(_name, %{command: ""}), do: nil
  def terminal_upgrade_command(_name, %{command: command}), do: command

  def terminal_upgrade_command(name, nil),
    do: "minga remote upgrade '" <> String.replace(name, "'", "'\"'\"'") <> "'"

  @doc "Seeds initial host compatibility state and schedules version checks for hosts already known to `ConnectionManager` at editor boot."
  @spec sync_initial(EditorState.t()) :: EditorState.t()
  def sync_initial(%EditorState{} = state) do
    ConnectionManager.destinations(state.remote.manager)
    |> Enum.reduce(state, fn
      %{name: server_name, status: :upgrade_required}, acc ->
        handle_upgrade_required(acc, server_name, :version_mismatch)

      %{name: server_name, node: remote_node, status: :connected}, acc ->
        RemoteStatusCheck.schedule(acc, server_name, remote_node)

      _other, acc ->
        acc
    end)
  end

  @doc "Records an API-incompatible host so the modeline surfaces its persistent problem segment."
  @spec handle_upgrade_required(EditorState.t(), String.t(), term()) :: EditorState.t()
  def handle_upgrade_required(%EditorState{} = state, server_name, reason)
      when is_binary(server_name) do
    %{
      state
      | feedback: Feedback.report_remote_upgrade_required(state.feedback, server_name, reason)
    }
    |> PickerUI.refresh_source(RemoteServerSource)
    |> HostsDrawerWorkflow.refresh_if_shown()
  end

  @doc "Applies a `RemoteAPI.status/0` reading from `server_name` and enforces the active `:remote_auto_upgrade` policy."
  @spec apply_remote_status(EditorState.t(), String.t(), map(), keyword()) :: EditorState.t()
  def apply_remote_status(%EditorState{} = state, server_name, status_info, opts \\ [])
      when is_binary(server_name) and is_map(status_info) do
    local_version = Keyword.get_lazy(opts, :local_version, &Minga.version/0)
    remote_version = Map.get(status_info, :version)
    active_tasks = Map.get(status_info, :active_tasks, 0)

    status_opts = [
      remote_node: Keyword.get(opts, :remote_node),
      destination: opts[:destination],
      install_kind: Map.get(status_info, :install_kind),
      package_kind: Map.get(status_info, :package_kind),
      package_manager: Map.get(status_info, :package_manager)
    ]

    if is_binary(remote_version) and remote_version != "" do
      state =
        %{
          state
          | feedback:
              Feedback.report_remote_version(
                state.feedback,
                server_name,
                remote_version,
                local_version,
                active_tasks,
                status_opts
              )
        }
        |> PickerUI.refresh_source(RemoteServerSource)
        |> HostsDrawerWorkflow.refresh_if_shown()

      if remote_version != local_version do
        enforce_drift_policy(
          state,
          server_name,
          remote_version,
          local_version,
          active_tasks,
          opts
        )
      else
        state
      end
    else
      state
    end
  end

  @doc "Re-evaluates connected lagging hosts when `:remote_auto_upgrade` is changed to `:when_idle`."
  @spec recheck_auto_upgrade(EditorState.t(), keyword()) :: EditorState.t()
  def recheck_auto_upgrade(%EditorState{} = state, opts \\ []) do
    if auto_upgrade_mode(state) == :when_idle do
      Enum.reduce(state.feedback.remote_versions, state, &recheck_host(&2, &1, opts))
    else
      state
    end
  end

  defp recheck_host(state, {name, %{destination: row} = info}, opts) when is_map(row) do
    if ConnectionManager.offered?(row) do
      enforce_drift_policy(
        state,
        name,
        info.version,
        info.local_version,
        info.active_tasks,
        Keyword.put(opts, :destination, row)
      )
    else
      state
    end
  end

  defp recheck_host(state, _, _), do: state

  @doc "Handles the completion outcome of a scheduled `RemoteUpgrade` effect."
  @spec apply_upgrade_result(EditorState.t(), String.t(), boolean(), term(), keyword()) ::
          EditorState.t()
  def apply_upgrade_result(%EditorState{} = state, server_name, auto?, outcome_value, opts \\ [])
      when is_binary(server_name) do
    local_version = Keyword.get_lazy(opts, :local_version, &Minga.version/0)
    state = %{state | feedback: Feedback.finish_remote_upgrade(state.feedback, server_name)}

    case outcome_value do
      {:completed, %{version: new_version}} ->
        Minga.API.message("Upgraded remote host #{server_name} to #{new_version}")

        next =
          %{
            state
            | feedback:
                state.feedback
                |> Feedback.clear_remote_package_managed(server_name)
                |> Feedback.report_remote_version(
                  server_name,
                  new_version,
                  local_version,
                  0
                )
          }
          |> PickerUI.refresh_source(RemoteServerSource)
          |> HostsDrawerWorkflow.refresh_if_shown()

        if auto?,
          do: next,
          else: NoticeWorkflow.publish(next, "Upgraded #{server_name} to #{new_version}")

      {:failed, reason} ->
        state
        |> handle_upgrade_failure(server_name, auto?, reason)
        |> HostsDrawerWorkflow.refresh_if_shown()

      {:canceled, _reason} ->
        HostsDrawerWorkflow.refresh_if_shown(state)

      {:stale, _reason} ->
        HostsDrawerWorkflow.refresh_if_shown(state)
    end
  end

  @spec enforce_drift_policy(
          EditorState.t(),
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer(),
          keyword()
        ) :: EditorState.t()
  defp enforce_drift_policy(state, server_name, remote_version, local_version, active_tasks, opts) do
    case auto_upgrade_mode(state) do
      :off ->
        state

      :prompt ->
        Notifications.remote_version_drift(state, server_name, remote_version, local_version)

      :when_idle ->
        maybe_trigger_when_idle(
          state,
          server_name,
          remote_version,
          local_version,
          active_tasks,
          opts
        )
    end
  end

  @spec maybe_trigger_when_idle(
          EditorState.t(),
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer(),
          keyword()
        ) :: EditorState.t()
  defp maybe_trigger_when_idle(
         state,
         server_name,
         remote_version,
         local_version,
         active_tasks,
         opts
       ) do
    case Feedback.remote_package_managed(state.feedback, server_name) do
      %{} = pkg_info ->
        Notifications.remote_version_drift(state, server_name, remote_version, local_version,
          package_managed: pkg_info
        )

      nil ->
        trigger_tarball_auto_upgrade(
          state,
          server_name,
          remote_version,
          local_version,
          active_tasks,
          opts
        )
    end
  end

  @spec trigger_tarball_auto_upgrade(
          EditorState.t(),
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer(),
          keyword()
        ) :: EditorState.t()
  defp trigger_tarball_auto_upgrade(
         state,
         server_name,
         remote_version,
         local_version,
         active_tasks,
         opts
       ) do
    case Feedback.try_auto_upgrade(
           state.feedback,
           server_name,
           remote_version,
           local_version,
           active_tasks
         ) do
      {:trigger, feedback} ->
        Minga.API.message(
          "Auto-upgrading remote host #{server_name} (#{remote_version} -> #{local_version})"
        )

        upgrade_opts = Keyword.put(opts, :auto?, true)

        %{state | feedback: feedback}
        |> RemoteUpgrade.enqueue(server_name, upgrade_opts)

      :skip ->
        if active_tasks > 0 do
          Notifications.remote_version_drift(state, server_name, remote_version, local_version)
        else
          state
        end
    end
  end

  @spec handle_upgrade_failure(EditorState.t(), String.t(), boolean(), term()) :: EditorState.t()
  defp handle_upgrade_failure(state, server_name, auto?, {:package_managed_host, info}) do
    message = Bootstrap.format_package_managed_error(info)

    Minga.Log.warning(
      :distribution,
      "Refused tarball upgrade for package-managed remote host #{server_name}: #{message}"
    )

    state = %{
      state
      | feedback: Feedback.report_remote_package_managed(state.feedback, server_name, info)
    }

    if auto? do
      state
    else
      NoticeWorkflow.publish(state, message)
    end
  end

  defp handle_upgrade_failure(state, server_name, _auto?, :timeout) do
    NoticeWorkflow.publish(
      state,
      "Upgrade of #{server_name} timed out. Check the host before retrying."
    )
  end

  defp handle_upgrade_failure(state, server_name, auto?, reason) do
    Minga.Log.warning(
      :distribution,
      "Failed to upgrade remote host #{server_name}: #{inspect(reason)}"
    )

    if auto? do
      state
    else
      NoticeWorkflow.publish(state, "Failed to upgrade #{server_name}: #{inspect(reason)}")
    end
  end

  @spec auto_upgrade_mode(EditorState.t()) :: :prompt | :when_idle | :off
  defp auto_upgrade_mode(%EditorState{interaction: %{options_server: options_server}}) do
    Options.get(options_server, :remote_auto_upgrade)
  rescue
    _ -> :prompt
  catch
    :exit, _ -> :prompt
  end
end
