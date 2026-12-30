defmodule Drive.MCP do
  @moduledoc "The driver exposes tools over stdio without loading the application or starting Mix."
  alias Drive.Actions
  alias Minga.MCP.Protocol

  @server_info %{"name" => "minga-drive", "version" => "1"}
  @cache %{"ttlMs" => 300_000, "cacheScope" => "public"}
  @limit 16

  @spec serve(Enumerable.t(), (map() -> term()), (String.t(), map() -> map()), (-> :ok)) :: :ok
  def serve(lines, write, call, close) do
    owner = self()
    catalog = Actions.tools()

    state = %{
      writer: spawn_link(fn -> write_loop(owner, write) end),
      queued: 0,
      call: call,
      close: close,
      catalog: catalog,
      names: MapSet.new(catalog, & &1["name"]),
      pending: %{},
      ids: %{},
      eof: false
    }

    # Read at most one line ahead, even if the peer stops consuming replies.
    reader =
      spawn_link(fn ->
        Enum.each(lines, fn line ->
          send(owner, {:line, self(), line})

          receive do
            :next -> :ok
          end
        end)

        send(owner, :eof)
      end)

    try do
      loop(state)
    after
      Process.unlink(reader)
      Process.exit(reader, :kill)
      Process.unlink(state.writer)
      Process.exit(state.writer, :kill)
    end
  end

  defp write_loop(owner, write) do
    receive do
      {:write, reply} ->
        case write.(reply) do
          {:error, reason} -> send(owner, {:output_error, reason})
          _ -> send(owner, :written)
        end

        write_loop(owner, write)
    end
  end

  defp loop(%{eof: true, pending: pending, queued: 0}) when map_size(pending) == 0, do: :ok

  defp loop(state) do
    receive do
      {:line, reader, line} ->
        next = accept(line, state)
        send(reader, :next)
        loop(next)

      :written ->
        loop(%{state | queued: state.queued - 1})

      {:output_error, reason} ->
        raise "MCP output failed: #{inspect(reason)}"

      :eof ->
        state.close.()
        loop(%{state | eof: true})

      {ref, reply} when is_reference(ref) and is_map_key(state.pending, ref) ->
        Process.demonitor(ref, [:flush])
        loop(finish(state, ref, reply))

      {:DOWN, ref, :process, _pid, _reason} when is_map_key(state.pending, ref) ->
        id = state.pending[ref]
        loop(finish(state, ref, Protocol.error(id, -32_603, "Driver task stopped")))
    end
  end

  defp finish(state, ref, reply) do
    {id, pending} = Map.pop!(state.pending, ref)

    if state.ids[id] == ref do
      emit(%{state | pending: pending, ids: Map.delete(state.ids, id)}, reply)
    else
      %{state | pending: pending}
    end
  end

  defp accept(line, state) do
    case JSON.decode(line) do
      {:ok, message} ->
        dispatch(Protocol.validate_request(message), state)

      {:error, _reason} ->
        if String.trim(line) == "",
          do: state,
          else: emit(state, Protocol.error(nil, -32_700, "Parse error"))
    end
  end

  defp dispatch(:ignore, state), do: state
  defp dispatch({:error, error}, state), do: emit(state, error)

  # Input already sent to an app cannot be undone. The cancelled worker still counts against the limit until it finishes.
  defp dispatch({:cancel, id}, state), do: %{state | ids: Map.delete(state.ids, id)}

  defp dispatch({:request, id, _, _}, state) when is_map_key(state.ids, id),
    do: emit(state, Protocol.error(id, -32_600, "Request ID already in use"))

  defp dispatch({:request, id, "server/discover", _}, state) do
    discovery =
      Map.merge(@cache, %{
        "supportedVersions" => [Protocol.version()],
        "capabilities" => %{"tools" => %{}},
        "instructions" => Actions.instructions()
      })

    emit(state, Protocol.result(id, discovery, @server_info))
  end

  defp dispatch({:request, id, "tools/list", %{"cursor" => _}}, state),
    do: emit(state, Protocol.error(id, -32_602, "Invalid tools/list cursor"))

  defp dispatch({:request, id, "tools/list", _}, state),
    do: emit(state, Protocol.result(id, Map.put(@cache, "tools", state.catalog), @server_info))

  defp dispatch({:request, id, "tools/call", params}, state) do
    name = params["name"]
    args = Map.get(params, "arguments", %{})

    cond do
      not MapSet.member?(state.names, name) ->
        emit(state, Protocol.error(id, -32_602, "Unknown tool"))

      not is_map(args) ->
        emit(state, Protocol.error(id, -32_602, "arguments must be an object"))

      map_size(state.pending) >= @limit ->
        emit(state, Protocol.error(id, 1, "Server busy: too many tool calls in flight"))

      true ->
        start_call(state, id, name, args)
    end
  end

  defp dispatch({:request, id, _, _}, state),
    do:
      emit(state, Protocol.error(id, -32_601, "Method not found. Use MCP #{Protocol.version()}"))

  defp start_call(%{call: call} = state, id, name, args) do
    Actions.validate!(name, args)
    task = Task.async(fn -> execute(call, id, name, args) end)

    %{
      state
      | pending: Map.put(state.pending, task.ref, id),
        ids: Map.put(state.ids, id, task.ref)
    }
  rescue
    error in ArgumentError -> emit(state, tool_failure(id, error))
  end

  defp execute(call, id, name, args) do
    Protocol.result(id, call.(name, args), @server_info)
  rescue
    error in [ArgumentError, RuntimeError, File.Error, File.CopyError] -> tool_failure(id, error)
    error -> Protocol.error(id, -32_603, Exception.message(error))
  catch
    :exit, _reason -> Protocol.error(id, -32_603, "Driver process stopped")
  end

  defp tool_failure(id, exception) do
    result = Actions.reply(%{"ok" => false, "error" => Exception.message(exception)})
    Protocol.result(id, result, @server_info)
  end

  # Keep the control loop responsive to cancellation even when stdout is full. Disconnect a peer that never drains replies instead of retaining unbounded screenshots.
  defp emit(%{queued: queued}, _) when queued >= @limit * 2,
    do: raise("MCP output queue is full")

  defp emit(state, message) do
    send(state.writer, {:write, message})
    %{state | queued: state.queued + 1}
  end
end
