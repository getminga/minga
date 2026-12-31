defmodule Minga.Mode.DescribeKey do
  @moduledoc """
  State for the describe-key meta-mode.

  When active, describe-key intercepts all input to walk the keymap
  trie and report the binding at the terminal node. `leader_node` and
  `keys` track its current prefix. The caller may attach a scoped context
  to check that a focused binding has not changed before the next key.
  """

  alias Minga.Keymap.Bindings

  @type t :: %__MODULE__{
          leader_node: Bindings.node_t() | nil,
          root_trie: Bindings.node_t() | nil,
          scoped_trie: Bindings.node_t() | nil,
          scoped_context: term(),
          keys: [String.t()]
        }

  defstruct leader_node: nil,
            root_trie: nil,
            scoped_trie: nil,
            scoped_context: nil,
            keys: []
end
