defmodule Drive.TargetDiscovery.Client do
  @moduledoc false
  use GenServer

  alias Drive.TargetDiscovery.{Command, Evaluator}
  alias Minga.MCP.Protocol

  @client_info %{"name" => "target-discovery-bench", "version" => "1"}
  @shutdown_timeout 75_000

  @spec with_driver(Path.t(), Path.t(), (pid(), map(), map() -> result)) :: result
        when result: var
  def with_driver(checkout, out, fun) do
    with_command(
      Path.join(checkout, "scripts/minga-drive"),
      ["mcp", "--no-build", "--out", Path.join(out, "drive")],
      checkout,
      Path.join(out, "server.log"),
      fun
    )
  end

  @spec with_command(Path.t(), [String.t()], Path.t(), Path.t(), (pid(), map(), map() -> result)) ::
          result
        when result: var
  def with_command(executable, args, cwd, log, fun) do
    Command.with_temp_dir(fn working ->
      case GenServer.start_link(
             __MODULE__,
             {executable, args, cwd, log, Path.join(working, "stdin")}
           ) do
        {:ok, client} ->
          try do
            discovery = result!(client, "server/discover")

            unless Protocol.version() in discovery["supportedVersions"],
              do: raise(RuntimeError, "minga-drive must support MCP #{Protocol.version()}")

            fun.(client, discovery, result!(client, "tools/list"))
          after
            case GenServer.call(client, :close, :infinity) do
              :ok -> :ok
              {:error, reason} -> raise RuntimeError, reason
            end
          end

        {:error, reason} ->
          raise RuntimeError, "Could not start minga-drive MCP: #{Exception.format_exit(reason)}"
      end
    end)
  end

  @spec call(pid(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def call(client, name, args \\ %{}) do
    with {:ok, reply} <- rpc(client, "tools/call", %{"name" => name, "arguments" => args}) do
      case Evaluator.error_text(reply) do
        nil -> {:ok, reply["result"]["structuredContent"]}
        error -> {:error, "#{name}: #{error}"}
      end
    end
  end

  @spec call!(pid(), String.t(), map()) :: map()
  def call!(client, name, args \\ %{}) do
    case call(client, name, args) do
      {:ok, payload} -> payload
      {:error, reason} -> raise RuntimeError, reason
    end
  end

  @spec request(pid(), String.t(), map()) :: {:ok, pos_integer()} | {:error, String.t()}
  def request(client, method, params),
    do: GenServer.call(client, {:request, method, params}, :infinity)

  @spec cancel(pid(), pos_integer()) :: :ok
  def cancel(client, id), do: GenServer.call(client, {:cancel, id}, :infinity)

  defp result!(client, method) do
    case rpc(client, method, %{}) do
      {:ok, reply} ->
        if error = Evaluator.error_text(reply), do: raise(RuntimeError, "#{method}: #{error}")
        reply["result"]

      {:error, reason} ->
        raise RuntimeError, "#{method}: #{reason}"
    end
  end

  defp rpc(client, method, params) do
    with {:ok, id} <- request(client, method, params) do
      receive do
        {:target_discovery_mcp, ^client, ^id, reply} -> reply
      end
    end
  end

  @impl GenServer
  def init({executable, args, cwd, log, path}) do
    input = Command.input!(path)
    port = Command.open(executable, args, cwd, stdin: path, stderr: log, line: 65_536)

    {:ok,
     %{
       input: input,
       port: port,
       chunks: [],
       sequence: 0,
       pending: %{},
       failure: nil,
       shutdown: nil
     }}
  end

  @impl GenServer
  def handle_call({:request, method, params}, {caller, _tag}, %{failure: nil} = state) do
    id = state.sequence + 1

    case write(state.input, Protocol.request(id, method, params, @client_info)) do
      :ok ->
        {:reply, {:ok, id}, %{state | sequence: id, pending: Map.put(state.pending, id, caller)}}

      {:error, reason} ->
        {:reply, {:error, reason}, fail(state, reason)}
    end
  end

  def handle_call({:request, _method, _params}, _from, state),
    do: {:reply, {:error, state.failure}, state}

  def handle_call({:cancel, id}, _from, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        {:reply, :ok, state}

      {_caller, pending} ->
        state = %{state | pending: pending}

        case write(state.input, Protocol.cancel(id)) do
          :ok -> {:reply, :ok, state}
          {:error, reason} -> {:reply, :ok, fail(state, reason)}
        end
    end
  end

  def handle_call(:close, _from, %{port: nil} = state), do: {:stop, :normal, :ok, state}

  def handle_call(:close, from, state) do
    :ok = :file.close(state.input)
    timer = Process.send_after(self(), :terminate_driver, @shutdown_timeout)
    state = fail(state, "minga-drive MCP is closing")
    {:noreply, %{state | input: nil, shutdown: {from, timer}}}
  end

  @impl GenServer
  def handle_info({port, {:data, _data}}, %{port: port, failure: failure} = state)
      when failure != nil,
      do: {:noreply, state}

  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state),
    do: {:noreply, %{state | chunks: [chunk | state.chunks]}}

  def handle_info({port, {:data, {:eol, line}}}, %{port: port} = state) do
    line =
      if state.chunks == [],
        do: line,
        else: state.chunks |> Enum.reverse([line]) |> IO.iodata_to_binary()

    {:noreply, receive_reply(line, %{state | chunks: []})}
  end

  def handle_info({port, {:exit_status, _status}}, %{port: port, shutdown: {from, timer}} = state) do
    Process.cancel_timer(timer)
    GenServer.reply(from, :ok)
    {:stop, :normal, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    :ok = :file.close(state.input)

    {:noreply,
     fail(%{state | port: nil, input: nil}, "minga-drive MCP exited (status #{status})")}
  end

  def handle_info(:terminate_driver, state), do: signal_driver(state, "-TERM", :kill_driver)
  def handle_info(:kill_driver, state), do: signal_driver(state, "-KILL", :driver_shutdown_failed)

  def handle_info(:driver_shutdown_failed, %{shutdown: {from, _timer}} = state) do
    GenServer.reply(from, {:error, "minga-drive MCP did not exit"})
    {:stop, :normal, state}
  end

  defp signal_driver(%{shutdown: {from, _timer}} = state, signal, next) do
    Command.signal(state.port, signal)
    timer = Process.send_after(self(), next, @shutdown_timeout)
    {:noreply, %{state | shutdown: {from, timer}}}
  end

  defp write(input, message) do
    case :file.write(input, [JSON.encode_to_iodata!(message), ?\n]) do
      :ok -> :ok
      {:error, reason} -> {:error, "Could not send MCP request: #{:file.format_error(reason)}"}
    end
  end

  defp receive_reply(line, state) do
    case JSON.decode(line) do
      {:ok, %{"id" => id} = reply} when is_integer(id) and id > 0 and id <= state.sequence ->
        case Map.pop(state.pending, id) do
          {nil, _pending} ->
            state

          {caller, pending} ->
            send(caller, {:target_discovery_mcp, self(), id, complete_reply(reply)})
            %{state | pending: pending}
        end

      {:ok, reply} when is_map(reply) ->
        fail(state, "Unexpected minga-drive MCP reply ID: #{inspect(reply["id"])}")

      {:ok, _reply} ->
        fail(state, "Expected an MCP response object")

      {:error, reason} ->
        fail(state, "Invalid minga-drive MCP JSON: #{inspect(reason)}")
    end
  end

  defp complete_reply(%{"error" => _} = reply), do: {:ok, reply}
  defp complete_reply(%{"result" => %{"resultType" => "complete"}} = reply), do: {:ok, reply}

  defp complete_reply(_reply),
    do: {:error, "Expected a complete MCP #{Protocol.version()} result"}

  defp fail(state, reason) do
    Enum.each(state.pending, fn {id, caller} ->
      send(caller, {:target_discovery_mcp, self(), id, {:error, reason}})
    end)

    %{state | failure: reason, pending: %{}, chunks: []}
  end
end
