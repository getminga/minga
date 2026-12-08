defmodule MingaEditor.Effects.UpdateCheck do
  @moduledoc """
  Schedules and applies the background Minga release update check after editor startup.
  """

  @behaviour MingaEditor.Effect

  alias Minga.UpdateCheck
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.State, as: EditorState

  @enforce_keys [:current_version, :backend]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          current_version: String.t(),
          backend: EditorState.backend()
        }

  @request_timeout_ms 10_000

  @doc """
  Schedules one background release update check when the editor runs an enabled installed build.
  """
  @spec schedule(EditorState.t(), keyword()) :: EditorState.t()
  def schedule(state, opts \\ [])

  def schedule(%EditorState{effect_scheduler: nil} = state, _opts), do: state

  def schedule(%EditorState{frontend: %{backend: :headless}} = state, _opts), do: state

  def schedule(%EditorState{} = state, opts) do
    gate_opts =
      Keyword.put_new(opts, :options_server, state.interaction.options_server)

    if UpdateCheck.enabled?(gate_opts) do
      effect = %__MODULE__{
        current_version: Keyword.get_lazy(opts, :current_version, &Minga.version/0),
        backend: state.frontend.backend
      }

      request =
        Request.new(
          effect,
          :release_update_check,
          Policy.latest_wins(),
          timeout_ms: @request_timeout_ms
        )

      _admitted = EffectScheduler.schedule(state.effect_scheduler, request)
      state
    else
      state
    end
  catch
    :exit, _reason -> state
  end

  @impl true
  @spec run(t()) :: {:ok, {:update_available, UpdateCheck.update_info()} | :no_update}
  def run(%__MODULE__{current_version: current_version, backend: backend}) do
    case UpdateCheck.check(current_version: current_version, backend: backend) do
      {:update_available, info} -> {:ok, {:update_available, info}}
      _other -> {:ok, :no_update}
    end
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(state, %Outcome{value: {:completed, {:update_available, info}}} = outcome) do
    {Notifications.release_update_available(state, info), outcome}
  end

  def apply(state, %Outcome{} = outcome), do: {state, outcome}

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {:completed, {:update_available, _info}}}), do: true
  def render?(%Outcome{}), do: false
end
