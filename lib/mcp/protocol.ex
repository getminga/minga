defmodule Minga.MCP.Protocol do
  @moduledoc """
  Wire contract shared by Minga's MCP client and server. The discovery catalog is also embedded by the stdio bridge so it works before an editor starts.
  """

  @path Path.join(__DIR__, "bridge.json")
  @external_resource @path
  @contract @path |> File.read!() |> JSON.decode!()
  @version Map.fetch!(@contract, "protocolVersion")
  @route_fields @contract
                |> Map.fetch!("tools")
                |> Enum.find(&(&1["name"] == "call_descriptor_tool"))
                |> get_in(["inputSchema", "properties", "arguments", "properties"])

  @version_key "io.modelcontextprotocol/protocolVersion"
  @capabilities_key "io.modelcontextprotocol/clientCapabilities"
  @client_key "io.modelcontextprotocol/clientInfo"
  @server_key "io.modelcontextprotocol/serverInfo"

  @type id :: String.t() | integer()
  @type message ::
          {:request, id(), String.t(), map()}
          | {:cancel, id()}
          | :ignore
          | {:error, map()}

  defguardp valid_id(id) when is_integer(id) or is_binary(id)

  @spec version() :: String.t()
  def version, do: @version

  @doc "Encodes a stateless tool client request. The client offers no optional capabilities."
  @spec request(id(), String.t(), map(), map() | nil) :: map()
  def request(id, method, params, client_info \\ nil) when valid_id(id) and is_binary(method) do
    meta = %{@version_key => @version, @capabilities_key => %{}}
    meta = if client_info, do: Map.put(meta, @client_key, client_info), else: meta

    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => method,
      "params" => Map.put(params, "_meta", meta)
    }
  end

  @spec cancel(id(), String.t() | nil) :: map()
  def cancel(id, reason \\ nil) when valid_id(id) do
    params = if reason, do: %{"requestId" => id, "reason" => reason}, else: %{"requestId" => id}
    %{"jsonrpc" => "2.0", "method" => "notifications/cancelled", "params" => params}
  end

  @spec result(id(), map(), map() | nil) :: map()
  def result(id, payload, server_info) do
    result = Map.put(payload, "resultType", "complete")

    result =
      if server_info,
        do:
          Map.update(
            result,
            "_meta",
            %{@server_key => server_info},
            &Map.put(&1, @server_key, server_info)
          ),
        else: result

    %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  end

  @spec server_info(map()) :: map() | nil
  def server_info(%{"_meta" => %{@server_key => info}}), do: info
  def server_info(_result), do: nil

  @spec error(id() | nil, integer(), String.t()) :: map()
  def error(id, code, message) do
    reply = %{"jsonrpc" => "2.0", "error" => %{"code" => code, "message" => message}}
    if valid_id(id), do: Map.put(reply, "id", id), else: reply
  end

  @doc "Validates an incoming JSON-RPC envelope before any server-specific dispatch."
  @spec validate_request(term()) :: message()
  def validate_request(%{"jsonrpc" => "2.0", "method" => method, "id" => id} = message)
      when valid_id(id) and is_binary(method) do
    validate_params(id, method, Map.get(message, "params"))
  end

  def validate_request(%{"id" => id}), do: {:error, error(id, -32_600, "Invalid request")}

  def validate_request(%{
        "jsonrpc" => "2.0",
        "method" => "notifications/cancelled",
        "params" => %{"requestId" => id}
      })
      when valid_id(id), do: {:cancel, id}

  def validate_request(%{"jsonrpc" => "2.0", "method" => method}) when is_binary(method),
    do: :ignore

  def validate_request(_message), do: {:error, error(nil, -32_600, "Invalid request")}

  @spec validate_params(id(), String.t(), term()) :: message()
  defp validate_params(id, _method, %{"_meta" => %{@version_key => version}})
       when is_binary(version) and version != @version do
    reply = error(id, -32_022, "Unsupported protocol version")

    {:error,
     put_in(reply, ["error", "data"], %{"requested" => version, "supported" => [@version]})}
  end

  defp validate_params(
         id,
         method,
         %{"_meta" => %{@version_key => @version, @capabilities_key => caps} = meta} = params
       )
       when is_map(caps) do
    case Map.fetch(meta, @client_key) do
      :error ->
        {:request, id, method, params}

      {:ok, %{"name" => name, "version" => version}}
      when is_binary(name) and is_binary(version) ->
        {:request, id, method, params}

      _invalid ->
        {:error, error(id, -32_602, "clientInfo requires a name and version")}
    end
  end

  defp validate_params(id, _method, _params),
    do:
      {:error,
       error(
         id,
         -32_602,
         "Include MCP #{@version} protocolVersion and clientCapabilities in params._meta"
       )}

  @doc "Adds the routing fields the bridge consumes before forwarding an editor tool call."
  @spec editor_tool(map()) :: map()
  def editor_tool(definition) do
    Map.update!(definition, "inputSchema", fn schema ->
      schema
      |> Map.update!("properties", &Map.merge(&1, @route_fields))
      |> Map.update("required", ["core_instance_id"], &["core_instance_id" | &1])
    end)
  end
end
