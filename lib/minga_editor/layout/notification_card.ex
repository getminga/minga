defmodule MingaEditor.Layout.NotificationCard do
  @moduledoc """
  Cell geometry of the terminal's notification card (`docs/design/anatomy.md`, "Error card").

  The terminal shows the newest notification as one card: a rounded box right-aligned on the rows just above the modeline, 72 columns wide or the area less one column when narrower. Its title, time and dismiss `x` sit in the top border, and any older cards are counted in the bottom border. Inside, the body wraps at word boundaries to at most three rows, then the actions follow in rows: each action is its label and key, joined by " · ", with `esc dismiss` last on an error card.

  The Go frontend lays out the same rows from the same rules (`go/tui/internal/ui/notification_card.go`) inside the rectangle this module computes. When the two ever disagree, the frontend keeps every action row and shortens the body.
  """

  alias Minga.Core.Unicode
  alias MingaEditor.Layout
  alias MingaEditor.Layout.OverlayBand

  @max_width 72
  @max_body_rows 3
  @frame_rows 2
  # A border column and a padding column on each side.
  @inset_columns 4
  @separator " · "

  @typedoc "The fields of a notification item the card's rows depend on."
  @type item :: %{
          required(:level) => atom(),
          required(:body) => String.t() | nil,
          required(:actions) => [%{required(:label) => String.t(), optional(:key) => String.t()}],
          optional(atom()) => term()
        }

  @doc "Returns the card's width in columns for an area `area_width` columns wide."
  @spec width(non_neg_integer()) :: non_neg_integer()
  def width(area_width) when is_integer(area_width), do: max(min(@max_width, area_width - 1), 0)

  @doc "Returns the rows the card needs at `width` columns: its frame, its body rows and its action rows."
  @spec rows(item(), non_neg_integer()) :: non_neg_integer()
  def rows(item, width) when is_integer(width) do
    inner = max(width - @inset_columns, 1)
    @frame_rows + length(body_lines(item.body, inner)) + length(action_rows(item, inner))
  end

  @doc """
  Returns the card's rectangle in `area`: bottom-anchored like the other footer bands, clamped to the same height, and right-aligned with one free column at the area's trailing edge. Returns nil when there is no room.
  """
  @spec rect(Layout.rect(), item(), non_neg_integer()) :: Layout.rect() | nil
  def rect({_row, col, area_width, _rows} = area, item, clamp_rows) do
    case width(area_width) do
      0 ->
        nil

      card_width ->
        case OverlayBand.rect(area, rows(item, card_width), clamp_rows) do
          {row, _col, _width, height} ->
            {row, col + area_width - card_width - 1, card_width, height}

          nil ->
            nil
        end
    end
  end

  @doc "Wraps body text at word boundaries into at most #{@max_body_rows} rows of `inner` columns; a word wider than a row is split."
  @spec body_lines(String.t() | nil, pos_integer()) :: [String.t()]
  def body_lines(nil, _inner), do: []
  def body_lines("", _inner), do: []

  def body_lines(body, inner) when is_binary(body) do
    body
    |> String.split()
    |> Enum.flat_map(&split_word(&1, inner))
    |> fill(inner, " ")
    |> Enum.take(@max_body_rows)
  end

  @doc "Groups the card's action tokens into rows of `inner` columns, separated by \"#{@separator}\"."
  @spec action_rows(item(), pos_integer()) :: [[String.t()]]
  def action_rows(item, inner) do
    item
    |> action_tokens()
    |> Enum.map(&clip(&1, inner))
    |> group(inner)
  end

  @doc "The text of each action as the card shows it: the label and its key, then `esc dismiss` on an error card."
  @spec action_tokens(item()) :: [String.t()]
  def action_tokens(%{actions: actions} = item) do
    tokens =
      Enum.map(actions, fn action ->
        case Map.get(action, :key, "") do
          "" -> action.label
          key -> action.label <> " " <> key
        end
      end)

    if item.level == :error, do: Enum.concat(tokens, ["esc dismiss"]), else: tokens
  end

  @spec split_word(String.t(), pos_integer()) :: [String.t()]
  defp split_word(word, inner) do
    if Unicode.display_width(word) <= inner do
      [word]
    else
      word
      |> String.graphemes()
      |> Enum.chunk_while({[], 0}, &take_grapheme(&1, &2, inner), &finish_chunk/1)
    end
  end

  @spec take_grapheme(String.t(), {[String.t()], non_neg_integer()}, pos_integer()) ::
          {:cont, String.t(), {[String.t()], non_neg_integer()}}
          | {:cont, {[String.t()], non_neg_integer()}}
  defp take_grapheme(grapheme, {acc, used}, inner) do
    width = Unicode.display_width(grapheme)

    if used + width > inner and acc != [],
      do: {:cont, acc |> Enum.reverse() |> Enum.join(), {[grapheme], width}},
      else: {:cont, {[grapheme | acc], used + width}}
  end

  @spec finish_chunk({[String.t()], non_neg_integer()}) ::
          {:cont, {[], 0}} | {:cont, String.t(), {[], 0}}
  defp finish_chunk({[], _used}), do: {:cont, {[], 0}}
  defp finish_chunk({acc, _used}), do: {:cont, acc |> Enum.reverse() |> Enum.join(), {[], 0}}

  # Greedy fill: each word joins the current line when it fits after the separator, or starts the next line.
  @spec fill([String.t()], pos_integer(), String.t()) :: [String.t()]
  defp fill(words, inner, separator) do
    words
    |> group_with(inner, separator)
    |> Enum.map(&Enum.join(&1, separator))
  end

  @spec group([String.t()], pos_integer()) :: [[String.t()]]
  defp group(tokens, inner), do: group_with(tokens, inner, @separator)

  @spec group_with([String.t()], pos_integer(), String.t()) :: [[String.t()]]
  defp group_with(tokens, inner, separator) do
    gap = Unicode.display_width(separator)

    {rows, current, _used} =
      Enum.reduce(tokens, {[], [], 0}, fn token, {rows, current, used} ->
        width = Unicode.display_width(token)

        cond do
          current == [] -> {rows, [token], width}
          used + gap + width <= inner -> {rows, [token | current], used + gap + width}
          true -> {[Enum.reverse(current) | rows], [token], width}
        end
      end)

    rows = if current == [], do: rows, else: [Enum.reverse(current) | rows]
    Enum.reverse(rows)
  end

  @spec clip(String.t(), pos_integer()) :: String.t()
  defp clip(token, inner) do
    if Unicode.display_width(token) <= inner do
      token
    else
      token |> split_word(max(inner - 1, 1)) |> hd() |> Kernel.<>("…")
    end
  end
end
