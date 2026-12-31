defmodule MingaEditor.Agent.SlashSkillCompletion do
  @moduledoc "Worker-only skill catalog lookup for `/skill:` completion in the composer."
  @behaviour MingaEditor.Effect

  alias MingaAgent.Session
  alias MingaAgent.Skills
  alias MingaEditor.Agent.SlashArgumentLookup
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.State, as: EditorState

  @enforce_keys [:session, :remote?]
  defstruct [:session, :remote?]

  @type t :: %__MODULE__{session: pid(), remote?: boolean()}
  @type result :: [Skills.skill()]

  @doc "Builds a latest-wins request scoped to the authoritative Session."
  @spec request(pid(), boolean()) :: Request.t()
  def request(session, remote?) do
    request =
      Request.new(
        %__MODULE__{session: session, remote?: remote?},
        {:slash_skill_completion, session},
        Policy.latest_wins()
      )

    if remote?, do: Request.remote(request, node(session)), else: request
  end

  @doc "Admits the lookup without blocking on disk or a remote Session."
  @spec admit(EditorState.t(), Request.t()) :: :ok | :error
  def admit(state, request), do: SlashArgumentLookup.admit(state, request)

  @impl true
  @spec run(t()) :: {:ok, result()} | {:error, term()}
  def run(%__MODULE__{session: session}) do
    # minga:allow-blocking — runs in the scheduler worker so typing never waits on disk or a remote Session.
    case Session.list_skills(session) do
      {:ok, skills, _active} when is_list(skills) -> {:ok, skills}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(state, outcome) do
    SlashArgumentLookup.apply(
      state,
      outcome,
      &AgentSubStates.finish_skill_lookup/4,
      :skill_argument_changed
    )
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {:completed, _skills}}), do: true
  def render?(%Outcome{}), do: false
end
