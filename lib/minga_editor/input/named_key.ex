defmodule MingaEditor.Input.NamedKey do
  @moduledoc """
  Normalizes Kitty keyboard protocol and AppKit `NSEvent` named key codepoints before printable-character dispatch.
  """

  require Minga.Mode

  @typedoc "Normalized named key atom."
  @type name ::
          :enter
          | :escape
          | :tab
          | :backspace
          | :up
          | :down
          | :left
          | :right
          | :forward_delete
          | :home
          | :end
          | :page_up
          | :page_down
          | :function_or_other

  @typedoc "Normalized input classification."
  @type classification :: {:named, name()} | {:printable, non_neg_integer()} | :control

  @doc "Classifies a protocol key codepoint as a normalized named key, a printable scalar, or a control/invalid value."
  @spec classify(non_neg_integer()) :: classification()
  def classify(cp) when cp in [13, 57_414], do: {:named, :enter}
  def classify(27), do: {:named, :escape}
  def classify(9), do: {:named, :tab}
  def classify(cp) when cp in [8, 127], do: {:named, :backspace}
  def classify(cp) when cp in [57_352, 0xF700], do: {:named, :up}
  def classify(cp) when cp in [57_353, 0xF701], do: {:named, :down}
  def classify(cp) when cp in [57_350, 0xF702], do: {:named, :left}
  def classify(cp) when cp in [57_351, 0xF703], do: {:named, :right}
  def classify(cp) when cp in [57_376, 57_349, 0xF728], do: {:named, :forward_delete}
  def classify(cp) when cp in [57_360, 0xF729], do: {:named, :home}
  def classify(cp) when cp in [57_361, 0xF72B], do: {:named, :end}
  def classify(cp) when cp in [57_362, 0xF72C], do: {:named, :page_up}
  def classify(cp) when cp in [57_363, 0xF72D], do: {:named, :page_down}

  # Kitty functional PUA keys (57_344..57_454) and AppKit NSEvent function keys (0xF700..0xF747).
  def classify(cp) when is_integer(cp) and (cp in 57_344..57_454 or cp in 0xF700..0xF747),
    do: {:named, :function_or_other}

  def classify(cp) when Minga.Mode.is_printable_codepoint(cp),
    do: {:printable, cp}

  def classify(_cp), do: :control
end
