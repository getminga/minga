defmodule MingaEditor.Effects.McpServerReconfigure do
  @moduledoc """
  Starts, restarts or stops the generation's BEAM MCP server to match the `:mcp_server` option, off the Editor process.

  The MCP server calls back into the Editor while it starts, so the change runs under the Editor's effect scheduler. One reconfiguration runs at a time and at most one waits behind it, and a newer request replaces the waiting one. The worker reads the option when it runs, not when it was requested, so the server ends in the mode the option has after the last change, whatever order the changes came in. Concurrent workers could otherwise finish out of order and leave the server running after the option turned it off.

  The mode comes from `Minga.CLI.runtime_mcp_server/1`, so `--minimal` keeps the server off.
  """

  @behaviour MingaEditor.Effect

  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.GenerationSupervisor
  alias MingaEditor.State, as: EditorState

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

  `server_opts` go to a server it starts, as in `MingaEditor.GenerationSupervisor.reconfigure_mcp_server/3`.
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
        {:error, reason} -> warn(state, reason)
      end
    else
      state
    end
  catch
    :exit, reason -> warn(state, reason)
  end

  @impl true
  @spec run(t()) :: {:ok, Minga.CLI.mcp_server_mode()} | {:error, term()}
  def run(%__MODULE__{} = effect) do
    mode = Minga.CLI.runtime_mcp_server(effect.options_server)

    case GenerationSupervisor.reconfigure_mcp_server(effect.generation, mode, effect.server_opts) do
      :ok -> {:ok, mode}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(%EditorState{} = state, %Outcome{value: {:failed, reason}} = outcome) do
    {warn(state, reason), outcome}
  end

  def apply(%EditorState{} = state, %Outcome{} = outcome), do: {state, outcome}

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{}), do: false

  @spec warn(EditorState.t(), term()) :: EditorState.t()
  defp warn(state, reason) do
    Minga.Log.warning(:editor, "MCP server reconfiguration failed: #{inspect(reason)}")
    state
  end
end
