defmodule MingaEditor.TaskMCP do
  @moduledoc "Opt-in source-launch Unix socket for submitting and reading editor tasks."

  use GenServer

  alias Minga.LocalEndpoint
  alias MingaAgent.WorkingFolder
  alias MingaEditor.GenerationSupervisor

  @max_frame 131_072
  @timeout 2_000

  @type state :: %{endpoint: LocalEndpoint.t(), acceptor: pid(), task_supervisor: pid()}
  @type identity :: %{checkout: String.t(), generation: String.t(), token: String.t()}

  @spec start_link({pid(), Minga.CLI.task_mcp_launch()}) :: GenServer.on_start()
  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  @spec init({pid(), Minga.CLI.task_mcp_launch()}) ::
          {:ok, nil, {:continue, {pid(), Minga.CLI.task_mcp_launch()}}}
  def init(args) do
    Process.flag(:trap_exit, true)
    {:ok, nil, {:continue, args}}
  end

  # After the child has acknowledged startup, the parent can answer which_children.
  # Resolve the PID once from this supervisor; never resolve a registered/latest Editor.
  @impl true
  @spec handle_continue({pid(), Minga.CLI.task_mcp_launch()}, nil) ::
          {:noreply, state()} | {:stop, :normal, nil}
  def handle_continue({generation, launch}, nil) do
    with {:ok, editor} <- GenerationSupervisor.editor_owner(generation),
         {:ok, endpoint, identity} <- open(launch),
         {:ok, task_supervisor} <- Task.Supervisor.start_link() do
      Process.monitor(editor)

      acceptor =
        LocalEndpoint.start_acceptor(
          endpoint,
          task_supervisor,
          fn client -> serve(client, editor, launch.selection, identity) end
        )

      send(editor, {:task_mcp_ready, endpoint.descriptor_path})
      {:noreply, %{endpoint: endpoint, acceptor: acceptor, task_supervisor: task_supervisor}}
    else
      {:error, _reason} ->
        Minga.Log.warning(:agent, "Task MCP could not open its private launch socket.")
        {:stop, :normal, nil}
    end
  end

  @doc false
  @spec child_spec({pid(), Minga.CLI.task_mcp_launch()}) :: Supervisor.child_spec()
  def child_spec(args),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [args]}, restart: :transient}

  @impl true
  @spec handle_info(term(), state()) :: {:stop, :normal, state()}
  def handle_info({:DOWN, _, :process, _, _}, state), do: {:stop, :normal, state}
  def handle_info({:EXIT, _, _}, state), do: {:stop, :normal, state}

  @impl true
  @spec terminate(term(), state() | nil) :: :ok
  def terminate(_reason, nil), do: :ok

  def terminate(_reason, state) do
    LocalEndpoint.close(state.endpoint)
    :ok
  end

  @spec open(Minga.CLI.task_mcp_launch()) ::
          {:ok, LocalEndpoint.t(), identity()} | {:error, term()}
  defp open(launch) do
    generation = LocalEndpoint.random_secret(16)
    socket = Path.join(launch.runtime, generation <> ".sock")
    descriptor = Path.join(launch.runtime, generation <> ".json")

    identity = %{
      checkout: launch.root,
      generation: generation,
      token: LocalEndpoint.random_secret(32)
    }

    contents = Map.merge(identity, %{version: 1, socket: socket})

    with {:ok, endpoint} <-
           LocalEndpoint.open(
             runtime_dir: launch.runtime,
             euid: launch.uid,
             socket_path: socket,
             descriptor_path: descriptor,
             descriptor: contents,
             generation: {"generation", generation},
             max_frame: @max_frame,
             backlog: 16,
             socket_opts: [send_timeout: @timeout, send_timeout_close: true]
           ) do
      {:ok, endpoint, identity}
    end
  end

  @spec serve(port(), pid(), WorkingFolder.launch_selection(), identity()) ::
          :ok | {:error, term()}
  defp serve(client, editor, selection, identity) do
    with {:ok, payload} <- :gen_tcp.recv(client, 0, @timeout) do
      response =
        with {:ok, request} <- JSON.decode(payload),
             :ok <- authenticate(request, identity) do
          dispatch(request, editor, selection)
        else
          {:error, reason} when is_atom(reason) -> {:error, reason}
          _malformed -> {:error, :invalid_request}
        end

      reply =
        case response do
          {:ok, result} -> %{result: result}
          {:error, reason} -> %{error: reason}
        end

      :gen_tcp.send(client, JSON.encode!(reply))
    end
  end

  @spec authenticate(term(), identity()) :: :ok | {:error, atom()}
  defp authenticate(%{"token" => token, "generation" => generation, "checkout" => root}, identity)
       when is_binary(token) and byte_size(token) == 43 do
    cond do
      not :crypto.hash_equals(token, identity.token) -> {:error, :invalid_token}
      generation != identity.generation -> {:error, :generation_mismatch}
      root != identity.checkout -> {:error, :checkout_mismatch}
      true -> :ok
    end
  end

  defp authenticate(_request, _identity), do: {:error, :invalid_token}

  @spec dispatch(map(), pid(), WorkingFolder.launch_selection()) ::
          {:ok, map()} | {:error, atom()}
  defp dispatch(
         %{"op" => "submit_task", "goal" => goal, "submission_id" => id} = request,
         editor,
         selection
       )
       when map_size(request) == 6 do
    deadline = System.monotonic_time(:millisecond) + 5_000
    call_editor(editor, {:task_mcp_submit, selection, goal, id, deadline}, :submission_unknown)
  end

  defp dispatch(%{"op" => "read_task", "handle" => handle} = request, editor, _selection)
       when map_size(request) == 5 and is_binary(handle) and byte_size(handle) == 32,
       do: call_editor(editor, {:task_mcp_read, handle}, :editor_unavailable)

  defp dispatch(%{"op" => "read_task"} = request, _editor, _selection)
       when map_size(request) == 5,
       do: {:error, :unknown_or_expired}

  defp dispatch(%{"op" => op}, _editor, _selection) when op in ["submit_task", "read_task"],
    do: {:error, :invalid_arguments}

  defp dispatch(_request, _editor, _selection), do: {:error, :unsupported_operation}

  @spec call_editor(pid(), term(), atom()) :: {:ok, map()} | {:error, atom()}
  defp call_editor(editor, message, lost_reply) do
    GenServer.call(editor, message, 5_000)
  catch
    :exit, {:noproc, _call} -> {:error, :editor_unavailable}
    :exit, _reason -> {:error, lost_reply}
  end
end
