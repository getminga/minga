defmodule MingaEditor.Agent.UIState.TranscriptProjection.Row do
  @moduledoc false

  alias MingaAgent.Session.Transcript.Entry
  alias MingaEditor.Agent.Transcript
  alias MingaEditor.Agent.UIState.TranscriptProjection

  @type role :: {:user, String.t()} | {:assistant, String.t()} | :turn | :system
  @type style :: :unprepared | {map(), TranscriptProjection.rendered_message() | nil}

  @typedoc """
  The row's place in a run of finished reads and searches (`MingaEditor.Agent.ToolGroup`): shown on its own, shown as
  the run's one row with the grouped message, or folded into the row before it, with no lines and no display entry.
  """
  @type group :: :solo | {:head, term()} | :member

  @enforce_keys [:entry, :lines, :role, :pinned?]
  defstruct [:entry, :lines, :role, :pinned?, group: :solo, style: :unprepared]

  @type t :: %__MODULE__{
          entry: Entry.t(),
          lines: Transcript.line_profile(),
          role: role(),
          pinned?: boolean(),
          group: group(),
          style: style()
        }

  @spec new(Entry.t(), boolean()) :: t()
  def new(%Entry{message: message} = entry, pinned?) do
    %__MODULE__{
      entry: entry,
      lines: Transcript.line_profile(message),
      role: role(message),
      pinned?: pinned?
    }
  end

  @doc "Preserves entry-local content when only the presentation revision changes."
  @spec revise(t(), Entry.t()) :: t()
  def revise(
        %__MODULE__{entry: %Entry{id: id, content_revision: revision}} = row,
        %Entry{id: id, content_revision: revision} = entry
      ),
      do: %{row | entry: entry}

  def revise(%__MODULE__{entry: %Entry{id: id}, pinned?: pinned?}, %Entry{id: id} = entry),
    do: new(entry, pinned?)

  @doc "Places the row in a run; a changed place drops the row's style, so it is styled again as what it now shows."
  @spec set_group(t(), group()) :: t()
  def set_group(%__MODULE__{group: group} = row, group), do: row

  def set_group(%__MODULE__{entry: %Entry{message: message}} = row, :solo),
    do: %{row | group: :solo, lines: Transcript.line_profile(message), style: :unprepared}

  def set_group(%__MODULE__{} = row, {:head, message} = group),
    do: %{row | group: group, lines: Transcript.line_profile(message), style: :unprepared}

  def set_group(%__MODULE__{} = row, :member), do: %{row | group: :member, style: :unprepared}

  @doc "The message the row shows: its own, or the grouped message when it heads a run."
  @spec displayed_message(t()) :: term()
  def displayed_message(%__MODULE__{group: {:head, message}}), do: message
  def displayed_message(%__MODULE__{entry: %Entry{message: message}}), do: message

  @doc "Whether the row is folded into the run before it and shows nothing of its own."
  @spec member?(t()) :: boolean()
  def member?(%__MODULE__{group: :member}), do: true
  def member?(%__MODULE__{}), do: false

  @doc "The row's line slots: its lines and the separator after them, or none when it is folded into a run."
  @spec slots(t()) :: non_neg_integer()
  def slots(%__MODULE__{group: :member}), do: 0
  def slots(%__MODULE__{lines: {count, _types}}), do: count + 1

  @spec pin(t(), boolean()) :: t()
  def pin(%__MODULE__{pinned?: pinned?} = row, pinned?), do: row
  def pin(%__MODULE__{} = row, pinned?), do: %{row | pinned?: pinned?}

  @spec style(t(), map(), TranscriptProjection.rendered_message() | nil) :: t()
  def style(%__MODULE__{} = row, syntax, rendered), do: %{row | style: {syntax, rendered}}

  @spec displayed_style(t()) :: TranscriptProjection.rendered_message() | nil
  def displayed_style(%__MODULE__{style: {_syntax, rendered}}), do: rendered
  def displayed_style(%__MODULE__{style: :unprepared}), do: nil

  @spec role(term()) :: role()
  defp role({:user, text}), do: {:user, text}
  defp role({:user, text, _attachments}), do: {:user, text}
  # A message sent now joined the running reply, so it is part of that turn.
  defp role({:user, _text, _attachments, :sent_now}), do: :turn

  defp role({:assistant, text}) when text != "" do
    [opening | _] = String.split(text, "\n", parts: 2)
    {:assistant, String.trim(opening)}
  end

  defp role({kind, _}) when kind in [:assistant, :tool_call, :usage], do: :turn
  defp role({:thinking, _, _, _}), do: :turn
  defp role(_message), do: :system
end
