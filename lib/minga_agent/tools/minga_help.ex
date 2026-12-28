defmodule MingaAgent.Tools.MingaHelp do
  @moduledoc "The canonical native adapter for Minga's installed Help lookup."

  alias Minga.Help.Lookup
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

  @doc false
  @spec build(Context.t()) :: Spec.callback()
  def build(%Context{metadata: metadata}) do
    role = Map.get(metadata, :help_host_role, :host)

    fn arguments ->
      with {:ok, %{"text" => text}} <- Lookup.call(arguments, role), do: {:ok, text}
    end
  end
end
