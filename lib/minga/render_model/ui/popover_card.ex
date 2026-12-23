defmodule Minga.RenderModel.UI.PopoverCard do
  @moduledoc "Shared semantic model for popover card surfaces (`gui_popover_card`, opcode `0xBC`)."

  import Bitwise, only: [bor: 2]

  @type surface_id :: :hover | :signature_help | :float_popup | :extension_panel
  @type placement :: :anchored_above | :anchored_below | :floating | :dock_bottom | :dock_right
  @type size_hint :: :compact | :medium | :large
  @type extent_kind :: :auto | :percent | :lines
  @type tone ::
          :none
          | :accent
          | :muted
          | :error
          | :warning
          | :info
          | :hint
          | :done
          | :minga
          | :syntax_keyword
          | :syntax_function
          | :syntax_type
          | :syntax_string
          | :syntax_number
          | :syntax_comment
          | :syntax_operator
          | :syntax_constant
          | :syntax_variable
          | :syntax_punctuation
          | :syntax_attribute
          | :syntax_module
  @type block_kind ::
          :paragraph
          | :heading
          | :code
          | :code_header
          | :blockquote
          | :list_item
          | :rule
          | :key_value
          | :table_header
          | :table_row
          | :progress
          | :tree_row
          | :empty

  # Surface flags (`docs/protocol_schema.toml`, `gui_popover_card`).
  @flag_selectable_text 0x01
  @flag_protect_caret 0x02
  @flag_dismiss_on_outside_click 0x04
  @flag_occlude_pointer 0x08
  @flag_no_shadow 0x10

  # Block flags (`docs/protocol_schema.toml`, `popover_block`).
  @block_flag_selected 0x01
  @block_flag_expandable 0x02
  @block_flag_expanded 0x04
  @block_flag_compact_hide 0x08

  # Span flags (`docs/protocol_schema.toml`, `popover_span`).
  @span_flag_bold 0x01
  @span_flag_italic 0x02
  @span_flag_monospace 0x04
  @span_flag_underline 0x08
  @span_flag_selected_link 0x10

  defmodule Action do
    @moduledoc "One footer or header action offered by a popover card."

    @enforce_keys [:action_id, :label]
    defstruct action_id: "",
              label: "",
              key: "",
              accessibility_label: "",
              tone: :none

    @type t :: %__MODULE__{
            action_id: String.t(),
            label: String.t(),
            key: String.t(),
            accessibility_label: String.t(),
            tone: Minga.RenderModel.UI.PopoverCard.tone()
          }
  end

  defmodule Span do
    @moduledoc "One styled inline span inside a popover block."

    defstruct tone: :none,
              flags: 0,
              link_id: 0,
              text: ""

    @type t :: %__MODULE__{
            tone: Minga.RenderModel.UI.PopoverCard.tone(),
            flags: byte(),
            link_id: non_neg_integer(),
            text: String.t()
          }
  end

  defmodule Block do
    @moduledoc "One content block inside a popover card body."

    @enforce_keys [:kind]
    defstruct kind: :paragraph,
              tone: :none,
              flags: 0,
              level: 0,
              value: 0,
              id: 0,
              label: "",
              text: "",
              spans: [],
              cells: []

    @type t :: %__MODULE__{
            kind: Minga.RenderModel.UI.PopoverCard.block_kind(),
            tone: Minga.RenderModel.UI.PopoverCard.tone(),
            flags: byte(),
            level: byte(),
            value: non_neg_integer(),
            id: non_neg_integer(),
            label: String.t(),
            text: String.t(),
            spans: [Minga.RenderModel.UI.PopoverCard.Span.t()],
            cells: [String.t()]
          }
  end

  @enforce_keys [:surface_id]
  defstruct surface_id: :hover,
            card_id: 0,
            offer: 0,
            placement: :anchored_above,
            size_hint: :medium,
            extent_kind: :auto,
            extent_value: 0,
            anchor_row: 0,
            anchor_col: 0,
            focused?: false,
            flags: 0,
            scroll_offset: 0,
            title: "",
            subtitle: "",
            badge: "",
            actions: [],
            blocks: []

  @type t :: %__MODULE__{
          surface_id: surface_id(),
          card_id: non_neg_integer(),
          offer: non_neg_integer(),
          placement: placement(),
          size_hint: size_hint(),
          extent_kind: extent_kind(),
          extent_value: non_neg_integer(),
          anchor_row: non_neg_integer(),
          anchor_col: non_neg_integer(),
          focused?: boolean(),
          flags: byte(),
          scroll_offset: non_neg_integer(),
          title: String.t(),
          subtitle: String.t(),
          badge: String.t(),
          actions: [Action.t()],
          blocks: [Block.t()]
        }

  @doc "Returns the hidden model for `(surface_id, card_id)`."
  @spec hidden(surface_id(), non_neg_integer()) :: t()
  def hidden(surface_id, card_id \\ 0) do
    %__MODULE__{surface_id: surface_id, card_id: card_id}
  end

  @doc "Combines surface flag atoms into the wire bitfield."
  @spec surface_flags([
          :selectable_text
          | :protect_caret
          | :dismiss_on_outside_click
          | :occlude_pointer
          | :no_shadow
        ]) :: byte()
  def surface_flags(flags) when is_list(flags) do
    Enum.reduce(flags, 0, fn
      :selectable_text, acc -> bor(acc, @flag_selectable_text)
      :protect_caret, acc -> bor(acc, @flag_protect_caret)
      :dismiss_on_outside_click, acc -> bor(acc, @flag_dismiss_on_outside_click)
      :occlude_pointer, acc -> bor(acc, @flag_occlude_pointer)
      :no_shadow, acc -> bor(acc, @flag_no_shadow)
    end)
  end

  @doc "Combines block flag atoms into the wire bitfield."
  @spec block_flags([:selected | :expandable | :expanded | :compact_hide]) :: byte()
  def block_flags(flags) when is_list(flags) do
    Enum.reduce(flags, 0, fn
      :selected, acc -> bor(acc, @block_flag_selected)
      :expandable, acc -> bor(acc, @block_flag_expandable)
      :expanded, acc -> bor(acc, @block_flag_expanded)
      :compact_hide, acc -> bor(acc, @block_flag_compact_hide)
    end)
  end

  @doc "Combines span flag atoms into the wire bitfield."
  @spec span_flags([:bold | :italic | :monospace | :underline | :selected_link]) :: byte()
  def span_flags(flags) when is_list(flags) do
    Enum.reduce(flags, 0, fn
      :bold, acc -> bor(acc, @span_flag_bold)
      :italic, acc -> bor(acc, @span_flag_italic)
      :monospace, acc -> bor(acc, @span_flag_monospace)
      :underline, acc -> bor(acc, @span_flag_underline)
      :selected_link, acc -> bor(acc, @span_flag_selected_link)
    end)
  end

  @doc "Returns the deterministic non-zero 64-bit card ID for an extension panel."
  @spec extension_panel_card_id(atom() | String.t(), term()) :: pos_integer()
  def extension_panel_card_id(extension, panel_id) do
    key = :erlang.term_to_binary({:extension_panel, to_string(extension), to_string(panel_id)})
    <<id::64, _rest::binary>> = :crypto.hash(:sha256, key)
    if id == 0, do: 1, else: id
  end
end
