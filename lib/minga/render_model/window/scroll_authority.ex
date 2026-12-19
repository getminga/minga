defmodule Minga.RenderModel.Window.ScrollAuthority do
  @moduledoc """
  The authoritative scroll token: one ordered number with two writers that can never issue the same value.

  A pane's view moves for two reasons the frontend must not undo with a wheel report it sent earlier. The editor process jumps it (half-page-down, `zz`, a search hit, a refold, a buffer switch, a forced resync), and the renderer process re-anchors it to follow the cursor. Each move issues a new token, frames carry the latest token to the frontend, the frontend stamps its wheel reports with the token of the frame it was showing, and the editor drops a report whose token is below the pane's current token.

  The two writers run in different processes and learn of each other's moves only through render receipts, which can be discarded, so a single shared counter lets both issue the same number and a stale wheel report slips through. The token is therefore the pair `(b, r)` of `specs/scroll/Scroll.tla`, ordered lexicographically: the editor is the only writer of `b` (`NextBeamAuth`) and the renderer the only writer of `r` (`NextRendAuth`). An editor move sets `r` back to zero, so it is greater than every token issued before it, including every renderer token issued under the previous `b`.

  The pair is packed into one integer as `(b <<< 32) ||| r`, with each half 32 bits wide. Numeric order on the packed integer is exactly the lexicographic order of the pair, so `<`, `>=` and `max/2` on tokens keep their meaning and frontends treat the token as one opaque ordered number. Callers outside this module compare and `max` tokens freely but issue new ones only through `next_editor/2` and `next_renderer/2`.

  ## Overflow

  Each half saturates at `#{0xFFFF_FFFF}` instead of carrying into the other half. A saturated `r` takes about four billion renderer re-anchors without an editor move in between, and a saturated `b` about four billion editor moves in one window. Past that point the saturated writer issues the same token again, so a later move of that writer no longer fences wheel reports sent before it (the tie behaviour of a shared counter), but the order of the pair never inverts and the renderer never writes the editor's half. The next editor move clears a saturated `r`; a saturated `b` returns the larger of its arguments unchanged, because restarting `r` at zero would move the token backwards.
  """

  import Bitwise

  @half_bits 32
  @half_max 0xFFFF_FFFF

  @typedoc "A packed authoritative scroll token, `(editor <<< 32) ||| renderer`."
  @type t :: non_neg_integer()

  @typedoc "One 32-bit half of a token."
  @type half :: non_neg_integer()

  @doc "The token before any move: `(0, 0)`."
  @spec initial() :: t()
  def initial, do: 0

  @doc "Packs an editor half and a renderer half into one token."
  @spec pack(half(), half()) :: t()
  def pack(editor, renderer)
      when is_integer(editor) and editor >= 0 and editor <= @half_max and
             is_integer(renderer) and renderer >= 0 and renderer <= @half_max,
      do: editor <<< @half_bits ||| renderer

  @doc "Returns the editor-written half (`b` in the model)."
  @spec editor_part(t()) :: half()
  def editor_part(token) when is_integer(token) and token >= 0, do: token >>> @half_bits

  @doc "Returns the renderer-written half (`r` in the model)."
  @spec renderer_part(t()) :: half()
  def renderer_part(token) when is_integer(token) and token >= 0, do: token &&& @half_max

  @doc """
  Issues the editor's next token: `NextBeamAuth(current, floor)`.

  The editor half is one more than the larger editor half of `current` and `floor`, and the renderer half is zero, so the result is greater than both.
  """
  @spec next_editor(t(), t()) :: t()
  def next_editor(current, floor)
      when is_integer(current) and current >= 0 and is_integer(floor) and floor >= 0 do
    case max(editor_part(current), editor_part(floor)) do
      @half_max -> max(current, floor)
      editor -> pack(editor + 1, 0)
    end
  end

  @doc """
  Issues the renderer's next token: `NextRendAuth(current, floor)`.

  It keeps the editor half of the larger of `current` and `floor` and adds one to that token's renderer half, so the result is greater than both and never changes the editor half.
  """
  @spec next_renderer(t(), t()) :: t()
  def next_renderer(current, floor)
      when is_integer(current) and current >= 0 and is_integer(floor) and floor >= 0 do
    base = max(current, floor)
    pack(editor_part(base), min(renderer_part(base) + 1, @half_max))
  end
end
