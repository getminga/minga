defmodule Minga.Mode.VisualState do
  @moduledoc """
  FSM state for Visual mode.

  Carries the selection type (characterwise or linewise), the fixed anchor
  position of the selection, and the standard count/leader fields.
  """

  @enforce_keys [:visual_type]
  defstruct filetype: :text,
            visual_type: :char,
            visual_anchor: {0, 0},
            anchor_source: nil,
            count: nil,
            pending_g: false,
            pending_find: nil,
            prefix_node: nil,
            mode_trie: nil,
            leader_trie: nil,
            leader_node: nil,
            leader_keys: [],
            leader_stack: [],
            text_object_modifier: nil

  @typedoc "Selection type: characterwise or linewise."
  @type selection_type :: :char | :line

  @typedoc "Text object modifier (inner vs around) for visual text object selection."
  @type text_object_modifier :: :inner | :around | nil

  @type anchor_source :: {pid(), {String.t() | nil, non_neg_integer(), non_neg_integer()}}

  @type t :: %__MODULE__{
          filetype: atom(),
          visual_type: selection_type(),
          visual_anchor: Minga.Buffer.Document.position(),
          anchor_source: anchor_source() | nil,
          count: non_neg_integer() | nil,
          pending_g: boolean(),
          pending_find: Minga.Mode.State.find_direction() | nil,
          prefix_node: Minga.Keymap.Bindings.node_t() | nil,
          mode_trie: Minga.Keymap.Bindings.node_t() | nil,
          leader_trie: Minga.Keymap.Bindings.node_t() | nil,
          leader_node: Minga.Keymap.Bindings.node_t() | nil,
          leader_keys: [String.t()],
          leader_stack: [Minga.Keymap.Bindings.node_t()],
          text_object_modifier: text_object_modifier()
        }

  @doc "Starts a selection at an anchor in an exact buffer revision."
  @spec new(selection_type(), Minga.Buffer.Document.position(), anchor_source() | nil) :: t()
  def new(type, anchor, source),
    do: %__MODULE__{visual_type: type, visual_anchor: anchor, anchor_source: source}

  @doc "Replaces the anchor and its provenance together."
  @spec set_anchor(t(), Minga.Buffer.Document.position(), anchor_source()) :: t()
  def set_anchor(%__MODULE__{} = visual, anchor, {buffer, {_, _, _}} = source)
      when is_pid(buffer),
      do: %{visual | visual_anchor: anchor, anchor_source: source}

  @doc "Changes the selection type without rebinding its anchor."
  @spec set_type(t(), selection_type()) :: t()
  def set_type(%__MODULE__{} = visual, type), do: %{visual | visual_type: type}
end
