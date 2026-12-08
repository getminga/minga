defmodule MingaAgent.Subagent.SessionOptions do
  @moduledoc """
  Builds the session options for a child agent from its parent session.

  The child inherits the parent's provider, model, thinking level, active skills and project root. Approvals are left to the session default, so the child asks the way its parent does.
  """

  alias MingaAgent.ProviderResolver
  alias MingaAgent.Session
  alias MingaAgent.SubagentContext

  @typedoc "Options: the parent session or context, explicit project root override, and provider options to add to the child's."
  @type opts :: [
          parent_session: GenServer.server() | nil,
          parent_context: SubagentContext.t() | nil,
          project_root: String.t() | nil,
          provider_opts: keyword()
        ]

  @typep resolved_provider :: %{
           module: module(),
           name: String.t(),
           id: String.t(),
           source: Minga.Extension.ContributionCleanup.contribution_source()
         }

  @doc "Returns the child's session options, or why its provider could not be resolved."
  @spec build(opts()) :: {:ok, keyword()} | {:error, {:provider_resolution_failed, String.t()}}
  def build(opts) do
    parent = resolve_parent_context(opts)
    root = Keyword.get(opts, :project_root) || parent.project_root || Minga.Project.resolve_root()

    case resolve_provider(parent) do
      {:ok, provider} ->
        provider_opts =
          [project_root: root, provider: provider.name]
          |> maybe_put(:model, parent.model)
          |> maybe_put(:thinking_level, parent.thinking_level)
          |> maybe_put_skills(parent.active_skill_names)
          |> Keyword.merge(passthrough(Keyword.get(opts, :provider_opts, [])))

        {:ok,
         [
           provider: provider.module,
           provider_id: provider.id,
           provider_source: provider.source,
           model_name: parent.model || "unknown",
           provider_opts: provider_opts
         ]
         |> maybe_put(:thinking_level, parent.thinking_level)}

      {:error, reason} ->
        {:error, {:provider_resolution_failed, reason}}
    end
  end

  @spec resolve_parent_context(opts()) :: SubagentContext.t()
  defp resolve_parent_context(opts) do
    case Keyword.get(opts, :parent_context) do
      %SubagentContext{} = context -> context
      nil -> parent_context(Keyword.get(opts, :parent_session))
    end
  end

  @spec parent_context(GenServer.server() | nil) :: SubagentContext.t()
  defp parent_context(nil), do: SubagentContext.default()

  defp parent_context(parent) do
    Session.subagent_context(parent)
  catch
    :exit, reason ->
      Minga.Log.warning(
        :agent,
        "[Subagent] parent session unreachable: #{inspect(reason, limit: 5)}"
      )

      SubagentContext.default()
  end

  @spec resolve_provider(SubagentContext.t()) :: {:ok, resolved_provider()} | {:error, String.t()}
  defp resolve_provider(%{provider_source: {kind, _name}, provider_id: id})
       when kind in [:bundle, :extension],
       do: resolve_registered(id)

  defp resolve_provider(parent) do
    {:ok,
     %{
       module: parent.provider_module,
       name: parent.provider_name,
       id: parent.provider_id,
       source: parent.provider_source
     }}
  end

  @spec resolve_registered(ProviderResolver.preference()) ::
          {:ok, resolved_provider()} | {:error, String.t()}
  defp resolve_registered(provider) do
    resolved = ProviderResolver.resolve(provider)

    {:ok,
     %{module: resolved.module, name: resolved.name, id: resolved.id, source: resolved.source}}
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  @spec passthrough(keyword()) :: keyword()
  defp passthrough(opts), do: Keyword.drop(opts, [:subscriber, :project_root])

  @spec maybe_put(keyword(), atom(), term()) :: keyword()
  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  @spec maybe_put_skills(keyword(), [String.t()]) :: keyword()
  defp maybe_put_skills(opts, []), do: opts
  defp maybe_put_skills(opts, names), do: Keyword.put(opts, :active_skill_names, names)
end
