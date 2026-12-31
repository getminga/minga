defmodule Minga.Keymap.ExtensionShortcuts do
  @moduledoc "Compiles and layers static shortcuts for focused extension contributions."

  alias Minga.Extension.PublicationValidation
  alias Minga.Keymap.{Bindings, KeyParser}
  alias Minga.Keymap.Bindings.Node

  @type scope :: {:sidebar | :panel | :semantic_panel, String.t()}
  @type defaults :: %{trie: Bindings.node_t(), actions: %{atom() => String.t()}}
  @type scopes :: %{scope() => defaults()}
  @type error :: {:keybind_registration_failed, term(), String.t()}

  @native_keys %{{9, 0} => "TAB", {9, 0x01} => "S-TAB", {13, 0} => "RET", {27, 0} => "ESC"}

  @doc "Whether a scope names one focusable extension contribution."
  defguard focused_scope?(scope)
           when is_tuple(scope) and tuple_size(scope) == 2 and
                  elem(scope, 0) in [:sidebar, :panel, :semantic_panel] and
                  is_binary(elem(scope, 1)) and byte_size(elem(scope, 1)) > 0

  @doc "Rejects keys owned by the host on a focused extension surface."
  @spec validate_sequence([Bindings.key()]) :: :ok | {:error, String.t()}
  def validate_sequence([{32, 0} | _]), do: {:error, "unmodified Space starts the leader"}

  def validate_sequence(keys) do
    case Enum.find_value(keys, &Map.get(@native_keys, &1)) do
      nil -> :ok
      key -> {:error, "#{key} is reserved for native focus and controls"}
    end
  end

  @doc "Layers an exact user command, prefix, or unbind over the defaults without hiding siblings."
  @spec effective_trie(Bindings.node_t(), Bindings.node_t()) :: Bindings.node_t()
  def effective_trie(defaults, %Node{children: children}) when map_size(children) == 0,
    do: defaults

  def effective_trie(defaults, overrides) do
    {trie, _user_binding?} = layer(defaults, overrides)
    trie
  end

  @spec layer(Bindings.node_t(), Bindings.node_t()) :: {Bindings.node_t(), boolean()}
  defp layer(_base, %Node{command: command} = override)
       when command != nil and command != {:focused_unbound},
       do: {%{override | children: %{}}, true}

  defp layer(base, overrides) do
    {children, user_prefix?} =
      Enum.reduce(overrides.children, {base.children, false}, fn {key, override},
                                                                 {children, user?} ->
        {child, bound?} = layer(Map.get(children, key, %Node{}), override)

        children =
          if child.command == nil and map_size(child.children) == 0,
            do: Map.delete(children, key),
            else: Map.put(children, key, child)

        {children, user? or bound?}
      end)

    if user_prefix? or overrides.command == {:focused_unbound},
      do: {%{base | children: children, command: nil, description: nil}, user_prefix?},
      else: {%{base | children: children}, false}
  end

  @spec compile(term()) :: {:ok, [Minga.Extension.keybind_spec()], scopes()} | {:error, error()}
  def compile(rows) when is_list(rows) do
    Enum.reduce_while(rows, {:ok, [], %{}}, fn row, {:ok, regular, focused} ->
      case compile_row(row, regular, focused) do
        {:ok, _, _} = result -> {:cont, result}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, regular, focused} -> {:ok, Enum.reverse(regular), focused}
      error -> error
    end
  end

  def compile(_invalid), do: error(:schema, "expected a list of keybind declarations")

  @spec compile_row(term(), [Minga.Extension.keybind_spec()], scopes()) ::
          {:ok, [Minga.Extension.keybind_spec()], scopes()} | {:error, error()}
  defp compile_row(
         {{scope, :normal}, key, command, description, opts},
         regular,
         focused
       )
       when focused_scope?(scope) and is_binary(key) and is_atom(command) and not is_nil(command) and
              is_binary(description) and is_list(opts) do
    defaults = Map.get(focused, scope, %{trie: Bindings.new(), actions: %{}})

    with {:ok, action} <- action_id(scope, opts),
         {:ok, keys} <- KeyParser.parse(key),
         :ok <- validate_sequence(keys),
         :ok <- reserve_sequence(defaults.trie, keys, command),
         :ok <- reserve_command(defaults.actions, command, action) do
      defaults = %{
        trie: Bindings.bind(defaults.trie, keys, command, description),
        actions: Map.put(defaults.actions, command, action)
      }

      {:ok, regular, Map.put(focused, scope, defaults)}
    else
      {:error, reason} -> error(key, reason)
    end
  end

  defp compile_row({{{kind, _}, _mode}, key, _, _, _}, _regular, _focused)
       when kind in [:sidebar, :panel, :semantic_panel],
       do:
         error(
           key,
           "focused bindings require a nonempty ID, Normal mode, a command atom and a description"
         )

  defp compile_row({mode, key, command, description, opts} = row, regular, focused)
       when is_binary(key) and is_atom(command) and is_binary(description) and is_list(opts) do
    if Keyword.keyword?(opts) and not Keyword.has_key?(opts, :sidebar_action) and
         not Keyword.has_key?(opts, :panel_action) and
         (is_atom(mode) or match?({scope, state} when is_atom(scope) and is_atom(state), mode)) do
      case KeyParser.parse(key) do
        {:ok, _keys} -> {:ok, [row | regular], focused}
        {:error, reason} -> error(key, reason)
      end
    else
      error(
        key,
        "sidebar_action and panel_action require their matching focused scope and valid keybind options"
      )
    end
  end

  defp compile_row(_row, _regular, _focused),
    do: error(:schema, "expected {mode, key, command, description, options}")

  @spec action_id(scope(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  defp action_id({kind, id}, opts) do
    selector = if kind == :sidebar, do: :sidebar_action, else: :panel_action

    cond do
      not PublicationValidation.id?(id) ->
        {:error, "expected a nonempty contribution ID"}

      not Keyword.keyword?(opts) or
          Enum.any?(opts, fn {key, _} -> key not in [selector, :default] end) ->
        {:error, "focused #{kind} bindings accept #{selector} and default options only"}

      not is_boolean(Keyword.get(opts, :default, true)) ->
        {:error, "default must be a boolean"}

      true ->
        action = Keyword.get(opts, selector)

        if PublicationValidation.text?(action, 255) and action != "" and
             (kind != :sidebar or action not in ["key", "mouse"]),
           do: {:ok, action},
           else: {:error, "#{selector} must name a displayed plain action"}
    end
  end

  @spec reserve_sequence(Bindings.node_t(), [Bindings.key()], atom()) ::
          :ok | {:error, String.t()}
  defp reserve_sequence(trie, keys, command) do
    case Bindings.lookup_sequence(trie, keys) do
      {:command, _, _} ->
        {:error, "duplicate focused key sequence"}

      _ ->
        case Bindings.overlap_warning(trie, keys, command) do
          nil -> :ok
          warning -> {:error, warning}
        end
    end
  end

  @spec reserve_command(%{atom() => String.t()}, atom(), String.t()) :: :ok | {:error, String.t()}
  defp reserve_command(actions, command, action) do
    case Map.get(actions, command) do
      nil -> :ok
      ^action -> :ok
      _other -> {:error, "#{inspect(command)} already names another action in this contribution"}
    end
  end

  @spec error(term(), String.t()) :: {:error, error()}
  defp error(key, reason), do: {:error, {:keybind_registration_failed, key, reason}}
end
