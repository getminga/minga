defmodule MingaAgent.RemoteAPI do
  @moduledoc """
  Brokered control boundary for remote agent sessions.

  Remote clients may use Erlang distribution as the transport for the MVP, but they should call only this module across the node boundary. The public contract is the verb set here, not arbitrary `:erpc` into `SessionManager`, `Session`, or other internals.

  The trust model is deliberately explicit. The Erlang cookie gates trusted node membership and is all-or-nothing: any cookie holder can bypass this broker with raw distribution. The per-session token checked here is defense in depth for Minga's own clients and the seam for a future socket transport; it is not isolation from an untrusted cookie holder.
  """

  alias Minga.Buffer
  alias Minga.Config.Options
  alias Minga.Distribution.WorkerCapabilities
  alias Minga.Git
  alias Minga.Log.MessagesBuffer
  alias Minga.Project
  alias Minga.UpdateCheck
  alias Minga.UserPaths
  alias MingaAgent.Credentials
  alias MingaAgent.EventLog
  alias MingaAgent.ImageInput
  alias MingaAgent.ModelDiscovery
  alias MingaAgent.OAuth
  alias MingaAgent.OAuth.Flow, as: OAuthFlow
  alias MingaAgent.RemoteAPI.AttachResult
  alias MingaAgent.RemoteAPI.CatalogSubscriber
  alias MingaAgent.RemoteAPI.DiagnosticsSubscriber
  alias MingaAgent.RemoteAPI.GitTrackerSubscriber
  alias MingaAgent.RemoteAPI.LogSubscriber
  alias MingaAgent.RemoteAPI.ReviewIndexSubscriber
  alias MingaAgent.RemoteAPI.SessionInfo
  alias MingaAgent.RemoteAPI.StoreSubscriber
  alias MingaAgent.RemoteAPI.ToolManagerSubscriber
  alias MingaAgent.Session
  alias MingaAgent.Session.{ConnectionTarget, Transcript}
  alias MingaAgent.SessionListing
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionStore
  alias MingaAgent.Subagent.{Handle, SessionOptions}
  alias MingaAgent.ArtifactStore.Fetched
  alias MingaAgent.Tool.Output.{Range, Reference}

  @remote_api_version 2

  @typedoc "Remote attachment role."
  @type role :: :driver | :viewer

  @typedoc "Install ownership reported by a remote daemon."
  @type install_kind :: :tarball | :package_manager

  @typedoc "Companion package variant when `install_kind` is `:package_manager`."
  @type package_kind :: :desktop | :headless | nil

  @typedoc "Remote daemon status returned by the broker."
  @type status_info :: %{
          required(:version) => String.t(),
          required(:remote_api_version) => pos_integer(),
          required(:node) => node(),
          required(:active_tasks) => non_neg_integer(),
          required(:session_count) => non_neg_integer(),
          required(:draining?) => boolean(),
          required(:uptime_ms) => non_neg_integer(),
          required(:uptime_seconds) => non_neg_integer(),
          optional(:install_kind) => install_kind(),
          optional(:package_kind) => package_kind(),
          optional(:package_manager) => UpdateCheck.package_manager() | nil
        }

  @typedoc "Public session record returned by the broker."
  @type session_info :: SessionInfo.t()

  @typedoc "Attach result returned by the broker."
  @type attach_result :: AttachResult.t()

  @typedoc "Remote subagent launch metadata returned by `start_remote_subagent/1`."
  @type remote_subagent_info :: %{
          session_id: String.t(),
          pid: pid(),
          token: String.t(),
          model: String.t() | nil,
          worktree_path: String.t() | nil,
          branch: String.t() | nil,
          repo_root: String.t() | nil
        }

  @type exact_session :: {String.t(), pid()}
  @type detach_authority :: pid() | {pid(), binary()} | {:editor_reservation, pid(), reference()}
  @type messages_snapshot :: %{
          content: String.t(),
          total_lines: non_neg_integer(),
          start_line: non_neg_integer(),
          line_count: non_neg_integer(),
          truncated?: boolean(),
          version: non_neg_integer()
        }

  @doc "Returns the wire-compatibility version of the RemoteAPI contract."
  @spec remote_api_version() :: pos_integer()
  def remote_api_version, do: @remote_api_version

  @doc "Returns runtime health, version, active task count, and uptime for this daemon."
  @spec status() :: status_info()
  def status do
    {uptime_ms, _since_last} = :erlang.statistics(:wall_clock)
    manager_status = safe_manager_status()
    ownership = detect_install_ownership()

    %{
      version: Minga.version(),
      remote_api_version: @remote_api_version,
      node: Node.self(),
      active_tasks: manager_status.active_tasks,
      session_count: manager_status.session_count,
      draining?: manager_status.draining?,
      uptime_ms: uptime_ms,
      uptime_seconds: div(uptime_ms, 1_000),
      install_kind: ownership.install_kind,
      package_kind: ownership.package_kind,
      package_manager: ownership.package_manager
    }
  end

  @doc false
  @spec detect_install_ownership(keyword()) :: %{
          install_kind: install_kind(),
          package_kind: package_kind(),
          package_manager: UpdateCheck.package_manager() | nil
        }
  def detect_install_ownership(opts \\ []) do
    root =
      Keyword.get_lazy(opts, :release_root, fn ->
        System.get_env("RELEASE_ROOT") || to_string(:code.root_dir())
      end)

    os_type = Keyword.get_lazy(opts, :os_type, &:os.type/0)

    os =
      case os_type do
        {:unix, :darwin} -> "macos"
        _other -> "linux"
      end

    if package_managed_root?(os, root) do
      desktop? = Keyword.get_lazy(opts, :gtk_present?, fn -> desktop_package_root?(os, root) end)
      package_kind = if desktop?, do: :desktop, else: :headless
      os_release = Keyword.get_lazy(opts, :os_release, &read_os_release/0)
      package_manager = UpdateCheck.detect_package_manager(os, os_release)

      %{
        install_kind: :package_manager,
        package_kind: package_kind,
        package_manager: package_manager
      }
    else
      %{install_kind: :tarball, package_kind: nil, package_manager: nil}
    end
  end

  @spec desktop_package_root?(String.t(), String.t()) :: boolean()
  defp desktop_package_root?("macos", root),
    do: String.starts_with?(root, "/Applications/Minga.app")

  defp desktop_package_root?(_os, root),
    do: Path.wildcard(Path.join(root, "lib/minga-*/priv/minga-renderer-gtk")) != []

  @spec package_managed_root?(String.t(), String.t()) :: boolean()
  defp package_managed_root?("macos", root) do
    Enum.any?(["/opt/homebrew/", "/usr/local/Cellar/", "/Applications/Minga.app"], fn prefix ->
      String.starts_with?(root, prefix)
    end)
  end

  defp package_managed_root?("linux", root) do
    root == "/usr/lib/minga" or String.starts_with?(root, "/usr/lib/minga/")
  end

  defp package_managed_root?(_os, _root), do: false

  @spec read_os_release() :: %{optional(String.t()) => String.t()} | nil
  defp read_os_release do
    case File.read("/etc/os-release") do
      {:ok, contents} -> UpdateCheck.parse_os_release(contents)
      {:error, _reason} -> nil
    end
  end

  @doc "Returns runtime capability metadata for this node as a distributed worker."
  @spec worker_capabilities(keyword()) :: WorkerCapabilities.t()
  def worker_capabilities(opts \\ []) when is_list(opts) do
    manager_status = Keyword.get_lazy(opts, :manager_status, &safe_manager_status/0)

    repo_roots =
      Keyword.get_lazy(opts, :repo_roots, fn ->
        collect_worker_repo_roots()
      end)

    WorkerCapabilities.collect(
      repo_roots: repo_roots,
      draining?: Keyword.get(opts, :draining?, manager_status.draining?),
      os: Keyword.get(opts, :os, WorkerCapabilities.current_os()),
      arch: Keyword.get(opts, :arch, WorkerCapabilities.current_arch()),
      schedulers_online: Keyword.get(opts, :schedulers_online, System.schedulers_online()),
      toolchains: Keyword.get_lazy(opts, :toolchains, &WorkerCapabilities.detect_toolchains/0)
    )
  end

  @doc """
  Enters drain mode so new sessions and turns are refused while active turns settle, then stops the daemon.

  Pass `now?: true` to pause active multi-round turns at the next tool boundary.
  """
  @spec drain(keyword()) ::
          {:ok, %{draining?: boolean(), mode: SessionManager.drain_mode()}} | {:error, term()}
  def drain(opts \\ []) when is_list(opts) do
    SessionManager.drain(opts)
  catch
    :exit, reason -> {:error, {:session_manager_unavailable, reason}}
  end

  @doc """
  Returns a bounded snapshot of this node's singleton `*Messages*` buffer.

  Accepts `:max_lines` (clamped to `MessagesBuffer.max_lines/0`) and `:max_bytes` (clamped to `MessagesBuffer.max_bytes/0`).
  """
  @spec messages_snapshot(keyword()) ::
          {:ok, messages_snapshot()} | {:error, :messages_unavailable}
  def messages_snapshot(opts \\ []) when is_list(opts) do
    buffer_pid = Keyword.get_lazy(opts, :buffer_pid, &MessagesBuffer.pid/0)

    max_lines =
      opts
      |> Keyword.get(:max_lines, MessagesBuffer.max_lines())
      |> min(MessagesBuffer.max_lines())
      |> max(1)

    max_bytes =
      opts
      |> Keyword.get(:max_bytes, MessagesBuffer.max_bytes())
      |> min(MessagesBuffer.max_bytes())
      |> max(1)

    read_messages_snapshot(buffer_pid, max_lines, max_bytes)
  end

  @doc """
  Subscribes `subscriber_pid` to filtered `:log_message` events on this node.

  Filter `:high_signal` (default) delivers `Minga.API.message/1` lifecycle notices plus `:warning` and `:error` entries. Filter `:all` delivers all non-forwarded log entries for live tailing.
  """
  @spec subscribe_messages(pid(), keyword()) ::
          {:ok, LogSubscriber.subscription()} | {:error, term()}
  def subscribe_messages(subscriber_pid, opts \\ [])
      when is_pid(subscriber_pid) and is_list(opts) do
    filter = Keyword.get(opts, :filter, :high_signal)

    if filter in [:high_signal, :all] do
      LogSubscriber.start(subscriber_pid, filter, opts)
    else
      {:error, :invalid_filter}
    end
  end

  @doc "Cancels a message subscription created by `subscribe_messages/2`."
  @spec unsubscribe_messages(LogSubscriber.subscription() | pid()) :: :ok
  def unsubscribe_messages(subscription), do: LogSubscriber.stop(subscription)

  @doc """
  Subscribes `subscriber_pid` to credit-gated `MingaAgent.SessionCatalog` updates on this node.

  Returns `{:ok, subscription, snapshot}` where `snapshot` is `{epoch, rev, entries}` (or `nil` if the catalog has not published that directory yet). Subsequent updates arrive as `{:remote_catalog_delta, ref, {epoch, rev, upserts, deleted_ids}}` or `{:remote_catalog_snapshot, ref, {epoch, rev, entries}}` when resyncing after an `epoch` change, revision gap, or dirty-ID threshold overflow.

  Accepts `:config_dir`, `:max_dirty_ids` (default `CatalogSubscriber.default_max_dirty_ids/0`), and optional reconnect cursor `:last_epoch` / `:last_rev`. Reconnecting with any cursor returns a fresh authoritative snapshot.
  """
  @spec subscribe_catalog(pid(), keyword()) ::
          {:ok, CatalogSubscriber.subscription(), CatalogSubscriber.snapshot() | nil}
          | {:error, term()}
  def subscribe_catalog(subscriber_pid, opts \\ [])
      when is_pid(subscriber_pid) and is_list(opts) do
    CatalogSubscriber.start(subscriber_pid, opts)
  end

  @doc "Acknowledges delivery of `{epoch, rev}` on a catalog subscription, releasing credit for the next coalesced delta or resync snapshot."
  @spec ack_catalog(CatalogSubscriber.subscription() | pid(), pos_integer(), non_neg_integer()) ::
          :ok | {:error, :not_found | :invalid_subscription | :invalid_ack}
  def ack_catalog(subscription, epoch, rev) do
    CatalogSubscriber.ack(subscription, epoch, rev)
  end

  @doc "Requests an immediate full snapshot resync on an existing catalog subscription and resets any stalled in-flight wait."
  @spec resync_catalog(CatalogSubscriber.subscription() | pid()) ::
          {:ok, CatalogSubscriber.snapshot() | nil}
          | {:error, :not_found | :invalid_subscription}
  def resync_catalog(subscription) do
    CatalogSubscriber.resync(subscription)
  end

  @doc "Cancels a catalog subscription created by `subscribe_catalog/2`."
  @spec unsubscribe_catalog(CatalogSubscriber.subscription() | pid()) :: :ok
  def unsubscribe_catalog(subscription), do: CatalogSubscriber.stop(subscription)

  @doc """
  Subscribes `subscriber_pid` to credit-gated `Minga.Session.ReviewIndex` updates for `:root`.

  Returns `{:ok, subscription, snapshot}` where `snapshot` is `{epoch, rev, files}` (or `nil` when no index runs for `:root`). Subsequent updates arrive as `{:remote_review_index_delta, ref, {epoch, rev, added, removed}}` or `{:remote_review_index_snapshot, ref, {epoch, rev, files}}` on resync.
  """
  @spec subscribe_review_index(pid(), keyword()) ::
          {:ok, ReviewIndexSubscriber.subscription(), ReviewIndexSubscriber.snapshot() | nil}
          | {:error, term()}
  def subscribe_review_index(subscriber_pid, opts \\ [])
      when is_pid(subscriber_pid) and is_list(opts) do
    ReviewIndexSubscriber.start(subscriber_pid, opts)
  end

  @doc "Acknowledges delivery of `{epoch, rev}` on a review-index subscription, releasing credit for the next coalesced delta or resync snapshot."
  @spec ack_review_index(
          ReviewIndexSubscriber.subscription() | pid(),
          pos_integer(),
          non_neg_integer()
        ) :: :ok | {:error, :not_found | :invalid_subscription | :invalid_ack}
  def ack_review_index(subscription, epoch, rev) do
    StoreSubscriber.ack(subscription, epoch, rev)
  end

  @doc "Requests an immediate full snapshot resync on an existing review-index subscription and resets any stalled in-flight wait."
  @spec resync_review_index(ReviewIndexSubscriber.subscription() | pid()) ::
          {:ok, ReviewIndexSubscriber.snapshot() | nil}
          | {:error, :not_found | :invalid_subscription}
  def resync_review_index(subscription) do
    StoreSubscriber.resync(subscription)
  end

  @doc "Cancels a review-index subscription created by `subscribe_review_index/2`."
  @spec unsubscribe_review_index(ReviewIndexSubscriber.subscription() | pid()) :: :ok
  def unsubscribe_review_index(subscription), do: StoreSubscriber.stop(subscription)

  @doc """
  Subscribes `subscriber_pid` to credit-gated `Minga.Diagnostics` updates on this node.

  Returns `{:ok, subscription, snapshot}` where `snapshot` is `{epoch, rev, entries}` with `entries` as sorted `{uri, diagnostics}` pairs (or `nil` when diagnostics are unavailable). Subsequent updates arrive as `{:remote_diagnostics_delta, ref, {epoch, rev, upserts, deleted_uris}}` or `{:remote_diagnostics_snapshot, ref, {epoch, rev, entries}}` on resync.
  """
  @spec subscribe_diagnostics(pid(), keyword()) ::
          {:ok, DiagnosticsSubscriber.subscription(), DiagnosticsSubscriber.snapshot() | nil}
          | {:error, term()}
  def subscribe_diagnostics(subscriber_pid, opts \\ [])
      when is_pid(subscriber_pid) and is_list(opts) do
    DiagnosticsSubscriber.start(subscriber_pid, opts)
  end

  @doc "Acknowledges delivery of `{epoch, rev}` on a diagnostics subscription, releasing credit for the next coalesced delta or resync snapshot."
  @spec ack_diagnostics(
          DiagnosticsSubscriber.subscription() | pid(),
          pos_integer(),
          non_neg_integer()
        ) :: :ok | {:error, :not_found | :invalid_subscription | :invalid_ack}
  def ack_diagnostics(subscription, epoch, rev) do
    StoreSubscriber.ack(subscription, epoch, rev)
  end

  @doc "Requests an immediate full snapshot resync on an existing diagnostics subscription and resets any stalled in-flight wait."
  @spec resync_diagnostics(DiagnosticsSubscriber.subscription() | pid()) ::
          {:ok, DiagnosticsSubscriber.snapshot() | nil}
          | {:error, :not_found | :invalid_subscription}
  def resync_diagnostics(subscription) do
    StoreSubscriber.resync(subscription)
  end

  @doc "Cancels a diagnostics subscription created by `subscribe_diagnostics/2`."
  @spec unsubscribe_diagnostics(DiagnosticsSubscriber.subscription() | pid()) :: :ok
  def unsubscribe_diagnostics(subscription), do: StoreSubscriber.stop(subscription)

  @doc """
  Subscribes `subscriber_pid` to credit-gated `Minga.Git.Tracker` updates on this node.

  Returns `{:ok, subscription, snapshot}` where `snapshot` is `{epoch, rev, entries}` with `entries` as sorted `{buffer_pid, git_pid}` pairs (or `nil` when the tracker table is unavailable). Subsequent updates arrive as `{:remote_git_tracker_delta, ref, {epoch, rev, upserts, deleted_pids}}` or `{:remote_git_tracker_snapshot, ref, {epoch, rev, entries}}` on resync.
  """
  @spec subscribe_git_tracker(pid(), keyword()) ::
          {:ok, GitTrackerSubscriber.subscription(), GitTrackerSubscriber.snapshot() | nil}
          | {:error, term()}
  def subscribe_git_tracker(subscriber_pid, opts \\ [])
      when is_pid(subscriber_pid) and is_list(opts) do
    GitTrackerSubscriber.start(subscriber_pid, opts)
  end

  @doc "Acknowledges delivery of `{epoch, rev}` on a git-tracker subscription, releasing credit for the next coalesced delta or resync snapshot."
  @spec ack_git_tracker(
          GitTrackerSubscriber.subscription() | pid(),
          pos_integer(),
          non_neg_integer()
        ) :: :ok | {:error, :not_found | :invalid_subscription | :invalid_ack}
  def ack_git_tracker(subscription, epoch, rev) do
    StoreSubscriber.ack(subscription, epoch, rev)
  end

  @doc "Requests an immediate full snapshot resync on an existing git-tracker subscription and resets any stalled in-flight wait."
  @spec resync_git_tracker(GitTrackerSubscriber.subscription() | pid()) ::
          {:ok, GitTrackerSubscriber.snapshot() | nil}
          | {:error, :not_found | :invalid_subscription}
  def resync_git_tracker(subscription) do
    StoreSubscriber.resync(subscription)
  end

  @doc "Cancels a git-tracker subscription created by `subscribe_git_tracker/2`."
  @spec unsubscribe_git_tracker(GitTrackerSubscriber.subscription() | pid()) :: :ok
  def unsubscribe_git_tracker(subscription), do: StoreSubscriber.stop(subscription)

  @doc """
  Subscribes `subscriber_pid` to credit-gated `Minga.Tool.Manager` updates on this node.

  Returns `{:ok, subscription, snapshot}` where `snapshot` is `{epoch, rev, entries}` with `entries` as sorted `Minga.Tool.Manager.tool_entry()` maps (or `nil` when the manager table is unavailable). Subsequent updates arrive as `{:remote_tool_manager_delta, ref, {epoch, rev, upserts, deleted_names}}` or `{:remote_tool_manager_snapshot, ref, {epoch, rev, entries}}` on resync.
  """
  @spec subscribe_tool_manager(pid(), keyword()) ::
          {:ok, ToolManagerSubscriber.subscription(), ToolManagerSubscriber.snapshot() | nil}
          | {:error, term()}
  def subscribe_tool_manager(subscriber_pid, opts \\ [])
      when is_pid(subscriber_pid) and is_list(opts) do
    ToolManagerSubscriber.start(subscriber_pid, opts)
  end

  @doc "Acknowledges delivery of `{epoch, rev}` on a tool-manager subscription, releasing credit for the next coalesced delta or resync snapshot."
  @spec ack_tool_manager(
          ToolManagerSubscriber.subscription() | pid(),
          pos_integer(),
          non_neg_integer()
        ) :: :ok | {:error, :not_found | :invalid_subscription | :invalid_ack}
  def ack_tool_manager(subscription, epoch, rev) do
    StoreSubscriber.ack(subscription, epoch, rev)
  end

  @doc "Requests an immediate full snapshot resync on an existing tool-manager subscription and resets any stalled in-flight wait."
  @spec resync_tool_manager(ToolManagerSubscriber.subscription() | pid()) ::
          {:ok, ToolManagerSubscriber.snapshot() | nil}
          | {:error, :not_found | :invalid_subscription}
  def resync_tool_manager(subscription) do
    StoreSubscriber.resync(subscription)
  end

  @doc "Cancels a tool-manager subscription created by `subscribe_tool_manager/2`."
  @spec unsubscribe_tool_manager(ToolManagerSubscriber.subscription() | pid()) :: :ok
  def unsubscribe_tool_manager(subscription), do: StoreSubscriber.stop(subscription)

  @doc "Starts a new session through the broker."
  @spec start_session(keyword()) :: {:ok, session_info()} | {:error, term()}
  def start_session(opts \\ []) do
    with {:ok, session_id, pid} <- SessionManager.start_session(worker_session_opts(opts)),
         {:ok, token} <- SessionManager.session_token(session_id) do
      {:ok, session_info(session_id, pid, token)}
    end
  end

  @doc "Starts an isolated remote subagent session, optionally inside a fresh Git worktree."
  @spec start_remote_subagent(keyword()) :: {:ok, remote_subagent_info()} | {:error, term()}
  def start_remote_subagent(opts) when is_list(opts) do
    manager = Keyword.get(opts, :session_manager, SessionManager)

    with :ok <- check_not_draining(opts),
         {:ok, worktree_info} <- prepare_remote_worktree(opts) do
      case build_remote_subagent_session_opts(opts, worktree_info.workdir) do
        {:ok, session_opts} ->
          start_remote_subagent_session(manager, opts, worktree_info, session_opts)

        {:error, _reason} = error ->
          cleanup_failed_worktree(worktree_info, opts)
          error
      end
    end
  end

  @doc "Starts or returns the stable session for a server-side working directory."
  @spec start_or_get_for_workdir(String.t(), keyword()) ::
          {:ok, session_info()} | {:error, term()}
  def start_or_get_for_workdir(workdir, opts \\ []) when is_binary(workdir) do
    normalized_workdir = normalize_workdir(workdir)
    session_id = SessionManager.stable_session_id_for_workdir(normalized_workdir)

    opts =
      opts
      |> Keyword.put(:session_id, session_id)
      |> Keyword.put(:workdir, normalized_workdir)
      |> worker_session_opts()

    with {:ok, ^session_id, pid} <- SessionManager.start_or_get_session(session_id, opts),
         {:ok, token} <- SessionManager.session_token(session_id) do
      {:ok, session_info(session_id, pid, token)}
    end
  end

  @doc "Lists live registrations with session metadata or a safe unavailable reason."
  @spec list_sessions() :: [session_info()]
  def list_sessions do
    SessionManager.list_sessions()
    |> Enum.flat_map(&session_info_if_live/1)
  end

  @doc "Prepares a monitored editor endpoint without attaching it or granting driver authority."
  @spec prepare_editor_attachment(exact_session(), String.t(), pid()) ::
          {:ok, reference()} | {:error, term()}
  def prepare_editor_attachment({id, session}, token, endpoint)
      when is_binary(id) and is_pid(session) and is_binary(token) and is_pid(endpoint) do
    with :ok <- authorize(id, token),
         {:ok, ^session} <- exact_session(id, session) do
      Session.broker_reserve_editor(session, endpoint)
    end
  end

  @doc """
  Attaches a client. Catch-up includes only the newest complete checklist snapshot instead of every superseded snapshot. A capable driver receives its private question receipt directly on the subscriber PID.
  """
  @spec attach(String.t(), String.t(), pid(), keyword()) ::
          {:ok, attach_result()} | {:error, term()}
  def attach(session_id, token, subscriber_pid, opts \\ [])
      when is_binary(session_id) and is_binary(token) and is_pid(subscriber_pid) do
    role = Keyword.get(opts, :role, :viewer)
    last_seen_event_id = Keyword.get(opts, :last_seen_event_id, 0)
    questions? = Keyword.get(opts, :questions?, false) == true

    with :ok <- validate_attach_role(role),
         :ok <- authorize(session_id, token),
         {:ok, pid} <- SessionManager.get_session(session_id),
         {:ok, attachment} <-
           subscribe(
             pid,
             subscriber_pid,
             role,
             questions?,
             Keyword.get(opts, :editor_reservation)
           ) do
      attach_after_subscribe(
        pid,
        session_id,
        token,
        subscriber_pid,
        last_seen_event_id,
        attachment
      )
    end
  end

  @spec validate_attach_role(term()) :: :ok | {:error, :invalid_role}
  defp validate_attach_role(role) when role in [:driver, :viewer], do: :ok
  defp validate_attach_role(_role), do: {:error, :invalid_role}

  @spec subscribe(pid(), pid(), role(), boolean(), {pid(), reference()} | nil) ::
          {:ok, Session.broker_attachment()} | {:error, term()}
  defp subscribe(pid, endpoint, role, questions?, nil),
    do: Session.broker_attach(pid, endpoint, role, questions?)

  defp subscribe(pid, endpoint, :driver, true, {pid, reservation}) when is_reference(reservation),
    do: Session.broker_commit_editor(pid, endpoint, reservation)

  defp subscribe(_pid, _endpoint, _role, _questions?, _reservation),
    do: {:error, :stale_attachment}

  @doc "Detaches a client. A protected driver must provide its current private receipt."
  @spec detach(String.t() | exact_session(), String.t(), detach_authority()) ::
          :ok | {:error, term()}
  def detach(session_id, token, authority)
      when is_binary(session_id) and is_binary(token) do
    with :ok <- authorize(session_id, token),
         {:ok, pid} <- SessionManager.get_session(session_id) do
      Session.broker_detach(pid, authority)
    end
  end

  def detach({id, session}, token, {:editor_reservation, endpoint, reservation})
      when is_binary(id) and is_pid(session) and is_binary(token) and is_pid(endpoint) and
             is_reference(reservation) do
    with :ok <- authorize(id, token),
         {:ok, ^session} <- exact_session(id, session) do
      Session.broker_retire_editor(session, endpoint, reservation)
    end
  end

  @spec exact_session(String.t(), pid()) :: {:ok, pid()} | {:error, term()}
  defp exact_session(id, expected) do
    case SessionManager.get_session(id) do
      {:ok, ^expected} = current -> current
      {:ok, _replaced} -> {:error, :stale_attachment}
      {:error, _reason} = error -> error
    end
  end

  @doc "Reads a bounded retained transcript page for a token-authorized session."
  @spec transcript_history_before(
          ConnectionTarget.t(),
          String.t(),
          ConnectionTarget.t() | Transcript.Cursor.t(),
          pos_integer() | :tail,
          1..64
        ) :: Transcript.history_result() | {:error, term()}
  def transcript_history_before(
        %ConnectionTarget{session_id: id, session: pid},
        token,
        source,
        anchor,
        limit
      ) do
    with :ok <- authorize(id, token),
         {:ok, ^pid} <- SessionManager.get_session(id) do
      Session.transcript_history_before(pid, source, anchor, limit)
    else
      {:ok, _other_pid} -> {:error, :stale_target}
      {:error, _reason} = error -> error
    end
  end

  @doc "Begins a server-side manual or browser-assisted OAuth flow through the broker."
  @spec begin_oauth(String.t(), String.t(), pid()) ::
          {:ok, String.t(), String.t()} | {:error, term()}
  @spec begin_oauth(String.t(), String.t(), pid(), keyword()) ::
          {:ok, String.t(), String.t()} | {:error, term()}
  def begin_oauth(session_id, token, client_pid, opts \\ [])
      when is_binary(session_id) and is_binary(token) and is_pid(client_pid) and is_list(opts) do
    with :ok <- authorize_driver(session_id, token, client_pid),
         {:ok, port} <- validate_oauth_port(opts) do
      OAuthFlow.begin_manual(session_id: session_id, client_pid: client_pid, port: port)
    end
  end

  @doc "Completes a server-side manual or browser-assisted OAuth flow through the broker."
  @spec complete_oauth(String.t(), String.t(), pid(), String.t(), String.t()) ::
          {:ok, :openai} | {:error, term()}
  def complete_oauth(session_id, token, client_pid, ref, pasted)
      when is_binary(session_id) and is_binary(token) and is_pid(client_pid) and is_binary(ref) and
             is_binary(pasted) do
    with :ok <- authorize_driver(session_id, token, client_pid) do
      complete_authorized_oauth(session_id, client_pid, ref, pasted)
    end
  end

  @doc "Begins a host-level OpenAI OAuth flow bound to `client_pid`, keeping the PKCE verifier on this daemon."
  @spec begin_host_oauth(pid()) ::
          {:ok, String.t(), String.t()}
          | {:error, :invalid_oauth_port | OAuthFlow.host_begin_error()}
  @spec begin_host_oauth(pid(), keyword()) ::
          {:ok, String.t(), String.t()}
          | {:error, :invalid_oauth_port | OAuthFlow.host_begin_error()}
  def begin_host_oauth(client_pid, opts \\ [])
      when is_pid(client_pid) and is_list(opts) do
    with {:ok, port} <- validate_oauth_port(opts) do
      OAuthFlow.begin_host_manual(client_pid, port)
    end
  end

  @doc "Completes a host-level OpenAI OAuth flow bound to `client_pid` and refreshes live sessions, returning typed atom errors without leaking raw provider responses."
  @spec complete_host_oauth(pid(), String.t(), String.t()) ::
          {:ok, :openai} | {:error, OAuthFlow.host_complete_error()}
  def complete_host_oauth(client_pid, ref, pasted)
      when is_pid(client_pid) and is_binary(ref) and is_binary(pasted) do
    case OAuthFlow.complete_host_manual(client_pid, ref, pasted) do
      {:ok, :openai} ->
        refresh_all_session_credentials()
        {:ok, :openai}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Returns secret-free credential readiness for one provider on this daemon."
  @spec credential_status(String.t(), keyword()) :: Credentials.single_provider_status()
  def credential_status(provider, opts \\ []) when is_binary(provider) and is_list(opts) do
    Credentials.provider_status(provider, opts)
  end

  @doc """
  Reloads credentials on this daemon after a verified out-of-band update to `credentials.json`, invalidating discovery cache and refreshing every live session.

  Returns secret-free readiness for `provider`. Never reads or returns secret material.
  """
  @spec reload_credentials(String.t(), keyword()) ::
          {:ok, Credentials.single_provider_status()}
  def reload_credentials(provider, opts \\ []) when is_binary(provider) and is_list(opts) do
    path = Credentials.credentials_path(opts)

    if Process.whereis(ModelDiscovery) do
      ModelDiscovery.credential_file_changed(path, :api_key)
    end

    refresh_all_session_credentials()
    {:ok, Credentials.provider_status(provider, opts)}
  end

  @doc "Adds a system message to a session through the broker."
  @spec add_system_message(String.t(), String.t(), pid(), String.t(), :info | :error) ::
          :ok | {:error, term()}
  def add_system_message(session_id, token, client_pid, message, level \\ :info)
      when is_binary(session_id) and is_binary(token) and is_pid(client_pid) and
             is_binary(message) and
             level in [:info, :error] do
    with :ok <- authorize_driver(session_id, token, client_pid),
         {:ok, pid} <- SessionManager.get_session(session_id) do
      Session.add_system_message(pid, message, level)
    end
  end

  @doc "Sends a prompt as an attached driver."
  @spec send_prompt(String.t(), String.t(), pid(), String.t() | [ReqLLM.Message.ContentPart.t()]) ::
          :ok | {:queued, :steering} | {:error, term()}
  def send_prompt(session_id, token, client_pid, prompt)
      when is_binary(session_id) and is_binary(token) and is_pid(client_pid) and
             (is_binary(prompt) or is_list(prompt)) do
    with :ok <- authorize(session_id, token),
         {:ok, pid} <- SessionManager.get_session(session_id) do
      Session.send_prompt_as(pid, client_pid, prompt)
    end
  end

  @doc "Continues an exact interrupted request only as the driver attached to the original Session."
  @spec continue_stopped(pid(), String.t(), {pid(), binary()}, {String.t(), String.t()}) ::
          :ok | {:error, term()}
  def continue_stopped(session, token, {driver, receipt} = authority, {id, request} = target)
      when is_pid(session) and is_binary(token) and is_pid(driver) and is_binary(receipt) and
             is_binary(id) and is_binary(request) do
    with :ok <- authorize(id, token),
         {:ok, ^session} <- SessionManager.get_session(id) do
      Session.continue_stopped_as(session, authority, target)
    else
      {:ok, _replacement} -> {:error, :stale_turn}
      {:error, _reason} = error -> error
    end
  end

  @doc "Recalls volatile queued input idempotently only as the driver attached to the original Session."
  @spec recall_volatile(
          pid(),
          String.t(),
          {pid(), binary()},
          String.t(),
          reference(),
          reference()
        ) ::
          {:ok, reference(), [String.t() | [ReqLLM.Message.ContentPart.t()]]}
          | {:error, term()}
  def recall_volatile(
        session,
        token,
        {driver, receipt} = authority,
        id,
        conversation,
        recall_ref
      )
      when is_pid(session) and is_binary(token) and is_pid(driver) and is_binary(receipt) and
             is_binary(id) and is_reference(conversation) and is_reference(recall_ref) do
    with :ok <- authorize(id, token),
         {:ok, ^session} <- SessionManager.get_session(id) do
      Session.recall_volatile_as(session, authority, conversation, recall_ref)
    else
      {:ok, _replacement} -> {:error, :stale_target}
      {:error, _reason} = error -> error
    end
  end

  @doc "Acknowledges a volatile recall receipt after the attached editor installs the prompts."
  @spec ack_volatile_recall(
          pid(),
          String.t(),
          {pid(), binary()},
          String.t(),
          reference(),
          reference()
        ) :: :ok | {:error, term()}
  def ack_volatile_recall(
        session,
        token,
        {driver, receipt} = authority,
        id,
        conversation,
        recall_ref
      )
      when is_pid(session) and is_binary(token) and is_pid(driver) and is_binary(receipt) and
             is_binary(id) and is_reference(conversation) and is_reference(recall_ref) do
    with :ok <- authorize(id, token),
         {:ok, ^session} <- SessionManager.get_session(id) do
      Session.ack_volatile_recall_as(session, authority, conversation, recall_ref)
    else
      {:ok, _replacement} -> {:error, :stale_target}
      {:error, _reason} = error -> error
    end
  end

  @doc "Resolves the exact displayed approval as an authorized attached driver."
  @spec approve(
          String.t(),
          String.t(),
          pid(),
          Session.approval_target(),
          Session.approval_decision()
        ) ::
          :ok | {:error, term()}
  def approve(session_id, token, client_pid, %MingaAgent.ToolApproval.Target{} = target, decision)
      when is_binary(session_id) and is_binary(token) and is_pid(client_pid) and
             decision in [
               :approve,
               :approve_session,
               :approve_turn,
               :approve_rule_session,
               :approve_rule_project,
               :reject
             ] do
    with :ok <- authorize(session_id, token),
         {:ok, pid} <- SessionManager.get_session(session_id) do
      Session.respond_to_approval_as(pid, client_pid, target, decision)
    end
  end

  @doc "Reads a clarification after authorizing access to the remote session."
  @spec pending_question(String.t(), String.t()) ::
          {:ok, {MingaAgent.Question.Target.t(), MingaAgent.Question.t()} | nil}
          | {:error, term()}
  def pending_question(session_id, token) when is_binary(session_id) and is_binary(token) do
    with :ok <- authorize(session_id, token),
         {:ok, pid} <- SessionManager.get_session(session_id) do
      {:ok, Session.pending_question(pid)}
    end
  end

  @doc "Answers or cancels the displayed clarification using the private current attachment receipt."
  @spec respond_to_question(
          String.t(),
          String.t(),
          {pid(), binary()} | pid(),
          MingaAgent.Question.Target.t(),
          MingaAgent.Question.response()
        ) :: :ok | {:error, term()}
  def respond_to_question(
        session_id,
        token,
        {client, receipt} = authority,
        %MingaAgent.Question.Target{} = target,
        response
      )
      when is_binary(session_id) and is_binary(token) and is_pid(client) and is_binary(receipt) do
    with :ok <- authorize(session_id, token),
         {:ok, pid} <- SessionManager.get_session(session_id) do
      Session.respond_to_question_as(pid, authority, target, response)
    end
  end

  def respond_to_question(_session_id, _token, _without_receipt, _target, _response),
    do: {:error, :not_driver}

  @doc "Executes a saved-composer operation only for the authenticated original Session."
  @spec composer(
          String.t(),
          String.t(),
          pid(),
          {pid(), binary()},
          Session.remote_composer_operation()
        ) :: Session.composer_result()
  def composer(session_id, token, session, {driver, receipt} = authority, operation)
      when is_binary(session_id) and is_binary(token) and is_pid(session) and
             is_pid(driver) and is_binary(receipt) do
    with :ok <- authorize(session_id, token),
         {:ok, ^session} <- SessionManager.get_session(session_id) do
      Session.remote_composer(session, session_id, authority, operation)
    else
      {:ok, _replacement} -> {:error, :stale_target}
      {:error, _reason} = error -> error
    end
  end

  @doc "Stops a session through the broker."
  @spec stop_session(String.t(), String.t()) :: :ok | {:error, term()}
  def stop_session(session_id, token) when is_binary(session_id) and is_binary(token) do
    with :ok <- authorize(session_id, token) do
      SessionManager.stop_session(session_id)
    end
  end

  @doc "Stops the existing stable session for a workdir through the broker."
  @spec stop_workdir_session(String.t()) :: :ok | {:error, term()}
  def stop_workdir_session(workdir) when is_binary(workdir) do
    session_id = workdir |> normalize_workdir() |> SessionManager.stable_session_id_for_workdir()

    case SessionManager.session_token(session_id) do
      {:ok, token} -> stop_session(session_id, token)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Loads persisted session data through the broker for an ended session."
  @spec session_data(String.t()) :: {:ok, SessionStore.session_data()} | {:error, term()}
  def session_data(session_id) when is_binary(session_id) do
    SessionStore.load(session_id)
  end

  @doc "Loads persisted session data through the broker for a live token-authorized session."
  @spec session_data(String.t(), String.t()) ::
          {:ok, SessionStore.session_data()} | {:error, term()}
  def session_data(session_id, token) when is_binary(session_id) and is_binary(token) do
    with :ok <- authorize(session_id, token) do
      SessionStore.load(session_id)
    end
  end

  @doc "Reads incremental editor transcript changes since `cursor` for an authorized exact session."
  @spec editor_transcript(String.t(), String.t(), pid(), :snapshot | Transcript.Cursor.t()) ::
          {:ok, Session.editor_arrival_transcript()} | {:error, term()}
  def editor_transcript(session_id, token, expected_pid, cursor)
      when is_binary(session_id) and is_binary(token) and is_pid(expected_pid) do
    with_authorized_exact_session(session_id, token, expected_pid, fn pid ->
      {:ok, Session.editor_transcript(pid, cursor)}
    end)
  end

  @doc "Reads the full message list for an authorized exact session."
  @spec session_messages(String.t(), String.t(), pid()) :: {:ok, [term()]} | {:error, term()}
  def session_messages(session_id, token, expected_pid)
      when is_binary(session_id) and is_binary(token) and is_pid(expected_pid) do
    with_authorized_exact_session(session_id, token, expected_pid, fn pid ->
      {:ok, Session.messages(pid)}
    end)
  end

  @doc "Stops a specific turn target on an authorized exact session."
  @spec stop_turn(String.t(), String.t(), pid(), {String.t(), String.t()}) ::
          :ok | {:error, term()}
  def stop_turn(session_id, token, expected_pid, {id, request} = target)
      when is_binary(session_id) and is_binary(token) and is_pid(expected_pid) and
             is_binary(id) and is_binary(request) do
    with_authorized_exact_session(session_id, token, expected_pid, fn pid ->
      Session.stop_turn(pid, target)
    end)
  end

  @doc "Aborts the current turn on an authorized live session."
  @spec abort_session(String.t(), String.t()) :: :ok | {:error, term()}
  def abort_session(session_id, token) when is_binary(session_id) and is_binary(token) do
    with :ok <- authorize(session_id, token),
         {:ok, pid} <- SessionManager.get_session(session_id) do
      Session.abort(pid)
    end
  end

  @doc "Removes a remote subagent worktree when the caller explicitly cleans it up."
  @spec remove_remote_worktree(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def remove_remote_worktree(repo_root, worktree_path, opts \\ [])
      when is_binary(repo_root) and is_binary(worktree_path) and is_list(opts) do
    Git.remove_worktree(repo_root, worktree_path, Keyword.merge([force: true], opts))
  end

  @doc "Reads original retained tool output for the exact token-authorized live session."
  @spec read_retained_output(
          ConnectionTarget.t(),
          String.t(),
          pos_integer(),
          Reference.t(),
          Range.t()
        ) ::
          {:ok, Fetched.t()} | {:error, term()}
  def read_retained_output(
        %ConnectionTarget{session_id: session_id, session: expected_pid} = target,
        token,
        id,
        reference,
        range
      ) do
    with :ok <- authorize(session_id, token),
         {:ok, ^expected_pid} <- SessionManager.get_session(session_id) do
      Session.read_retained_output(target, id, reference, range)
    else
      {:ok, _replacement_pid} -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc "Reads stored image bytes for an authorized exact session outside its GenServer mailbox."
  @spec read_image_bytes(String.t(), String.t(), pid(), Reference.t()) ::
          {:ok, binary()} | {:error, term()}
  def read_image_bytes(session_id, token, expected_pid, reference)
      when is_binary(session_id) and is_binary(token) and is_pid(expected_pid) do
    with_authorized_exact_session(session_id, token, expected_pid, fn pid ->
      with :ok <- validate_image_reference(reference) do
        Session.read_image_bytes(pid, reference)
      end
    end)
  end

  @spec validate_image_reference(term()) ::
          :ok | {:error, :invalid_image_reference | :image_too_large}
  defp validate_image_reference(%Reference{media_type: "image/" <> _, bytes: bytes})
       when is_integer(bytes) and bytes > 0 do
    if bytes <= ImageInput.max_stored_bytes(),
      do: :ok,
      else: {:error, :image_too_large}
  end

  defp validate_image_reference(_other), do: {:error, :invalid_image_reference}

  @doc "Authorizes a broker call with the per-session token."
  @spec authorize(String.t(), String.t()) :: :ok | {:error, :unauthorized | :not_found}
  def authorize(session_id, token) when is_binary(session_id) and is_binary(token) do
    case SessionManager.session_token(session_id) do
      {:ok, ^token} -> :ok
      {:ok, _other} -> {:error, :unauthorized}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  @spec attach_after_subscribe(
          pid(),
          String.t(),
          String.t(),
          pid(),
          non_neg_integer(),
          Session.broker_attachment()
        ) :: {:ok, attach_result()} | {:error, term()}
  defp attach_after_subscribe(
         pid,
         session_id,
         token,
         subscriber_pid,
         last_seen_event_id,
         attachment
       ) do
    case event_catchup(session_id, last_seen_event_id) do
      {:ok, events, latest_event_id} ->
        info = session_info(session_id, pid, token)
        role = Session.subscriber_role(pid, subscriber_pid) || :viewer

        transcript = Session.editor_transcript(pid, :snapshot)

        {:ok,
         AttachResult.new(info, role, transcript, Session.editor_snapshot(pid),
           events: events,
           latest_event_id: latest_event_id
         )}

      {:error, _reason} = error ->
        Session.rollback_broker_attach(pid, attachment)
        error
    end
  end

  @spec authorize_driver(String.t(), String.t(), pid()) ::
          :ok | {:error, :unauthorized | :not_found | :not_driver}
  defp authorize_driver(session_id, token, client_pid) do
    with :ok <- authorize(session_id, token),
         {:ok, pid} <- SessionManager.get_session(session_id),
         :driver <- Session.subscriber_role(pid, client_pid) do
      :ok
    else
      nil -> {:error, :not_driver}
      :viewer -> {:error, :not_driver}
      {:error, _reason} = error -> error
    end
  end

  @spec complete_authorized_oauth(String.t(), pid(), String.t(), String.t()) ::
          {:ok, :openai} | {:error, String.t()}
  defp complete_authorized_oauth(session_id, client_pid, ref, pasted) do
    case OAuthFlow.complete_manual(ref, pasted, session_id: session_id, client_pid: client_pid) do
      {:ok, :openai} ->
        refresh_all_session_credentials()
        {:ok, :openai}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec validate_oauth_port(keyword()) :: {:ok, pos_integer()} | {:error, :invalid_oauth_port}
  defp validate_oauth_port(opts) do
    %{port: default_port, fallback_port: fallback_port} = OAuth.openai_config()

    case Keyword.get(opts, :port) do
      nil -> {:ok, default_port}
      port when port in [default_port, fallback_port] -> {:ok, port}
      _other -> {:error, :invalid_oauth_port}
    end
  end

  @spec event_catchup(String.t(), non_neg_integer()) ::
          {:ok, [EventLog.EventRecord.t()], non_neg_integer()} | {:error, term()}
  defp event_catchup(session_id, last_seen_event_id)
       when is_integer(last_seen_event_id) and last_seen_event_id >= 0 do
    case EventLog.open_read_connection() do
      {:ok, db} ->
        result =
          with {:ok, events} <-
                 EventLog.Store.catchup_events_after(db, session_id, last_seen_event_id, 10_000),
               {:ok, latest_event_id} <- EventLog.latest_id(db, session_id) do
            {:ok, events, safe_latest_event_id(events, latest_event_id)}
          end

        MingaAgent.EventLog.Store.close(db)
        result

      {:error, :database_not_found} ->
        {:ok, [], 0}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp event_catchup(_session_id, _last_seen_event_id), do: {:error, :invalid_event_cursor}

  @spec safe_latest_event_id([EventLog.EventRecord.t()], non_neg_integer()) :: non_neg_integer()
  defp safe_latest_event_id([], latest_event_id), do: latest_event_id

  defp safe_latest_event_id(events, latest_event_id) do
    delivered_latest_id = events |> Enum.at(-1) |> Map.fetch!(:id)
    min(delivered_latest_id, latest_event_id)
  end

  @spec normalize_workdir(String.t()) :: String.t()
  defp normalize_workdir(workdir) when is_binary(workdir), do: Path.expand(workdir)

  @spec session_info_if_live(SessionListing.t()) :: [session_info()]
  defp session_info_if_live(%SessionListing{id: session_id} = listing) do
    case SessionManager.session_token(session_id) do
      {:ok, token} -> [SessionInfo.from_listing(listing, token)]
      {:error, _reason} -> []
    end
  catch
    :exit, _reason -> []
  end

  @spec refresh_all_session_credentials() :: :ok
  defp refresh_all_session_credentials do
    if Process.whereis(SessionManager) do
      SessionManager.list_sessions()
      |> Enum.each(fn %SessionListing{pid: pid} -> Session.refresh_credentials(pid) end)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  @spec session_info(String.t(), pid(), String.t()) :: session_info()
  defp session_info(session_id, pid, token) do
    SessionInfo.new(session_id, pid, token, Session.metadata(pid))
  end

  @spec with_authorized_exact_session(String.t(), String.t(), pid(), (pid() -> term())) ::
          term()
  defp with_authorized_exact_session(session_id, token, expected_pid, fun) do
    with :ok <- authorize(session_id, token),
         {:ok, ^expected_pid} <- SessionManager.get_session(session_id) do
      fun.(expected_pid)
    else
      {:ok, _replacement_pid} -> {:error, :stale_target}
      {:error, _reason} = error -> error
    end
  end

  @spec check_not_draining(keyword()) :: :ok | {:error, :draining}
  defp check_not_draining(opts) do
    if Keyword.has_key?(opts, :session_manager) do
      :ok
    else
      if safe_manager_status().draining?, do: {:error, :draining}, else: :ok
    end
  end

  @spec prepare_remote_worktree(keyword()) ::
          {:ok,
           %{
             workdir: String.t() | nil,
             worktree_path: String.t() | nil,
             branch: String.t() | nil,
             repo_root: String.t() | nil,
             created?: boolean()
           }}
          | {:error, term()}
  defp prepare_remote_worktree(opts) do
    repo_root = Keyword.get(opts, :repo_root)
    worktree? = Keyword.get(opts, :worktree?, true)

    cond do
      not worktree? ->
        {:ok,
         %{
           workdir: repo_root || Keyword.get(opts, :workdir),
           worktree_path: nil,
           branch: nil,
           repo_root: repo_root,
           created?: false
         }}

      is_binary(repo_root) ->
        create_isolated_worktree(repo_root, opts)

      true ->
        {:error, :missing_repo_root}
    end
  end

  @spec create_isolated_worktree(String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  defp create_isolated_worktree(repo_root, opts) do
    child_id = Keyword.get(opts, :child_id) || "subagent"
    suffix = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    safe_id = sanitize_branch_segment(child_id)
    branch = Keyword.get(opts, :branch) || "minga/subagent/#{safe_id}-#{suffix}"
    base_dir = Keyword.get(opts, :worktree_base_dir, default_worktree_base_dir())
    worktree_path = Path.join(base_dir, "#{safe_id}-#{suffix}")
    worktree_fun = Keyword.get(opts, :worktree_fun, &Git.add_worktree/3)

    case worktree_fun.(repo_root, worktree_path, branch: branch) do
      {:ok, created_path} ->
        {:ok,
         %{
           workdir: created_path,
           worktree_path: created_path,
           branch: branch,
           repo_root: repo_root,
           created?: true
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec build_remote_subagent_session_opts(keyword(), String.t() | nil) ::
          {:ok, keyword()} | {:error, term()}
  defp build_remote_subagent_session_opts(opts, workdir) do
    case Keyword.fetch(opts, :session_opts) do
      {:ok, session_opts} ->
        {:ok, session_opts}

      :error ->
        task = Keyword.fetch!(opts, :task)
        tool_allowlist = Keyword.get(opts, :tool_allowlist)

        provider_opts =
          Keyword.get(opts, :provider_opts, [])
          |> maybe_put_kw(:tool_allowlist, tool_allowlist)

        working_folder =
          Keyword.get(opts, :working_folder) || Keyword.get(provider_opts, :working_folder)

        case SessionOptions.build(
               parent_context: Keyword.get(opts, :parent_context),
               project_root: workdir,
               working_folder: working_folder,
               provider_opts: provider_opts
             ) do
          {:ok, built} ->
            {:ok, Keyword.put(built, :conversation_title, task)}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @spec worker_session_opts(keyword()) :: keyword()
  defp worker_session_opts(opts) do
    provider_opts = Keyword.put(Keyword.get(opts, :provider_opts, []), :help_host_role, :worker)
    Keyword.put(opts, :provider_opts, provider_opts)
  end

  @spec start_remote_subagent_session(GenServer.server(), keyword(), map(), keyword()) ::
          {:ok, remote_subagent_info()} | {:error, term()}
  defp start_remote_subagent_session(manager, opts, worktree_info, session_opts) do
    task = Keyword.fetch!(opts, :task)

    start_opts = [
      session_opts: worker_session_opts(session_opts),
      model: Keyword.get(session_opts, :model_name),
      deliver_prompt: Keyword.get(opts, :deliver_prompt, false),
      call: Keyword.get(opts, :call),
      child_id: Keyword.get(opts, :child_id)
    ]

    case SessionManager.start_background_subagent(manager, nil, task, start_opts) do
      {:ok, %Handle{session_id: session_id, pid: pid, model: model}} ->
        token = fetch_session_token(manager, session_id)
        apply_trusted_tools(pid, Keyword.get(opts, :trusted_tools, []))

        {:ok,
         %{
           session_id: session_id,
           pid: pid,
           token: token,
           model: model,
           worktree_path: worktree_info.worktree_path,
           branch: worktree_info.branch,
           repo_root: worktree_info.repo_root
         }}

      {:error, _reason} = error ->
        cleanup_failed_worktree(worktree_info, opts)
        error
    end
  end

  @spec cleanup_failed_worktree(map(), keyword()) :: :ok
  defp cleanup_failed_worktree(
         %{created?: true, repo_root: repo_root, worktree_path: wt} = info,
         opts
       )
       when is_binary(repo_root) and is_binary(wt) do
    branch = Map.get(info, :branch)

    case Keyword.get(opts, :remove_worktree_fun) do
      nil ->
        _ = Git.remove_worktree(repo_root, wt, force: true, branch: branch)
        :ok

      remove_fun when is_function(remove_fun, 3) ->
        _ = remove_fun.(repo_root, wt, branch: branch)
        :ok

      remove_fun when is_function(remove_fun, 2) ->
        _ = remove_fun.(repo_root, wt)
        :ok
    end
  end

  defp cleanup_failed_worktree(_worktree_info, _opts), do: :ok

  @spec fetch_session_token(GenServer.server(), String.t()) :: String.t()
  defp fetch_session_token(SessionManager, session_id) do
    case SessionManager.session_token(session_id) do
      {:ok, token} -> token
      _ -> ""
    end
  end

  defp fetch_session_token(manager, session_id) do
    case SessionManager.session_token(manager, session_id) do
      {:ok, token} -> token
      _ -> ""
    end
  end

  @spec apply_trusted_tools(pid(), [String.t()]) :: :ok
  defp apply_trusted_tools(_pid, []), do: :ok

  defp apply_trusted_tools(pid, tool_names) when is_list(tool_names) do
    Enum.each(tool_names, fn name ->
      if is_binary(name), do: Session.set_tool_trust(pid, name, :session)
    end)
  catch
    :exit, _reason -> :ok
  end

  @spec collect_worker_repo_roots() :: [String.t()]
  defp collect_worker_repo_roots do
    configured = safe_option_remote_repo_roots()
    app_env = Application.get_env(:minga, :remote_repo_roots, [])
    known = safe_known_projects()
    live = safe_live_session_workdirs()

    (configured ++ app_env ++ known ++ live)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  @spec safe_option_remote_repo_roots() :: [String.t()]
  defp safe_option_remote_repo_roots do
    case Process.whereis(Options) do
      nil ->
        []

      _pid ->
        case Options.get(:remote_repo_roots) do
          roots when is_list(roots) -> roots
          _ -> []
        end
    end
  catch
    :exit, _reason -> []
  end

  @spec safe_known_projects() :: [String.t()]
  defp safe_known_projects do
    case Process.whereis(Project) do
      nil ->
        []

      _pid ->
        Project.known_projects()
        |> Enum.map(fn
          {path, _label} when is_binary(path) -> path
          path when is_binary(path) -> path
          %{root: path} when is_binary(path) -> path
          _ -> nil
        end)
        |> Enum.reject(&is_nil/1)
    end
  catch
    :exit, _reason -> []
  end

  @spec safe_live_session_workdirs() :: [String.t()]
  defp safe_live_session_workdirs do
    case Process.whereis(SessionManager) do
      nil ->
        []

      _pid ->
        SessionManager.list_sessions()
        |> Enum.flat_map(fn
          %SessionListing{details: {:available, %{workdir: workdir}}} when is_binary(workdir) ->
            [workdir]

          _ ->
            []
        end)
    end
  catch
    :exit, _reason -> []
  end

  @spec default_worktree_base_dir() :: String.t()
  defp default_worktree_base_dir do
    Path.join(UserPaths.data_dir(), "remote_worktrees")
  end

  @spec sanitize_branch_segment(String.t()) :: String.t()
  defp sanitize_branch_segment(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9._-]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "task"
      clean -> clean
    end
  end

  @spec maybe_put_kw(keyword(), atom(), term()) :: keyword()
  defp maybe_put_kw(opts, _key, nil), do: opts
  defp maybe_put_kw(opts, key, value), do: Keyword.put(opts, key, value)

  @spec safe_manager_status() :: %{
          active_tasks: non_neg_integer(),
          session_count: non_neg_integer(),
          draining?: boolean()
        }
  defp safe_manager_status do
    SessionManager.status()
  catch
    :exit, _reason -> %{active_tasks: 0, session_count: 0, draining?: false}
  end

  @spec read_messages_snapshot(pid() | nil, pos_integer(), pos_integer()) ::
          {:ok, messages_snapshot()} | {:error, :messages_unavailable}
  defp read_messages_snapshot(nil, _max_lines, _max_bytes), do: {:error, :messages_unavailable}

  defp read_messages_snapshot(buffer_pid, max_lines, max_bytes) when is_pid(buffer_pid) do
    total_lines = Buffer.line_count(buffer_pid)
    start_line = max(0, total_lines - max_lines)
    count = total_lines - start_line

    {content, line_count, actual_total, version, complete?} =
      Buffer.content_on_lines_with_version(buffer_pid, start_line, count, max_bytes)

    {:ok,
     %{
       content: content,
       total_lines: actual_total,
       start_line: start_line,
       line_count: line_count,
       truncated?: start_line > 0 or not complete?,
       version: version
     }}
  catch
    :exit, _reason -> {:error, :messages_unavailable}
  end
end
