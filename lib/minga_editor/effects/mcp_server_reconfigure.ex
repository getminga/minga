defmodule MingaEditor.Effects.McpServerReconfigure do
  @moduledoc """
  Starts, restarts or stops the generation's BEAM MCP server to match the `:mcp_server` option, off the Editor process.

  The MCP server calls back into the Editor while it starts, so the change runs under the Editor's effect scheduler. One reconfiguration runs at a time and at most one waits behind it, and a newer request replaces the waiting one. The worker reads the option when it runs, not when it was requested, so the server ends in the mode the option has after the last change, whatever order the changes came in. Concurrent workers could otherwise finish out of order and leave the server running after the option turned it off.

  The mode comes from `Minga.CLI.runtime_mcp_server/1`: the configured option, or `:off` under `--minimal`. A `--mcp-server` launch flag sets only the startup mode; a later reload or Settings change applies the option. A server already live in that mode is left alone, so a reload that keeps the setting does not rotate its token.

  If the change cannot be scheduled or fails while the mode is `:off`, the Editor revokes the running server directly, as `:mcp-stop` does, so a failure never leaves access open that the config closed.
  """

  @behaviour MingaEditor.Effect

  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.GenerationSupervisor
  alias MingaEditor.MCP.Server
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Session, as: SessionState

  @resource :mcp_server_reconfigure

  @enforce_keys [:generation, :options_server]
  defstruct [:generation, :options_server, server_opts: []]

  @type t :: %__MODULE__{
          generation: Supervisor.supervisor(),
          options_server: Minga.Config.Options.server(),
          server_opts: keyword()
        }

  @doc """
  Builds the coalescing request that brings `generation`'s MCP server to the mode the options server holds.

  `server_opts` go to a server it starts, as in `MingaEditor.GenerationSupervisor.ensure_mcp_server/3`.
  """
  @spec request(Supervisor.supervisor(), Minga.Config.Options.server(), keyword()) :: Request.t()
  def request(generation, options_server, server_opts \\ []) when is_list(server_opts) do
    effect = %__MODULE__{
      generation: generation,
      options_server: options_server,
      server_opts: server_opts
    }

    Request.new(effect, @resource, Policy.coalescing(1))
  end

  @doc "Schedules a reconfiguration of the named Editor generation's MCP server to the Editor's `:mcp_server` option."
  @spec schedule(EditorState.t()) :: EditorState.t()
  def schedule(%EditorState{effect_scheduler: nil} = state), do: state

  def schedule(%EditorState{} = state) do
    # An Editor outside the named generation, such as a test's, has no MCP server to reconfigure.
    if Process.whereis(GenerationSupervisor) do
      request = request(GenerationSupervisor, state.interaction.options_server)

      case EffectScheduler.schedule(state.effect_scheduler, request) do
        {:ok, _request_id, _disposition} -> state
        {:error, reason} -> fail(state, reason)
      end
    else
      state
    end
  catch
    :exit, reason -> fail(state, reason)
  end

  @doc "Returns the live MCP mode (`:off` when no server is running) for `generation`."
  @spec live_mode(Supervisor.supervisor()) :: Minga.CLI.mcp_server_mode()
  def live_mode(generation \\ GenerationSupervisor) do
    GenerationSupervisor.live_mcp_mode(generation) || :off
  catch
    :exit, _reason -> :off
  end

  @doc "Reconfigures `generation`'s MCP server synchronously to `mode` and confirms the effective live mode."
  @spec reconfigure_mode(Supervisor.supervisor(), Minga.CLI.mcp_server_mode(), keyword()) ::
          {:ok, Minga.CLI.mcp_server_mode()} | {:error, term()}
  def reconfigure_mode(generation \\ GenerationSupervisor, mode, server_opts \\ [])
      when mode in [:off, :read_only, :sessions] and is_list(server_opts) do
    if Process.whereis(generation) do
      case GenerationSupervisor.ensure_mcp_server(generation, mode, server_opts) do
        :ok -> {:ok, live_mode(generation)}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :not_running}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "Stops the generation's MCP endpoint immediately so a failed reduction never leaves broader access open."
  @spec stop_endpoint(Supervisor.supervisor()) :: :ok
  def stop_endpoint(generation \\ GenerationSupervisor) do
    if Process.whereis(generation) do
      _ = GenerationSupervisor.reconfigure_mcp_server(generation, :off)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  @impl true
  @spec run(t()) :: {:ok, Minga.CLI.mcp_server_mode()} | {:error, term()}
  def run(%__MODULE__{} = effect) do
    mode = Minga.CLI.runtime_mcp_server(effect.options_server)

    case GenerationSupervisor.ensure_mcp_server(effect.generation, mode, effect.server_opts) do
      :ok -> {:ok, mode}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(%EditorState{} = state, %Outcome{value: {:failed, reason}} = outcome) do
    {fail(state, reason), outcome}
  end

  def apply(%EditorState{} = state, %Outcome{} = outcome), do: {state, outcome}

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{}), do: false

  @spec fail(EditorState.t(), term()) :: EditorState.t()
  defp fail(state, reason) do
    Minga.Log.warning(:editor, "MCP server reconfiguration failed: #{inspect(reason)}")

    if Minga.CLI.runtime_mcp_server(state.interaction.options_server) == :off,
      do: revoke(state),
      else: state
  end

  # Closes the listener and invalidates the token without the generation supervisor, as `:mcp-stop` does.
  @spec revoke(EditorState.t()) :: EditorState.t()
  defp revoke(state) do
    case SessionState.mcp_server(state.session) do
      %{pid: pid} when is_pid(pid) ->
        :ok = Server.stop_endpoint(pid)
        EditorState.clear_mcp_server(state)

      nil ->
        state
    end
  end
end
