defmodule Minga.Remote.CredentialPolicy do
  @moduledoc """
  Provider-by-provider export policy for sending one local Minga credential to a trusted headless Minga server.

  Only stateless hosted API keys stored in Minga's local `credentials.json` are exportable. Environment-only API keys, OpenAI Codex OAuth (rotating refresh tokens), model gateways, and external tool logins (such as `minga-antigravity` / `agy` or Apple Intelligence) are rejected with an explanation and manual sign-in instructions.
  """

  alias Minga.Remote.CredentialPolicy.Candidate
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.InferenceRoute.Spec, as: InferenceRouteSpec
  alias MingaAgent.InferenceRouteRegistry

  @provider_labels %{
    "anthropic" => "Anthropic",
    "openai" => "OpenAI",
    "google" => "Google",
    "openrouter" => "OpenRouter",
    "groq" => "Groq",
    "mistral" => "Mistral",
    "deepseek" => "DeepSeek",
    "openai_codex" => "ChatGPT (OpenAI OAuth)"
  }

  @doc "Returns the display label for a provider identifier."
  @spec provider_label(String.t()) :: String.t()
  def provider_label(provider) when is_binary(provider) do
    Map.get(@provider_labels, String.downcase(provider), provider)
  end

  @doc "Lists all locally configured credentials and non-exportable local providers/routes with their exportability classification, without reading any raw secret."
  @spec local_candidates(keyword()) :: [Candidate.t()]
  def local_candidates(opts \\ []) when is_list(opts) do
    {snapshot, stored, gateways} = load_local_inventory(opts)
    routes = Keyword.get_lazy(opts, :routes, &safe_contributed_routes/0)

    api =
      for provider <- Credentials.known_providers(),
          candidate <- classify_present_api_key(provider, snapshot, stored),
          do: candidate

    oauth = if Snapshot.oauth_ref(snapshot), do: [oauth_candidate()], else: []
    gw = gateways |> Enum.sort() |> Enum.map(&gateway_candidate/1)

    ext =
      routes
      |> Enum.reject(&match?(%InferenceRouteSpec{id: "gateway:" <> _}, &1))
      |> Enum.sort_by(& &1.id)
      |> Enum.map(&route_owned_candidate/1)

    api ++ oauth ++ gw ++ ext
  end

  @doc "Classifies one requested provider identifier against local credential state and export policy."
  @spec classify(String.t(), keyword()) :: Candidate.t()
  def classify(provider, opts \\ []) when is_binary(provider) and is_list(opts) do
    normalized = normalize_provider(provider)
    {snapshot, stored, gateways} = load_local_inventory(opts)
    routes = Keyword.get_lazy(opts, :routes, &safe_contributed_routes/0)

    cond do
      normalized == "openai_codex" ->
        oauth_candidate()

      normalized in Credentials.known_providers() ->
        classify_api_key(normalized, snapshot, stored)

      MapSet.member?(gateways, provider) ->
        gateway_candidate(provider)

      match?("gateway:" <> _, normalized) ->
        gateway_candidate(String.replace_prefix(normalized, "gateway:", ""))

      route = find_route(routes, provider) ->
        route_owned_candidate(route)

      true ->
        unknown_candidate(provider)
    end
  end

  @doc "Returns true when `provider` is a hosted API-key provider eligible for remote `credentials.json` storage or removal."
  @spec removable_provider?(String.t()) :: boolean()
  def removable_provider?(provider) when is_binary(provider) do
    String.downcase(provider) in Credentials.known_providers()
  end

  @doc "Describes what access the remote host receives when an API key is transferred."
  @spec access_summary(String.t()) :: String.t()
  def access_summary(provider) when is_binary(provider) do
    label = provider_label(provider)

    "Grants the remote host API access to #{label} using a copy of your stored API key (same billing and rate limits as local; local login unchanged)."
  end

  @doc "Builds provider-side revocation guidance for a hosted API-key provider."
  @spec revocation_guidance(String.t(), String.t()) :: String.t()
  def revocation_guidance(provider, server_name)
      when is_binary(provider) and is_binary(server_name) do
    label = provider_label(provider)

    case Credentials.dashboard_url_for(provider) do
      url when is_binary(url) ->
        "Removing the copy on #{server_name} stops the daemon from reading it, but because this #{label} API key was copied to #{server_name}, rotate or revoke the key at #{url} if you no longer trust that host or suspect exposure."

      nil ->
        "Removing the copy on #{server_name} stops the daemon from reading it, but rotate or revoke the #{label} API key with the provider if you no longer trust that host or suspect exposure."
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec normalize_provider(String.t()) :: String.t()
  defp normalize_provider(provider) do
    case String.downcase(String.trim(provider)) do
      name when name in ["openai-codex", "chatgpt"] -> "openai_codex"
      other -> other
    end
  end

  @spec load_local_inventory(keyword()) ::
          {Snapshot.t(), MapSet.t(String.t()), MapSet.t(String.t())}
  defp load_local_inventory(opts) do
    reader =
      Keyword.get_lazy(opts, :credentials_reader, fn ->
        result = read_json_map(Credentials.credentials_path(opts))
        fn _path -> result end
      end)

    read_opts = Keyword.put(opts, :credentials_reader, reader)
    snapshot = Keyword.get_lazy(opts, :snapshot, fn -> Credentials.snapshot(read_opts) end)

    stored =
      Keyword.get_lazy(opts, :stored_providers, fn ->
        Credentials.stored_file_providers(read_opts)
      end)
      |> MapSet.new()

    gateways =
      Keyword.get_lazy(opts, :gateway_names, fn ->
        Credentials.gateway_credential_names(read_opts)
      end)

    {snapshot, stored, gateways}
  end

  @spec read_json_map(String.t()) :: {:ok, map()} | {:error, term()}
  defp read_json_map(path) do
    case File.read(path) do
      {:ok, ""} -> {:ok, %{}}
      {:ok, body} -> decode_json_map(body)
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec decode_json_map(String.t()) :: {:ok, map()} | {:error, :invalid_credentials_file}
  defp decode_json_map(body) do
    case JSON.decode(body) do
      {:ok, data} when is_map(data) -> {:ok, data}
      _invalid -> {:error, :invalid_credentials_file}
    end
  end

  @spec classify_present_api_key(String.t(), Snapshot.t(), MapSet.t(String.t())) :: [
          Candidate.t()
        ]
  defp classify_present_api_key(provider, snapshot, stored) do
    cond do
      MapSet.member?(stored, provider) -> [exportable_api_key(provider)]
      Snapshot.provider_source(snapshot, provider) == :env -> [env_only_api_key(provider)]
      true -> []
    end
  end

  @spec classify_api_key(String.t(), Snapshot.t(), MapSet.t(String.t())) :: Candidate.t()
  defp classify_api_key(provider, snapshot, stored) do
    cond do
      MapSet.member?(stored, provider) -> exportable_api_key(provider)
      Snapshot.provider_source(snapshot, provider) == :env -> env_only_api_key(provider)
      true -> unconfigured_api_key(provider)
    end
  end

  @spec exportable_api_key(String.t()) :: Candidate.t()
  defp exportable_api_key(provider) do
    %Candidate{
      provider: provider,
      label: provider_label(provider),
      kind: :api_key,
      source: :file,
      exportable?: true,
      manual_sign_in:
        "Or configure #{Credentials.env_var_for(provider)} directly on the remote host."
    }
  end

  @spec env_only_api_key(String.t()) :: Candidate.t()
  defp env_only_api_key(provider) do
    label = provider_label(provider)
    env_var = Credentials.env_var_for(provider)

    %Candidate{
      provider: provider,
      label: label,
      kind: :api_key,
      source: :env,
      exportable?: false,
      unsupported_reason: :external_env_not_exportable,
      explanation:
        "#{label} is configured via local #{env_var} outside Minga's credential store, so Minga will not export ambient environment secrets.",
      manual_sign_in:
        "Set #{env_var} on the remote host, or save a key in Minga with /auth #{provider} first."
    }
  end

  @spec unconfigured_api_key(String.t()) :: Candidate.t()
  defp unconfigured_api_key(provider) do
    label = provider_label(provider)

    %Candidate{
      provider: provider,
      label: label,
      kind: :api_key,
      source: :none,
      exportable?: false,
      unsupported_reason: :not_configured_locally,
      explanation: "No stored #{label} API key exists in local credentials.json.",
      manual_sign_in:
        "Configure #{label} locally with /auth #{provider}, or set #{Credentials.env_var_for(provider)} directly on the remote host."
    }
  end

  @spec oauth_candidate() :: Candidate.t()
  defp oauth_candidate do
    %Candidate{
      provider: "openai_codex",
      label: provider_label("openai_codex"),
      kind: :oauth,
      source: :oauth,
      exportable?: false,
      unsupported_reason: :rotating_refresh_token_unsupported,
      explanation:
        "ChatGPT OAuth uses rotating refresh tokens bound to one machine; copying them can invalidate your local sign-in on refresh.",
      manual_sign_in:
        "Sign in directly on the remote host with /login --manual or `minga login --manual` for a distinct credential."
    }
  end

  @spec gateway_candidate(String.t()) :: Candidate.t()
  defp gateway_candidate(name) do
    %Candidate{
      provider: "gateway:#{name}",
      label: "Gateway: #{name}",
      kind: :gateway,
      source: :file,
      exportable?: false,
      unsupported_reason: :gateway_requires_remote_route_config,
      explanation:
        "Model gateway credentials depend on matching gateway route configuration in config.exs.",
      manual_sign_in: "Configure the #{name} gateway route and token directly on the remote host."
    }
  end

  @spec route_owned_candidate(InferenceRouteSpec.t()) :: Candidate.t()
  defp route_owned_candidate(%InferenceRouteSpec{
         id: id,
         display_name: name,
         setup_action: action
       }) do
    remedy =
      case action do
        %{description: desc} when is_binary(desc) and desc != "" ->
          "Sign in directly on the remote host (#{desc})."

        _other ->
          "Install and sign in to #{name} directly on the remote host."
      end

    %Candidate{
      provider: id,
      label: name,
      kind: :route_owned,
      source: :external,
      exportable?: false,
      unsupported_reason: :route_owned_external_login,
      explanation:
        "#{name} manages its own login outside Minga; Minga never reads or copies external tool logins or keychains.",
      manual_sign_in: remedy
    }
  end

  @spec unknown_candidate(String.t()) :: Candidate.t()
  defp unknown_candidate(provider) do
    %Candidate{
      provider: provider,
      label: provider,
      kind: :unknown,
      source: :none,
      exportable?: false,
      unsupported_reason: :unknown_provider,
      explanation: "Provider #{inspect(provider)} is not a supported exportable credential.",
      manual_sign_in: "Sign in directly on the remote host using that provider's own setup."
    }
  end

  @spec find_route([InferenceRouteSpec.t()], String.t()) :: InferenceRouteSpec.t() | nil
  defp find_route(routes, provider) do
    down = String.downcase(provider)

    Enum.find(routes, fn %InferenceRouteSpec{id: id, display_name: name} ->
      String.downcase(id) == down or String.downcase(name) == down
    end)
  end

  @spec safe_contributed_routes() :: [InferenceRouteSpec.t()]
  defp safe_contributed_routes do
    case Process.whereis(InferenceRouteRegistry) do
      nil -> []
      pid -> pid |> InferenceRouteRegistry.list() |> Enum.map(& &1.spec)
    end
  catch
    :exit, _reason -> []
  end
end
