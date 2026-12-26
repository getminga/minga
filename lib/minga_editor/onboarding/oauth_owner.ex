defmodule MingaEditor.Onboarding.OAuthOwner do
  @moduledoc """
  Single serialized owner for onboarding ChatGPT OAuth attempts (`oauth.json`, #6172).

  Matches the serialized ownership contract of `MingaAgent.Session.commit_oauth_workflow/5`: ONE GenServer owns both `cancel/2` and `commit_oauth/3`, verifying `active_ref == ref` and writing `oauth.json` atomically inside one serialized call. This eliminates any check-then-cancel-then-write TOCTOU race.
  """

  use GenServer

  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Secret
  alias MingaAgent.OAuth

  @type write_fun :: (Secret.t(), String.t() -> :ok | {:error, term()})
  @type revoke_fun :: (String.t() -> :ok | {:error, term()})

  @type state :: %{
          active_ref: reference() | nil,
          active_editor_pid: pid() | nil,
          last_committed_ref: reference() | nil,
          editor_pid: pid() | nil,
          oauth_path: String.t(),
          write_fun: write_fun(),
          revoke_fun: revoke_fun(),
          editor_monitor: reference() | nil
        }

  @doc "Starts a serialized OAuth commit owner."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Keyword.pop(opts, :name) do
      {nil, init_opts} -> GenServer.start_link(__MODULE__, init_opts)
      {name, init_opts} -> GenServer.start_link(__MODULE__, init_opts, name: name)
    end
  end

  @doc "Registers a fresh OAuth attempt and returns its unique reference."
  @spec begin(GenServer.server(), pid() | nil) :: {:ok, reference()}
  def begin(owner, editor_pid \\ nil) do
    GenServer.call(owner, {:begin, editor_pid})
  end

  @doc "Cancels the attempt identified by `ref` if it is still active, or returns `:already_committed` if its write already completed."
  @spec cancel(GenServer.server(), reference(), timeout()) :: :ok | :already_committed
  def cancel(owner, ref, timeout \\ 5_000) when is_reference(ref) do
    GenServer.call(owner, {:cancel, ref}, timeout)
  end

  @doc "Marks the attempt identified by `ref` as failed if it is still active."
  @spec fail(GenServer.server(), reference(), atom()) :: :ok
  def fail(owner, ref, reason \\ :failed) when is_reference(ref) and is_atom(reason) do
    GenServer.call(owner, {:fail, ref, reason})
  end

  @doc """
  Atomically verifies `active_ref == ref` and writes `oauth.json` in one serialized operation.

  Returns `{:error, :cancelled}` when the attempt was cancelled or superseded by a newer attempt.
  """
  @spec commit_oauth(GenServer.server(), reference(), Secret.t()) ::
          :ok | {:error, :cancelled | term()}
  def commit_oauth(owner, ref, secret) when is_reference(ref) do
    GenServer.call(owner, {:commit_oauth, ref, secret}, 15_000)
  end

  @doc "Cancels any active attempt and removes the stored Codex OAuth entry from `oauth.json`."
  @spec sign_out(GenServer.server()) :: :ok | {:error, term()}
  def sign_out(owner) do
    GenServer.call(owner, :sign_out, 15_000)
  end

  @doc "Returns the currently active attempt reference, or `nil`."
  @spec active_ref(GenServer.server()) :: reference() | nil
  def active_ref(owner) do
    GenServer.call(owner, :active_ref)
  end

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    oauth_path = Keyword.get_lazy(opts, :oauth_path, &Credentials.oauth_path/0)
    write_fun = Keyword.get(opts, :write_fun, &default_write/2)
    revoke_fun = Keyword.get(opts, :revoke_fun, &OAuth.revoke_oauth_file/1)

    editor_pid =
      case Keyword.get(opts, :editor_pid) do
        pid when is_pid(pid) -> pid
        _none -> nil
      end

    editor_monitor = if is_pid(editor_pid), do: Process.monitor(editor_pid), else: nil

    {:ok,
     %{
       active_ref: nil,
       active_editor_pid: nil,
       last_committed_ref: nil,
       editor_pid: editor_pid,
       oauth_path: oauth_path,
       write_fun: write_fun,
       revoke_fun: revoke_fun,
       editor_monitor: editor_monitor
     }}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{editor_monitor: ref} = state)
      when is_reference(ref) do
    {:stop, :normal, %{state | active_ref: nil, active_editor_pid: nil, editor_monitor: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call(:begin, _from, state) do
    ref = make_ref()

    {:reply, {:ok, ref},
     %{state | active_ref: ref, active_editor_pid: state.editor_pid, last_committed_ref: nil}}
  end

  def handle_call({:begin, editor_pid}, _from, state) do
    ref = make_ref()
    target = if is_pid(editor_pid), do: editor_pid, else: state.editor_pid

    {:reply, {:ok, ref},
     %{state | active_ref: ref, active_editor_pid: target, last_committed_ref: nil}}
  end

  def handle_call({:cancel, ref}, _from, %{active_ref: ref} = state) do
    notify_outcome(state, ref, {:error, :cancelled})
    {:reply, :ok, %{state | active_ref: nil, active_editor_pid: nil}}
  end

  def handle_call({:cancel, ref}, _from, %{last_committed_ref: ref} = state) do
    {:reply, :already_committed, state}
  end

  def handle_call({:cancel, _stale_ref}, _from, state) do
    {:reply, :ok, state}
  end

  def handle_call({:fail, ref, reason}, _from, %{active_ref: ref} = state) do
    notify_outcome(state, ref, {:error, sanitize_reason(reason)})
    {:reply, :ok, %{state | active_ref: nil, active_editor_pid: nil}}
  end

  def handle_call({:fail, _stale_ref, _reason}, _from, state) do
    {:reply, :ok, state}
  end

  def handle_call({:commit_oauth, ref, secret}, _from, %{active_ref: ref} = state) do
    result = state.write_fun.(secret, state.oauth_path)
    last_committed = if result == :ok, do: ref, else: state.last_committed_ref
    outcome = if result == :ok, do: :ok, else: {:error, :failed}
    notify_outcome(state, ref, outcome)

    {:reply, result,
     %{state | active_ref: nil, active_editor_pid: nil, last_committed_ref: last_committed}}
  end

  def handle_call({:commit_oauth, _stale_ref, _secret}, _from, state) do
    {:reply, {:error, :cancelled}, state}
  end

  def handle_call(:sign_out, _from, state) do
    result = state.revoke_fun.(state.oauth_path)
    {:reply, result, %{state | active_ref: nil, active_editor_pid: nil, last_committed_ref: nil}}
  end

  def handle_call(:active_ref, _from, state) do
    {:reply, state.active_ref, state}
  end

  @spec sanitize_reason(atom()) :: atom()
  defp sanitize_reason(reason)
       when reason in [
              :browser_launch_failed,
              :timeout,
              :access_denied,
              :invalid_grant,
              :cancelled
            ],
       do: reason

  defp sanitize_reason(_other), do: :failed

  @spec notify_outcome(state(), reference(), :ok | {:error, atom()}) :: :ok
  defp notify_outcome(%{active_editor_pid: pid}, ref, outcome) when is_pid(pid) do
    send(pid, {:onboarding_oauth_outcome, ref, outcome})
    :ok
  end

  defp notify_outcome(%{editor_pid: pid}, ref, outcome) when is_pid(pid) do
    send(pid, {:onboarding_oauth_outcome, ref, outcome})
    :ok
  end

  defp notify_outcome(_state, _ref, _outcome), do: :ok

  @spec default_write(Secret.t(), String.t()) :: :ok | {:error, term()}
  defp default_write(secret, path) do
    Secret.write_oauth(secret, path, nil)
  end
end
