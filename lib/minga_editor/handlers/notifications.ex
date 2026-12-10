defmodule MingaEditor.Handlers.Notifications do
  @moduledoc """
  Notification helpers: building, displaying, and auto-dismissing editor notifications.

  Changes when: notification presentation, scheduling, or lifecycle logic changes.
  """

  alias Minga.Config.LoadFailure
  alias Minga.Events.LspStatusEvent
  alias Minga.Keymap
  alias Minga.Keymap.{Bindings, Defaults}
  alias Minga.UpdateCheck
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.UI.Notification

  @conversation_read_only_id "agent:conversation_read_only"

  @typedoc "Editor state (same as `MingaEditor.state()`)."
  @type state :: EditorState.t()

  @doc """
  Publishes recovery for the exact failed global config, or retires it after a successful load.

  The notification is recorded in `*Messages*` unless `logged?` is false, for a caller that records the failure itself, such as a config reload.
  """
  @spec report_config_load(state(), LoadFailure.t() | nil, boolean()) :: state()
  def report_config_load(state, failure, logged? \\ true)

  def report_config_load(%EditorState{} = state, nil, _logged?),
    do: %{state | feedback: Feedback.report_config_load(state.feedback, nil)}

  def report_config_load(%EditorState{} = state, %LoadFailure{} = failure, logged?)
      when is_boolean(logged?) do
    id = "config:load:#{System.unique_integer([:positive, :monotonic])}"
    state = %{state | feedback: Feedback.report_config_load(state.feedback, {failure, id})}

    put_notification(
      state,
      Notification.new(
        id: id,
        level: :error,
        title: "Config failed to load",
        body: config_failure_body(failure),
        actions: [
          recovery_action(state, "open_config", "Open config", :open_config),
          recovery_action(state, "reload_config", "Reload", :reload_config)
        ]
      ),
      logged?
    )
  end

  @doc "Publishes or retires the recovery offer for a language server on its own project root."
  @spec report_lsp_status(state(), LspStatusEvent.t()) :: state()
  def report_lsp_status(state, %LspStatusEvent{
        name: name,
        status: :crashed,
        uri: "file://" <> _ = uri
      }) do
    id = "lsp:failure:#{System.unique_integer([:positive, :monotonic])}"
    root = Minga.LSP.SyncServer.uri_to_path(uri)
    key = {name, root}
    feedback = Feedback.report_lsp_notice(state.feedback, {name, uri}, id)
    restart = recovery_action(state, "restart", "Restart", :lsp_restart)

    put_notification(
      %{state | feedback: feedback},
      Notification.new(
        id: id,
        level: :error,
        title: "#{name} failed",
        body: "Editing continues. #{name} is not checking #{Path.basename(root)}.",
        actions: [
          %{restart | dispatch: {:command, {:lsp_recover, key}}},
          recovery_action(state, "details", "Details", :lsp_info),
          recovery_action(state, "tools", "Manage tools", :tool_manage)
        ]
      )
    )
  end

  def report_lsp_status(state, %LspStatusEvent{status: :ready, reconciliation_ref: ref} = event)
      when is_reference(ref),
      do: retire_lsp_notice(state, event)

  def report_lsp_status(state, %LspStatusEvent{status: :stopped} = event),
    do: retire_lsp_notice(state, event)

  def report_lsp_status(state, %LspStatusEvent{}), do: state

  @spec retire_lsp_notice(state(), LspStatusEvent.t()) :: state()
  defp retire_lsp_notice(state, %LspStatusEvent{name: name, uri: uri}),
    do: %{state | feedback: Feedback.report_lsp_notice(state.feedback, {name, uri}, nil)}

  @doc false
  @spec update_test_notification(state(), non_neg_integer()) :: state()
  def update_test_notification(state, 0) do
    put_notification(
      state,
      Notification.new(
        id: "build:test",
        level: :success,
        title: "Build finished",
        body: "Tests passed",
        source: "Build",
        auto_dismiss_ms: 4_000
      )
    )
  end

  def update_test_notification(state, exit_code) do
    put_notification(
      state,
      Notification.new(
        id: "build:test",
        level: :error,
        title: "Build failed",
        body: "Test command exited with code #{exit_code}",
        source: "Build",
        actions: [
          %{id: "show_logs", label: "Show logs", dispatch: {:command, :test_output}},
          %{id: "retry", label: "Retry", dispatch: {:command, :test_rerun}}
        ]
      )
    )
  end

  @doc """
  Shows a model's plan limit with a "Choose another model" action that opens `/model`.

  The chat transcript already carries the same sentence; this adds the action. Opening the picker keeps the draft.
  """
  @spec model_limit_reached(state(), String.t()) :: state()
  def model_limit_reached(state, message) when is_binary(message) do
    put_notification(
      state,
      Notification.new(
        id: "agent:model_limit",
        level: :warning,
        title: "Plan limit reached",
        body: message,
        source: "Agent",
        actions: [
          %{
            id: "choose_model",
            label: "Choose another model",
            dispatch: {:command, :agent_pick_model}
          }
        ]
      )
    )
  end

  @doc """
  Offers a new conversation when a restored one can only be read.

  A conversation continues only in the folder it worked in. The transcript already carries `line`, which says why this one cannot; this adds the next step as an action, and names its key when one is bound.
  """
  @spec conversation_read_only(state(), String.t()) :: state()
  def conversation_read_only(state, line) when is_binary(line) do
    put_notification(
      state,
      Notification.new(
        id: @conversation_read_only_id,
        level: :warning,
        title: "This agent view can only be read",
        body: read_only_body(line, new_session_key(state)),
        source: "Agent",
        actions: [
          %{
            id: "new_conversation",
            label: "New agent",
            dispatch: {:command, :agent_new_session}
          }
        ]
      )
    )
  end

  @doc "Removes the read-only card once the conversation on screen is one that continues, or a new one."
  @spec dismiss_conversation_read_only(state()) :: state()
  def dismiss_conversation_read_only(state) do
    %{
      state
      | feedback:
          MingaEditor.State.Feedback.dismiss_notification(
            state.feedback,
            @conversation_read_only_id
          )
    }
  end

  @doc """
  Shows one dismissible notification and logs one `*Messages*` entry when a newer Minga release is available.
  """
  @spec release_update_available(state(), UpdateCheck.update_info()) :: state()
  def release_update_available(%EditorState{} = state, %{
        current_version: current_version,
        latest_version: latest_version,
        upgrade_command: upgrade_command
      }) do
    Minga.API.message(
      "Minga #{latest_version} is available (current: #{current_version}). Upgrade with: #{upgrade_command}"
    )

    notification =
      Notification.new(
        id: "minga:update_available",
        level: :info,
        title: "Minga #{latest_version} available",
        body: "Run: #{upgrade_command}",
        source: "Update",
        dismissable: true
      )

    %{
      state
      | feedback: Feedback.upsert_notification(state.feedback, notification)
    }
  end

  @doc """
  Shows one dismissible notification per `{host, remote_version, local_version}` pair when a connected remote host runs a different Minga version than local.
  """
  @spec remote_version_drift(state(), String.t(), String.t(), String.t()) :: state()
  def remote_version_drift(%EditorState{} = state, server_name, version, version)
      when is_binary(server_name) and is_binary(version),
      do: state

  def remote_version_drift(%EditorState{} = state, server_name, remote_version, local_version)
      when is_binary(server_name) and is_binary(remote_version) and is_binary(local_version) do
    title =
      if Feedback.lagging_version?(remote_version, local_version) do
        "#{server_name} is behind local Minga"
      else
        "#{server_name} version differs"
      end

    notification =
      Notification.new(
        id: Feedback.remote_version_drift_notification_id(server_name),
        level: :info,
        title: title,
        body: "Running #{remote_version} (local is #{local_version}).",
        source: "Remote",
        dismissable: true,
        actions: [
          %{
            id: "upgrade_remote",
            label: "Upgrade #{server_name}",
            dispatch: {:command, {:remote_upgrade, server_name}}
          }
        ]
      )

    %{
      state
      | feedback:
          Feedback.maybe_notify_remote_version_drift(
            state.feedback,
            server_name,
            remote_version,
            local_version,
            notification
          )
    }
  end

  @spec read_only_body(String.t(), String.t() | nil) :: String.t()
  defp read_only_body(line, nil), do: line
  # The line ends with the folder's path, which a narrow surface may cut. The key comes first.
  defp read_only_body(line, key), do: "Key: #{key} starts a new agent. #{line}"

  @spec new_session_key(state()) :: String.t() | nil
  defp new_session_key(state) do
    Minga.Keymap.Scope.Agent.new_session_key_hint(
      Minga.Keymap.leader_trie(),
      state.interaction.editing_model,
      Minga.Config.get(:space_leader)
    )
  end

  # ── Private helpers ──────────────────────────────────────────────────

  @spec config_failure_body(LoadFailure.t()) :: String.t()
  defp config_failure_body(%LoadFailure{path: path, line: line, detail: detail}) do
    location = if line, do: "#{Path.basename(path)}:#{line}", else: Path.basename(path)

    "#{location}: #{detail}"
  end

  @spec recovery_action(state(), String.t(), String.t(), atom()) :: map()
  defp recovery_action(state, id, label, command) do
    %{editing_model: model, keymap_server: keymap, options_server: options} = state.interaction

    label =
      if model == :cua and Minga.Config.Options.get(options, :space_leader) == :off do
        label
      else
        case Keymap.leader_keys_for(keymap, command) do
          nil -> label
          keys -> "#{label} · #{Bindings.format_sequence([Defaults.leader_key() | keys])}"
        end
      end

    %{id: id, label: label, dispatch: {:command, command}}
  end

  @spec put_notification(state(), Notification.t(), boolean()) :: state()
  defp put_notification(state, %Notification{} = notification, logged? \\ true) do
    notification = maybe_schedule_notification_dismiss(notification, state.frontend.backend)

    state = if logged?, do: log_notification(state, notification), else: state

    %{
      state
      | feedback: MingaEditor.State.Feedback.upsert_notification(state.feedback, notification)
    }
  end

  @spec maybe_schedule_notification_dismiss(Notification.t(), EditorState.backend()) ::
          Notification.t()
  defp maybe_schedule_notification_dismiss(
         %Notification{auto_dismiss_ms: ms, id: id} = notification,
         backend
       )
       when is_integer(ms) and ms > 0 and backend != :headless do
    dismiss_ref = make_ref()
    Process.send_after(self(), {:dismiss_notification, id, dismiss_ref}, ms)
    Notification.with_dismiss_ref(notification, dismiss_ref)
  end

  defp maybe_schedule_notification_dismiss(%Notification{} = notification, _backend),
    do: notification

  @spec log_notification(state(), Notification.t()) :: state()
  defp log_notification(state, %Notification{} = notification) do
    source = if notification.source, do: "[#{notification.source}] ", else: ""
    body = if notification.body in [nil, ""], do: "", else: ": #{notification.body}"
    log(notification.level, "#{source}#{notification.title}#{body}")
    state
  end

  # An error or warning notification is recorded at its own level, so it does not read as routine output.
  @spec log(Notification.level(), String.t()) :: :ok
  defp log(:error, message), do: Minga.Log.error(:editor, message)
  defp log(:warning, message), do: Minga.Log.warning(:editor, message)
  defp log(_level, message), do: Minga.Log.info(:editor, message)
end
