defmodule Minga.MCP.Tool do
  @moduledoc """
  A server tool with its original name and locally validated schemas. JSON Schema 2020-12 and draft-07 are supported without fetching remote references.
  """

  @draft_2020_12 "https://json-schema.org/draft/2020-12/schema"
  @draft_07 "http://json-schema.org/draft-07/schema"
  @schema_build_opts [resolver: [], atoms: false]
  @max_input_depth 32
  @max_input_nodes 8_192
  @max_enum_choices 5
  @max_enum_choice_bytes 96
  @meta_2020_12 JSV.build!(%{"$ref" => @draft_2020_12}, @schema_build_opts)
  @meta_07 JSV.build!(%{"$ref" => @draft_07}, @schema_build_opts)

  @enforce_keys [:name, :description, :input_schema, :input_validator]
  defstruct [:name, :description, :input_schema, :input_validator, :output_validator]

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          input_schema: map(),
          input_validator: JSV.Root.t() | :limit,
          output_validator: JSV.Root.t() | nil
        }

  @doc "Validates all pages of a tool catalog before publishing any of its entries."
  @spec from_list([term()]) :: {:ok, [t()]} | {:error, String.t()}
  def from_list(tools) when is_list(tools), do: build_tools(tools, [])

  @doc "Rejects oversized argument trees before copying them to a validation worker."
  @spec check_argument_size(map()) :: :ok | {:error, String.t()}
  def check_argument_size(args) do
    if within_input_limits?(args),
      do: :ok,
      else: {:error, "MCP tool arguments exceed the size or nesting limit"}
  end

  @doc "Checks arguments against a compiled input schema without changing them."
  @spec validate_arguments(JSV.Root.t(), map()) :: :ok | {:error, String.t()}
  def validate_arguments(%JSV.Root{} = validator, args) do
    validation_args =
      case canonical_numbers(args) do
        :unchanged -> args
        {:changed, normalized} -> normalized
      end

    case JSV.validate(validation_args, validator, cast: false) do
      {:ok, _validated} ->
        :ok

      {:error, %JSV.ValidationError{errors: [first | _] = errors}} ->
        error =
          Enum.find(
            errors,
            first,
            &(&1.kind not in [
                :properties,
                :items,
                :prefixItems,
                :additionalProperties,
                :patternProperties,
                :propertyNames
              ])
          )

        field = declared_field(error.schema_path)

        {:error,
         "MCP tool arguments do not match inputSchema: #{field}#{argument_error_detail(error)}"}
    end
  end

  # JSV's uniqueItems uses exact term equality, but JSON Schema considers 1 and 1.0 equal.
  # Canonicalize only for validation, never for the wire request.
  @spec canonical_numbers(term()) :: :unchanged | {:changed, term()}
  defp canonical_numbers(value) when is_float(value) do
    integer = trunc(value)
    if integer == value, do: {:changed, integer}, else: :unchanged
  end

  defp canonical_numbers(map) when is_map(map) do
    Enum.reduce(map, :unchanged, fn {key, value}, acc ->
      case {canonical_numbers(value), acc} do
        {:unchanged, _} -> acc
        {{:changed, value}, :unchanged} -> {:changed, Map.put(map, key, value)}
        {{:changed, value}, {:changed, updated}} -> {:changed, Map.put(updated, key, value)}
      end
    end)
  end

  defp canonical_numbers([head | tail]) do
    case {canonical_numbers(head), canonical_numbers(tail)} do
      {:unchanged, :unchanged} -> :unchanged
      {{:changed, head}, :unchanged} -> {:changed, [head | tail]}
      {:unchanged, {:changed, tail}} -> {:changed, [head | tail]}
      {{:changed, head}, {:changed, tail}} -> {:changed, [head | tail]}
    end
  end

  defp canonical_numbers(_value), do: :unchanged

  # Schema paths contain declared names. Data paths can contain arbitrary argument keys.
  @spec declared_field(list()) :: String.t()
  defp declared_field([{:properties, name} | _]) when is_binary(name),
    do: "#{inspect(name, printable_limit: 80)}: "

  defp declared_field([_ | rest]), do: declared_field(rest)
  defp declared_field([]), do: ""

  @spec argument_error_detail(JSV.Validator.Error.t()) :: String.t()
  defp argument_error_detail(%{kind: :required, args: args}),
    do: "missing required fields #{Enum.join(Map.new(args).required, ", ")}"

  defp argument_error_detail(%{kind: :type, args: args}) do
    types = Enum.join(List.wrap(Map.new(args).type), " or ")
    "expected a value of type #{types}"
  end

  defp argument_error_detail(%{kind: :enum, args: args}),
    do: choice_detail(Map.new(args).enum)

  defp argument_error_detail(%{kind: :const, args: args}),
    do: choice_detail([Map.new(args).const])

  defp argument_error_detail(%{kind: :anyOf, args: args, data_path: path}) do
    branches =
      Enum.reduce_while(Map.new(args).invalidated, [], fn {_index, errors}, branches ->
        case branch_choices(errors, path) do
          nil -> {:halt, nil}
          values -> {:cont, [values | branches]}
        end
      end)

    case branches do
      nil -> "did not satisfy anyOf"
      branches -> branches |> Enum.reverse() |> Stream.concat() |> choice_detail()
    end
  end

  defp argument_error_detail(%{kind: :minimum, args: args}),
    do: "expected a value of at least #{Map.new(args).n}"

  defp argument_error_detail(%{kind: :maximum, args: args}),
    do: "expected a value of at most #{Map.new(args).n}"

  defp argument_error_detail(%{kind: :boolean_schema, args: args}) do
    case Map.get(Map.new(args), :keyword) do
      :additionalProperties -> "additional fields are not allowed"
      :items -> "additional array items are not allowed"
      :additionalItems -> "additional array items are not allowed"
      keyword when is_atom(keyword) and not is_nil(keyword) -> "did not satisfy #{keyword}"
      nil -> "a value is not allowed by the schema"
    end
  end

  defp argument_error_detail(%{kind: kind}), do: "did not satisfy #{kind}"

  # Only list a disjunction's choices when every branch is restricted to literals or null.
  @spec branch_choices([JSV.Validator.Error.t()], list()) :: [term()] | nil
  defp branch_choices([%{kind: :type, data_path: path, args: args}], path) do
    if Map.new(args).type == :null, do: [nil]
  end

  defp branch_choices(errors, path) do
    Enum.find_value(errors, fn
      %{kind: :enum, data_path: ^path, args: args} -> Map.new(args).enum
      %{kind: :const, data_path: ^path, args: args} -> [Map.new(args).const]
      _error -> nil
    end)
  end

  @spec choice_detail(Enumerable.t()) :: String.t()
  defp choice_detail(values) do
    {preview, rest} = values |> Enum.take(@max_enum_choices + 1) |> Enum.split(@max_enum_choices)
    choices = Enum.flat_map(preview, &choice_preview/1)

    case choices do
      [] ->
        "expected one of the declared choices (too large to show)"

      choices ->
        suffix =
          if rest != [] or length(choices) != length(preview),
            do: " (more choices omitted)",
            else: ""

        "expected one of: #{Enum.join(choices, ", ")}#{suffix}"
    end
  end

  @spec choice_preview(term()) :: [String.t()]
  defp choice_preview(choice) do
    # Skip large terms before encoding and cap the result in case JSON escaping expands it.
    with size when size <= @max_enum_choice_bytes <- :erlang.external_size(choice),
         encoded when byte_size(encoded) <= @max_enum_choice_bytes <- JSON.encode!(choice) do
      [encoded]
    else
      _too_large -> []
    end
  end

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
         {:ok, input_validator} <- compile_input_schema(schema),
         {:ok, output_validator} <- compile_output_schema(tool) do
      {:ok,
       %__MODULE__{
         name: name,
         description: description,
         input_schema: schema,
         input_validator: input_validator,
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

  @spec compile_input_schema(map()) :: {:ok, JSV.Root.t() | :limit} | {:error, String.t()}
  defp compile_input_schema(schema) do
    with {:ok, validator} <- compile_schema(schema, "inputSchema") do
      {:ok, if(within_input_limits?(schema), do: validator, else: :limit)}
    end
  end

  @spec within_input_limits?(map()) :: boolean()
  defp within_input_limits?(input),
    do: is_integer(remaining_nodes(input, @max_input_depth, @max_input_nodes))

  @spec remaining_nodes(term(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer() | :limit
  defp remaining_nodes(_value, _depth, 0), do: :limit
  defp remaining_nodes(_value, 0, _left), do: :limit
  defp remaining_nodes(map, _depth, left) when is_map(map) and map_size(map) >= left, do: :limit

  defp remaining_nodes(map, depth, left) when is_map(map) do
    Enum.reduce_while(map, left - 1, fn {_key, value}, left ->
      count_child(value, depth, left)
    end)
  end

  defp remaining_nodes(list, depth, left) when is_list(list) do
    Enum.reduce_while(list, left - 1, fn value, left -> count_child(value, depth, left) end)
  end

  defp remaining_nodes(_value, _depth, left), do: left - 1

  @spec count_child(term(), pos_integer(), non_neg_integer()) ::
          {:cont, non_neg_integer()} | {:halt, :limit}
  defp count_child(value, depth, left) do
    case remaining_nodes(value, depth - 1, left) do
      :limit -> {:halt, :limit}
      left -> {:cont, left}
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

        {:error, _reason} ->
          {:error, "MCP tools/list invalid #{field}"}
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
