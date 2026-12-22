defmodule MingaAgent.Session.Transcript.Entry do
  @moduledoc """
  Current source entry and its revision facts within one reset generation.

  `created_revision` distinguishes appends from revisions relative to a cursor.
  `content_revision` changes only when message content changes, not when a tool
  preview or collapse flag changes. `change_revision` includes presentation changes.
  Ordinals are zero-based and stable until an explicit reset.
  """

  alias MingaAgent.Message
  alias MingaAgent.ToolCall
  alias MingaAgent.TranscriptEntry

  @enforce_keys [:id, :ordinal, :message, :created_revision, :content_revision, :change_revision]
  defstruct @enforce_keys ++ [:occurred_at, :reply_summary]

  @type t :: %__MODULE__{
          id: pos_integer(),
          ordinal: non_neg_integer(),
          message: Message.t(),
          created_revision: non_neg_integer(),
          content_revision: non_neg_integer(),
          change_revision: non_neg_integer(),
          occurred_at: DateTime.t() | nil,
          reply_summary: TranscriptEntry.reply_summary() | nil
        }

  @doc "Creates the current facts for an identified source entry."
  @spec new(TranscriptEntry.t(), non_neg_integer(), non_neg_integer()) :: t()
  def new(%TranscriptEntry{} = entry, ordinal, revision) do
    %__MODULE__{
      id: entry.id,
      ordinal: ordinal,
      message: entry.message,
      occurred_at: entry.occurred_at,
      reply_summary: entry.reply_summary,
      created_revision: revision,
      content_revision: revision,
      change_revision: revision
    }
  end

  @doc "Revises current facts, retaining content revision for presentation-only changes."
  @spec revise(t(), Message.t(), non_neg_integer()) :: t()
  def revise(%__MODULE__{message: message} = entry, message, _revision), do: entry

  def revise(%__MODULE__{} = entry, message, revision) do
    content_revision =
      if same_content?(entry.message, message), do: entry.content_revision, else: revision

    %{entry | message: message, content_revision: content_revision, change_revision: revision}
  end

  @doc "Records a completed reply footer without making it a content revision."
  @spec summarize_reply(t(), TranscriptEntry.reply_summary(), non_neg_integer()) :: t()
  def summarize_reply(%__MODULE__{} = entry, summary, revision) do
    %{entry | reply_summary: summary, change_revision: revision}
  end

  @doc "Freezes the identified payload at the explicit branch/persistence list boundary."
  @spec freeze(t()) :: TranscriptEntry.t()
  def freeze(%__MODULE__{} = entry) do
    TranscriptEntry.new(entry.id, {entry.message, facts(entry)})
  end

  @doc "Returns the presentation facts stored alongside a message."
  @spec facts(t()) :: TranscriptEntry.facts()
  def facts(%__MODULE__{} = entry),
    do: %{occurred_at: entry.occurred_at, reply_summary: entry.reply_summary}

  defp same_content?({:thinking, text, _, duration_ms}, {:thinking, text, _, duration_ms}),
    do: true

  defp same_content?({:tool_call, %ToolCall{} = old}, {:tool_call, %ToolCall{} = new}) do
    same_tool_identity?(old, new) and
      old.status == new.status and old.terminal_reason == new.terminal_reason and
      old.result == new.result and old.output == new.output and
      old.is_error == new.is_error and old.auto_approved_scope == new.auto_approved_scope and
      old.started_at == new.started_at and old.duration_ms == new.duration_ms
  end

  defp same_content?(old, new), do: old == new

  @spec same_tool_identity?(ToolCall.t(), ToolCall.t()) :: boolean()
  defp same_tool_identity?(old, new) do
    old.id == new.id and old.name == new.name and old.args == new.args and
      old.invocation_key == new.invocation_key and old.source == new.source
  end
end
