defmodule MingaAgent.MCP.FakeTransport do
  @moduledoc false

  @behaviour MingaAgent.MCP.Transport

  use GenServer

  alias Minga.Test.Call
  alias MingaAgent.MCP.ServerConfig

  # Static catalogs stay fresh for the lifetime of any test. Expiry tests set TTL explicitly.
  @static_ttl_ms 9_007_199_254_740_991

  @type state :: %{
          server_name: String.t(),
          owner: pid(),
          owner_ref: reference(),
          tools: term(),
          discover_result: map() | (timeout() -> {:ok, map()} | {:error, term()}),
          list_results: map(),
          call_results: map(),
          request_errors: map(),
          test_pid: pid() | nil
        }

  @impl MingaAgent.MCP.Transport
  @spec start(ServerConfig.t(), pid(), keyword()) :: GenServer.on_start()
  def start(%ServerConfig{} = config, owner, opts) do
    # What the server would be started with: the program and the directory, which a test may want to see.
    if test_pid = Keyword.get(opts, :test_pid),
      do: send(test_pid, {:mcp_transport_config, config})

    GenServer.start(__MODULE__, {config.name, owner, opts})
  end

  @impl MingaAgent.MCP.Transport
  @spec request(pid(), map(), timeout()) :: MingaAgent.MCP.Transport.request_result()
  def request(pid, message, timeout) when is_pid(pid) do
    case GenServer.call(pid, {:request, message, timeout}, wait_timeout()) do
      {:ok, result} -> {:ok, result, pid}
      {:error, reason} -> {:error, reason, pid}
    end
  end

  @impl MingaAgent.MCP.Transport
  @spec stop(pid()) :: :ok
  def stop(pid) when is_pid(pid) do
    GenServer.call(pid, :stop, wait_timeout())
    :ok
  catch
    :exit, _ -> :ok
  end

  @impl MingaAgent.MCP.Transport
  @spec handle_transport_info(term(), pid()) :: {:ok, pid()} | {:down, term()}
  def handle_transport_info({:mcp_fake_transport_exit, pid, reason}, pid), do: {:down, reason}
  def handle_transport_info(_message, pid), do: {:ok, pid}

  @spec crash(pid()) :: :ok
  def crash(pid), do: Call.call(pid, :crash)

  @spec replace_list_results(pid(), map()) :: :ok
  def replace_list_results(pid, results), do: Call.call(pid, {:replace_list_results, results})

  @impl GenServer
  @spec init({String.t(), pid(), keyword()}) :: {:ok, state()}
  def init({server_name, owner, opts}) do
    owner_ref = Process.monitor(owner)
    tools = per_server(opts, :tools_by_server, server_name, Keyword.get(opts, :tools, []))

    discover_result =
      Keyword.get(opts, :discover_result, %{
        "resultType" => "complete",
        "supportedVersions" => ["2026-07-28"],
        "capabilities" => %{"tools" => %{}},
        "ttlMs" => @static_ttl_ms,
        "cacheScope" => "public"
      })

    call_results =
      per_server(
        opts,
        :call_results_by_server,
        server_name,
        Keyword.get(opts, :call_results, %{})
      )

    request_errors =
      per_server(
        opts,
        :request_errors_by_server,
        server_name,
        Keyword.get(opts, :request_errors, %{})
      )

    test_pid = Keyword.get(opts, :test_pid)

    state = %{
      server_name: server_name,
      owner: owner,
      owner_ref: owner_ref,
      tools: tools,
      discover_result: discover_result,
      list_results: Keyword.get(opts, :list_results, %{}),
      call_results: call_results,
      request_errors: request_errors,
      test_pid: test_pid
    }

    maybe_report(state, {:mcp_transport_started, self()})
    maybe_report(state, {:mcp_transport_started, server_name, self()})
    {:ok, state}
  end

  @impl GenServer
  @spec handle_call(term(), GenServer.from(), state()) ::
          {:reply, term(), state()} | {:stop, :normal, :ok, state()}
  def handle_call(
        {:request, %{"method" => method, "params" => params} = message, timeout},
        _from,
        state
      ) do
    maybe_report(state, {:mcp_request, message})
    maybe_report(state, {:mcp_request, state.server_name, message})
    {:reply, request_reply(method, params, state, timeout), state}
  end

  def handle_call({:replace_list_results, results}, _from, state) do
    {:reply, :ok, %{state | list_results: results}}
  end

  def handle_call(:crash, _from, state) do
    send(state.owner, {:mcp_fake_transport_exit, self(), :boom})
    {:reply, :ok, state}
  end

  def handle_call(:stop, _from, state) do
    maybe_report(state, {:mcp_transport_stopped, self()})
    maybe_report(state, {:mcp_transport_stopped, state.server_name, self()})
    {:stop, :normal, :ok, state}
  end

  @impl GenServer
  @spec handle_info(term(), state()) :: {:stop, :normal, state()}
  def handle_info(
        {:DOWN, ref, :process, owner, _reason},
        %{owner: owner, owner_ref: ref} = state
      ),
      do: {:stop, :normal, state}

  defp request_reply("server/discover", _params, state, timeout) do
    case Map.fetch(state.request_errors, "server/discover") do
      {:ok, reason} -> {:error, reason}
      :error -> result_reply(state.discover_result, timeout)
    end
  end

  defp request_reply("tools/list", params, state, timeout) do
    case Map.fetch(state.request_errors, "tools/list") do
      {:ok, reason} ->
        {:error, reason}

      :error ->
        result =
          Map.get_lazy(state.list_results, params["cursor"], fn ->
            %{
              "resultType" => "complete",
              "tools" => state.tools,
              "ttlMs" => @static_ttl_ms,
              "cacheScope" => "public"
            }
          end)

        result_reply(result, timeout)
    end
  end

  defp request_reply("tools/call", %{"name" => name, "arguments" => args}, state, _timeout) do
    maybe_report(state, {:mcp_tool_call, name, args})
    maybe_report(state, {:mcp_tool_call, state.server_name, name, args})

    case Map.fetch(state.request_errors, name) do
      {:ok, reason} ->
        {:error, reason}

      :error ->
        result =
          Map.get_lazy(state.call_results, name, fn ->
            %{
              "resultType" => "complete",
              "content" => [%{"type" => "text", "text" => "called #{name}"}]
            }
          end)

        {:ok, result}
    end
  end

  defp request_reply(_method, _params, _state, _timeout),
    do: {:error, %{"code" => -32601, "message" => "Method not found"}}

  defp result_reply(reply, timeout) when is_function(reply, 1), do: reply.(timeout)
  defp result_reply(result, _timeout), do: {:ok, result}

  defp per_server(opts, key, server_name, default) do
    case Keyword.get(opts, key) do
      values when is_map(values) -> Map.get(values, server_name, default)
      _other -> default
    end
  end

  defp maybe_report(%{test_pid: nil}, _message), do: :ok
  defp maybe_report(%{test_pid: test_pid}, message), do: send(test_pid, message)

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
