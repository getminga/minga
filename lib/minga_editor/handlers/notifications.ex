defmodule MingaEditor.Handlers.Notifications do
  @moduledoc """
  Notification helpers: building, displaying, and auto-dismissing editor notifications.

  A failure is an error card (`docs/design/surfaces.md`, "Errors and notices"). It has no timer, is recorded once in `*Messages*` at error level, ends with a Messages action that opens Messages on that entry, and keeps a stable id, so the same failure again updates its card and raises its repeat count instead of stacking a new one.

  Changes when: notification presentation, scheduling, or lifecycle logic changes.
  """

  alias Minga.Config.LoadFailure
  alias Minga.Events.LspStatusEvent
  alias Minga.Keymap
  alias Minga.Keymap.{Bindings, Defaults}
  alias Minga.UpdateCheck
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.State.Feedback
  alias MingaEditor.UI.Notification
  alias MingaEditor.UI.Notification.Action
  alias MingaEditor.UI.NotificationCenter
  alias MingaEditor.UI.Panel.MessageStore

  @conversation_read_only_id "agent:conversation_read_only"
  @config_load_id "config:load"
  @config_reload_id "config:reload"
  @config_saved_id "config:saved"

  @typedoc """
  How a notification reaches `*Messages*`: logged here (`:log`), or already recorded by the caller under the given text (`{:recorded, text}`).
  """
  @type logging :: :log | {:recorded, String.t()}

  @typedoc "Editor state (same as `MingaEditor.state()`)."
  @type state :: EditorState.t()

  @doc """
  Publishes recovery for the exact failed global config, or retires it after a successful load.

  The card is recorded in `*Messages*` unless `recorded` names the entry a caller already recorded, such as a config reload, which logs its own outcome.
  """
  @spec report_config_load(state(), LoadFailure.t() | nil, String.t() | nil) :: state()
  def report_config_load(state, failure, recorded \\ nil)

  def report_config_load(%EditorState{} = state, nil, _recorded),
    do: %{state | feedback: Feedback.report_config_load(state.feedback, nil)}

  def report_config_load(%EditorState{} = state, %LoadFailure{} = failure, recorded)
      when is_binary(recorded) or is_nil(recorded) do
    state = %{
      state
      | feedback: Feedback.report_config_load(state.feedback, {failure, @config_load_id})
    }

    put_notification(
      state,
      Notification.new(
        id: @config_load_id,
        level: :error,
        title: "Config failed to load",
        body: config_failure_body(failure),
        source: "Config",
        actions: config_actions(state)
      ),
      logging(recorded),
      :config
    )
  end

  @doc """
  Shows the outcome of a config reload that did not fully apply, under one card that the next failed reload updates.

  `entry` is the error entry the reload recorded in `*Messages*`, which the card's Messages action selects. A global config that did not evaluate has its own "Config failed to load" card instead.
  """
  @spec report_config_reload(state(), :not_applied | :partly_applied, String.t()) :: state()
  def report_config_reload(%EditorState{} = state, outcome, entry)
      when outcome in [:not_applied, :partly_applied] and is_binary(entry) do
    {title, body} =
      case outcome do
        :not_applied -> {"Config reload failed", "Nothing was applied."}
        :partly_applied -> {"Config only partly applied", nil}
      end

    put_notification(
      state,
      Notification.new(
        id: @config_reload_id,
        level: :error,
        title: title,
        body: reload_body(body, entry),
        source: "Config",
        actions: config_actions(state)
      ),
      {:recorded, entry},
      :config
    )
  end

  @doc "Retires the reload card after a reload that applied cleanly."
  @spec retire_config_reload(state()) :: state()
  def retire_config_reload(%EditorState{} = state),
    do: %{state | feedback: Feedback.dismiss_notification(state.feedback, @config_reload_id)}

  @doc """
  Offers a reload after you save a file the config is read from: the global config, `after.exs` beside it, or the project's `.minga.exs`.

  A config that already failed to load has its own card with the same action, so this stays quiet then.
  """
  @spec offer_config_reload(state(), String.t()) :: state()
  def offer_config_reload(%EditorState{feedback: %{config_problem: nil}} = state, path)
      when is_binary(path) do
    if not Minga.CLI.minimal_launch?() and Path.expand(path) in config_sources(state) do
      put_notification(
        state,
        Notification.new(
          id: @config_saved_id,
          level: :info,
          title: "Configuration saved",
          body: "Reload to apply #{Path.basename(path)}.",
          actions: [recovery_action(state, "reload_config", "Reload", :reload_config)]
        )
      )
    else
      state
    end
  end

  def offer_config_reload(state, _path), do: state

  @doc "Retires the reload offer once a reload starts."
  @spec dismiss_config_reload_offer(state()) :: state()
  def dismiss_config_reload_offer(state),
    do: %{state | feedback: Feedback.dismiss_notification(state.feedback, @config_saved_id)}

  @spec config_sources(state()) :: [String.t()]
  defp config_sources(state) do
    global = Minga.Config.config_path()
    project_root = state.workspace.file_tree.project_root
    project = if project_root, do: [Path.join(project_root, ".minga.exs")], else: []

    Enum.map([global, Path.join(Path.dirname(global), "after.exs") | project], &Path.expand/1)
  end

  @doc "Publishes or retires the recovery offer for a language server on its own project root."
  @spec report_lsp_status(state(), LspStatusEvent.t()) :: state()
  def report_lsp_status(state, %LspStatusEvent{
        name: name,
        status: :crashed,
        uri: "file://" <> _ = uri
      }) do
    root = Minga.LSP.SyncServer.uri_to_path(uri)
    key = {name, root}
    id = "lsp:failure:#{name}:#{root}"
    feedback = Feedback.report_lsp_notice(state.feedback, {name, uri}, id)
    restart = recovery_action(state, "restart", "Restart", :lsp_restart)

    put_notification(
      %{state | feedback: feedback},
      Notification.new(
        id: id,
        level: :error,
        title: "#{name} failed",
        body: "Editing continues. #{name} is not checking #{Path.basename(root)}.",
        source: "Language server",
        actions: [
          %{restart | dispatch: {:command, {:lsp_recover, key}}},
          recovery_action(state, "details", "Details", :lsp_info),
          recovery_action(state, "tools", "Manage tools", :tool_manage)
        ]
      ),
      :log,
      :lsp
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

  @doc """
  Shows a failure the user should not miss as an error card: something they asked for did not happen.

  `message` reads like a notice, "What failed: detail"; the text before the first ": " becomes the card's title and the rest its body. The card's id is its title, so the same failure again updates the card. `steps` are the next steps an echo-line notice would offer, built with `MingaEditor.RenderModel.UI.EmptyStateBuilder.next_steps/1`; each becomes a button, and Messages is always last.
  """
  @spec report_failure(
          state(),
          String.t(),
          [Minga.RenderModel.UI.EmptyList.Action.t()],
          keyword()
        ) ::
          state()
  def report_failure(%EditorState{} = state, message, steps \\ [], opts \\ [])
      when is_binary(message) and is_list(steps) and is_list(opts) do
    {title, body} = split_failure(message)
    id = Keyword.get(opts, :id, "failure:" <> title)

    put_notification(
      state,
      Notification.new(
        id: id,
        level: :error,
        title: title,
        body: body,
        actions: Enum.map(steps, &step_action/1)
      ),
      :log,
      :editor
    )
  end

  @doc """
  Shows the card for an extension whose background install failed: the title names it, one line says why, and Retry (`SPC ! r`) and Show output (`SPC ! o`) act on it. The card uses the chip style, so it has no Messages button; a click on it opens `*Messages*` on its Error line.

  The card's repeat count is how often this extension's install failed, so a failed retry brings the card back with ×2 even after the first card closed.
  """
  @spec report_extension_install_failure(state(), Minga.Extension.InstallJob.t()) :: state()
  def report_extension_install_failure(
        %EditorState{} = state,
        %Minga.Extension.InstallJob{name: name} = job
      ) do
    notification =
      Notification.new(
        id: "extension_install:#{name}",
        level: :error,
        title: "#{name} failed to install",
        body: Minga.Extension.BackgroundInstall.reason_line(job),
        source: "Extensions",
        style: :chips,
        repeat_count: max(job.failures, 1),
        actions: [
          card_action(state, "retry", "Retry", "r", {:extension_install_retry, name}),
          card_action(state, "show_output", "Show output", "o", {:extension_install_output, name})
        ]
      )

    put_notification(state, notification, :log, :config)
  end

  @doc "Retires an extension's install failure card, as a retry that succeeded or started does."
  @spec retire_extension_install_failure(state(), atom()) :: state()
  def retire_extension_install_failure(%EditorState{} = state, name) when is_atom(name),
    do: %{
      state
      | feedback: Feedback.dismiss_notification(state.feedback, "extension_install:#{name}")
    }

  # A card action reached with `SPC !` and its letter; the key shown is the one that is actually bound.
  @spec card_action(state(), String.t(), String.t(), String.t(), {atom(), term()}) :: map()
  defp card_action(state, id, label, letter, command) do
    %{
      id: id,
      label: label,
      letter: letter,
      key: leader_key(state, MingaEditor.Commands.ErrorCard.command_for(letter)),
      dispatch: {:command, command}
    }
  end

  @doc """
  Opens `*Messages*` on the error entry with `entry`'s text, as `SPC b m` opens it, or on the newest row when the entry is gone.
  """
  @spec open_messages(state(), String.t() | nil) :: state()
  def open_messages(%EditorState{} = state, entry) when is_binary(entry) or is_nil(entry) do
    row = if entry, do: MessageStore.newest_matching(state.render.message_store, :error, entry)
    OutputDrawerWorkflow.open_at(state, :messages, row)
  end

  @doc """
  `SPC b m`: opens `*Messages*`. While an error card shows, it opens on the newest card's entry and closes that card, as clicking the card does.
  """
  @spec view_messages(state()) :: state()
  def view_messages(%EditorState{} = state) do
    case NotificationCenter.newest_error(state.feedback.notifications) do
      %Notification{id: id, message: entry} ->
        %{state | feedback: Feedback.dismiss_notification(state.feedback, id)}
        |> open_messages(entry)

      nil ->
        OutputDrawerWorkflow.open(state, :messages)
    end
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
  Shows one dismissible notification with an Update action and logs one `*Messages*` entry
  when one or more extensions have newer compatible releases available.
  """
  @spec extension_updates_available(
          state(),
          [Minga.Mode.ExtensionConfirmState.update_entry()]
        ) :: state()
  def extension_updates_available(%EditorState{} = state, []), do: state

  def extension_updates_available(%EditorState{} = state, updates) when is_list(updates) do
    summary = Enum.map_join(updates, ", ", fn u -> "#{u.name} (#{u.old_ref} -> #{u.new_ref})" end)

    title =
      case updates do
        [_single] -> "Extension update available"
        many -> "#{Enum.count(many)} extension updates available"
      end

    Minga.API.message("Extension updates available: #{summary}")

    notification =
      Notification.new(
        id: "extensions:update_available",
        level: :info,
        title: title,
        body: summary,
        source: "Extensions",
        dismissable: true,
        actions: [
          %{
            id: "update_extensions",
            label: "Update",
            dispatch: {:command, {:apply_extension_updates, updates}}
          }
        ]
      )

    %{
      state
      | feedback: Feedback.upsert_notification(state.feedback, notification)
    }
  end

  @doc """
  Shows one dismissible notification per `{host, remote_version, local_version}` pair when a connected remote host runs a different Minga version than local.
  """
  @spec remote_version_drift(state(), String.t(), String.t(), String.t(), keyword()) :: state()
  def remote_version_drift(state, server_name, remote_version, local_version, opts \\ [])

  def remote_version_drift(%EditorState{} = state, server_name, version, version, _opts)
      when is_binary(server_name) and is_binary(version),
      do: state

  def remote_version_drift(
        %EditorState{} = state,
        server_name,
        remote_version,
        local_version,
        opts
      )
      when is_binary(server_name) and is_binary(remote_version) and is_binary(local_version) do
    title =
      if Feedback.lagging_version?(remote_version, local_version) do
        "#{server_name} is behind local Minga"
      else
        "#{server_name} version differs"
      end

    package_info =
      Keyword.get_lazy(opts, :package_managed, fn ->
        Feedback.remote_package_managed(state.feedback, server_name)
      end)

    {body, actions} =
      case package_info do
        %{command: command} when is_binary(command) and command != "" ->
          {"Running #{remote_version} (local is #{local_version}). Upgrade with: #{command}",
           [
             %{
               id: "open_remote_hosts",
               label: "Open Hosts",
               dispatch: {:command, :remote_hosts}
             }
           ]}

        %{} ->
          {"Running #{remote_version} (local is #{local_version}). Upgrade via your OS package manager and restart the headless service.",
           [
             %{
               id: "open_remote_hosts",
               label: "Open Hosts",
               dispatch: {:command, :remote_hosts}
             }
           ]}

        nil ->
          {"Running #{remote_version} (local is #{local_version}).",
           [
             %{
               id: "upgrade_remote",
               label: "Upgrade #{server_name}",
               dispatch:
                 {:command,
                  {:remote_upgrade,
                   {server_name,
                    get_in(state.feedback.remote_versions, [server_name, :destination])}}}
             }
           ]}
      end

    notification =
      Notification.new(
        id: Feedback.remote_version_drift_notification_id(server_name),
        level: :info,
        title: title,
        body: body,
        source: "Remote",
        dismissable: true,
        actions: actions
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

  @spec config_actions(state()) :: [map()]
  defp config_actions(state) do
    [
      recovery_action(state, "open_config", "Open config", :open_config),
      recovery_action(state, "reload_config", "Reload", :reload_config)
    ]
  end

  # The reload entry reads "Config reload failed, nothing was applied: <reasons>"; the card keeps only the reasons.
  @spec reload_body(String.t() | nil, String.t()) :: String.t()
  defp reload_body(lead, entry) do
    detail =
      case String.split(entry, ": ", parts: 2) do
        [_outcome, detail] -> detail
        [whole] -> whole
      end

    Enum.join(Enum.reject([lead, detail], &is_nil/1), " ")
  end

  @spec logging(String.t() | nil) :: logging()
  defp logging(nil), do: :log
  defp logging(recorded), do: {:recorded, recorded}

  @spec split_failure(String.t()) :: {String.t(), String.t() | nil}
  defp split_failure(message) do
    case String.split(message, ": ", parts: 2) do
      [title, body] when title != "" and body != "" -> {title, body}
      _whole -> {message, nil}
    end
  end

  @spec step_action(Minga.RenderModel.UI.EmptyList.Action.t()) :: map()
  defp step_action(%Minga.RenderModel.UI.EmptyList.Action{id: id, key: key, label: label}),
    do: %{id: id, label: label, key: key, dispatch: {:command, String.to_existing_atom(id)}}

  @spec recovery_action(state(), String.t(), String.t(), atom()) :: map()
  defp recovery_action(state, id, label, command),
    do: %{id: id, label: label, key: leader_key(state, command), dispatch: {:command, command}}

  # The leader sequence that runs `command`, as the card shows it beside the label, or "" when none does.
  @spec leader_key(state(), atom()) :: String.t()
  defp leader_key(state, command) do
    %{editing_model: model, keymap_server: keymap, options_server: options} = state.interaction

    if model == :cua and Minga.Config.Options.get(options, :space_leader) == :off do
      ""
    else
      case Keymap.leader_keys_for(keymap, command) do
        nil -> ""
        keys -> Bindings.format_sequence([Defaults.leader_key() | keys])
      end
    end
  end

  @doc """
  Publishes a notification through the standard editor notification path.

  Error cards are recorded in `*Messages*`, gain the Messages action button, and use repeat tracking. Non-error cards are logged and schedule auto-dismiss timers on the calling process when `auto_dismiss_ms > 0` and the backend is not `:headless`.
  """
  @spec publish(state(), Notification.t(), keyword()) :: state()
  def publish(%EditorState{} = state, %Notification{} = notification, opts \\ [])
      when is_list(opts) do
    logging = Keyword.get(opts, :logging, :log)
    subsystem = Keyword.get(opts, :subsystem, :editor)
    put_notification(state, notification, logging, subsystem)
  end

  @doc """
  Schedules auto-dismiss timers on the editor process for notifications newly added or changed by a committed extension event result.
  """
  @spec schedule_committed_dismissals(state(), state()) :: state()
  def schedule_committed_dismissals(%EditorState{} = state, %EditorState{} = base_state) do
    backend = state.frontend.backend
    previous = base_state.feedback.notifications

    Enum.reduce(NotificationCenter.list(state.feedback.notifications), state, fn notification,
                                                                                 acc ->
      if needs_editor_dismiss_timer?(notification, previous, backend) do
        updated = maybe_schedule_notification_dismiss(notification, backend)
        %{acc | feedback: Feedback.upsert_notification(acc.feedback, updated)}
      else
        acc
      end
    end)
  end

  @spec needs_editor_dismiss_timer?(
          Notification.t(),
          NotificationCenter.t(),
          EditorState.backend()
        ) :: boolean()
  defp needs_editor_dismiss_timer?(
         %Notification{level: level, auto_dismiss_ms: ms, id: id} = notification,
         previous,
         backend
       )
       when level != :error and is_integer(ms) and ms > 0 and backend != :headless do
    NotificationCenter.find(previous, id) != notification
  end

  defp needs_editor_dismiss_timer?(_notification, _previous, _backend), do: false

  @spec put_notification(state(), Notification.t(), logging(), Minga.Log.subsystem()) :: state()
  defp put_notification(state, notification, logging \\ :log, subsystem \\ :editor)

  defp put_notification(state, %Notification{level: :error} = notification, logging, subsystem) do
    entry = record_error(notification, logging, subsystem)

    messages = %{
      id: Action.messages_id(),
      label: "Messages",
      key: leader_key(state, :view_messages),
      dispatch: {:command, {:notification_messages, entry}}
    }

    notification =
      notification
      |> Notification.update(actions: Enum.concat(notification.actions, [messages]))
      |> Notification.with_message(entry)

    %{state | feedback: Feedback.report_failure(state.feedback, notification)}
  end

  defp put_notification(state, %Notification{} = notification, logging, _subsystem) do
    notification = maybe_schedule_notification_dismiss(notification, state.frontend.backend)
    if logging == :log, do: log_notification(notification)
    %{state | feedback: Feedback.upsert_notification(state.feedback, notification)}
  end

  # An error card is one error entry in `*Messages*`, recorded whatever the log level, so opening Messages from the card
  # always has a row to select.
  @spec record_error(Notification.t(), logging(), Minga.Log.subsystem()) :: String.t()
  defp record_error(_notification, {:recorded, entry}, _subsystem), do: entry

  defp record_error(%Notification{title: title, body: body}, :log, subsystem) do
    entry = if body in [nil, ""], do: title, else: "#{title}: #{body}"
    Minga.Log.message(:error, subsystem, entry)
    entry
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

  @spec log_notification(Notification.t()) :: :ok
  defp log_notification(%Notification{} = notification) do
    source = if notification.source, do: "[#{notification.source}] ", else: ""
    body = if notification.body in [nil, ""], do: "", else: ": #{notification.body}"
    log(notification.level, "#{source}#{notification.title}#{body}")
  end

  # A warning notification is recorded at its own level, so it does not read as routine output.
  @spec log(Notification.level(), String.t()) :: :ok
  defp log(:warning, message), do: Minga.Log.warning(:editor, message)
  defp log(_level, message), do: Minga.Log.info(:editor, message)
end
