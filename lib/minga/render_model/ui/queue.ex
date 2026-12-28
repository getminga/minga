defmodule Minga.RenderModel.UI.Queue do
  @moduledoc """
  A conversation's resident queue and the controls attached to its displayed identities.

  Each row's `preview` keeps the message's line breaks and indentation, up to its first few lines; `more_lines` counts the lines left out, and `attachments` names what goes with it. Every pending row has edit and remove controls, drawn as icon buttons; `send_now?` adds send now before them, offered for every pending row while Minga works.
  """

  alias Minga.RenderModel.UI.EmptyList

  @type action ::
          :select
          | :remove
          | :paste_after
          | :paste_before
          | :edit
          | :close
          | :composer
          | :send_now
  @type hint :: {String.t(), String.t(), action()}
  @type row :: %{
          id: pos_integer(),
          revision: pos_integer(),
          kind: :steering | :follow_up,
          label: String.t(),
          preview: String.t(),
          more_lines: non_neg_integer(),
          attachments: [String.t()],
          attachment_count: non_neg_integer(),
          send_now?: boolean()
        }
  @type t :: %__MODULE__{
          visible?: boolean(),
          focused?: boolean(),
          workspace_id: non_neg_integer(),
          record_id: String.t(),
          title: String.t(),
          summary: String.t(),
          removed_note: String.t(),
          selected_id: pos_integer() | nil,
          hints: [hint()],
          pending: [row()],
          removed: [row()],
          message_images: [{pos_integer(), [Minga.RenderModel.UI.AgentChat.message_image()]}],
          empty: EmptyList.t() | nil
        }

  defstruct visible?: false,
            focused?: false,
            workspace_id: 0,
            record_id: "",
            title: "",
            summary: "",
            removed_note: "",
            selected_id: nil,
            hints: [],
            pending: [],
            removed: [],
            message_images: [],
            empty: nil
end
