defmodule Minga.Extension.PublicationValidation do
  @moduledoc false

  alias Minga.RenderModel.UI.{Action, ExtensionPanel.Content, ExtensionPanel.Panel}

  alias Content.{
    KeyValue,
    Progress,
    Separator,
    StyledRun,
    StyledText,
    Table,
    Text,
    Tree,
    TreeNode,
    Unknown
  }

  @max_publication_bytes 1_048_576
  @max_depth 64
  @max_blocks 4096
  @max_text16 65_535
  @max_text8 255

  @spec data(term()) :: :ok | {:error, term()}
  def data(term) do
    cond do
      :erlang.external_size(term) > @max_publication_bytes -> {:error, :publication_too_large}
      not data?(term, @max_depth) -> {:error, :invalid_publication_data}
      true -> :ok
    end
  end

  @spec text?(term(), non_neg_integer()) :: boolean()
  def text?(value, limit \\ @max_text16),
    do:
      is_binary(value) and byte_size(value) <= limit and String.valid?(value) and
        :binary.match(value, <<0>>) == :nomatch

  @spec id?(term()) :: boolean()
  def id?(value), do: value != "" and text?(value)

  @spec mfa?(term()) :: boolean()
  defp mfa?(nil), do: true

  defp mfa?({module, function}) when is_atom(module) and is_atom(function),
    do: function_exported?(module, function, 3)

  defp mfa?({module, function, args})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: function_exported?(module, function, 3 + length(args))

  defp mfa?(_), do: false

  @spec actions(term()) :: {:ok, [Action.t()]} | {:error, term()}
  def actions(actions), do: collect_actions(actions, %{}, [])

  @spec collect_actions(term(), %{String.t() => true}, [Action.t()]) ::
          {:ok, [Action.t()]} | {:error, term()}
  defp collect_actions([], _ids, acc), do: {:ok, Enum.reverse(acc)}

  defp collect_actions([attrs | rest], ids, acc) when map_size(ids) < @max_text8 do
    with {:ok, action} <- normalize_action(attrs) do
      cond do
        not text?(action.id, @max_text8) -> {:error, {:invalid, :action_id}}
        not text?(action.label) -> {:error, {:invalid, :action_label}}
        Map.has_key?(ids, action.id) -> {:error, {:duplicate_action_id, action.id}}
        true -> collect_actions(rest, Map.put(ids, action.id, true), [action | acc])
      end
    end
  end

  defp collect_actions(_actions, _ids, _acc), do: {:error, {:invalid, :actions}}

  @spec normalize_action(term()) :: {:ok, Action.t()} | {:error, term()}
  defp normalize_action(%Action{} = attrs) do
    attrs = Map.put_new(attrs, :native_input, :simple)

    if complete?(attrs, %Action{id: "", label: ""}),
      do: Action.new(attrs),
      else: {:error, {:invalid, :action}}
  end

  defp normalize_action(attrs), do: Action.new(attrs)

  @doc "Checks that a wire-facing record contains the fields of its known struct shape."
  @spec complete?(struct(), struct()) :: boolean()
  def complete?(value, shape) do
    map_size(value) == map_size(shape) and
      :maps.fold(fn field, _, complete -> complete and is_map_key(value, field) end, true, shape)
  end

  @spec recipients([Action.t()], term(), :panel | :transcript_enrichment) ::
          :ok | {:error, term()}
  def recipients(actions, handler, surface) do
    cond do
      not mfa?(handler) ->
        {:error, {:invalid, :action_handler}}

      Enum.any?(actions, &(not supported_command?(&1.editor_action))) ->
        {:error, {:unsupported, :editor_action}}

      surface == :transcript_enrichment and Enum.any?(actions, &(&1.native_input != :simple)) ->
        {:error, {:unsupported, :native_input}}

      surface == :transcript_enrichment ->
        :ok

      Enum.any?(actions, &(&1.enabled? and &1.id == "link")) ->
        {:error, {:reserved, :action_id, "link"}}

      Enum.any?(actions, &(&1.enabled? and is_nil(&1.editor_action) and is_nil(handler))) ->
        {:error, :action_handler_required}

      true ->
        :ok
    end
  end

  @spec supported_command?(Action.editor_action()) :: boolean()
  defp supported_command?(name) when is_atom(name), do: true
  defp supported_command?({:select_register, name}), do: is_binary(name)
  defp supported_command?(_other), do: false

  @spec panel(term()) :: :ok | {:error, term()}
  def panel(%Panel{
        panel_id: id,
        extension: extension,
        title: title,
        position: position,
        size: size,
        visible?: visible,
        content: blocks
      }) do
    cond do
      not (text?(id) and text?(extension) and text?(title)) ->
        {:error, :invalid_panel_text}

      position not in [:bottom, :right, :float] ->
        {:error, {:invalid, :position}}

      not size?(size) ->
        {:error, {:invalid, :size}}

      not is_boolean(visible) ->
        {:error, {:invalid, :visible}}

      true ->
        content(blocks)
    end
  end

  def panel(_), do: {:error, :invalid_panel_fields}

  @spec content(term()) :: :ok | {:error, term()}
  def content(blocks), do: content(blocks, 0)

  @spec content(term(), non_neg_integer()) :: :ok | {:error, term()}
  defp content([], _count), do: :ok

  defp content([block | rest], count) do
    case block_count(block) do
      n when is_integer(n) and n + count <= @max_blocks -> content(rest, n + count)
      _ -> {:error, {:invalid, :content}}
    end
  end

  defp content(_blocks, _count), do: {:error, {:invalid, :content}}

  @spec size?(term()) :: boolean()
  defp size?({:percent, size}), do: size in 1..100
  defp size?({:lines, size}), do: size in 1..65_535
  defp size?(_), do: false

  @spec block_count(term()) :: non_neg_integer() | :invalid
  defp block_count(%Text{text: text}),
    do: if(text?(text, @max_publication_bytes), do: 1, else: :invalid)

  defp block_count(%StyledText{runs: runs}) when is_list(runs) do
    if Enum.count_until(runs, 65_536) <= 65_535 and Enum.all?(runs, &run?/1),
      do: 1,
      else: :invalid
  end

  defp block_count(%Table{columns: columns, rows: rows, selected: selected}) when is_list(rows) do
    if cells?(columns) and Enum.all?(rows, &cells?/1) and
         (is_nil(selected) or selected in 0..(length(rows) - 1)//1),
       do: 1 + length(rows),
       else: :invalid
  end

  defp block_count(%KeyValue{pairs: pairs}) when is_list(pairs) do
    if Enum.all?(pairs, &pair?/1), do: length(pairs), else: :invalid
  end

  defp block_count(%Progress{label: label, percent: percent}) do
    if text?(label) and is_number(percent) and percent >= 0 and percent <= 100,
      do: 1,
      else: :invalid
  end

  defp block_count(%Tree{nodes: nodes}), do: tree_count(nodes, 0)
  defp block_count(%Separator{}), do: 1
  defp block_count(%Unknown{}), do: 1
  defp block_count(_), do: :invalid

  @spec run?(term()) :: boolean()
  defp run?(%StyledRun{text: text, fg: fg, attrs: attrs}) do
    text?(text, @max_publication_bytes) and fg in 0..0xFF_FFFF and is_map(attrs) and
      Enum.all?(attrs, fn {key, value} -> key in [:bold?, :italic?] and is_boolean(value) end)
  end

  defp run?(_), do: false

  @spec cells?(term()) :: boolean()
  defp cells?(cells),
    do: is_list(cells) and length(cells) <= @max_text8 and Enum.all?(cells, &text?/1)

  @spec pair?(term()) :: boolean()
  defp pair?({key, value}), do: text?(key) and text?(value, @max_publication_bytes)
  defp pair?(_), do: false

  @spec tree_count(term(), non_neg_integer()) :: non_neg_integer() | :invalid
  defp tree_count(nodes, depth) when is_list(nodes) and depth < @max_depth do
    Enum.reduce_while(nodes, 0, fn node, count ->
      case tree_node_count(node, depth) do
        n when is_integer(n) and count + n <= @max_blocks -> {:cont, count + n}
        _ -> {:halt, :invalid}
      end
    end)
  end

  defp tree_count(_nodes, _depth), do: :invalid

  @spec tree_node_count(term(), non_neg_integer()) :: pos_integer() | :invalid
  defp tree_node_count(%TreeNode{label: label, expanded?: expanded?, children: children}, depth)
       when is_boolean(expanded?) do
    if text?(label) do
      case tree_count(children, depth + 1) do
        n when is_integer(n) -> n + 1
        :invalid -> :invalid
      end
    else
      :invalid
    end
  end

  defp tree_node_count(_node, _depth), do: :invalid

  @spec data?(term(), non_neg_integer()) :: boolean()
  defp data?(_, 0), do: false
  defp data?(value, _depth) when is_binary(value), do: String.valid?(value)
  defp data?(value, depth) when is_list(value), do: list_data?(value, depth - 1)

  defp data?(value, depth) when is_map(value),
    do: Enum.all?(:maps.to_list(value), &data?(&1, depth - 1))

  defp data?(value, depth) when is_tuple(value), do: list_data?(Tuple.to_list(value), depth - 1)

  defp data?(value, _depth),
    do: is_atom(value) or is_number(value) or is_pid(value) or is_reference(value)

  @spec list_data?(term(), non_neg_integer()) :: boolean()
  defp list_data?([], _depth), do: true
  defp list_data?([head | tail], depth), do: data?(head, depth) and list_data?(tail, depth)
  defp list_data?(_, _), do: false
end
