defmodule MingaAgent.MCP.Tool do
  @moduledoc "Presents MCP tools to a model without changing the original name used on the wire."

  alias Minga.MCP.Tool, as: MCPTool
  alias ReqLLM.Tool

  @max_tool_name_length 64
  @hash_length 8

  @typep names :: MapSet.t(String.t())

  @doc "Allocates names against all previously offered tools, including built-ins and other servers."
  @spec for_provider(String.t(), [MCPTool.t()], names(), (String.t(), map() -> term())) ::
          {[Tool.t()], names()}
  def for_provider(server_name, tools, seen, call) do
    Enum.map_reduce(tools, seen, fn tool, seen ->
      original_name = tool.name
      name = unique_name(safe_name(server_name, original_name), seen)

      offered =
        Tool.new!(
          name: name,
          description:
            "#{tool.description}\n\nMCP server: #{server_name}. Original tool name: #{original_name}.",
          parameter_schema: tool.input_schema,
          callback: fn args -> call.(original_name, args || %{}) end
        )

      {offered, MapSet.put(seen, name)}
    end)
  end

  @doc "Returns the safe provider-facing name for an MCP tool."
  @spec safe_name(String.t(), String.t()) :: String.t()
  def safe_name(server_name, tool_name) do
    base = "mcp_#{sanitize(server_name)}__#{sanitize(tool_name)}"
    fit_name(base, "#{server_name}:#{tool_name}")
  end

  @spec unique_name(String.t(), names()) :: String.t()
  defp unique_name(name, seen) do
    if MapSet.member?(seen, name), do: unique_name(name, seen, 2), else: name
  end

  @spec unique_name(String.t(), names(), pos_integer()) :: String.t()
  defp unique_name(name, seen, index) do
    suffix = "_#{index}"
    candidate = String.slice(name, 0, @max_tool_name_length - String.length(suffix)) <> suffix

    if MapSet.member?(seen, candidate) do
      unique_name(name, seen, index + 1)
    else
      candidate
    end
  end

  @spec fit_name(String.t(), String.t()) :: String.t()
  defp fit_name(name, fingerprint_source) do
    if String.length(name) <= @max_tool_name_length do
      name
    else
      suffix = "_" <> short_hash(fingerprint_source)
      name_length = @max_tool_name_length - String.length(suffix)
      String.slice(name, 0, name_length) <> suffix
    end
  end

  @spec short_hash(String.t()) :: String.t()
  defp short_hash(value) do
    value
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> String.slice(0, @hash_length)
  end

  @spec sanitize(String.t()) :: String.t()
  defp sanitize(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_]+/, "_")
    |> String.trim("_")
    |> non_empty_safe_name()
  end

  @spec non_empty_safe_name(String.t()) :: String.t()
  defp non_empty_safe_name(""), do: "server"
  defp non_empty_safe_name(value), do: value
end
