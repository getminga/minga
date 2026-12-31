defmodule Minga.Extension.Panel do
  @moduledoc "Publishes structured panels to the Editor host assigned to this extension activation."

  alias Minga.Extension.{InvocationContext, Publication, PublicationValidation}
  alias Minga.RenderModel.UI.ExtensionPanel.Content
  alias Minga.RenderModel.UI.ExtensionPanel.Panel, as: PanelModel

  alias Content.{
    KeyValue,
    Progress,
    Separator,
    StyledRun,
    StyledText,
    Table,
    Text,
    Tree,
    TreeNode
  }

  @type position :: :bottom | :right | :float
  @type size :: {:percent, 1..100} | {:lines, 1..65_535}
  @type content_block ::
          {:text, String.t()}
          | {:styled_text, [{String.t(), non_neg_integer(), keyword()}]}
          | {:table, map()}
          | {:key_value, [{String.t(), String.t()}]}
          | {:separator}
          | {:progress, map()}
          | {:tree, map()}
  @type id :: atom() | integer() | String.t()
  @type result :: :ok | {:error, term()}
  @typep destination :: Publication.origin() | {:editorless, [module()]}

  @doc """
  Publishes a panel from extension setup or a Minga-invoked callback.

  During intentional editorless startup, setup validates the declaration and discards it. For placement, content blocks, and actions, see the [panel contributions guide](https://github.com/getminga/minga/blob/main/docs/EXTENSION_API.md#panel-contributions).
  """
  @spec set(atom(), id(), map()) :: result()
  def set(extension, id, opts) do
    case InvocationContext.editorless_setup_modules({:extension, extension}) do
      {:ok, modules} -> publish({:editorless, modules}, extension, id, opts)
      :none -> in_context(extension, &publish(&1, extension, id, opts))
    end
  end

  @spec publish(destination(), atom(), term(), term()) :: result()
  defp publish(destination, extension, id, opts) when is_map(opts) do
    handler = Map.get(opts, :action_handler)

    with :ok <- PublicationValidation.data({id, opts}),
         {:ok, model_id} <- model_id(id),
         {:ok, content} <- convert_list(Map.get(opts, :content, []), &block/1),
         {:ok, actions} <- PublicationValidation.actions(Map.get(opts, :actions, [])),
         :ok <- PublicationValidation.recipients(actions, handler, :panel) do
      panel = %PanelModel{
        extension: Atom.to_string(extension),
        panel_id: model_id,
        title: Map.get(opts, :title, ""),
        position: Map.get(opts, :position, :bottom),
        size: Map.get(opts, :size, {:percent, 30}),
        visible?: Map.get(opts, :visible, true),
        content: content
      }

      with :ok <- PublicationValidation.panel(panel) do
        publish_validated(destination, id, %{
          panel: panel,
          actions: actions,
          action_handler: handler
        })
      end
    end
  end

  defp publish(_destination, _extension, _id, _opts), do: {:error, :invalid_panel_options}

  @spec publish_validated(destination(), id(), map()) :: result()
  defp publish_validated({:editorless, modules}, _id, %{action_handler: handler})
       when is_tuple(handler) do
    module = elem(handler, 0)
    if module in modules, do: :ok, else: {:error, {:action_handler_not_owned, module}}
  end

  defp publish_validated({:editorless, _modules}, _id, %{action_handler: nil}), do: :ok

  defp publish_validated(origin, id, entry),
    do: Publication.publish(origin, :panel, [{id, entry}])

  @spec model_id(term()) :: {:ok, String.t()} | {:error, term()}
  defp model_id(id) when is_atom(id) and not is_nil(id), do: {:ok, Atom.to_string(id)}
  defp model_id(id) when is_integer(id), do: {:ok, Integer.to_string(id)}
  defp model_id(id) when is_binary(id), do: {:ok, id}
  defp model_id(_), do: {:error, {:invalid, :panel_id}}

  @spec remove(atom(), id()) :: result()
  def remove(extension, id), do: in_context(extension, &Publication.remove(&1, :panel, id))

  @spec remove_all(atom()) :: result()
  def remove_all(extension), do: in_context(extension, &Publication.remove_all(&1, :panel))

  @spec hide(atom(), id()) :: result()
  def hide(extension, id), do: in_context(extension, &visibility(&1, id, false))

  @spec show(atom(), id()) :: result()
  def show(extension, id), do: in_context(extension, &visibility(&1, id, true))

  @spec visibility(Publication.origin(), id(), boolean()) :: result()
  defp visibility(origin, id, visible),
    do: Publication.update(origin, :panel, id, &{:ok, put_in(&1.panel.visible?, visible)}, :ok)

  @spec in_context(atom(), (Publication.origin() -> Publication.result())) :: Publication.result()
  defp in_context(extension, fun) do
    with {:ok, origin} <- Publication.current_origin({:extension, extension}), do: fun.(origin)
  end

  @spec block(term()) :: {:ok, Content.t()} | {:error, term()}
  defp block({:text, text}), do: {:ok, %Text{text: text}}
  defp block({:separator}), do: {:ok, %Separator{}}
  defp block({:key_value, pairs}), do: {:ok, %KeyValue{pairs: pairs}}

  defp block({:progress, attrs}) when is_map(attrs),
    do: {:ok, %Progress{label: Map.get(attrs, :label, ""), percent: Map.get(attrs, :percent, 0)}}

  defp block({:table, attrs}) when is_map(attrs),
    do:
      {:ok,
       %Table{
         columns: Map.get(attrs, :columns, []),
         rows: Map.get(attrs, :rows, []),
         selected: Map.get(attrs, :selected)
       }}

  defp block({:tree, attrs}) when is_map(attrs) do
    with {:ok, nodes} <- convert_list(Map.get(attrs, :nodes, []), &tree_node/1),
         do: {:ok, %Tree{nodes: nodes}}
  end

  defp block({:styled_text, runs}) do
    with {:ok, runs} <- convert_list(runs, &style_run/1), do: {:ok, %StyledText{runs: runs}}
  end

  defp block(_), do: {:error, {:invalid, :content}}

  @spec style_run(term()) :: {:ok, StyledRun.t()} | {:error, term()}
  defp style_run({text, fg, attrs}) do
    if Keyword.keyword?(attrs) and Keyword.keys(attrs) -- [:bold, :italic] == [] do
      {:ok,
       %StyledRun{
         text: text,
         fg: fg,
         attrs: %{
           bold?: Keyword.get(attrs, :bold, false),
           italic?: Keyword.get(attrs, :italic, false)
         }
       }}
    else
      {:error, {:invalid, :content}}
    end
  end

  defp style_run(_), do: {:error, {:invalid, :content}}

  @spec tree_node(term()) :: {:ok, TreeNode.t()} | {:error, term()}
  defp tree_node(attrs) when is_map(attrs) do
    with {:ok, children} <- convert_list(Map.get(attrs, :children, []), &tree_node/1) do
      {:ok,
       %TreeNode{
         label: Map.get(attrs, :label, ""),
         expanded?: Map.get(attrs, :expanded, false),
         children: children
       }}
    end
  end

  defp tree_node(_), do: {:error, {:invalid, :content}}

  @spec convert_list(term(), (term() -> {:ok, value} | {:error, term()})) ::
          {:ok, [value]} | {:error, term()}
        when value: var
  defp convert_list(items, cast), do: convert_list(items, cast, [])

  @spec convert_list(term(), (term() -> {:ok, value} | {:error, term()}), [value]) ::
          {:ok, [value]} | {:error, term()}
        when value: var
  defp convert_list([], _cast, acc), do: {:ok, Enum.reverse(acc)}

  defp convert_list([item | rest], cast, acc) do
    with {:ok, value} <- cast.(item), do: convert_list(rest, cast, [value | acc])
  end

  defp convert_list(_other, _cast, _acc), do: {:error, {:invalid, :content}}
end
