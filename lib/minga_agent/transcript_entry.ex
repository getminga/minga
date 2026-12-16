defmodule MingaAgent.TranscriptEntry do
  @moduledoc """
  Couples one transcript message to its stable identity.

  A message can change while it is streaming or while tool state is updated, but
  its identity never changes. Keeping both values in this struct makes it
  impossible to reorder content independently from its ID.
  """

  alias MingaAgent.Message

  @enforce_keys [:id, :message]
  defstruct [:id, :message, :occurred_at, :reply_summary]

  @type reply_summary :: %{files_changed: pos_integer(), duration_ms: non_neg_integer()}
  @type facts :: %{occurred_at: DateTime.t() | nil, reply_summary: reply_summary() | nil}
  @type payload :: Message.t() | {Message.t(), facts()}
  @type facts_by_id :: %{optional(pos_integer()) => facts()}

  @type t :: %__MODULE__{
          id: pos_integer(),
          message: Message.t(),
          occurred_at: DateTime.t() | nil,
          reply_summary: reply_summary() | nil
        }

  @doc "Creates an identified transcript entry."
  @spec new(pos_integer(), payload()) :: t()
  def new(id, {message, %{occurred_at: occurred_at, reply_summary: reply_summary}})
      when is_integer(id) and id > 0 do
    %__MODULE__{id: id, message: message, occurred_at: occurred_at, reply_summary: reply_summary}
  end

  def new(id, message) when is_integer(id) and id > 0 do
    %__MODULE__{id: id, message: message}
  end

  @doc "Pairs a message with its actual occurrence time, if known."
  @spec occurring(Message.t(), DateTime.t() | nil) :: payload()
  def occurring(message, nil), do: message

  def occurring(message, %DateTime{} = occurred_at),
    do: {message, %{occurred_at: occurred_at, reply_summary: nil}}

  @doc "Extracts the message from a payload without making presentation facts part of its identity."
  @spec message(payload()) :: Message.t()
  def message({message, %{occurred_at: _, reply_summary: _}}), do: message
  def message(message), do: message

  @doc "Returns the payload needed to reconstruct this entry, even when normalizing IDs."
  @spec payload(t()) :: payload()
  def payload(%__MODULE__{occurred_at: nil, reply_summary: nil, message: message}), do: message

  def payload(%__MODULE__{} = entry) do
    {entry.message, %{occurred_at: entry.occurred_at, reply_summary: entry.reply_summary}}
  end

  @doc "Replaces an entry's content while preserving its stable identity."
  @spec replace(t(), Message.t()) :: t()
  def replace(%__MODULE__{} = entry, message), do: %__MODULE__{entry | message: message}
end
