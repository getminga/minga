defmodule MingaEditor.Agent.SessionDetails do
  @moduledoc """
  Editor-side state for the on-demand Session Details / Usage surface (`PopoverCard` `:float_popup`).

  Tracks an active modal offer ID, the session ID it belongs to, and the snapshot returned by `MingaAgent.Session.usage_summary/2`. Dismissal clears the surface without changing the active workspace buffer, prompt draft, or focus scope.
  """

  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.{DraftImages, Session}
  alias MingaEditor.Agent.{DraftSave, PromptBuffer}
  alias MingaEditor.State, as: EditorState

  @enforce_keys [:offer_id, :session_id, :summary]
  defstruct [:offer_id, :session_id, :summary]

  @type t :: %__MODULE__{
          offer_id: pos_integer(),
          session_id: String.t(),
          summary: Session.usage_summary()
        }

  @type draft_input :: %{
          text_chars: non_neg_integer(),
          image_count: non_neg_integer(),
          attachment_chars: non_neg_integer()
        }

  @doc "Constructs a SessionDetails surface state from a session usage summary."
  @spec new(pos_integer(), Session.usage_summary()) :: t()
  def new(offer_id, %{session_id: session_id} = summary)
      when is_integer(offer_id) and offer_id > 0 and is_binary(session_id) do
    %__MODULE__{offer_id: offer_id, session_id: session_id, summary: summary}
  end

  @doc "Collects only secret-free draft size counts for pre-send context estimation so unsent prompt text never leaves the editor."
  @spec draft_input(EditorState.t()) :: draft_input()
  def draft_input(%EditorState{workspace: %{agent_ui: agent_ui}}) do
    panel = agent_ui.panel
    text = safe_prompt_text(panel)
    image_count = live_image_count(panel, text)
    attachment_chars = draft_attachment_chars(agent_ui.draft_save)

    %{
      text_chars: String.length(text),
      image_count: image_count,
      attachment_chars: attachment_chars
    }
  end

  def draft_input(_state), do: %{text_chars: 0, image_count: 0, attachment_chars: 0}

  @spec safe_prompt_text(map()) :: String.t()
  defp safe_prompt_text(%{prompt_buffer: buffer} = panel) when is_pid(buffer) do
    PromptBuffer.prompt_text(panel)
  catch
    :exit, _reason -> ""
  end

  defp safe_prompt_text(_panel), do: ""

  @spec live_image_count(map(), String.t()) :: non_neg_integer()
  defp live_image_count(%{draft_images: images}, text)
       when is_struct(images, DraftImages) and is_binary(text) and text != "" do
    if DraftImages.empty?(images), do: 0, else: length(DraftImages.live_ids(images, text))
  end

  defp live_image_count(_panel, _text), do: 0

  @spec draft_attachment_chars(DraftSave.t() | nil) :: non_neg_integer()
  defp draft_attachment_chars(%DraftSave{attachments: attachments}) when is_list(attachments) do
    Enum.reduce(attachments, 0, fn attachment, acc -> acc + attachment_char_count(attachment) end)
  end

  defp draft_attachment_chars(_save), do: 0

  @spec attachment_char_count(term()) :: non_neg_integer()
  defp attachment_char_count(
         {_kind, _source, _label, _revision, {:snapshot, %Reference{bytes: bytes}}}
       )
       when is_integer(bytes) and bytes >= 0,
       do: bytes

  defp attachment_char_count({_kind, _source, _label, _revision, :live}), do: 0

  defp attachment_char_count(%{bytes: bytes}) when is_integer(bytes) and bytes >= 0, do: bytes

  defp attachment_char_count(%{text: text}) when is_binary(text), do: String.length(text)

  defp attachment_char_count(text) when is_binary(text), do: String.length(text)
  defp attachment_char_count(_other), do: 0
end
