defmodule MingaAgent.Tools.MingaHelp do
  @moduledoc "The canonical native adapter for Minga's installed Help lookup."

  alias Minga.Help.Lookup
  alias MingaAgent.CommandHelp
  alias MingaAgent.Tool.Invocation
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Spec

  @doc "Returns the shipped declaration, including its executable builder."
  @spec spec() :: Spec.t()
  def spec do
    descriptor = Lookup.descriptor()

    Spec.new!(
      name: descriptor["name"],
      description: descriptor["description"],
      parameter_schema: descriptor["inputSchema"],
      source: :builtin,
      category: :agent,
      effect: :read_only,
      approval_level: :auto,
      capabilities: [],
      context_requirements: [:tool_context],
      build: &__MODULE__.build/1
    )
  end

  @doc "Checks the full reserved declaration, including its builder."
  @spec canonical?(Spec.t()) :: boolean()
  def canonical?(%Spec{} = candidate) do
    candidate == spec()
  end

  @doc "Returns true when `candidate` is the canonical built-in read-only Help declaration."
  @spec canonical_read_only?(Spec.t()) :: boolean()
  def canonical_read_only?(%Spec{} = candidate) do
    canonical?(candidate) and Spec.read_only?(candidate)
  end

  @doc "Accepts only the shipped declaration at a private worker boundary."
  @spec check_canonical(Spec.t()) :: :ok | {:error, {:tool_refused, :tool_declaration_changed}}
  def check_canonical(spec) do
    if canonical?(spec), do: :ok, else: {:error, {:tool_refused, :tool_declaration_changed}}
  end

  @doc "Stages an admitted lookup for the Session to settle before releasing it."
  @spec read_admitted(
          Lookup.arguments(),
          Lookup.host_role(),
          GenServer.server(),
          Invocation.t(),
          CommandHelp.t()
        ) ::
          {:ok, String.t()} | {:error, :invalid_arguments}
  def read_admitted(args, role, session, invocation, grant) do
    with {:ok, candidate} <- CommandHelp.lookup(args, role, grant, GenServer.whereis(session)) do
      if candidate.generation, do: stage_live_answer(session, invocation, candidate)
      {:ok, candidate.fallback["text"]}
    end
  end

  @spec stage_live_answer(GenServer.server(), Invocation.t(), CommandHelp.candidate()) :: term()
  defp stage_live_answer(session, invocation, candidate) do
    GenServer.call(session, {:stage_command_help, invocation, candidate}, 400)
  catch
    :exit, _ -> :unavailable
  end

  @doc "Builds the static callback for invocations without an editor attachment."
  @spec build(Context.t()) :: Spec.callback()
  def build(%Context{metadata: metadata}) do
    role = Map.get(metadata, :help_host_role, :host)

    fn arguments ->
      with {:ok, %{"text" => text}} <- Lookup.call(arguments, role), do: {:ok, text}
    end
  end
end
