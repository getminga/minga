defmodule Minga.Keymap.NativeLeaderGroup do
  @moduledoc "A native GUI alternative to a single leader command."

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.KeyParser

  @type t :: {String.t(), %{Bindings.key() => {atom(), String.t()}}}

  @doc "Parses a labeled group of single keys relative to the base binding."
  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse({label, [_ | _] = entries}) when is_binary(label) and label != "" do
    with {:ok, children} <- Enum.reduce_while(entries, {:ok, %{}}, &parse_child/2) do
      {:ok, {label, children}}
    end
  end

  def parse(_), do: {:error, "native_gui_group must be a label and a nonempty list of bindings"}

  @spec parse_child(term(), {:ok, map()}) :: {:cont, {:ok, map()}} | {:halt, {:error, String.t()}}
  defp parse_child({key, command, description}, {:ok, children})
       when is_binary(key) and is_atom(command) and not is_nil(command) and is_binary(description) do
    case KeyParser.parse(key) do
      {:ok, [child]} when not is_map_key(children, child) ->
        {:cont, {:ok, Map.put(children, child, {command, description})}}

      _ ->
        {:halt, {:error, "native_gui_group keys must be distinct single keys: #{inspect(key)}"}}
    end
  end

  defp parse_child(_, _), do: {:halt, {:error, "invalid native_gui_group binding"}}

  @doc "Replaces the base commands with groups without replacing explicitly bound children."
  @spec project(Bindings.node_t(), %{[Bindings.key()] => t()}) :: Bindings.node_t()
  def project(trie, groups) do
    groups
    |> Enum.sort_by(fn {keys, _group} -> length(keys) end)
    |> Enum.reduce(trie, &put_group/2)
  end

  @spec put_group({[Bindings.key()], t()}, Bindings.node_t()) :: Bindings.node_t()
  defp put_group({parent, {label, children}}, trie) do
    reversed = Enum.reverse(parent)
    root = Enum.reduce(children, Bindings.unbind(trie, parent), &put_child(&1, &2, reversed))

    case Bindings.lookup_sequence(root, parent) do
      {:prefix, _} -> Bindings.bind_prefix(root, parent, label)
      :not_found -> root
    end
  end

  @spec put_child({Bindings.key(), {atom(), String.t()}}, Bindings.node_t(), [Bindings.key()]) ::
          Bindings.node_t()
  defp put_child({key, {command, description}}, root, reversed) do
    path = Enum.reverse(reversed, [key])

    case Bindings.lookup_sequence(root, path) do
      :not_found -> Bindings.bind(root, path, command, description)
      _existing -> root
    end
  end
end
