defmodule MingaAgent.OAuth.Flow do
  @moduledoc """
  Orchestrates the OpenAI OAuth acquisition flow.

  Generates PKCE credentials, starts a Bandit callback server, opens
  the browser, waits for the redirect, exchanges the code, and writes
  the tokens to `oauth.json`. Runs as a synchronous function intended
  to be called inside a Task under `Minga.Eval.TaskSupervisor`.
  """

  alias MingaAgent.Credentials.Secret
  alias MingaAgent.OAuth
  alias MingaAgent.OAuth.CallbackHandler
  alias MingaAgent.OAuth.PendingFlow
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionTarget

  @flow_timeout_ms 120_000
  @binding_timeout_ms 5_000

  @type run_result ::
          {:ok, :openai}
          | {:manual_required, String.t(), String.t()}
          | {:error, String.t() | atom()}
  @type complete_result :: {:ok, :openai} | {:error, String.t() | atom()}
  @type exchange_fun :: (String.t(), String.t(), pos_integer() ->
                           {:ok, OAuth.token_response()} | {:error, String.t()})
  @type write_fun :: (OAuth.token_response() -> :ok | {:error, String.t() | atom()})
  @type connection_result :: {:ok, :openai} | {:error, atom()}
  @type external_begin_fun ::
          (pos_integer() -> {:ok, String.t(), String.t()} | {:error, term()})
  @type external_complete_fun :: (String.t(), String.t() -> {:ok, :openai} | {:error, term()})
  @type external_error ::
          :already_in_progress
          | :ports_unavailable
          | {:server_start_failed, pos_integer()}
          | {:begin_failed, atom()}
          | :invalid_authorize_url
          | :browser_launch_failed
          | :cancelled
          | :timeout
          | :authorization_denied
          | {:complete_failed, atom()}
  @type external_result :: {:ok, :openai} | {:error, external_error()}
  @type remote_begin_error :: :too_many_pending_flows | :begin_failed
  @type remote_complete_error ::
          :invalid_input
          | :expired
          | :unknown_flow
          | :wrong_owner
          | :state_mismatch
          | :authorization_denied
          | :exchange_failed
          | :write_failed

  @doc "Acquires OAuth material only after Session admits this exact worker."
  @spec run_connection(
          ConnectionTarget.t(),
          reference(),
          :oauth_browser | :oauth_manual,
          pid(),
          (MingaAgent.OAuth.ManualReady.t() -> term()),
          keyword()
        ) ::
          connection_result()
  def run_connection(target, ref, method, owner, notify_manual, opts \\ [])

  def run_connection(
        %ConnectionTarget{session: session} = target,
        ref,
        method,
        owner,
        notify_manual,
        opts
      )
      when is_pid(session) and node(session) == node() and is_pid(owner) and node(owner) == node() do
    Process.flag(:sensitive, true)
    owner_monitor = Process.monitor(owner)
    session_monitor = Process.monitor(target.session)
    monitors = {owner_monitor, session_monitor}

    bound_opts = [
      operation_ref: ref,
      session_id: target.session_id,
      client_pid: owner,
      monitors: monitors,
      write_fun: fn tokens ->
        case Session.commit_oauth(target.session, target, ref, Secret.new(tokens)) do
          {:ok, _snapshot} -> :ok
          {:error, reason} -> {:error, reason}
        end
      end
    ]

    opts = Keyword.merge(Keyword.take(opts, [:exchange_fun, :launch_fun]), bound_opts)

    try do
      with :ok <- await_binding(ref, monitors) do
        case acquire(method, opts) do
          {:manual_required, url, flow_ref} ->
            notify_manual.(MingaAgent.OAuth.ManualReady.new(target, ref, self(), flow_ref, url))

            await_manual(
              ref,
              flow_ref,
              opts,
              System.monotonic_time(:millisecond) + @flow_timeout_ms
            )

          result ->
            safe_result(result, :authorization_failed)
        end
      end
    catch
      :exit, _reason -> {:error, :session_unavailable}
    after
      PendingFlow.cancel_operation(ref, {target.session_id, owner})
      Process.demonitor(owner_monitor, [:flush])
      Process.demonitor(session_monitor, [:flush])
    end
  end

  def run_connection(%ConnectionTarget{}, _ref, _method, _owner, _notify_manual, _opts),
    do: {:error, :local_credentials_only}

  @doc "Submits sealed input and waits for the exact acquisition result."
  @spec complete_connection(pid(), reference(), String.t(), Secret.t()) :: connection_result()
  def complete_connection(worker, ref, flow_ref, secret)
      when is_pid(worker) and node(worker) == node() do
    monitor = Process.monitor(worker, alias: :demonitor)

    try do
      send(worker, {:oauth_manual_complete, monitor, ref, flow_ref, secret})

      receive do
        {:oauth_manual_result, ^monitor, result} -> result
        {:DOWN, ^monitor, :process, ^worker, _reason} -> {:error, :worker_unavailable}
      after
        150_000 -> {:error, :completion_timeout}
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  def complete_connection(_worker, _ref, _flow_ref, _secret),
    do: {:error, :local_credentials_only}

  @doc """
  Runs the full OAuth acquisition flow synchronously.

  Returns:
  - `{:ok, :openai}` on success (tokens written to oauth.json)
  - `{:manual_required, url, ref}` if the browser could not be opened and the server is waiting for paste-back completion
  - `{:error, reason}` on any failure

  The callback server binds `:port` and falls back to `:fallback_port` when the first port is already in use. Both default to the ports in `MingaAgent.OAuth.openai_config/0`.

  Tests can supply `:start_server_fun`, which receives the Bandit options and defaults to `Bandit.start_link/1`.

  The caller is responsible for wrapping this in a Task if async
  execution is needed.
  """
  @spec run(keyword()) :: run_result()
  def run(opts \\ []) do
    pkce = OAuth.generate_pkce()
    state = generate_state()
    config = OAuth.openai_config()

    ports =
      {Keyword.get(opts, :port, config.port),
       Keyword.get(opts, :fallback_port, config.fallback_port)}

    case register_flow() do
      :ok -> run_registered_flow(pkce, state, ports, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Runs a local browser callback listener for an externally generated OpenAI OAuth flow (such as a remote headless daemon).

  Binds the local callback port (`1455`, fallback `1457`) before calling `begin_fun.(port)` so the remote `redirect_uri` matches the actual listener port. Validates that the returned authorize URL targets OpenAI with the bound callback port and a non-empty `state`, launches the local browser, awaits the matching callback inside a `:sensitive` process, and forwards only `code#state` to `complete_fun.(ref, pasted)`. The PKCE verifier and tokens never leave the remote host.
  """
  @spec run_external_browser_flow(external_begin_fun(), external_complete_fun(), keyword()) ::
          external_result()
  def run_external_browser_flow(begin_fun, complete_fun, opts \\ [])
      when is_function(begin_fun, 1) and is_function(complete_fun, 2) and is_list(opts) do
    old_sensitive = Process.flag(:sensitive, true)

    try do
      config = OAuth.openai_config()
      port = Keyword.get(opts, :port, config.port)
      fallback_port = Keyword.get(opts, :fallback_port, config.fallback_port)

      case register_flow() do
        :ok ->
          try do
            run_registered_external_flow(
              begin_fun,
              complete_fun,
              {port, fallback_port},
              opts
            )
          after
            unregister_flow()
          end

        {:error, _reason} ->
          {:error, :already_in_progress}
      end
    after
      Process.flag(:sensitive, old_sensitive)
    end
  end

  @doc "Begins a remote (session- or host-scoped) OAuth flow bound to `{session_id, client_pid}`, returning typed atom errors without raw diagnostic strings."
  @spec begin_remote_manual(String.t() | nil, pid(), pos_integer(), keyword()) ::
          {:ok, String.t(), String.t()} | {:error, remote_begin_error()}
  def begin_remote_manual(session_id, client_pid, port, opts \\ [])
      when (is_binary(session_id) or is_nil(session_id)) and is_pid(client_pid) and
             is_integer(port) and port > 0 and is_list(opts) do
    pkce = OAuth.generate_pkce()
    state = generate_state()
    timeout_ms = Keyword.get(opts, :timeout_ms, @flow_timeout_ms)
    url = OAuth.openai_authorize_url(pkce.challenge, state, port)
    flow = PendingFlow.Entry.new(pkce.verifier, state, port, session_id, client_pid)

    case PendingFlow.put(flow, timeout_ms) do
      {:ok, ref} -> {:ok, url, ref}
      {:error, :too_many_pending_flows} -> {:error, :too_many_pending_flows}
      {:error, _reason} -> {:error, :begin_failed}
    end
  end

  @doc "Completes a remote (session- or host-scoped) OAuth flow bound to `{session_id, client_pid}`, returning typed atom errors so raw provider diagnostics never cross RPC boundaries."
  @spec complete_remote_manual(String.t() | nil, pid(), String.t(), String.t(), keyword()) ::
          {:ok, :openai} | {:error, remote_complete_error()}
  def complete_remote_manual(session_id, client_pid, ref, pasted, opts \\ [])
      when (is_binary(session_id) or is_nil(session_id)) and is_pid(client_pid) and
             is_binary(ref) and is_binary(pasted) and is_list(opts) do
    exchange_fun = Keyword.get(opts, :exchange_fun, &OAuth.exchange_code/3)
    write_fun = Keyword.get(opts, :write_fun, &OAuth.write_oauth_file/1)

    with {:ok, event} <- parse_host_callback(pasted),
         {:ok, pending} <- take_remote_pending(ref, session_id, client_pid),
         {:ok, code} <- validate_host_event(event, pending),
         {:ok, tokens} <- exchange_host_code(code, pending.verifier, pending.port, exchange_fun) do
      write_host_tokens(tokens, write_fun)
    end
  end

  @doc "Begins a manual paste-back OAuth flow without starting a local callback server."
  @spec begin_manual(keyword()) :: {:ok, String.t(), String.t()} | {:error, String.t()}
  def begin_manual(opts \\ []) do
    pkce = OAuth.generate_pkce()
    state = generate_state()
    config = OAuth.openai_config()
    port = Keyword.get(opts, :port, config.port)
    timeout_ms = Keyword.get(opts, :timeout_ms, @flow_timeout_ms)
    url = OAuth.openai_authorize_url(pkce.challenge, state, port)
    owner_session_id = Keyword.get(opts, :session_id)
    owner_client_pid = Keyword.get(opts, :client_pid)

    begin_manual_flow(
      url,
      pkce.verifier,
      state,
      port,
      timeout_ms,
      owner_session_id,
      owner_client_pid,
      opts
    )
  end

  @doc "Completes a manual paste-back OAuth flow from a pasted redirect value."
  @spec complete_manual(String.t(), String.t(), keyword()) :: complete_result()
  def complete_manual(ref, pasted, opts \\ []) when is_binary(ref) and is_binary(pasted) do
    exchange_fun = Keyword.get(opts, :exchange_fun, &OAuth.exchange_code/3)
    write_fun = Keyword.get(opts, :write_fun, &OAuth.write_oauth_file/1)

    with {:ok, event} <- parse_manual_callback(pasted),
         {:ok, {pending, bound_writer, _operation_ref}} <- pending_flow(ref, opts),
         {:ok, code} <- validate_manual_event(event, pending) do
      exchange_and_persist(
        code,
        pending.verifier,
        pending.port,
        exchange_fun,
        bound_writer || write_fun
      )
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec await_binding(reference(), {reference(), reference()}) :: :ok | {:error, atom()}
  defp await_binding(ref, {owner_monitor, session_monitor}) do
    receive do
      {:connection_worker_binding, ^ref, result} ->
        result

      {:connection_cancelled, ^ref} ->
        {:error, :cancelled}

      {:DOWN, monitor, :process, _pid, _reason}
      when monitor in [owner_monitor, session_monitor] ->
        {:error, :session_unavailable}
    after
      @binding_timeout_ms -> {:error, :worker_unavailable}
    end
  end

  @spec acquire(:oauth_browser | :oauth_manual, keyword()) :: run_result() | {:error, atom()}
  defp acquire(:oauth_browser, opts), do: run(opts)

  defp acquire(:oauth_manual, opts) do
    case begin_manual(opts) do
      {:ok, url, ref} -> {:manual_required, url, ref}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec await_manual(reference(), String.t(), keyword(), integer()) :: connection_result()
  defp await_manual(ref, flow_ref, opts, deadline) do
    {owner_monitor, session_monitor} = Keyword.fetch!(opts, :monitors)
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:oauth_manual_complete, reply, ^ref, ^flow_ref, secret}
      when is_reference(reply) ->
        result = Secret.complete_manual_oauth(secret, flow_ref, opts)
        send(reply, {:oauth_manual_result, reply, result})

        case result do
          {:error, :invalid_input} -> await_manual(ref, flow_ref, opts, deadline)
          terminal -> terminal
        end

      {:oauth_manual_complete, reply, _other_ref, _other_flow, _secret}
      when is_reference(reply) ->
        send(reply, {:oauth_manual_result, reply, {:error, :refused}})
        await_manual(ref, flow_ref, opts, deadline)

      {:connection_cancelled, ^ref} ->
        {:error, :cancelled}

      {:DOWN, monitor, :process, _pid, _reason}
      when monitor in [owner_monitor, session_monitor] ->
        {:error, :session_unavailable}
    after
      remaining -> {:error, :expired}
    end
  end

  @doc false
  @spec complete_bound_manual(String.t(), String.t(), keyword()) :: connection_result()
  def complete_bound_manual(ref, pasted, opts) do
    case parse_manual_callback(pasted) do
      {:ok, event} -> complete_bound_event(ref, event, opts)
      {:error, _reason} -> {:error, :invalid_input}
    end
  end

  @spec complete_bound_event(String.t(), term(), keyword()) :: connection_result()
  defp complete_bound_event(ref, event, opts) do
    with {:ok, {pending, writer, operation}}
         when is_function(writer, 1) and is_reference(operation) <-
           PendingFlow.take(ref, opts),
         {:ok, code} <- validate_manual_event(event, pending) do
      exchange_fun = Keyword.get(opts, :exchange_fun, &OAuth.exchange_code/3)

      safe_result(
        exchange_and_persist(code, pending.verifier, pending.port, exchange_fun, writer),
        :exchange_failed
      )
    else
      {:error, :expired_flow} -> {:error, :expired}
      {:error, reason} when is_atom(reason) -> {:error, :refused}
      {:error, _reason} -> {:error, :authorization_failed}
      _invalid -> {:error, :refused}
    end
  end

  @spec safe_result(complete_result(), atom()) :: connection_result()
  defp safe_result({:ok, :openai}, _fallback), do: {:ok, :openai}
  defp safe_result({:error, reason}, _fallback) when is_atom(reason), do: {:error, reason}
  defp safe_result({:error, _reason}, fallback), do: {:error, fallback}

  defp generate_state do
    :crypto.strong_rand_bytes(16)
    |> Base.url_encode64(padding: false)
  end

  defp run_registered_flow(pkce, state, {port, fallback_port}, opts) do
    start_fun = Keyword.get(opts, :start_server_fun, &Bandit.start_link/1)

    try do
      case start_server_with_fallback(port, fallback_port, start_fun) do
        {:ok, bandit_pid, bound_port} ->
          try do
            url = OAuth.openai_authorize_url(pkce.challenge, state, bound_port)

            case launch_browser(url, opts) do
              :ok ->
                await_and_exchange(state, pkce.verifier, bound_port, opts)

              {:interrupted, reason} ->
                {:error, reason}

              {:error, _reason} ->
                owner_id = Keyword.get(opts, :session_id)
                owner_pid = Keyword.get(opts, :client_pid)

                case begin_manual_flow(
                       url,
                       pkce.verifier,
                       state,
                       bound_port,
                       @flow_timeout_ms,
                       owner_id,
                       owner_pid,
                       opts
                     ) do
                  {:ok, manual_url, ref} -> {:manual_required, manual_url, ref}
                  {:error, reason} -> {:error, reason}
                end
            end
          after
            stop_server(bandit_pid)
          end

        {:error, :ports_unavailable} ->
          {:error,
           "Ports #{port} and #{fallback_port} are already in use. Free one of those ports or use /auth with an API key instead."}

        {:error, {:start_failed, failed_port, reason}} ->
          {:error, start_failed_message(failed_port, reason)}
      end
    after
      unregister_flow()
    end
  end

  defp run_registered_external_flow(begin_fun, complete_fun, {port, fallback_port}, opts) do
    start_fun = Keyword.get(opts, :start_server_fun, &Bandit.start_link/1)
    timeout_ms = Keyword.get(opts, :timeout_ms, @flow_timeout_ms)

    case start_server_with_fallback(port, fallback_port, start_fun) do
      {:ok, bandit_pid, bound_port} ->
        try do
          execute_external_flow(begin_fun, complete_fun, bound_port, timeout_ms, opts)
        after
          stop_server(bandit_pid)
        end

      {:error, :ports_unavailable} ->
        {:error, :ports_unavailable}

      {:error, {:start_failed, failed_port, _reason}} ->
        {:error, {:server_start_failed, failed_port}}
    end
  end

  @spec start_server_with_fallback(
          pos_integer(),
          pos_integer(),
          (keyword() -> Supervisor.on_start())
        ) ::
          {:ok, pid(), pos_integer()}
          | {:error, :ports_unavailable | {:start_failed, pos_integer(), term()}}
  defp start_server_with_fallback(port, fallback_port, start_fun) do
    case start_server_on_port(port, start_fun) do
      {:ok, pid} -> {:ok, pid, port}
      {:error, :eaddrinuse} -> start_fallback_port(fallback_port, start_fun)
      {:error, {:start_failed, reason}} -> {:error, {:start_failed, port, reason}}
    end
  end

  @spec start_fallback_port(pos_integer(), (keyword() -> Supervisor.on_start())) ::
          {:ok, pid(), pos_integer()}
          | {:error, :ports_unavailable | {:start_failed, pos_integer(), term()}}
  defp start_fallback_port(fallback_port, start_fun) do
    case start_server_on_port(fallback_port, start_fun) do
      {:ok, pid} -> {:ok, pid, fallback_port}
      {:error, :eaddrinuse} -> {:error, :ports_unavailable}
      {:error, {:start_failed, reason}} -> {:error, {:start_failed, fallback_port, reason}}
    end
  end

  @spec execute_external_flow(
          external_begin_fun(),
          external_complete_fun(),
          pos_integer(),
          pos_integer(),
          keyword()
        ) :: external_result()
  defp execute_external_flow(begin_fun, complete_fun, bound_port, timeout_ms, opts) do
    with {:ok, url, ref} <- call_external_begin(begin_fun, bound_port),
         {:ok, expected_state} <- validate_external_authorize_url(url, bound_port),
         :ok <- call_external_browser(url, opts),
         deadline = System.monotonic_time(:millisecond) + timeout_ms,
         {:ok, pasted} <- await_external_callback(expected_state, deadline, opts) do
      call_external_complete(complete_fun, ref, pasted)
    end
  end

  @spec call_external_begin(external_begin_fun(), pos_integer()) ::
          {:ok, String.t(), String.t()} | {:error, {:begin_failed, atom()}}
  defp call_external_begin(begin_fun, bound_port) do
    case begin_fun.(bound_port) do
      {:ok, url, ref} when is_binary(url) and is_binary(ref) -> {:ok, url, ref}
      {:error, reason} -> {:error, {:begin_failed, sanitize_external_reason(reason)}}
      _other -> {:error, {:begin_failed, :invalid_response}}
    end
  end

  @spec validate_external_authorize_url(String.t(), pos_integer()) ::
          {:ok, String.t()} | {:error, :invalid_authorize_url}
  defp validate_external_authorize_url(
         "https://auth.openai.com/oauth/authorize?" <> _query = url,
         bound_port
       ) do
    expected_redirect = OAuth.redirect_uri(bound_port)

    with %URI{
           scheme: "https",
           host: "auth.openai.com",
           port: 443,
           userinfo: nil,
           path: "/oauth/authorize",
           query: query,
           fragment: nil
         }
         when is_binary(query) <- URI.parse(url),
         %{"state" => state, "redirect_uri" => ^expected_redirect}
         when is_binary(state) and state != "" <- URI.decode_query(query) do
      {:ok, state}
    else
      _invalid -> {:error, :invalid_authorize_url}
    end
  end

  defp validate_external_authorize_url(_url, _bound_port), do: {:error, :invalid_authorize_url}

  @spec call_external_browser(String.t(), keyword()) ::
          :ok | {:error, :cancelled | :browser_launch_failed}
  defp call_external_browser(url, opts) do
    case launch_browser(url, opts) do
      :ok -> :ok
      {:interrupted, :cancelled} -> {:error, :cancelled}
      {:interrupted, _reason} -> {:error, :browser_launch_failed}
      {:error, _reason} -> {:error, :browser_launch_failed}
    end
  end

  @spec await_external_callback(String.t(), integer(), keyword()) ::
          {:ok, String.t()}
          | {:error, :cancelled | :timeout | :authorization_denied}
  defp await_external_callback(expected_state, deadline, opts) do
    operation_ref = Keyword.get(opts, :operation_ref)
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:oauth_callback, code, ^expected_state} when is_binary(code) and code != "" ->
        {:ok, "#{code}##{expected_state}"}

      {:oauth_callback_error, _reason, ^expected_state} ->
        {:error, :authorization_denied}

      {:oauth_callback, _code, _other_state} ->
        await_external_callback(expected_state, deadline, opts)

      {:oauth_callback_error, _reason, _other_state} ->
        await_external_callback(expected_state, deadline, opts)

      {:connection_cancelled, ^operation_ref} when is_reference(operation_ref) ->
        {:error, :cancelled}
    after
      remaining ->
        {:error, :timeout}
    end
  end

  @spec call_external_complete(external_complete_fun(), String.t(), String.t()) ::
          {:ok, :openai} | {:error, {:complete_failed, atom()}}
  defp call_external_complete(complete_fun, ref, pasted) do
    case complete_fun.(ref, pasted) do
      {:ok, :openai} -> {:ok, :openai}
      {:error, reason} -> {:error, {:complete_failed, sanitize_external_reason(reason)}}
      _other -> {:error, {:complete_failed, :invalid_response}}
    end
  end

  @spec sanitize_external_reason(term()) :: atom()
  defp sanitize_external_reason({:remote_unavailable, _reason}), do: :disconnected
  defp sanitize_external_reason(reason) when is_atom(reason), do: reason
  defp sanitize_external_reason(_other), do: :failed

  @spec parse_host_callback(String.t()) ::
          {:ok,
           {:oauth_callback, String.t(), String.t() | nil}
           | {:oauth_callback_error, {:provider_error, String.t()} | :missing_code,
              String.t() | nil}}
          | {:error, :invalid_input}
  defp parse_host_callback(pasted) do
    case parse_manual_callback(pasted) do
      {:ok, event} -> {:ok, event}
      {:error, _msg} -> {:error, :invalid_input}
    end
  end

  @spec take_remote_pending(String.t(), String.t() | nil, pid()) ::
          {:ok, PendingFlow.flow()} | {:error, :expired | :unknown_flow | :wrong_owner}
  defp take_remote_pending(ref, session_id, client_pid) do
    case PendingFlow.take(ref, session_id: session_id, client_pid: client_pid) do
      {:ok, {pending, _writer, _op_ref}} -> {:ok, pending}
      {:error, :expired_flow} -> {:error, :expired}
      {:error, :unknown_flow} -> {:error, :unknown_flow}
      {:error, _other} -> {:error, :wrong_owner}
    end
  end

  @spec validate_host_event(
          {:oauth_callback, String.t(), String.t() | nil}
          | {:oauth_callback_error, {:provider_error, String.t()} | :missing_code,
             String.t() | nil},
          PendingFlow.flow()
        ) :: {:ok, String.t()} | {:error, :state_mismatch | :authorization_denied}
  defp validate_host_event({:oauth_callback, code, state}, pending) when state == pending.state,
    do: {:ok, code}

  defp validate_host_event({:oauth_callback, code, nil}, _pending), do: {:ok, code}

  defp validate_host_event({:oauth_callback, _code, _wrong_state}, _pending),
    do: {:error, :state_mismatch}

  defp validate_host_event({:oauth_callback_error, _reason, _state}, _pending),
    do: {:error, :authorization_denied}

  @spec exchange_host_code(String.t(), String.t(), pos_integer(), exchange_fun()) ::
          {:ok, OAuth.token_response()} | {:error, :exchange_failed}
  defp exchange_host_code(code, verifier, port, exchange_fun) do
    case exchange_fun.(code, verifier, port) do
      {:ok, tokens} -> {:ok, tokens}
      {:error, _reason} -> {:error, :exchange_failed}
    end
  end

  @spec write_host_tokens(OAuth.token_response(), write_fun()) ::
          {:ok, :openai} | {:error, :write_failed}
  defp write_host_tokens(tokens, write_fun) do
    case write_fun.(tokens) do
      :ok -> {:ok, :openai}
      {:error, _reason} -> {:error, :write_failed}
    end
  end

  defp register_flow do
    case Process.whereis(:minga_oauth_flow) do
      nil ->
        Process.register(self(), :minga_oauth_flow)
        :ok

      _pid ->
        {:error, "Another OAuth flow is already in progress"}
    end
  rescue
    ArgumentError -> {:error, "Another OAuth flow is already in progress"}
  end

  @spec launch_browser(String.t(), keyword()) ::
          :ok | {:error, String.t() | atom()} | {:interrupted, atom()}
  defp launch_browser(url, opts) do
    launch = Keyword.get(opts, :launch_fun, &open_browser/1)
    operation = Keyword.get(opts, :operation_ref)
    {owner_monitor, session_monitor} = Keyword.get(opts, :monitors, {nil, nil})
    parent = self()
    receipt = make_ref()
    {pid, monitor} = spawn_monitor(fn -> send(parent, {receipt, launch.(url)}) end)

    try do
      receive do
        {^receipt, result} ->
          result

        {:connection_cancelled, ^operation} when is_reference(operation) ->
          {:interrupted, :cancelled}

        {:DOWN, ref, :process, _pid, _reason} when ref in [owner_monitor, session_monitor] ->
          {:interrupted, :session_unavailable}

        {:DOWN, ^monitor, :process, ^pid, _reason} ->
          {:error, :launcher_unavailable}
      after
        @binding_timeout_ms -> {:error, :launcher_timeout}
      end
    after
      Process.exit(pid, :kill)
      Process.demonitor(monitor, [:flush])
    end
  end

  defp unregister_flow do
    Process.unregister(:minga_oauth_flow)
  rescue
    ArgumentError -> :ok
  end

  defp start_server_on_port(port, start_fun) do
    case start_linked_server(port, start_fun) do
      {:ok, pid} ->
        {:ok, pid}

      # ThousandIsland stops its listener with the bare `:gen_tcp.listen/2` reason.
      # This is the only busy-port shape the locked Bandit and ThousandIsland versions produce.
      # The fallback tests bind a real busy port, so a dependency upgrade that changes it fails them.
      {:error, {:shutdown, {:failed_to_start_child, :listener, :eaddrinuse}}} ->
        {:error, :eaddrinuse}

      {:error, reason} ->
        {:error, {:start_failed, reason}}
    end
  end

  # Bandit links its server supervisor to the caller, and a listener that cannot bind exits that supervisor.
  # Trapping exits for the start alone makes OTP return `{:error, reason}` and consume the exit signal.
  # The flow can then fall back to the second port instead of crashing.
  # Another linked process's exit signal that arrives during the start is delivered again after the restore.
  @spec start_linked_server(pos_integer(), (keyword() -> Supervisor.on_start())) ::
          Supervisor.on_start()
  defp start_linked_server(port, start_fun) do
    trapping? = Process.flag(:trap_exit, true)

    try do
      start_fun.(
        plug: MingaAgent.OAuth.CallbackHandler,
        port: port,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1]
      )
    after
      Process.flag(:trap_exit, trapping?)
      if not trapping?, do: redeliver_exit_signals()
    end
  end

  @spec redeliver_exit_signals() :: :ok
  defp redeliver_exit_signals do
    receive do
      {:EXIT, _from, :normal} ->
        redeliver_exit_signals()

      {:EXIT, _from, reason} ->
        Process.exit(self(), reason)
        :ok
    after
      0 -> :ok
    end
  end

  defp start_failed_message(port, reason) do
    "Could not start callback server on port #{port}: #{inspect(reason)}. Free the port or use /auth with an API key instead."
  end

  defp stop_server(pid) when is_pid(pid) do
    Supervisor.stop(pid, :normal)
  catch
    :exit, _ -> :ok
  end

  @doc "Opens the generated OpenAI authorization URL in the local browser."
  @spec open_browser(String.t()) :: :ok | {:error, String.t()}
  def open_browser("https://auth.openai.com/oauth/authorize?" <> _query = url) do
    {cmd, args} =
      case :os.type() do
        {:unix, :darwin} -> {"open", [url]}
        {:unix, _} -> {"xdg-open", [url]}
        {:win32, _} -> {"cmd", ["/c", "start", "", url]}
      end

    case System.cmd(cmd, args, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, code} -> {:error, "#{cmd} exited with #{code}: #{output}"}
    end
  rescue
    e in [ErlangError] -> {:error, "Failed to open browser: #{Exception.message(e)}"}
  end

  def open_browser(_url), do: {:error, "Invalid OpenAI authorization URL."}

  @spec begin_manual_flow(
          String.t(),
          String.t(),
          String.t(),
          pos_integer(),
          pos_integer(),
          String.t() | nil,
          pid() | nil,
          keyword()
        ) :: {:ok, String.t(), String.t()} | {:error, String.t()}
  defp begin_manual_flow(
         url,
         verifier,
         state,
         port,
         timeout_ms,
         owner_session_id,
         owner_client_pid,
         opts
       ) do
    flow = PendingFlow.Entry.new(verifier, state, port, owner_session_id, owner_client_pid)

    case PendingFlow.put(flow, timeout_ms, Keyword.take(opts, [:operation_ref, :write_fun])) do
      {:ok, ref} -> {:ok, url, ref}
      {:error, reason} -> {:error, "Could not start manual OAuth flow: #{inspect(reason)}"}
    end
  end

  @spec parse_manual_callback(String.t()) ::
          {:ok,
           {:oauth_callback, String.t(), String.t() | nil}
           | {:oauth_callback_error, {:provider_error, String.t()} | :missing_code,
              String.t() | nil}}
          | {:error, String.t()}
  defp parse_manual_callback(pasted) do
    pasted
    |> String.trim()
    |> parse_manual_callback_value()
  end

  @spec parse_manual_callback_value(String.t()) ::
          {:ok,
           {:oauth_callback, String.t(), String.t() | nil}
           | {:oauth_callback_error, {:provider_error, String.t()} | :missing_code,
              String.t() | nil}}
          | {:error, String.t()}
  defp parse_manual_callback_value(""),
    do: {:error, "No redirect value was provided. Run /login --manual to try again."}

  defp parse_manual_callback_value(value) do
    value
    |> URI.parse()
    |> parse_manual_uri(value)
  end

  @spec parse_manual_uri(URI.t(), String.t()) ::
          {:ok,
           {:oauth_callback, String.t(), String.t() | nil}
           | {:oauth_callback_error, {:provider_error, String.t()} | :missing_code,
              String.t() | nil}}
          | {:error, String.t()}
  defp parse_manual_uri(%URI{query: query}, _value) when is_binary(query) and query != "" do
    query
    |> URI.decode_query()
    |> CallbackHandler.callback_event()
    |> then(&{:ok, &1})
  end

  defp parse_manual_uri(_uri, value), do: parse_manual_blob(value)

  @spec parse_manual_blob(String.t()) ::
          {:ok,
           {:oauth_callback, String.t(), String.t() | nil}
           | {:oauth_callback_error, {:provider_error, String.t()} | :missing_code,
              String.t() | nil}}
          | {:error, String.t()}
  defp parse_manual_blob(value) do
    value
    |> split_manual_blob()
    |> CallbackHandler.callback_event()
    |> then(&{:ok, &1})
  end

  @spec split_manual_blob(String.t()) :: map()
  defp split_manual_blob(value) do
    case String.split(value, "#", parts: 2) do
      [code, state] -> %{"code" => code, "state" => state}
      [_single] -> split_ampersand_blob(value)
    end
  end

  @spec split_ampersand_blob(String.t()) :: map()
  defp split_ampersand_blob(value) do
    case String.split(value, "&", parts: 2) do
      [code, state] -> %{"code" => code, "state" => state}
      [code] -> %{"code" => code}
    end
  end

  @spec pending_flow(String.t(), keyword()) ::
          {:ok, PendingFlow.completion()} | {:error, String.t()}
  defp pending_flow(ref, opts) do
    case PendingFlow.take(ref, opts) do
      {:ok, pending} ->
        {:ok, pending}

      {:error, :expired_flow} ->
        {:error, "OAuth flow expired. Run /login --manual to try again."}

      {:error, :unknown_flow} ->
        {:error, "Unknown OAuth flow. Run /login --manual to try again."}

      {:error, :wrong_owner} ->
        {:error,
         "OAuth flow belongs to a different remote session. Run /login --manual to try again."}

      {:error, reason} ->
        {:error, "Could not read OAuth flow: #{inspect(reason)}"}
    end
  end

  @spec validate_manual_event(
          {:oauth_callback, String.t(), String.t() | nil}
          | {:oauth_callback_error, {:provider_error, String.t()} | :missing_code,
             String.t() | nil},
          PendingFlow.flow()
        ) :: {:ok, String.t()} | {:error, String.t()}
  defp validate_manual_event({:oauth_callback, code, state}, pending)
       when state == pending.state do
    {:ok, code}
  end

  defp validate_manual_event({:oauth_callback, code, nil}, _pending), do: {:ok, code}

  defp validate_manual_event({:oauth_callback, _code, _wrong_state}, _pending) do
    {:error, "OAuth state mismatch (possible CSRF). Run /login --manual to try again."}
  end

  defp validate_manual_event(
         {:oauth_callback_error, {:provider_error, message}, _state},
         _pending
       ) do
    {:error, "Authorization failed: #{message}. Run /login --manual to try again."}
  end

  defp validate_manual_event({:oauth_callback_error, :missing_code, _state}, _pending) do
    {:error, "Authorization was denied or failed. Run /login --manual to try again."}
  end

  defp await_and_exchange(expected_state, verifier, port, opts) do
    deadline = System.monotonic_time(:millisecond) + @flow_timeout_ms
    await_and_exchange_until(expected_state, verifier, port, deadline, opts)
  end

  defp await_and_exchange_until(expected_state, verifier, port, deadline, opts) do
    operation_ref = Keyword.get(opts, :operation_ref)
    exchange_fun = Keyword.get(opts, :exchange_fun, &OAuth.exchange_code/3)
    writer = Keyword.get(opts, :write_fun, &OAuth.write_oauth_file/1)
    {owner_monitor, session_monitor} = Keyword.get(opts, :monitors, {nil, nil})
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:oauth_callback, code, ^expected_state} when is_binary(code) and code != "" ->
        exchange_and_persist(code, verifier, port, exchange_fun, writer)

      {:connection_cancelled, ^operation_ref} when is_reference(operation_ref) ->
        {:error, :cancelled}

      {:DOWN, monitor, :process, _pid, _reason}
      when monitor in [owner_monitor, session_monitor] ->
        {:error, :session_unavailable}

      {:oauth_callback_error, _reason, ^expected_state} when is_reference(operation_ref) ->
        {:error, :authorization_failed}

      {:oauth_callback_error, {:provider_error, message}, ^expected_state} ->
        {:error, "Authorization failed: #{message}. Run /login to try again."}

      {:oauth_callback_error, :missing_code, ^expected_state} ->
        {:error, "Authorization was denied or failed. Run /login to try again."}

      {:oauth_callback, _code, _other_state} ->
        await_and_exchange_until(expected_state, verifier, port, deadline, opts)

      {:oauth_callback_error, _reason, _other_state} ->
        await_and_exchange_until(expected_state, verifier, port, deadline, opts)
    after
      remaining ->
        {:error,
         "Authentication timed out after #{div(@flow_timeout_ms, 1000)} seconds. Run /login to try again."}
    end
  end

  @spec exchange_and_persist(String.t(), String.t(), pos_integer(), exchange_fun(), write_fun()) ::
          complete_result()
  defp exchange_and_persist(code, verifier, port, exchange_fun, write_fun) do
    with {:ok, tokens} <- exchange_fun.(code, verifier, port),
         :ok <- write_fun.(tokens) do
      {:ok, :openai}
    end
  end
end
