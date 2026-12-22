defmodule MingaEditor.Effects.ExtensionUpdateCheck do
  @moduledoc """
  Schedules and applies the background extension update check after editor startup.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Extension.UpdateCheck, as: ExtUpdateCheck
  alias Minga.UpdateCheck
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.State, as: EditorState

  @enforce_keys []
  defstruct opts: []

  @type t :: %__MODULE__{opts: keyword()}

  @request_timeout_ms 30_000

  @doc """
  Schedules one background extension update check when the editor runs an enabled installed build.
  """
  @spec schedule(EditorState.t(), keyword()) :: EditorState.t()
  def schedule(state, opts \\ [])

  def schedule(%EditorState{effect_scheduler: nil} = state, _opts), do: state

  def schedule(%EditorState{frontend: %{backend: :headless}} = state, _opts), do: state

  def schedule(%EditorState{} = state, opts) do
    gate_opts =
      Keyword.put_new(opts, :options_server, state.interaction.options_server)

    if UpdateCheck.enabled?(gate_opts) do
      effect = %__MODULE__{opts: gate_opts}

      request =
        Request.new(
          effect,
          :extension_update_check,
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
  @spec run(t()) ::
          {:ok,
           {:update_available, list()}
           | {:update_available, list(), [{atom(), String.t()}]}
           | {:error, [{atom(), String.t()}]}
           | :no_update}
  def run(%__MODULE__{opts: opts}) do
    case ExtUpdateCheck.check(opts) do
      {:update_available, updates} -> {:ok, {:update_available, updates}}
      {:update_available, updates, errors} -> {:ok, {:update_available, updates, errors}}
      {:error, errors} -> {:ok, {:error, errors}}
      _other -> {:ok, :no_update}
    end
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(state, %Outcome{value: {:completed, {:update_available, updates}}} = outcome) do
    {Notifications.extension_updates_available(state, updates), outcome}
  end

  def apply(state, %Outcome{value: {:completed, {:update_available, updates, errors}}} = outcome) do
    log_check_errors(errors)
    {Notifications.extension_updates_available(state, updates), outcome}
  end

  def apply(state, %Outcome{value: {:completed, {:error, errors}}} = outcome) do
    log_check_errors(errors)
    {state, outcome}
  end

  def apply(state, %Outcome{} = outcome), do: {state, outcome}

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {:completed, {:update_available, _updates}}}), do: true
  def render?(%Outcome{value: {:completed, {:update_available, _updates, _errors}}}), do: true
  def render?(%Outcome{}), do: false

  @spec log_check_errors([{atom(), String.t()}]) :: :ok
  defp log_check_errors(errors) do
    details = Enum.map_join(errors, "; ", fn {name, reason} -> "#{name}: #{reason}" end)
    Minga.API.message("Extension update check failed: #{details}")
    :ok
  end
end
