defmodule MingaAgent.MCP.Tool do
  @moduledoc """
  MCP tool metadata with both the original server name and Minga-safe name.

  MCP servers may expose names that are not safe for LLM provider tool-name
  restrictions. Native provider requests use `safe_name`; MCP calls use the
  original `name` captured in the tool callback.

  Tool schemas support JSON Schema 2020-12 (the default) and draft-07,
  without fetching remote references.
  """

  @max_tool_name_length 64
  @hash_length 8
  @draft_2020_12 "https://json-schema.org/draft/2020-12/schema"
  @draft_07 "http://json-schema.org/draft-07/schema"
  @schema_build_opts [resolver: [], atoms: false]
  @meta_2020_12 JSV.build!(%{"$ref" => @draft_2020_12}, @schema_build_opts)
  @meta_07 JSV.build!(%{"$ref" => @draft_07}, @schema_build_opts)

  @enforce_keys [:server_name, :name, :safe_name, :description, :input_schema]
  defstruct [:server_name, :name, :safe_name, :description, :input_schema, :output_validator]

  @typedoc "Tool advertised by an MCP server."
  @type t :: %__MODULE__{
          server_name: String.t(),
          name: String.t(),
          safe_name: String.t(),
          description: String.t(),
          input_schema: map(),
          output_validator: JSV.Root.t() | nil
        }

  @typep names :: %{optional(String.t()) => true}

  @doc "Builds tool structs from a MCP `tools/list` result."
  @spec from_list(String.t(), [term()]) :: {:ok, [t()]} | {:error, String.t()}
  def from_list(server_name, tools) when is_binary(server_name) and is_list(tools) do
    build_tools(tools, server_name, [], %{})
  end

  @spec build_tools([term()], String.t(), [t()], names()) ::
          {:ok, [t()]} | {:error, String.t()}
  defp build_tools([], _server_name, acc, _seen), do: {:ok, Enum.reverse(acc)}

  defp build_tools([definition | rest], server_name, acc, seen) do
    with {:ok, tool} <- from_map(server_name, definition, seen) do
      build_tools(rest, server_name, [tool | acc], Map.put(seen, tool.safe_name, true))
    end
  end

  @doc "Returns the safe provider-facing name for a MCP tool."
  @spec safe_name(String.t(), String.t()) :: String.t()
  def safe_name(server_name, tool_name) do
    base = "mcp_#{sanitize(server_name)}__#{sanitize(tool_name)}"
    fit_name(base, "#{server_name}:#{tool_name}")
  end

  @spec from_map(String.t(), term(), names()) :: {:ok, t()} | {:error, String.t()}
  defp from_map(
         server_name,
         %{"name" => name, "inputSchema" => %{"type" => "object"} = schema} = tool,
         seen
       )
       when is_binary(name) and name != "" do
    with {:ok, description} <- description(tool, name),
         {:ok, _input_validator} <- compile_schema(schema, "inputSchema"),
         {:ok, output_validator} <- compile_output_schema(tool) do
      {:ok,
       %__MODULE__{
         server_name: server_name,
         name: name,
         safe_name: unique_name(safe_name(server_name, name), seen),
         description: description,
         input_schema: schema,
         output_validator: output_validator
       }}
    end
  end

  defp from_map(_server_name, _tool, _seen),
    do: {:error, "MCP tools/list result contains an invalid tool definition"}

  @spec description(map(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp description(tool, name) do
    case Map.get(tool, "description", "") do
      "" -> {:ok, "MCP tool #{name}"}
      desc when is_binary(desc) -> {:ok, desc}
      _ -> {:error, "MCP tools/list result contains an invalid tool definition description"}
    end
  end

  @spec compile_output_schema(map()) :: {:ok, JSV.Root.t() | nil} | {:error, String.t()}
  defp compile_output_schema(tool) do
    case Map.fetch(tool, "outputSchema") do
      :error -> {:ok, nil}
      {:ok, schema} -> compile_schema(schema, "outputSchema")
    end
  end

  @spec compile_schema(term(), String.t()) :: {:ok, JSV.Root.t()} | {:error, String.t()}
  defp compile_schema(schema, field) when is_map(schema) do
    dialect = Map.get(schema, "$schema", @draft_2020_12)

    with {:ok, meta} <- dialect_validator(dialect, field),
         :ok <- validate_schema(schema, meta, field) do
      case JSV.build(schema, @schema_build_opts) do
        {:ok, validator} ->
          {:ok, validator}

        {:error, reason} ->
          {:error, "MCP tools/list invalid #{field}: #{Exception.message(reason)}"}
      end
    end
  end

  defp compile_schema(_schema, field),
    do: {:error, "MCP tools/list #{field} must be a JSON Schema object"}

  @spec dialect_validator(term(), String.t()) :: {:ok, JSV.Root.t()} | {:error, String.t()}
  defp dialect_validator(dialect, _field) when dialect in [@draft_2020_12, @draft_2020_12 <> "#"],
    do: {:ok, @meta_2020_12}

  defp dialect_validator(dialect, _field) when dialect in [@draft_07, @draft_07 <> "#"],
    do: {:ok, @meta_07}

  defp dialect_validator(_dialect, field),
    do: {:error, "MCP tools/list #{field} declares an unsupported JSON Schema dialect"}

  @spec validate_schema(map(), JSV.Root.t(), String.t()) :: :ok | {:error, String.t()}
  defp validate_schema(schema, meta, field) do
    case JSV.validate(schema, meta, cast: false) do
      {:ok, _validated} -> :ok
      {:error, _reason} -> {:error, "MCP tools/list #{field} is not a valid JSON Schema"}
    end
  end

  @spec unique_name(String.t(), names()) :: String.t()
  defp unique_name(name, seen) when is_map_key(seen, name), do: unique_name(name, seen, 2)
  defp unique_name(name, _seen), do: name

  @spec unique_name(String.t(), names(), pos_integer()) :: String.t()
  defp unique_name(name, seen, index) do
    suffix = "_#{index}"
    candidate = String.slice(name, 0, @max_tool_name_length - String.length(suffix)) <> suffix

    if Map.has_key?(seen, candidate) do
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
