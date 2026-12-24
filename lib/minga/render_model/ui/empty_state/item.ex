defmodule Minga.RenderModel.UI.EmptyState.Item do
  @moduledoc """
  One row of the project home (Home Hub v3, #6093).

  `jump_key` is the single key that opens the row (`"1"` to `"9"` for recent files, projects, and chats). `chord` is the live-keymap resolved shortcut an action row runs (`"SPC SPC"`, `"⌘P"`, `"⌃P"`, or `""`). `detail` is muted secondary text and `meta` trailing muted text. Rich v3 metadata carries separate fields for project badges, file git/line/dir/error facts, and chat grouping/status/target/snippet facts.
  """

  alias Minga.Design.Tokens

  @typedoc "Row kind, for focus and activation."
  @type kind :: :recent_file | :project | :task | :action | :recent_chat

  @typedoc "Semantic icon kind encoded on the v3 wire (`0..12`)."
  @type icon_kind ::
          :none
          | :file
          | :folder
          | :project
          | :chat
          | :action
          | :add
          | :git
          | :search
          | :tree
          | :switch
          | :sessions
          | :review

  @typedoc "Live state encoded on the v3 wire (`0..3`)."
  @type live_state :: :none | :needs_you | :working | :done

  @typedoc "Section subgroup for `recent_chats` (`0..2`)."
  @type group :: :none | :active | :earlier

  @type t :: %__MODULE__{
          id: String.t(),
          kind: kind(),
          label: String.t(),
          detail: String.t(),
          meta: String.t(),
          jump_key: String.t() | nil,
          chord: String.t(),
          icon: String.t(),
          icon_color: non_neg_integer(),
          icon_kind: icon_kind(),
          state: Tokens.state_id() | nil,
          live_state: live_state(),
          group: group(),
          unsaved_recovery?: boolean(),
          pinned?: boolean(),
          minga_edit?: boolean(),
          is_scratch?: boolean(),
          needs_you_count: non_neg_integer(),
          working_count: non_neg_integer(),
          branch: String.t(),
          changed_count: non_neg_integer(),
          open_files_count: non_neg_integer(),
          git_status: String.t(),
          line_hint: String.t(),
          dir_path: String.t(),
          filename: String.t(),
          error_count: non_neg_integer(),
          recency_label: String.t(),
          target_label: String.t(),
          snippet: String.t()
        }

  @enforce_keys [:id, :kind, :label]
  defstruct id: nil,
            kind: nil,
            label: "",
            detail: "",
            meta: "",
            jump_key: nil,
            chord: "",
            icon: "",
            icon_color: 0,
            icon_kind: :none,
            state: nil,
            live_state: :none,
            group: :none,
            unsaved_recovery?: false,
            pinned?: false,
            minga_edit?: false,
            is_scratch?: false,
            needs_you_count: 0,
            working_count: 0,
            branch: "",
            changed_count: 0,
            open_files_count: 0,
            git_status: "",
            line_hint: "",
            dir_path: "",
            filename: "",
            error_count: 0,
            recency_label: "",
            target_label: "",
            snippet: ""
end
