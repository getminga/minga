defmodule Minga.MCP.Tool do
  @moduledoc """
  A server tool with its original name and locally validated schemas. JSON Schema 2020-12 and draft-07 are supported without fetching remote references.
  """

  @draft_2020_12 "https://json-schema.org/draft/2020-12/schema"
  @draft_07 "http://json-schema.org/draft-07/schema"
  @schema_build_opts [resolver: [], atoms: false]
  @meta_2020_12 JSV.build!(%{"$ref" => @draft_2020_12}, @schema_build_opts)
  @meta_07 JSV.build!(%{"$ref" => @draft_07}, @schema_build_opts)

  @enforce_keys [:name, :description, :input_schema]
  defstruct [:name, :description, :input_schema, :output_validator]

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          input_schema: map(),
          output_validator: JSV.Root.t() | nil
        }

  @doc "Validates all pages of a tool catalog before publishing any of its entries."
  @spec from_list([term()]) :: {:ok, [t()]} | {:error, String.t()}
  def from_list(tools) when is_list(tools), do: build_tools(tools, [])

  @spec build_tools([term()], [t()]) :: {:ok, [t()]} | {:error, String.t()}
  defp build_tools([], acc), do: {:ok, Enum.reverse(acc)}

  defp build_tools([definition | rest], acc) do
    with {:ok, tool} <- from_map(definition) do
      build_tools(rest, [tool | acc])
    end
  end

  @spec from_map(term()) :: {:ok, t()} | {:error, String.t()}
  defp from_map(%{"name" => name, "inputSchema" => %{"type" => "object"} = schema} = tool)
       when is_binary(name) and name != "" do
    with {:ok, description} <- description(tool, name),
         {:ok, _input_validator} <- compile_schema(schema, "inputSchema"),
         {:ok, output_validator} <- compile_output_schema(tool) do
      {:ok,
       %__MODULE__{
         name: name,
         description: description,
         input_schema: schema,
         output_validator: output_validator
       }}
    end
  end

  defp from_map(_tool), do: {:error, "MCP tools/list result contains an invalid tool definition"}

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
end
