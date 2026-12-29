defmodule Minga.RenderModel.UI.EmptyState do
  @moduledoc """
  Semantic model for the project home, `*home*` (#4056, #6093), shown in the active window.

  Carries Home Hub v3 state: where you are (`place`, `title`, `path`, `project_icon`, git state, `folder_note`, `needs_you_count`, `working_count`, `review_label`, `review_shortcut`), BEAM-owned prompt composer state (`composer_focused?`, `composer_text`, `composer_target_label`, `composer_is_scratch?`, `composer_placeholder`, `composer_focus_hint`), active model/provider summary (`model_label`, `thinking_label`, `provider_status`, `installing_label`), and sections (`:next`, `:projects`, `:recent`, `:recent_chats`, `:tasks`).

  Every displayed shortcut is resolved exclusively by the BEAM from the active live keymap via `Minga.Keymap.ShortcutDisplay`. Frontends own layout and send semantic intents (`empty_state_activate` and singleton `surface_action` / `surface_action_payload` on surface `192` with `offer = 1`).
  """

  alias Minga.RenderModel.UI.EmptyState.Item
  alias Minga.RenderModel.UI.EmptyState.Section

  # Wire and frame budgets for `gui_empty_state` (`0xA5`, payload v3).
  # The command payload is length-prefixed with uint16 (`65_535` bytes max) and
  # each section's item count is a uint8 (`255` items max). Reserving
  # `32_768` bytes for `composer_text` and `32_767` bytes for the rest of Home
  # guarantees the largest supported snapshot always encodes inside one frame.
  @max_payload_bytes 65_535
  @max_composer_bytes 32_768
  @max_non_composer_bytes @max_payload_bytes - @max_composer_bytes
  @max_section_items 255
  @max_primary_rows 9
  @max_recent_chats 50

  @typedoc "Where the home was opened."
  @type place :: :outside | :project | :folder

  @typedoc "Provider readiness shown by the Home composer."
  @type provider_status :: :none | :connected | :installing

  @type t :: %__MODULE__{
          visible?: boolean(),
          place: place(),
          focused_id: String.t() | nil,
          title: String.t(),
          path: String.t(),
          project_icon: String.t(),
          git_branch: String.t(),
          git_changed_count: non_neg_integer(),
          last_commit_age: String.t(),
          folder_note: String.t(),
          needs_you_count: non_neg_integer(),
          working_count: non_neg_integer(),
          review_label: String.t(),
          review_shortcut: String.t(),
          status: String.t(),
          note: String.t(),
          composer_focused?: boolean(),
          composer_text: String.t(),
          composer_image_offer: non_neg_integer(),
          composer_images: [{pos_integer(), String.t()}],
          composer_generation: non_neg_integer(),
          composer_acknowledged_edit_seq: non_neg_integer(),
          composer_target_label: String.t(),
          composer_is_scratch?: boolean(),
          composer_placeholder: String.t(),
          composer_focus_hint: String.t(),
          model_label: String.t(),
          thinking_label: String.t(),
          provider_status: provider_status(),
          installing_label: String.t(),
          sections: [Section.t()],
          dep_key: term()
        }

  defstruct visible?: false,
            place: :outside,
            focused_id: nil,
            title: "",
            path: "",
            project_icon: "",
            git_branch: "",
            git_changed_count: 0,
            last_commit_age: "",
            folder_note: "",
            needs_you_count: 0,
            working_count: 0,
            review_label: "",
            review_shortcut: "",
            status: "",
            note: "",
            composer_focused?: false,
            composer_text: "",
            composer_image_offer: 0,
            composer_images: [],
            composer_generation: 0,
            composer_acknowledged_edit_seq: 0,
            composer_target_label: "Scratch",
            composer_is_scratch?: true,
            composer_placeholder: "",
            composer_focus_hint: "",
            model_label: "",
            thinking_label: "",
            provider_status: :none,
            installing_label: "",
            sections: [],
            dep_key: nil

  @doc "Returns every item across sections in display order."
  @spec items(t()) :: [Item.t()]
  def items(%__MODULE__{sections: sections}) do
    Enum.flat_map(sections, & &1.items)
  end

  @doc "Maximum byte size of a `gui_empty_state` (`0xA5`) frame payload (`uint16`)."
  @spec max_payload_bytes() :: pos_integer()
  def max_payload_bytes, do: @max_payload_bytes

  @doc "Maximum UTF-8 byte size of `composer_text` accepted by the Home prompt composer."
  @spec max_composer_bytes() :: pos_integer()
  def max_composer_bytes, do: @max_composer_bytes

  @doc "Maximum encoded payload bytes reserved for Home chrome, header, and sections outside `composer_text`."
  @spec max_non_composer_bytes() :: pos_integer()
  def max_non_composer_bytes, do: @max_non_composer_bytes

  @doc "Maximum number of items any single Home section can encode (`uint8`)."
  @spec max_section_items() :: pos_integer()
  def max_section_items, do: @max_section_items

  @doc "Maximum number of recent files or recent projects shown in the primary Home card."
  @spec max_primary_rows() :: pos_integer()
  def max_primary_rows, do: @max_primary_rows

  @doc "Maximum number of recent chat rows shown in `Recent chats` before `All sessions`."
  @spec max_recent_chats() :: pos_integer()
  def max_recent_chats, do: @max_recent_chats
end
