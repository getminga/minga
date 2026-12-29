defmodule MingaEditor.State.Feedback do
  @moduledoc """
  Cross-shell user feedback owned by the Editor.

  Native notifications and long-running operation feedback share lifecycle at
  the editor boundary while shell-specific notices and overlays remain in the
  active shell state.
  """

  alias Minga.Config.LoadFailure
  alias Minga.Extension.InstallJob
  alias Minga.UpdateCheck
  alias MingaEditor.State.LSP
  alias MingaEditor.State.Operation
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.OperationQueue
  alias MingaEditor.UI.Notification
  alias MingaEditor.UI.NotificationCenter

  @type config_problem :: {LoadFailure.t(), notification_id :: String.t()} | nil
  @type remote_version_pair :: {String.t(), String.t(), String.t()}
  @typedoc "Cached package-manager ownership metadata for a remote host."
  @type remote_package_info :: %{
          required(:package) => :desktop | :headless,
          required(:command) => String.t(),
          optional(:node) => node() | nil,
          optional(:remove_command) => String.t() | nil,
          optional(:os) => String.t() | nil
        }

  @type remote_version_info :: %{
          required(:version) => String.t(),
          required(:local_version) => String.t(),
          required(:active_tasks) => non_neg_integer(),
          required(:lagging?) => boolean(),
          optional(:destination) => Minga.Distribution.ConnectionManager.destination(),
          optional(:install_kind) => :tarball | :package_manager,
          optional(:package_kind) => :desktop | :headless | nil,
          optional(:package_manager) => UpdateCheck.package_manager() | nil
        }

  @type t :: %__MODULE__{
          notifications: NotificationCenter.t(),
          operation_feedback: OperationFeedback.t(),
          config_problem: config_problem(),
          lsp_notices: %{LSP.server_instance() => String.t()},
          remote_versions: %{String.t() => remote_version_info()},
          remote_package_managed: %{String.t() => remote_package_info()},
          notified_remote_versions: MapSet.t(remote_version_pair()),
          remote_upgrade_required: %{String.t() => term()},
          remote_upgrades_in_flight: MapSet.t(String.t()),
          triggered_auto_upgrades: MapSet.t(remote_version_pair()),
          extension_installs: [InstallJob.t()]
        }

  defstruct notifications: NotificationCenter.new(),
            operation_feedback: OperationFeedback.new(),
            config_problem: nil,
            lsp_notices: %{},
            remote_versions: %{},
            remote_package_managed: %{},
            notified_remote_versions: MapSet.new(),
            remote_upgrade_required: %{},
            remote_upgrades_in_flight: MapSet.new(),
            triggered_auto_upgrades: MapSet.new(),
            extension_installs: []

  @doc """
  Records the latest global config failure. A failure reported under the same notification id keeps its card, so the card can count the repeat; a cleared problem retires it.

  The modeline shows a recorded error as a persistent problem ("config: defaults") until a load succeeds.
  """
  @spec report_config_load(t(), config_problem()) :: t()
  def report_config_load(%__MODULE__{} = feedback, problem) do
    feedback =
      case {feedback.config_problem, problem} do
        {{_failure, id}, {_next, id}} -> feedback
        {{_failure, id}, _other} -> dismiss_notification(feedback, id)
        {nil, _problem} -> feedback
      end

    %{feedback | config_problem: problem}
  end

  @doc """
  Records where every background extension install stands, in config order, as `Minga.Extension.BackgroundInstall` last published it.
  """
  @spec track_extension_installs(t(), [InstallJob.t()]) :: t()
  def track_extension_installs(%__MODULE__{} = feedback, jobs) when is_list(jobs),
    do: %{feedback | extension_installs: jobs}

  @doc "The last known install of `name`, or nil when it never installed in the background."
  @spec extension_install(t(), atom()) :: InstallJob.t() | nil
  def extension_install(%__MODULE__{extension_installs: jobs}, name),
    do: Enum.find(jobs, &(&1.name == name))

  @doc "The extensions whose install is waiting or running, in config order; the modeline counts these."
  @spec installing_extensions(t()) :: [atom()]
  def installing_extensions(%__MODULE__{extension_installs: jobs}),
    do: for(job <- jobs, InstallJob.active?(job), do: job.name)

  @doc "Records, keeps or retires the failure card for one exact language server instance."
  @spec report_lsp_notice(t(), LSP.server_instance(), String.t() | nil) :: t()
  def report_lsp_notice(%__MODULE__{} = feedback, instance, id) do
    {previous, notices} = Map.pop(feedback.lsp_notices, instance)

    feedback =
      if previous && previous != id, do: dismiss_notification(feedback, previous), else: feedback

    notices = if id, do: Map.put(notices, instance, id), else: notices
    %{feedback | lsp_notices: notices}
  end

  @doc """
  Dismisses the newest error card, the one nearest the modeline, and leaves its problem active: a lasting problem keeps its modeline segment.
  """
  @spec dismiss_newest_error(t()) :: {:dismissed, t()} | :absent
  def dismiss_newest_error(%__MODULE__{} = feedback) do
    case NotificationCenter.newest_error(feedback.notifications) do
      %Notification{id: id} -> {:dismissed, dismiss_notification(feedback, id)}
      nil -> :absent
    end
  end

  @doc "Reports a failure: a new error card, or the same card again with its repeat count raised."
  @spec report_failure(t(), Notification.t()) :: t()
  def report_failure(%__MODULE__{} = feedback, %Notification{} = notification) do
    %{feedback | notifications: NotificationCenter.repeat(feedback.notifications, notification)}
  end

  @doc "Adds or replaces a native notification."
  @spec upsert_notification(t(), Notification.t()) :: t()
  def upsert_notification(%__MODULE__{} = feedback, %Notification{} = notification) do
    %{feedback | notifications: NotificationCenter.upsert(feedback.notifications, notification)}
  end

  @doc "Dismisses a native notification by id."
  @spec dismiss_notification(t(), String.t()) :: t()
  def dismiss_notification(%__MODULE__{} = feedback, id) when is_binary(id),
    do: %{feedback | notifications: NotificationCenter.dismiss(feedback.notifications, id)}

  @doc "Removes all native notifications owned by `source`."
  @spec remove_notification_source(
          t(),
          Minga.Extension.ContributionCleanup.contribution_source()
        ) :: t()
  def remove_notification_source(%__MODULE__{} = feedback, source),
    do: %{
      feedback
      | notifications: NotificationCenter.remove_source(feedback.notifications, source)
    }

  @doc "Dismisses a notification only when its timer correlation still matches."
  @spec dismiss_notification(t(), String.t(), reference()) :: t()
  def dismiss_notification(%__MODULE__{} = feedback, id, dismiss_ref) when is_binary(id),
    do: %{
      feedback
      | notifications: NotificationCenter.dismiss(feedback.notifications, id, dismiss_ref)
    }

  @doc "Commits operation feedback produced by its focused owner."
  @spec accept_operation_feedback(t(), OperationFeedback.t()) :: t()
  def accept_operation_feedback(%__MODULE__{} = feedback, %OperationFeedback{} = operations),
    do: %{feedback | operation_feedback: operations}

  @doc "Applies a scheduler-authored queued transition to the owned operation feedback."
  @spec queue_operation(t(), Operation.id(), String.t(), integer(), integer()) ::
          {:ok, t()} | {:error, OperationQueue.error()}
  def queue_operation(%__MODULE__{} = feedback, id, message, position, total) do
    case OperationFeedback.queued(feedback.operation_feedback, id, message, position, total) do
      {:ok, operations} -> {:ok, accept_operation_feedback(feedback, operations)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Applies a running transition to the owned operation feedback."
  @spec run_operation(t(), Operation.id(), String.t()) :: t()
  def run_operation(%__MODULE__{} = feedback, id, message) do
    accept_operation_feedback(
      feedback,
      OperationFeedback.running(feedback.operation_feedback, id, message)
    )
  end

  @doc "Finishes an active operation in the owned operation feedback."
  @spec finish_operation(t(), Operation.id(), Operation.terminal_status(), String.t()) :: t()
  def finish_operation(%__MODULE__{} = feedback, id, status, message) do
    accept_operation_feedback(
      feedback,
      OperationFeedback.finish(feedback.operation_feedback, id, status, message)
    )
  end

  @doc "Records an API-incompatible remote host so the modeline surfaces a persistent problem."
  @spec report_remote_upgrade_required(t(), String.t(), term()) :: t()
  def report_remote_upgrade_required(%__MODULE__{} = feedback, server_name, reason)
      when is_binary(server_name) do
    %{
      feedback
      | remote_upgrade_required: Map.put(feedback.remote_upgrade_required, server_name, reason),
        remote_versions: Map.delete(feedback.remote_versions, server_name)
    }
  end

  @doc "Clears the API-incompatible problem indicator for a remote host."
  @spec clear_remote_upgrade_required(t(), String.t()) :: t()
  def clear_remote_upgrade_required(%__MODULE__{} = feedback, server_name)
      when is_binary(server_name) do
    %{
      feedback
      | remote_upgrade_required: Map.delete(feedback.remote_upgrade_required, server_name)
    }
  end

  @doc "Returns sorted names of connected remote hosts currently requiring an API upgrade."
  @spec upgrade_required_hosts(t()) :: [String.t()]
  def upgrade_required_hosts(%__MODULE__{remote_upgrade_required: required}) do
    required |> Map.keys() |> Enum.sort()
  end

  @doc "Records package-manager ownership details for `server_name` so the Hosts drawer and auto-upgrade guard fail closed before starting an SSH upgrade."
  @spec report_remote_package_managed(t(), String.t(), remote_package_info()) :: t()
  def report_remote_package_managed(%__MODULE__{} = feedback, server_name, info)
      when is_binary(server_name) and is_map(info) do
    normalized = %{
      package: Map.get(info, :package, :headless),
      command: Map.get(info, :command, ""),
      node: Map.get(info, :node),
      remove_command: Map.get(info, :remove_command),
      os: Map.get(info, :os)
    }

    %{
      feedback
      | remote_package_managed: Map.put(feedback.remote_package_managed, server_name, normalized)
    }
  end

  @doc "Clears cached package-manager ownership details for `server_name`."
  @spec clear_remote_package_managed(t(), String.t()) :: t()
  def clear_remote_package_managed(%__MODULE__{} = feedback, server_name)
      when is_binary(server_name) do
    %{
      feedback
      | remote_package_managed: Map.delete(feedback.remote_package_managed, server_name)
    }
  end

  @doc "Returns cached package-manager ownership details for `server_name`, or nil when tarball-managed or unknown."
  @spec remote_package_managed(t(), String.t()) :: remote_package_info() | nil
  def remote_package_managed(%__MODULE__{remote_package_managed: managed}, server_name)
      when is_binary(server_name) do
    Map.get(managed, server_name)
  end

  @doc "A reused host alias must not inherit a different endpoint's package instructions."
  @spec remote_package_managed(t(), String.t(), node()) :: remote_package_info() | nil
  def remote_package_managed(feedback, server_name, remote_node) do
    case remote_package_managed(feedback, server_name) do
      %{node: ^remote_node} = info when remote_node != nil -> info
      _ -> nil
    end
  end

  @doc "Updates known remote Minga version state for a connected host and clears any prior incompatibility."
  @spec report_remote_version(
          t(),
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer(),
          keyword()
        ) :: t()
  def report_remote_version(
        %__MODULE__{} = feedback,
        server_name,
        remote_version,
        local_version,
        active_tasks \\ 0,
        opts \\ []
      )
      when is_binary(server_name) and is_binary(remote_version) and is_binary(local_version) and
             is_integer(active_tasks) and active_tasks >= 0 do
    install_kind = Keyword.get(opts, :install_kind)
    package_kind = allowlisted_package_kind(Keyword.get(opts, :package_kind))
    package_manager = allowlisted_package_manager(Keyword.get(opts, :package_manager))

    feedback =
      feedback
      |> clear_remote_upgrade_required(server_name)
      |> update_package_managed_from_status(
        server_name,
        install_kind,
        package_kind,
        package_manager,
        Keyword.get(opts, :remote_node)
      )

    if remote_version == local_version do
      feedback
      |> dismiss_notification(remote_version_drift_notification_id(server_name))
      |> Map.put(:remote_versions, Map.delete(feedback.remote_versions, server_name))
    else
      info =
        %{
          version: remote_version,
          local_version: local_version,
          active_tasks: active_tasks,
          lagging?: lagging_version?(remote_version, local_version)
        }
        |> maybe_put(:destination, opts[:destination])
        |> maybe_put(:install_kind, install_kind)
        |> maybe_put(:package_kind, package_kind)
        |> maybe_put(:package_manager, package_manager)

      %{feedback | remote_versions: Map.put(feedback.remote_versions, server_name, info)}
    end
  end

  @spec update_package_managed_from_status(
          t(),
          String.t(),
          :tarball | :package_manager | nil,
          :desktop | :headless | nil,
          UpdateCheck.package_manager() | nil,
          node() | nil
        ) :: t()
  defp update_package_managed_from_status(
         feedback,
         server_name,
         :package_manager,
         package_kind,
         package_manager,
         remote_node
       ) do
    pkg = package_kind || :headless

    # Always synthesize the command locally from allowlisted metadata; never trust command strings from a remote daemon.
    cmd = UpdateCheck.remote_package_upgrade_command_for(package_manager, pkg) || ""

    report_remote_package_managed(feedback, server_name, %{
      package: pkg,
      command: cmd,
      node: remote_node
    })
  end

  defp update_package_managed_from_status(feedback, server_name, :tarball, _pkg, _pm, _node),
    do: clear_remote_package_managed(feedback, server_name)

  defp update_package_managed_from_status(feedback, _server_name, _kind, _pkg, _pm, _node),
    do: feedback

  @spec allowlisted_package_kind(term()) :: :desktop | :headless | nil
  defp allowlisted_package_kind(kind) when kind in [:desktop, :headless], do: kind
  defp allowlisted_package_kind(_other), do: nil

  @spec allowlisted_package_manager(term()) :: UpdateCheck.package_manager() | nil
  defp allowlisted_package_manager(pm) when pm in [:dnf, :apt, :pacman, :brew], do: pm
  defp allowlisted_package_manager(_other), do: nil

  @spec maybe_put(map(), atom(), term()) :: map()
  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @doc "Clears transient live version info when a host disconnects while preserving notification deduplication."
  @spec clear_remote_host_connection(t(), String.t()) :: t()
  def clear_remote_host_connection(%__MODULE__{} = feedback, server_name)
      when is_binary(server_name) do
    %{feedback | remote_versions: Map.delete(feedback.remote_versions, server_name)}
    |> finish_remote_upgrade(server_name)
    |> dismiss_notification(remote_version_drift_notification_id(server_name))
  end

  @doc "Upserts a version-drift notification at most once per `{host, remote_version, local_version}` pair."
  @spec maybe_notify_remote_version_drift(
          t(),
          String.t(),
          String.t(),
          String.t(),
          Notification.t()
        ) :: t()
  def maybe_notify_remote_version_drift(
        %__MODULE__{} = feedback,
        _server_name,
        version,
        version,
        _notification
      ),
      do: feedback

  def maybe_notify_remote_version_drift(
        %__MODULE__{} = feedback,
        server_name,
        remote_version,
        local_version,
        %Notification{} = notification
      )
      when is_binary(server_name) and is_binary(remote_version) and is_binary(local_version) do
    pair = {server_name, remote_version, local_version}

    if MapSet.member?(feedback.notified_remote_versions, pair) do
      feedback
    else
      %{
        feedback
        | notified_remote_versions: MapSet.put(feedback.notified_remote_versions, pair)
      }
      |> upsert_notification(notification)
    end
  end

  @doc "Returns true when an upgrade is already in flight for `server_name`."
  @spec remote_upgrade_in_flight?(t(), String.t()) :: boolean()
  def remote_upgrade_in_flight?(%__MODULE__{} = feedback, server_name)
      when is_binary(server_name) do
    MapSet.member?(feedback.remote_upgrades_in_flight, server_name)
  end

  @doc "Marks a remote upgrade as in flight for `server_name`."
  @spec mark_remote_upgrade_in_flight(t(), String.t()) :: t()
  def mark_remote_upgrade_in_flight(%__MODULE__{} = feedback, server_name)
      when is_binary(server_name) do
    %{
      feedback
      | remote_upgrades_in_flight: MapSet.put(feedback.remote_upgrades_in_flight, server_name)
    }
  end

  @doc "Marks a manual or automatic remote upgrade as in flight, rejecting duplicate concurrent triggers."
  @spec begin_remote_upgrade(t(), String.t()) :: {:ok, t()} | :already_in_flight
  def begin_remote_upgrade(%__MODULE__{} = feedback, server_name) when is_binary(server_name) do
    if remote_upgrade_in_flight?(feedback, server_name) do
      :already_in_flight
    else
      {:ok, mark_remote_upgrade_in_flight(feedback, server_name)}
    end
  end

  @doc "Clears the in-flight upgrade guard for a remote host."
  @spec finish_remote_upgrade(t(), String.t()) :: t()
  def finish_remote_upgrade(%__MODULE__{} = feedback, server_name) when is_binary(server_name) do
    %{
      feedback
      | remote_upgrades_in_flight: MapSet.delete(feedback.remote_upgrades_in_flight, server_name)
    }
  end

  @doc """
  Attempts to reserve an automatic `:when_idle` upgrade for a lagging host with zero active tasks.

  Guards against both concurrent in-flight upgrades for `server_name` and duplicate triggers for the same `{server_name, remote_version, local_version}` pair.
  """
  @spec try_auto_upgrade(t(), String.t(), String.t(), String.t(), non_neg_integer()) ::
          {:trigger, t()} | :skip
  def try_auto_upgrade(
        %__MODULE__{} = feedback,
        server_name,
        remote_version,
        local_version,
        0
      )
      when is_binary(server_name) and is_binary(remote_version) and is_binary(local_version) do
    pair = {server_name, remote_version, local_version}

    if lagging_version?(remote_version, local_version) and
         not MapSet.member?(feedback.remote_upgrades_in_flight, server_name) and
         not MapSet.member?(feedback.triggered_auto_upgrades, pair) do
      {:trigger,
       %{
         feedback
         | remote_upgrades_in_flight: MapSet.put(feedback.remote_upgrades_in_flight, server_name),
           triggered_auto_upgrades: MapSet.put(feedback.triggered_auto_upgrades, pair)
       }}
    else
      :skip
    end
  end

  def try_auto_upgrade(%__MODULE__{}, _server_name, _remote_version, _local_version, _active),
    do: :skip

  @doc "Returns the notification id used for a remote host's version-drift notice."
  @spec remote_version_drift_notification_id(String.t()) :: String.t()
  def remote_version_drift_notification_id(server_name) when is_binary(server_name) do
    "remote:version_drift:#{server_name}"
  end

  @doc "Returns true when `remote_version` is strictly older than `local_version`."
  @spec lagging_version?(String.t(), String.t()) :: boolean()
  def lagging_version?(remote_version, local_version)
      when is_binary(remote_version) and is_binary(local_version) do
    UpdateCheck.compare_versions(remote_version, local_version) == {:ok, :lt}
  end
end
