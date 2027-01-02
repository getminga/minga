defmodule Minga.LiveDefinition.Syntax do
  @moduledoc "Parses restricted review definitions without interning source names or expanding code."

  @namespace "Elixir.Minga.LiveDefinition.Units."
  @max_files 16
  @max_source_bytes 64 * 1024
  @max_functions 64
  @comparisons [:==, :!=, :===, :!==, :<, :>, :<=, :>=]
  @boolean_binary [:and, :or, :&&, :||]
  @traversals ~w(map filter find all?)

  @type entry :: {String.t(), String.t(), non_neg_integer()}
  @type source :: {String.t(), String.t()}
  @typep call :: {:local, String.t(), non_neg_integer()} | entry()
  @typep callable :: %{entry() => {visibility :: :public | :private, [call()]}}
  @typep rejected :: {:error, String.t()}

  @doc "Identifies module names reserved exclusively for restricted definitions."
  @spec reserved?(module() | String.t()) :: boolean()
  def reserved?(module) when is_atom(module), do: reserved?(Atom.to_string(module))
  def reserved?(module) when is_binary(module), do: String.starts_with?(module, @namespace)

  @doc "Checks an immutable source set against the declared inventory and entry before preparation."
  @spec validate([source()], [String.t()], entry()) :: :ok | rejected()
  def validate([_ | _] = sources, modules, entry) do
    with :ok <- check_size(sources),
         {:ok, functions} <- parse_sources(sources),
         :ok <- compare_inventory(functions, modules),
         :ok <- check_entry(functions, entry) do
      check_calls(functions)
    end
  end

  def validate(_sources, _modules, _entry), do: {:error, "Invalid source file count"}

  @spec check_size([source()]) :: :ok | rejected()
  defp check_size(sources) do
    bytes = Enum.sum_by(sources, fn {_file, source} -> byte_size(source) end)

    cond do
      length(sources) > @max_files -> {:error, "Invalid source file count"}
      bytes > @max_source_bytes -> {:error, "Source exceeds the size limit"}
      true -> :ok
    end
  end

  @spec parse_sources([source()]) :: {:ok, callable()} | rejected()
  defp parse_sources(sources) do
    parse = fn {file, source}, functions ->
      case Code.string_to_quoted(source, static_atoms_encoder: &encode_name/2) do
        {:ok, ast} -> each(block(ast), functions, &parse_module/2)
        {:error, _diagnostic} -> {:error, "Cannot parse #{file}"}
      end
    end

    each(sources, %{}, parse)
  end

  @spec encode_name(String.t(), keyword()) :: {:ok, {:name, String.t()}} | {:error, String.t()}
  defp encode_name(name, _metadata) when byte_size(name) <= 96, do: {:ok, {:name, name}}
  defp encode_name(_name, _metadata), do: {:error, "A source name exceeds the size limit"}

  @spec parse_module(term(), callable()) :: {:ok, callable()} | rejected()
  defp parse_module({{:name, "defmodule"}, _, [alias_ast, [do: body]]}, functions) do
    with {:ok, name} <- module_name(alias_ast),
         :ok <- check_module(name, functions),
         {:ok, result} <- each(block(body), functions, &parse_function(name, &1, &2)) do
      if map_size(result) > map_size(functions),
        do: {:ok, result},
        else: {:error, "A declared module must contain at least one function"}
    end
  end

  defp parse_module(_ast, _functions),
    do: {:error, "Only declared modules are allowed at file level"}

  @spec check_module(String.t(), callable()) :: :ok | rejected()
  defp check_module(module, functions) do
    cond do
      not reserved?(module) ->
        {:error, "Module must use the reserved live definition namespace"}

      Enum.any?(functions, fn {{name, _, _}, _} -> name == module end) ->
        {:error, "Duplicate module #{module}"}

      true ->
        :ok
    end
  end

  @spec parse_function(String.t(), term(), callable()) :: {:ok, callable()} | rejected()
  defp parse_function(module, {{:name, kind}, _, [{{:name, name}, _, args}, body]}, functions)
       when kind in ["def", "defp"] and is_list(args) do
    key = {module, name, length(args)}
    visibility = if kind == "def", do: :public, else: :private

    with :ok <- check_function_name(name),
         {:ok, expression} <- function_body(body) do
      if Enum.all?(args, &pattern?/1),
        do: record_clause(functions, key, visibility, expression),
        else: {:error, "Unsupported parameter pattern in #{name}"}
    end
  end

  defp parse_function(_module, _ast, _functions),
    do: {:error, "Only named fixed-arity function clauses are allowed in a module"}

  @spec check_function_name(String.t()) :: :ok | rejected()
  defp check_function_name(name) do
    if Regex.match?(~r/\A[a-z][a-z0-9_]*[!?]?\z/, name) and
         name not in ~w(module_info behaviour_info),
       do: :ok,
       else: {:error, "Unsupported function name #{name}"}
  end

  defp function_body([{key, body}]) when key in [:do, {:name, "do"}], do: {:ok, body}
  defp function_body(_body), do: {:error, "Unsupported function body"}

  @spec record_clause(callable(), entry(), :public | :private, term()) ::
          {:ok, callable()} | rejected()
  defp record_clause(functions, key, visibility, expression) do
    case Map.get(functions, key, {visibility, []}) do
      {^visibility, calls} ->
        add_clause(functions, key, visibility, expression, calls)

      {_other, _calls} ->
        {:error, "Function visibility must be consistent across its clauses"}
    end
  end

  defp add_clause(functions, key, visibility, body, calls) do
    if map_size(functions) < @max_functions or Map.has_key?(functions, key) do
      with {:ok, calls} <- expression(body, calls) do
        {:ok, Map.put(functions, key, {visibility, calls})}
      end
    else
      {:error, "Too many functions in the source unit"}
    end
  end

  @spec expression(term(), [call()]) :: {:ok, [call()]} | rejected()
  defp expression({{:name, _name}, _, nil}, calls), do: {:ok, calls}
  defp expression({:name, name}, calls) when is_binary(name), do: {:ok, calls}

  defp expression(value, calls)
       when is_binary(value) or is_number(value) or value in [true, false, nil],
       do: {:ok, calls}

  defp expression({:__block__, _, body}, calls), do: expressions(body, calls)

  defp expression({:=, _, [target, value]}, calls) do
    if pattern?(target), do: expression(value, calls), else: {:error, "Unsupported match pattern"}
  end

  defp expression({op, _, [left, right]}, calls) when op in @comparisons or op in @boolean_binary,
    do: expressions([left, right], calls)

  defp expression({op, _, [value]}, calls) when op in [:not, :!], do: expression(value, calls)

  defp expression({:|>, _, [value, {{:name, _}, _, args} = call]}, calls) when is_list(args),
    do: expression(put_elem(call, 2, [value | args]), calls)

  defp expression({:|>, _, [value, {{:., _, _}, _, args} = call]}, calls) when is_list(args),
    do: expression(put_elem(call, 2, [value | args]), calls)

  defp expression({{:name, "if"}, _, [condition, branches]}, calls) do
    case branches do
      [{key, binding}] when key in [:do, {:name, "do"}] ->
        expressions([condition, binding], calls)

      [{first, yes}, {second, no}]
      when first in [:do, {:name, "do"}] and second in [:else, {:name, "else"}] ->
        expressions([condition, yes, no], calls)

      _other ->
        {:error, "Unsupported if branches"}
    end
  end

  defp expression({{:name, "case"}, _, [value, [do: clauses]]}, calls) when is_list(clauses) do
    with {:ok, calls} <- expression(value, calls), do: each(clauses, calls, &branch/2)
  end

  defp expression({{:., _, [alias_ast, {:name, name}]}, _, args}, calls) when is_list(args) do
    with {:ok, module} <- module_name(alias_ast), do: remote_call(module, name, args, calls)
  end

  defp expression({{:name, name}, _, args}, calls) when is_list(args),
    do: expressions(args, [{:local, name, length(args)} | calls])

  defp expression({:{}, _, members}, calls), do: expressions(members, calls)
  defp expression({:%{}, _, entries}, calls), do: each(entries, calls, &map_entry/2)
  defp expression({first, second}, calls), do: expressions([first, second], calls)
  defp expression(list, calls) when is_list(list), do: expressions(list, calls)
  defp expression(_ast, _calls), do: {:error, "Unsupported expression in a live definition"}

  @spec remote_call(String.t(), String.t(), [term()], [call()]) :: {:ok, [call()]} | rejected()
  defp remote_call("Elixir.String", "split", [text, separator, opts], calls)
       when is_binary(separator) and byte_size(separator) > 0 and
              opts in [[], [{{:name, "trim"}, true}], [{{:name, "trim"}, false}]],
       do: expression(text, calls)

  defp remote_call("Elixir.String", "contains?", [text, needle], calls) when is_binary(needle),
    do: expression(text, calls)

  defp remote_call("Elixir.Enum", "with_index", [list], calls), do: expression(list, calls)

  defp remote_call("Elixir.Enum", name, [list, {:fn, _, [clause]}], calls)
       when name in @traversals do
    with {:ok, calls} <- expression(list, calls), do: branch(clause, calls)
  end

  defp remote_call(module, name, args, calls) do
    if reserved?(module),
      do: expressions(args, [{module, name, length(args)} | calls]),
      else: {:error, "Unsupported call #{module}.#{name}/#{length(args)}"}
  end

  defp branch({:->, _, [[target], body]}, calls) do
    if pattern?(target), do: expression(body, calls), else: {:error, "Unsupported branch pattern"}
  end

  defp branch(_other, _calls), do: {:error, "Unsupported branch"}

  defp map_entry({key, value}, calls), do: expressions([key, value], calls)
  defp map_entry(_other, _calls), do: {:error, "Unsupported map entry"}

  defp pattern?({{:name, _name}, _, nil}), do: true
  defp pattern?({:name, name}) when is_binary(name), do: true
  defp pattern?({:{}, _, elements}), do: Enum.all?(elements, &pattern?/1)
  defp pattern?({:%{}, _, entries}), do: Enum.all?(entries, &map_pattern_entry?/1)
  defp pattern?({left, right}), do: pattern?(left) and pattern?(right)
  defp pattern?(items) when is_list(items), do: Enum.all?(items, &pattern?/1)
  defp pattern?(value), do: is_binary(value) or is_number(value) or value in [true, false, nil]

  defp map_pattern_entry?({{:name, _key}, value}), do: pattern?(value)
  defp map_pattern_entry?({key, value}) when is_binary(key) or is_number(key), do: pattern?(value)
  defp map_pattern_entry?(_other), do: false

  defp expressions(values, calls), do: each(values, calls, &expression/2)

  defp block({:__block__, _, expressions}), do: expressions
  defp block(expression), do: [expression]

  @spec module_name(term()) :: {:ok, String.t()} | rejected()
  defp module_name({:__aliases__, _, parts}) do
    case parts do
      [{:name, "Elixir"} | names] -> literal_module_name(names)
      names -> literal_module_name(names)
    end
  end

  defp module_name(_other), do: {:error, "The module name must be a literal alias"}

  defp literal_module_name(parts) do
    names = for {:name, name} <- parts, do: name

    if names != [] and length(names) == length(parts),
      do: {:ok, Enum.join(["Elixir" | names], ".")},
      else: {:error, "The module name must be a literal alias"}
  end

  defp compare_inventory(functions, modules) do
    actual = functions |> Map.keys() |> MapSet.new(&elem(&1, 0))

    if actual == MapSet.new(modules),
      do: :ok,
      else: {:error, "Source does not match the declared module inventory"}
  end

  defp check_entry(functions, entry) do
    case Map.get(functions, entry) do
      {:public, _calls} -> :ok
      _other -> {:error, "The declared entry must be a public function"}
    end
  end

  @spec check_calls(callable()) :: :ok | rejected()
  defp check_calls(functions) do
    graph = :digraph.new()

    try do
      Enum.each(Map.keys(functions), &:digraph.add_vertex(graph, &1))

      with {:ok, _graph} <- each(functions, graph, &edges(&1, &2, functions)) do
        if :digraph_utils.is_acyclic(graph),
          do: :ok,
          else: {:error, "Recursive calls are unavailable in a live definition"}
      end
    after
      :digraph.delete(graph)
    end
  end

  defp edges({{module, _, _} = caller, {_visibility, calls}}, graph, functions) do
    each(calls, graph, fn
      {:local, name, arity}, graph ->
        add_edge(
          graph,
          caller,
          {module, name, arity},
          Map.has_key?(functions, {module, name, arity})
        )

      target, graph ->
        add_edge(graph, caller, target, match?({:public, _}, Map.get(functions, target)))
    end)
  end

  defp add_edge(graph, caller, target, true) do
    :digraph.add_edge(graph, caller, target)
    {:ok, graph}
  end

  defp add_edge(_graph, _caller, {module, name, arity}, false),
    do: {:error, "Undeclared helper #{module}.#{name}/#{arity}"}

  defp each(items, initial, fun) do
    Enum.reduce_while(items, {:ok, initial}, fn item, {:ok, result} ->
      case fun.(item, result) do
        {:ok, _next} = ok -> {:cont, ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end
end
