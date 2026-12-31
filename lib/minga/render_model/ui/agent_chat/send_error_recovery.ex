defmodule Minga.RenderModel.UI.AgentChat.SendErrorRecovery do
  @moduledoc """
  Inline recovery offer attached to one failed send error row in `gui_agent_transcript` (`0x05`, `level = 1`), delivered over `gui_agent_chat` section `0x1D` (`protocol_version = 157`).

  Frontends render `action_label` exactly as sent and never author recovery copy or decide retry safety. Activating the button emits `surface_action` (`0x89`) on singleton `surface_id = 198` with the exact `offer`, `action_id`, and `row_id = message_id`.
  """

  @typedoc "Recovery action kind offered on a failed send error row."
  @type kind :: :retry | :sign_in | :choose_model | :open_messages

  @enforce_keys [:message_id, :offer, :kind, :action_label, :pending?]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          message_id: pos_integer(),
          offer: pos_integer(),
          kind: kind(),
          action_label: String.t(),
          pending?: boolean()
        }

  @valid_action_ids ["retry", "sign_in", "choose_model", "open_messages"]

  @doc "Constructs a new non-pending recovery offer bound to `message_id` and `offer`."
  @spec new(pos_integer(), pos_integer(), kind()) :: t()
  @spec new(pos_integer(), pos_integer(), kind(), String.t() | nil) :: t()
  def new(message_id, offer, kind, action_label \\ nil)
      when is_integer(message_id) and message_id > 0 and is_integer(offer) and offer > 0 and
             kind in [:retry, :sign_in, :choose_model, :open_messages] do
    label = action_label || default_label(kind)

    %__MODULE__{
      message_id: message_id,
      offer: offer,
      kind: kind,
      action_label: label,
      pending?: false
    }
  end

  @doc "Marks an offer as in-flight so frontends show progress and reject duplicate clicks."
  @spec mark_pending(t()) :: t()
  def mark_pending(%__MODULE__{kind: :retry, action_label: "Continue"} = recovery),
    do: %{recovery | pending?: true, action_label: "Continuing…"}

  def mark_pending(%__MODULE__{kind: :retry} = recovery),
    do: %{recovery | pending?: true, action_label: "Retrying…"}

  def mark_pending(%__MODULE__{} = recovery), do: %{recovery | pending?: true}

  @doc "Returns the wire `action_id` string for `surface_action` (`0x89`) on surface `198`."
  @spec action_id(kind()) :: String.t()
  def action_id(:retry), do: "retry"
  def action_id(:sign_in), do: "sign_in"
  def action_id(:choose_model), do: "choose_model"
  def action_id(:open_messages), do: "open_messages"

  @doc "Returns true when `action_id` matches a valid surface `198` recovery action."
  @spec valid_action_id?(binary()) :: boolean()
  def valid_action_id?(action_id) when is_binary(action_id), do: action_id in @valid_action_ids
  def valid_action_id?(_other), do: false

  @doc "Returns the BEAM-authored default button label for `kind`."
  @spec default_label(kind()) :: String.t()
  def default_label(:retry), do: "Retry"
  def default_label(:sign_in), do: "Sign in"
  def default_label(:choose_model), do: "Choose model"
  def default_label(:open_messages), do: "Open Messages"
end
