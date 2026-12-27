defmodule MingaAgent.Credentials.Secret do
  @moduledoc """
  Ephemeral credential material for a guarded credential operation.

  This holder is not encryption.
  Inspection is redacted and JSON encoding is deliberately unsupported.
  Only the named credential operations below open it; consumers must not pattern-match its representation or retain it in public outcomes.
  """

  alias MingaAgent.Credentials
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelGateway
  alias MingaAgent.ModelGateway.Route
  alias MingaAgent.OAuth

  @derive {Inspect, only: []}
  @enforce_keys [:material]
  defstruct [:material]

  @opaque t :: %__MODULE__{material: String.t() | OAuth.token_response()}

  @doc "Seals API-key text or acquired OAuth tokens for an immediate guarded installation."
  @spec new(String.t() | OAuth.token_response()) :: t()
  def new(material) when is_binary(material) or is_map(material),
    do: %__MODULE__{material: material}

  @doc "Stores an API key with the existing writer, then activates the current runtime."
  @spec write_api_key(t(), String.t(), keyword()) ::
          :ok | {:error, :invalid_secret | :credential_store_failed}
  def write_api_key(%__MODULE__{material: key}, provider, opts)
      when is_binary(key) and byte_size(key) > 0 and is_binary(provider) do
    if is_binary(Credentials.env_var_for(provider)) and String.valid?(key) and
         String.trim(key) != "" and :binary.match(key, [<<0>>, "\r", "\n"]) == :nomatch do
      store_api_key(provider, key, opts)
    else
      {:error, :invalid_secret}
    end
  end

  def write_api_key(_secret, _provider, _opts), do: {:error, :invalid_secret}

  @doc "Opens sealed input only for authenticated discovery at the offered gateway endpoint."
  @spec verify_gateway(t(), ModelGateway.t()) ::
          {:ok, [String.t()]} | {:error, :invalid_secret | ModelGateway.catalog_error()}
  def verify_gateway(%__MODULE__{material: token}, gateway) do
    if ModelGateway.valid_token?(token),
      do: ModelGateway.fetch_catalog(gateway, token),
      else: {:error, :invalid_secret}
  end

  @doc "Stores and publishes the verified gateway connection under its original registration."
  @spec install_gateway(
          t(),
          ModelGateway.t(),
          [String.t()],
          keyword(),
          GenServer.server(),
          reference()
        ) ::
          :ok | {:error, :invalid_secret | :credential_store_failed | :stale_gateway}
  def install_gateway(%__MODULE__{material: token}, gateway, ids, opts, registry, registration) do
    if ModelGateway.valid_token?(token) do
      models = Route.verified_catalog(gateway, ids, token)
      status = {:ready, gateway.base_url}
      persist = fn -> Credentials.store_gateway(gateway, token, ids, opts) end

      case InferenceRouteRegistry.commit_connection(
             registry,
             ModelGateway.route_id(gateway),
             registration,
             models,
             status,
             persist
           ) do
        :ok -> :ok
        {:error, :stale_registration} -> {:error, :stale_gateway}
        {:error, _reason} -> {:error, :credential_store_failed}
      end
    else
      {:error, :invalid_secret}
    end
  catch
    :exit, {:noproc, _call} -> {:error, :stale_gateway}
  end

  @doc "Writes acquired OAuth material only when it matches any pinned account."
  @spec write_oauth(t(), String.t(), String.t() | nil) ::
          :ok | {:error, :invalid_secret | :credential_store_failed | :account_mismatch}
  def write_oauth(%__MODULE__{material: tokens}, path, expected_account)
      when is_map(tokens) and is_binary(path) do
    case tokens do
      %{access: access, refresh: refresh, expires: expires, account_id: account_id}
      when is_binary(access) and byte_size(access) > 0 and
             (is_binary(refresh) or is_nil(refresh)) and
             (is_integer(expires) or is_nil(expires)) and
             (is_binary(account_id) or is_nil(account_id)) ->
        write_oauth_for_account(tokens, path, account_id, expected_account)

      _invalid ->
        {:error, :invalid_secret}
    end
  end

  def write_oauth(_secret, _path, _expected_account), do: {:error, :invalid_secret}

  @spec write_oauth_for_account(
          OAuth.token_response(),
          String.t(),
          String.t() | nil,
          String.t() | nil
        ) ::
          :ok | {:error, :credential_store_failed | :account_mismatch}
  defp write_oauth_for_account(tokens, path, account, expected)
       when is_nil(expected) or account == expected,
       do: store_oauth(tokens, path)

  defp write_oauth_for_account(_tokens, _path, _account, _expected),
    do: {:error, :account_mismatch}

  @doc "Returns true when a sealed secret holds non-empty text."
  @spec non_empty?(t() | nil) :: boolean()
  def non_empty?(%__MODULE__{material: text}) when is_binary(text), do: text != ""
  def non_empty?(_other), do: false

  @doc "Returns a non-reversible SHA-256 digest of a sealed secret for correlation fingerprints."
  @spec digest(t() | nil) :: binary() | nil
  def digest(%__MODULE__{material: text}) when is_binary(text),
    do: :crypto.hash(:sha256, text)

  def digest(_other), do: nil

  @doc "Opens sealed token material only to claim a brand-new gateway entry in `credentials.json`."
  @spec claim_new_gateway(t(), ModelGateway.t(), [String.t()], keyword()) ::
          {:ok, String.t()} | {:error, :invalid_secret | :already_exists | term()}
  def claim_new_gateway(%__MODULE__{material: token}, gateway, ids, opts) do
    if ModelGateway.valid_token?(token),
      do: Credentials.claim_new_gateway(gateway, token, ids, opts),
      else: {:error, :invalid_secret}
  end

  @doc "Stores a sealed API key in `credentials.json` without mutating the process environment unless requested by `opts`."
  @spec persist_api_key(t(), String.t(), keyword()) :: :ok | {:error, :invalid_secret | term()}
  def persist_api_key(%__MODULE__{material: key}, provider, opts)
      when is_binary(key) and is_binary(provider) do
    trimmed = String.trim(key)

    if trimmed != "" and String.valid?(trimmed) and
         :binary.match(trimmed, [<<0>>, "\r", "\n"]) == :nomatch do
      Credentials.store(provider, trimmed, opts)
    else
      {:error, :invalid_secret}
    end
  end

  def persist_api_key(_secret, _provider, _opts), do: {:error, :invalid_secret}

  @doc "Opens sealed API-key material only to pass a single-line JSON payload to a guarded transport callback, without returning the secret."
  @spec with_api_key_payload(t(), String.t(), (String.t() -> result)) ::
          result | {:error, :invalid_secret}
        when result: var
  def with_api_key_payload(%__MODULE__{material: key}, provider, transport_fun)
      when is_binary(key) and byte_size(key) > 0 and is_binary(provider) and
             is_function(transport_fun, 1) do
    if is_binary(Credentials.env_var_for(provider)) and String.valid?(key) and
         String.trim(key) != "" and :binary.match(key, [<<0>>, "\r", "\n"]) == :nomatch do
      Process.flag(:sensitive, true)
      payload_line = JSON.encode!(%{provider: provider, key: key}) <> "\n"
      transport_fun.(payload_line)
    else
      {:error, :invalid_secret}
    end
  end

  def with_api_key_payload(_secret, _provider, _transport_fun), do: {:error, :invalid_secret}

  @doc "Opens sealed redirect text only for completion of an owned OAuth flow."
  @spec complete_manual_oauth(t(), String.t(), keyword()) :: OAuth.Flow.connection_result()
  def complete_manual_oauth(%__MODULE__{material: redirect}, flow_ref, opts)
      when is_binary(redirect),
      do: OAuth.Flow.complete_bound_manual(flow_ref, redirect, opts)

  def complete_manual_oauth(_secret, _flow_ref, _opts), do: {:error, :invalid_input}

  @spec store_oauth(OAuth.token_response(), String.t()) ::
          :ok | {:error, :credential_store_failed}
  defp store_oauth(tokens, path) do
    case OAuth.write_oauth_file(tokens, path) do
      :ok -> :ok
      {:error, _reason} -> {:error, :credential_store_failed}
    end
  end

  @spec store_api_key(String.t(), String.t(), keyword()) ::
          :ok | {:error, :credential_store_failed}
  defp store_api_key(provider, key, opts) do
    case Credentials.store(provider, key, Keyword.put(opts, :activate_runtime?, true)) do
      :ok -> :ok
      {:error, _reason} -> {:error, :credential_store_failed}
    end
  end
end
