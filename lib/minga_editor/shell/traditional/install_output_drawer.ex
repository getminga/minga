defmodule MingaEditor.Shell.Traditional.InstallOutputDrawer do
  @moduledoc """
  The Show output drawer's own presentation state: which extension's install it shows, the run it shows, and where the cursor is.

  The output itself is the read-only buffer `*install <name>*` that `Minga.Extension.BackgroundInstall` fills; the drawer keeps a copy of its lines so a frame never waits on that buffer. `offer` names one run, so a retry, which clears the buffer and starts over, is a new offer. While the install runs the drawer follows the newest line. After a failure it tints the line that says why and puts the cursor on it (`docs/design/surfaces.md`, "Install output"). Moving the cursor stops following until a new run starts.
  """

  @typedoc "The identity of one shown run of one install."
  @type offer :: pos_integer()

  @type t :: %__MODULE__{
          name: atom(),
          buffer: pid(),
          offer: offer(),
          lines: tuple(),
          cursor: non_neg_integer() | nil,
          failing: non_neg_integer() | nil,
          failed?: boolean(),
          follow?: boolean()
        }

  @enforce_keys [:name, :buffer, :offer]
  defstruct [
    :name,
    :buffer,
    :offer,
    lines: {},
    cursor: nil,
    failing: nil,
    failed?: false,
    follow?: true
  ]

  @doc "A drawer that shows `name`'s run in `buffer`, following its newest line."
  @spec new(atom(), pid(), offer(), String.t()) :: t()
  def new(name, buffer, offer, text) when is_atom(name) and is_pid(buffer) and is_integer(offer),
    do: %__MODULE__{name: name, buffer: buffer, offer: offer, lines: split(text)}

  @doc """
  Replaces the shown lines with the buffer's current text. The cursor stays on its line.

  While output only grows, the drawer keeps its offer, so the frontend gets only the new lines. When the installer dropped older lines to stay under its limit, the shown lines no longer continue the ones the frontend holds, so the drawer takes `offer` and the frontend gets them all again.
  """
  @spec refresh(t(), String.t(), offer()) :: t()
  def refresh(%__MODULE__{} = drawer, text, offer) when is_integer(offer) do
    lines = split(text)
    offer = if continues?(drawer.lines, lines), do: drawer.offer, else: offer
    %{drawer | lines: lines, offer: offer, cursor: clamp(drawer.cursor, lines)}
  end

  # Every line but the last, which may still be growing, is where it was.
  @spec continues?(tuple(), tuple()) :: boolean()
  defp continues?(old, new) when tuple_size(new) < tuple_size(old), do: false

  defp continues?(old, new),
    do: Enum.all?(0..(tuple_size(old) - 2)//1, &(elem(old, &1) == elem(new, &1)))

  @doc "Starts showing a new run: no lines yet, no failing line, following again."
  @spec restart(t(), offer(), String.t()) :: t()
  def restart(%__MODULE__{} = drawer, offer, text),
    do: %{
      drawer
      | offer: offer,
        lines: split(text),
        cursor: nil,
        failing: nil,
        failed?: false,
        follow?: true
    }

  @doc """
  Marks the run failed for `reason`: tints the line that says it and puts the cursor there.

  The failing line is the last line that carries the reason's words; when no line does, the last line that is not blank. A run with no output is still failed, with no line to tint.
  """
  @spec failed(t(), String.t()) :: t()
  def failed(%__MODULE__{} = drawer, reason) when is_binary(reason) do
    failing = failing_line(drawer.lines, String.trim(reason))
    %{drawer | failing: failing, cursor: failing, failed?: true, follow?: failing == nil}
  end

  @doc "True once the drawer shows its run's failure."
  @spec failed?(t()) :: boolean()
  def failed?(%__MODULE__{failed?: failed?}), do: failed?

  @doc "Moves the cursor one line, starting from the newest line when there is no cursor yet. It stops following."
  @spec move(t(), :next | :previous) :: t()
  def move(%__MODULE__{lines: {}} = drawer, _direction), do: drawer

  def move(%__MODULE__{} = drawer, direction) do
    last = tuple_size(drawer.lines) - 1
    from = drawer.cursor || last

    cursor =
      case direction do
        :next -> min(from + 1, last)
        :previous -> max(from - 1, 0)
      end

    %{drawer | cursor: cursor, follow?: false}
  end

  @doc "Puts the cursor on the line at `index`, when there is one. It stops following."
  @spec select(t(), non_neg_integer()) :: t()
  def select(%__MODULE__{lines: lines} = drawer, index)
      when is_integer(index) and index >= 0 and index < tuple_size(lines),
      do: %{drawer | cursor: index, follow?: false}

  def select(%__MODULE__{} = drawer, _index), do: drawer

  @spec failing_line(tuple(), String.t()) :: non_neg_integer() | nil
  defp failing_line(lines, reason) do
    indexes = (tuple_size(lines) - 1)..0//-1

    Enum.find(indexes, &carries?(elem(lines, &1), reason)) ||
      Enum.find(indexes, &(String.trim(elem(lines, &1)) != ""))
  end

  @spec carries?(String.t(), String.t()) :: boolean()
  defp carries?(_line, ""), do: false

  defp carries?(line, reason) do
    trimmed = String.trim(line)

    # A short line such as "*" or "ok" sits inside almost any reason, so only a sentence counts that way.
    String.contains?(trimmed, reason) or
      (String.length(trimmed) >= 12 and String.contains?(reason, trimmed))
  end

  @spec clamp(non_neg_integer() | nil, tuple()) :: non_neg_integer() | nil
  defp clamp(nil, _lines), do: nil
  defp clamp(_cursor, {}), do: nil
  defp clamp(cursor, lines), do: min(cursor, tuple_size(lines) - 1)

  # A run's text ends with a newline after each finished line; the line still being written has none yet.
  @spec split(String.t()) :: tuple()
  defp split(""), do: {}

  defp split(text) do
    text
    |> String.replace_suffix("\n", "")
    |> String.replace_suffix("\r", "")
    |> String.split(["\r\n", "\n"])
    |> List.to_tuple()
  end
end
