defmodule Minga.MCP.Response do
  @moduledoc "Validates discovery, tool catalogs and call results before the client exposes them."

  alias Minga.MCP.Tool

  @spec discover(map(), String.t()) :: {:ok, :tools | :no_tools} | {:error, String.t()}
  def discover(result, protocol_version) do
    with :ok <- complete(result, "server/discover"),
         {:ok, _ttl} <- cache_ttl(result, "server/discover"),
         :ok <- supported_version(result, protocol_version) do
      tools_capability(result)
    end
  end

  @spec tools_page(map()) ::
          {:ok, [term()], String.t() | nil, non_neg_integer()} | {:error, String.t()}
  def tools_page(result) do
    with :ok <- complete(result, "tools/list"),
         {:ok, ttl} <- cache_ttl(result, "tools/list"),
         {:ok, tools} <- listed_tools(result),
         {:ok, cursor} <- next_cursor(result) do
      {:ok, tools, cursor, ttl}
    end
  end

  @spec tool_call(map(), Tool.t() | nil) :: {:ok, map()} | {:error, map() | String.t()}
  def tool_call(result, tool) do
    with :ok <- complete(result, "tools/call"),
         :ok <- tool_content(result) do
      case Map.get(result, "isError", false) do
        false -> validate_tool_output(result, tool)
        true -> {:error, result}
        _other -> {:error, "MCP tools/call result has a non-boolean isError"}
      end
    end
  end

  @spec complete(term(), String.t()) :: :ok | {:error, String.t()}
  defp complete(%{"resultType" => "complete"}, _method), do: :ok

  defp complete(%{"resultType" => "input_required"}, method),
    do: {:error, "MCP #{method} requires additional input, which this client does not support"}

  defp complete(_result, method),
    do: {:error, "MCP #{method} result must declare resultType complete"}

  @spec cache_ttl(map(), String.t()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  defp cache_ttl(%{"ttlMs" => ttl, "cacheScope" => scope}, _method)
       when is_integer(ttl) and ttl >= 0 and scope in ["public", "private"],
       do: {:ok, ttl}

  defp cache_ttl(_result, method),
    do: {:error, "MCP #{method} result must include valid ttlMs and cacheScope"}

  @spec supported_version(map(), String.t()) :: :ok | {:error, String.t()}
  defp supported_version(%{"supportedVersions" => versions}, version) when is_list(versions) do
    cond do
      not Enum.all?(versions, &is_binary/1) ->
        {:error, "MCP server/discover result must contain a supportedVersions list of strings"}

      version in versions ->
        :ok

      true ->
        {:error, "MCP server does not support required protocol version #{version}"}
    end
  end

  defp supported_version(_result, _version),
    do: {:error, "MCP server/discover result must contain a supportedVersions list of strings"}

  @spec tools_capability(map()) :: {:ok, :tools | :no_tools} | {:error, String.t()}
  defp tools_capability(%{"capabilities" => capabilities}) when is_map(capabilities) do
    case Map.fetch(capabilities, "tools") do
      :error ->
        {:ok, :no_tools}

      {:ok, %{"listChanged" => changed}} when not is_boolean(changed) ->
        {:error, "MCP server/discover result has a non-boolean tools.listChanged capability"}

      {:ok, tools} when is_map(tools) ->
        {:ok, :tools}

      {:ok, _other} ->
        {:error, "MCP server/discover result must declare the tools capability as an object"}
    end
  end

  defp tools_capability(_result),
    do: {:error, "MCP server/discover result must contain a capabilities object"}

  @spec listed_tools(map()) :: {:ok, [term()]} | {:error, String.t()}
  defp listed_tools(%{"tools" => tools}) when is_list(tools), do: {:ok, tools}
  defp listed_tools(_result), do: {:error, "MCP tools/list result must contain a tools list"}

  @spec next_cursor(map()) :: {:ok, String.t() | nil} | {:error, String.t()}
  defp next_cursor(result) do
    case Map.fetch(result, "nextCursor") do
      :error -> {:ok, nil}
      {:ok, cursor} when is_binary(cursor) -> {:ok, cursor}
      {:ok, _other} -> {:error, "MCP tools/list result has a non-string nextCursor"}
    end
  end

  @spec validate_tool_output(map(), Tool.t() | nil) :: {:ok, map()} | {:error, String.t()}
  defp validate_tool_output(result, %Tool{output_validator: %JSV.Root{} = validator}) do
    case Map.fetch(result, "structuredContent") do
      {:ok, value} ->
        case JSV.validate(value, validator, cast: false) do
          {:ok, _validated} ->
            {:ok, result}

          {:error, _reason} ->
            {:error, "MCP tools/call structuredContent does not match outputSchema"}
        end

      :error ->
        {:error, "MCP tools/call result must include structuredContent for its outputSchema"}
    end
  end

  defp validate_tool_output(result, _tool), do: {:ok, result}

  @spec tool_content(map()) :: :ok | {:error, String.t()}
  defp tool_content(%{"content" => content}) when is_list(content) do
    if Enum.all?(content, &content_block?/1),
      do: :ok,
      else: {:error, "MCP tools/call result contains an invalid content block"}
  end

  defp tool_content(_result), do: {:error, "MCP tools/call result must contain a content list"}

  @spec content_block?(term()) :: boolean()
  defp content_block?(%{"type" => "text", "text" => text}), do: is_binary(text)

  defp content_block?(%{"type" => type, "data" => data, "mimeType" => mime})
       when type in ["image", "audio"],
       do: is_binary(data) and is_binary(mime)

  defp content_block?(%{"type" => "resource_link", "uri" => uri, "name" => name}),
    do: is_binary(uri) and is_binary(name)

  defp content_block?(%{"type" => "resource", "resource" => %{"uri" => uri} = resource})
       when is_binary(uri),
       do: is_binary(resource["text"]) or is_binary(resource["blob"])

  defp content_block?(_block), do: false
end
