defmodule MingaEditor.Observatory.Data do
  @moduledoc """
  Shell-level BEAM Observatory snapshot prepared for GUI protocol emission.
  """

  alias Minga.SystemObserver.TreeNode

  @enforce_keys [:visible, :tree, :samples]
  defstruct [:visible, :tree, :samples, offer_id: 0]

  @type t :: %__MODULE__{
          visible: boolean(),
          tree: TreeNode.t() | nil,
          samples: [Minga.SystemObserver.process_tree_snapshot()],
          offer_id: non_neg_integer()
        }

  @doc "Builds visible Observatory data from a tree and sample history."
  @spec visible(TreeNode.t() | nil, [Minga.SystemObserver.process_tree_snapshot()]) :: t()
  def visible(tree, samples) when is_list(samples) do
    %__MODULE__{
      visible: true,
      tree: tree,
      samples: samples,
      offer_id: System.unique_integer([:monotonic, :positive])
    }
  end

  @doc "Builds a hidden Observatory payload."
  @spec hidden() :: t()
  def hidden do
    %__MODULE__{visible: false, tree: nil, samples: [], offer_id: 0}
  end

  @doc "Returns flattened tree nodes visible under `collapsed_pids`, omitting descendants of collapsed supervisors."
  @spec visible_nodes(t() | nil, MapSet.t(pid())) :: [TreeNode.t()]
  def visible_nodes(nil, _collapsed_pids), do: []
  def visible_nodes(%__MODULE__{tree: nil}, _collapsed_pids), do: []

  def visible_nodes(%__MODULE__{tree: %TreeNode{} = tree}, %MapSet{} = collapsed_pids) do
    collect_visible_nodes(tree, collapsed_pids, []) |> Enum.reverse()
  end

  @spec collect_visible_nodes(TreeNode.t(), MapSet.t(pid()), [TreeNode.t()]) :: [TreeNode.t()]
  defp collect_visible_nodes(%TreeNode{} = node, collapsed_pids, acc) do
    acc = [node | acc]

    if MapSet.member?(collapsed_pids, node.pid) do
      acc
    else
      Enum.reduce(node.children, acc, &collect_visible_nodes(&1, collapsed_pids, &2))
    end
  end
end
