defmodule MingaEditor.Agent.MentionCompletion do
  @moduledoc """
  State of the composer's completion popup: an `@` file mention or a slash command.

  An `@` mention holds the project `MentionRanking.Index` and the `MentionRanking.Signals` gathered when it opened, and re-ranks them on each keystroke. `candidates` are what accepting a row inserts, best first; `total` counts every match, so the popup can say how many it left out.

  Slash completion builds the same navigation fields itself (`candidates`, `selected`, the anchor) plus its own `slash_candidates`; `select_next/1` and `select_prev/1` serve both.
  """

  alias MingaEditor.Agent.MentionRanking
  alias MingaEditor.Agent.MentionRanking.{Index, Signals}

  # The most matches a query keeps navigable. The BEAM still searches every
  # project file and counts every match; typing more narrows the rest.
  @navigable 50

  # A bare `@` offers at most this many likely files.
  @likely 8

  @type t :: %{
          required(:prefix) => String.t(),
          required(:candidates) => [String.t()],
          required(:selected) => non_neg_integer(),
          required(:anchor_line) => non_neg_integer(),
          required(:anchor_col) => non_neg_integer(),
          optional(:index) => Index.t(),
          optional(:signals) => Signals.t(),
          optional(:total) => non_neg_integer(),
          optional(atom()) => term()
        }

  @doc """
  Opens an `@` completion over the project's files.

  `anchor_line` and `anchor_col` mark where the `@` was typed, so accepting a row knows what to replace.
  """
  @spec new([String.t()], Signals.t(), non_neg_integer(), non_neg_integer()) :: t()
  def new(files, %Signals{} = signals, anchor_line, anchor_col) do
    rank(
      %{
        prefix: "",
        index: MentionRanking.index(files),
        signals: signals,
        candidates: [],
        total: 0,
        selected: 0,
        anchor_line: anchor_line,
        anchor_col: anchor_col
      },
      ""
    )
  end

  @doc "Re-ranks an `@` completion for the text typed after the `@`, selecting the best row."
  @spec update_prefix(t(), String.t()) :: t()
  def update_prefix(%{index: %Index{}} = completion, prefix) when is_binary(prefix),
    do: rank(completion, prefix)

  @doc "Moves the selection down, wrapping around."
  @spec select_next(t()) :: t()
  def select_next(%{candidates: []} = c), do: c

  def select_next(%{candidates: candidates, selected: sel} = c),
    do: %{c | selected: rem(sel + 1, Enum.count(candidates))}

  @doc "Moves the selection up, wrapping around."
  @spec select_prev(t()) :: t()
  def select_prev(%{candidates: []} = c), do: c

  def select_prev(%{candidates: candidates, selected: sel} = c) do
    total = Enum.count(candidates)
    %{c | selected: rem(sel - 1 + total, total)}
  end

  @doc "Returns the selected candidate, or nil when there is none."
  @spec selected_path(t()) :: String.t() | nil
  def selected_path(%{candidates: candidates, selected: sel}), do: Enum.at(candidates, sel)

  @doc "Returns why an `@` row ranked: `:open`, `:edited`, `:changed` or nil."
  @spec tag(t(), String.t()) :: MentionRanking.tag()
  def tag(%{signals: %Signals{} = signals}, path), do: MentionRanking.tag(signals, path)
  def tag(_completion, _path), do: nil

  @spec rank(t(), String.t()) :: t()
  defp rank(completion, prefix) do
    limit = if prefix == "", do: @likely, else: @navigable
    {candidates, total} = MentionRanking.rank(completion.index, completion.signals, prefix, limit)
    %{completion | prefix: prefix, candidates: candidates, total: total, selected: 0}
  end
end
