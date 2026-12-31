defmodule Minga.MCP.Client do
  @moduledoc """
  Owns one MCP connection and its expiring tool catalog. The caller owns the client lifetime and decides how to present the server's tools.
  """

  use GenServer

  alias Minga.MCP.Endpoint
  alias Minga.MCP.Protocol
  alias Minga.MCP.Response
  alias Minga.MCP.StdioTransport
  alias Minga.MCP.Tool

  @default_timeout 5_000
  @protocol_version Protocol.version()
  @max_tool_pages 256
  @validation_timeout 1_000
  @validation_heap_words 2_000_000

  @typep catalog :: %{tools: [Tool.t()], expires_at: integer()}
  @typep deadline :: integer() | :infinity
  @typep catalog_result :: {:ok, state()} | {:error, term(), state()}
  @typep cursors :: %{optional(String.t()) => true}

  @enforce_keys [
    :endpoint,
    :transport_mod,
    :transport,
    :catalog,
    :next_id,
    :notify_pid,
    :alive,
    :request_timeout,
    :client_info,
    :monotonic_ms
  ]
  defstruct [
    :endpoint,
    :transport_mod,
    :transport,
    :catalog,
    :next_id,
    :notify_pid,
    :alive,
    :request_timeout,
    :client_info,
    :monotonic_ms
  ]

  @typedoc "Client process state."
  @type state :: %__MODULE__{
          endpoint: Endpoint.t(),
          transport_mod: module(),
          transport: term(),
          catalog: :unsupported | catalog(),
          next_id: pos_integer(),
          notify_pid: pid() | nil,
          alive: boolean(),
          request_timeout: timeout(),
          client_info: map() | nil,
          monotonic_ms: (-> integer())
        }

  @doc "Starts a linked MCP client and discovers its tools before returning."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Starts an unlinked MCP client and discovers its tools before returning."
  @spec start(keyword()) :: GenServer.on_start()
  def start(opts) do
    GenServer.start(__MODULE__, opts)
  end

  @doc "Returns the server's tool definitions, refreshing an expired catalog."
  @spec list_tools(GenServer.server()) :: {:ok, [Tool.t()]} | {:error, term()}
  def list_tools(client), do: safe_call(client, :list_tools)

  @doc "Calls an MCP tool by its original server-declared name."
  @spec call_tool(GenServer.server(), String.t(), map()) :: {:ok, term()} | {:error, term()}
  def call_tool(client, original_name, args) when is_binary(original_name) and is_map(args) do
    safe_call(client, {:call_tool, original_name, args})
  end

  @impl GenServer
  @spec init(keyword()) :: {:ok, state()} | {:stop, term()}
  def init(opts) do
    case Keyword.get(opts, :endpoint) do
      %Endpoint{} = endpoint ->
        Process.flag(:trap_exit, true)
        transport_mod = Keyword.get(opts, :transport, StdioTransport)
        transport_opts = Keyword.get(opts, :transport_opts, [])

        state = %__MODULE__{
          endpoint: endpoint,
          transport_mod: transport_mod,
          transport: nil,
          catalog: :unsupported,
          next_id: 1,
          notify_pid: Keyword.get(opts, :notify_pid),
          alive: true,
          request_timeout: Keyword.get(opts, :request_timeout, @default_timeout),
          client_info: Keyword.get(opts, :client_info),
          monotonic_ms:
            Keyword.get(opts, :monotonic_ms, fn -> System.monotonic_time(:millisecond) end)
        }

        start_transport(state, transport_opts, deadline(state))

      _other ->
        {:stop, "MCP endpoint is required"}
    end
  end

  @impl GenServer
  @spec handle_call(term(), GenServer.from(), state()) :: {:reply, term(), state()}
  def handle_call(:list_tools, _from, %{alive: false} = state) do
    {:reply, {:error, unavailable_message(state)}, state}
  end

  def handle_call(:list_tools, _from, state) do
    case refresh_catalog(state) do
      {:ok, state} ->
        {:reply, {:ok, listed_tools(state.catalog)}, state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, maybe_mark_transport_down(state, reason)}
    end
  end

  def handle_call({:call_tool, _name, _args}, _from, %{alive: false} = state) do
    {:reply, {:error, unavailable_message(state)}, state}
  end

  def handle_call({:call_tool, _name, _args}, _from, %{catalog: :unsupported} = state) do
    {:reply, {:error, "MCP server #{state.endpoint.name} does not advertise tools"}, state}
  end

  def handle_call({:call_tool, name, args}, _from, state) do
    case refresh_catalog(state) do
      {:ok, state} ->
        tool = Enum.find(state.catalog.tools, &(&1.name == name))
        call_remote_tool(state, tool, name, args)

      {:error, reason, state} ->
        {:reply, {:error, reason}, maybe_mark_transport_down(state, reason)}
    end
  end

  @impl GenServer
  @spec handle_info(term(), state()) :: {:noreply, state()}
  def handle_info(_message, %{alive: false} = state), do: {:noreply, state}

  def handle_info(message, state) do
    case state.transport_mod.handle_transport_info(message, state.transport) do
      {:ok, transport} -> {:noreply, %{state | transport: transport}}
      {:down, reason} -> {:noreply, mark_transport_down(state, reason)}
    end
  end

  @impl GenServer
  @spec terminate(term(), state()) :: :ok
  def terminate(_reason, %{alive: false}), do: :ok
  def terminate(_reason, state), do: stop_transport(state.transport_mod, state.transport)

  @spec start_transport(state(), keyword(), deadline()) :: {:ok, state()} | {:stop, term()}
  defp start_transport(state, transport_opts, deadline) do
    with {:ok, transport} <- state.transport_mod.start(state.endpoint, self(), transport_opts),
         {:ok, state} <- discover(%{state | transport: transport}, deadline) do
      {:ok, state}
    else
      {:error, reason, state} ->
        stop_transport(state.transport_mod, state.transport)
        {:stop, startup_error(reason)}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @spec discover(state(), deadline()) :: catalog_result()
  defp discover(state, deadline) do
    with {:ok, result, _received_at, state} <-
           request_before(state, "server/discover", %{}, deadline),
         {:ok, capability} <- tag_error(Response.discover(result, @protocol_version), state) do
      case capability do
        :tools -> list_pages(state, %{}, %{}, {[], :infinity}, deadline)
        :no_tools -> {:ok, state}
      end
    end
  end

  # OTP logs init failures before the caller can redact them. Never forward a server's error text.
  @spec startup_error(term()) :: String.t() | atom()
  defp startup_error({:request_failed, "server/discover", reason}) do
    "MCP server/discover failed (requires #{@protocol_version}): #{request_diagnostic(reason)}"
  end

  defp startup_error({:request_failed, "tools/list", reason}) when is_atom(reason), do: reason

  defp startup_error({:request_failed, "tools/list", reason}),
    do: "MCP tools/list failed: #{request_diagnostic(reason)}"

  defp startup_error(local_reason), do: local_reason

  @spec request_diagnostic(term()) :: String.t()
  defp request_diagnostic(%{"code" => -32_022}), do: "Unsupported protocol version"
  defp request_diagnostic(%{"code" => -32_601}), do: "Method not found"
  defp request_diagnostic(%{"code" => code}) when is_integer(code), do: "JSON-RPC error #{code}"
  defp request_diagnostic(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp request_diagnostic(_reason), do: "transport error"

  @spec tag_error(:ok | {:ok, value} | {:error, term()}, state()) ::
          :ok | {:ok, value} | {:error, term(), state()}
        when value: term()
  defp tag_error(:ok, _state), do: :ok
  defp tag_error({:ok, _value} = ok, _state), do: ok
  defp tag_error({:error, reason}, state), do: {:error, reason, state}

  @spec refresh_catalog(state()) :: catalog_result()
  defp refresh_catalog(%{catalog: :unsupported} = state), do: {:ok, state}

  defp refresh_catalog(state) do
    now = state.monotonic_ms.()

    if now < state.catalog.expires_at do
      {:ok, state}
    else
      case list_pages(state, %{}, %{}, {[], :infinity}, deadline(state, now)) do
        {:error, {:request_failed, _method, reason}, state} -> {:error, reason, state}
        result -> result
      end
    end
  end

  @typep pages :: {[[term()]], deadline()}

  @spec list_pages(state(), map(), cursors(), pages(), deadline()) :: catalog_result()
  defp list_pages(state, params, seen, {pages, expires_at}, deadline) do
    with {:ok, result, received_at, state} <-
           request_before(state, "tools/list", params, deadline) do
      case Response.tools_page(result) do
        {:ok, tools, cursor, ttl} ->
          collected = {[tools | pages], min(expires_at, received_at + ttl)}
          collect_page(state, collected, cursor, seen, deadline)

        {:error, reason} ->
          {:error, reason, state}
      end
    end
  end

  @spec collect_page(state(), pages(), String.t() | nil, cursors(), deadline()) ::
          catalog_result()
  defp collect_page(state, {pages, expires_at}, nil, _seen, deadline) do
    definitions = :lists.append(Enum.reverse(pages))

    with {:ok, tools} <- Tool.from_list(definitions),
         :ok <- check_deadline(deadline, state.monotonic_ms.()) do
      {:ok, %{state | catalog: %{tools: tools, expires_at: expires_at}}}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp collect_page(state, _pages, cursor, seen, _deadline) when is_map_key(seen, cursor),
    do: {:error, "MCP tools/list returned a repeated nextCursor", state}

  defp collect_page(state, _pages, _cursor, seen, _deadline)
       when map_size(seen) >= @max_tool_pages - 1,
       do: {:error, "MCP tools/list exceeded #{@max_tool_pages} pages", state}

  defp collect_page(state, pages, cursor, seen, deadline) do
    list_pages(state, %{"cursor" => cursor}, Map.put(seen, cursor, true), pages, deadline)
  end

  @spec request_before(state(), String.t(), map(), deadline()) ::
          {:ok, map(), integer(), state()} | {:error, term(), state()}
  defp request_before(state, method, params, deadline) do
    case remaining_ms(deadline, state.monotonic_ms.()) do
      0 ->
        {:error, :timeout, state}

      remaining ->
        with {:ok, result, state} <- catalog_request(state, method, params, remaining),
             received_at = state.monotonic_ms.(),
             :ok <- tag_error(check_deadline(deadline, received_at), state) do
          {:ok, result, received_at, state}
        end
    end
  end

  @spec catalog_request(state(), String.t(), map(), timeout()) ::
          {:ok, map(), state()} | {:error, {:request_failed, String.t(), term()}, state()}
  defp catalog_request(state, method, params, timeout) do
    case send_request(state, method, params, timeout) do
      {:error, reason, state} -> {:error, {:request_failed, method, reason}, state}
      success -> success
    end
  end

  @spec deadline(state()) :: deadline()
  defp deadline(state), do: deadline(state, state.monotonic_ms.())

  @spec deadline(state(), integer()) :: deadline()
  defp deadline(%{request_timeout: :infinity}, _now), do: :infinity
  defp deadline(state, now), do: now + state.request_timeout

  @spec remaining_ms(deadline(), integer()) :: timeout()
  defp remaining_ms(:infinity, _now), do: :infinity
  defp remaining_ms(deadline, now), do: max(deadline - now, 0)

  @spec check_deadline(deadline(), integer()) :: :ok | {:error, :timeout}
  defp check_deadline(:infinity, _now), do: :ok
  defp check_deadline(deadline, now) when now < deadline, do: :ok
  defp check_deadline(_deadline, _now), do: {:error, :timeout}

  @spec send_request(state(), String.t(), map(), timeout()) ::
          {:ok, map(), state()} | {:error, term(), state()}
  defp send_request(state, method, params, timeout) do
    request = Protocol.request(state.next_id, method, params, state.client_info)

    state = %{state | next_id: state.next_id + 1}

    case state.transport_mod.request(state.transport, request, timeout) do
      {:ok, result, transport} -> {:ok, result, %{state | transport: transport}}
      {:error, reason, transport} -> {:error, reason, %{state | transport: transport}}
    end
  end

  @spec call_remote_tool(state(), Tool.t() | nil, String.t(), map()) :: {:reply, term(), state()}
  defp call_remote_tool(state, tool, name, args) do
    with :ok <- validate_tool_arguments(tool, args),
         params = %{"name" => name, "arguments" => args},
         {:ok, result, state} <- send_request(state, "tools/call", params, state.request_timeout) do
      {:reply, Response.tool_call(result, tool), state}
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, maybe_mark_transport_down(state, reason)}
    end
  end

  @spec validate_tool_arguments(Tool.t() | nil, map()) :: :ok | {:error, String.t()}
  defp validate_tool_arguments(nil, _args), do: :ok

  defp validate_tool_arguments(%Tool{input_validator: :limit}, _args),
    do: {:error, "MCP tool inputSchema exceeds the size or nesting limit"}

  defp validate_tool_arguments(%Tool{input_validator: validator}, args) do
    with :ok <- Tool.check_argument_size(args), do: run_validation(validator, args)
  end

  @spec run_validation(JSV.Root.t(), map()) :: :ok | {:error, String.t()}
  defp run_validation(validator, args) do
    # The client traps exits. Link so an in-flight validation also stops if the client is killed.
    pid =
      :erlang.spawn_opt(fn -> exit({:mcp_validation, validation_result(validator, args)}) end, [
        :link,
        {:max_heap_size, %{size: @validation_heap_words, kill: true, error_logger: false}}
      ])

    receive do
      {:EXIT, ^pid, {:mcp_validation, result}} ->
        result

      {:EXIT, ^pid, :killed} ->
        {:error, "MCP tool inputSchema validation exceeded its memory limit"}
    after
      @validation_timeout ->
        Process.unlink(pid)
        Process.exit(pid, :kill)

        receive do
          {:EXIT, ^pid, _reason} -> :ok
        after
          0 -> :ok
        end

        {:error, "MCP tool inputSchema validation timed out"}
    end
  end

  @spec validation_result(JSV.Root.t(), map()) :: :ok | {:error, String.t()}
  defp validation_result(validator, args) do
    Tool.validate_arguments(validator, args)
  rescue
    _error -> {:error, "MCP tool inputSchema could not be validated"}
  end

  @spec listed_tools(:unsupported | catalog()) :: [Tool.t()]
  defp listed_tools(:unsupported), do: []
  defp listed_tools(%{tools: tools}), do: tools

  @spec safe_call(GenServer.server(), term()) :: term()
  defp safe_call(client, message) do
    GenServer.call(client, message, :infinity)
  catch
    :exit, reason -> {:error, {:mcp_client_unavailable, reason}}
  end

  @spec stop_transport(module(), term()) :: :ok
  defp stop_transport(transport_mod, transport) do
    transport_mod.stop(transport)
    :ok
  catch
    :exit, _ -> :ok
  end

  @spec maybe_mark_transport_down(state(), term()) :: state()
  defp maybe_mark_transport_down(state, reason) do
    if transport_down_reason?(reason), do: mark_transport_down(state, reason), else: state
  end

  @spec mark_transport_down(state(), term()) :: state()
  defp mark_transport_down(state, reason) do
    stop_transport(state.transport_mod, state.transport)
    notify_down(state, reason)
    %{state | alive: false, transport: nil, catalog: :unsupported}
  end

  @spec transport_down_reason?(term()) :: boolean()
  defp transport_down_reason?({:exit_status, _status}), do: true
  defp transport_down_reason?({:port_exit, _reason}), do: true
  defp transport_down_reason?({:cancel_failed, _reason}), do: true
  defp transport_down_reason?({:invalid_json, _reason}), do: true
  defp transport_down_reason?(:invalid_mcp_message), do: true
  defp transport_down_reason?({:uncorrelated_rpc_error, _error}), do: true
  defp transport_down_reason?(:badarg), do: true
  defp transport_down_reason?(:closed), do: true
  defp transport_down_reason?(:noproc), do: true
  defp transport_down_reason?({:line_too_long, _bytes}), do: true
  defp transport_down_reason?(_reason), do: false

  @spec unavailable_message(state()) :: String.t()
  defp unavailable_message(state), do: "MCP server #{state.endpoint.name} is unavailable"

  @spec notify_down(state(), term()) :: :ok
  defp notify_down(%{notify_pid: nil}, _reason), do: :ok

  defp notify_down(state, reason) do
    send(state.notify_pid, {:mcp_client_down, self(), state.endpoint.name, reason})
    :ok
  end
end
