defmodule MingaAgent.Tools.OutputSink do
  @moduledoc """
  The bounded view of a command's output that the model and job inspection read.

  The sink keeps the first `head_bytes` of output and a rolling tail of the most recent bytes, within one `max_bytes` budget (50 KiB by default: a 20 KiB head and a 30 KiB tail). When output overflows the budget, `view/1` joins the head and the tail with a marker that says how many bytes were left out between them. Each line is also capped at `max_columns` bytes (768 by default): a longer line is cut, ends in an ellipsis, and the rest of that line is dropped.

  The sink is pure and holds at most `max_bytes` of output however much the command writes, so it can follow a command that runs for hours. It never stores the full output; the shell's retained capture does that.
  """

  @default_max_bytes 51_200
  @default_head_bytes 20_480
  @default_max_columns 768
  @ellipsis "…"

  @typedoc "Options: `:max_bytes`, `:head_bytes` and `:max_columns`."
  @type opts :: [
          max_bytes: pos_integer(),
          head_bytes: non_neg_integer(),
          max_columns: pos_integer()
        ]

  @typedoc "Facts about what the view left out."
  @type summary :: %{
          total_bytes: non_neg_integer(),
          shown_bytes: non_neg_integer(),
          elided_bytes: non_neg_integer(),
          column_dropped_bytes: non_neg_integer(),
          column_truncated_lines: non_neg_integer()
        }

  @type t :: %__MODULE__{
          max_bytes: pos_integer(),
          head_limit: non_neg_integer(),
          tail_limit: non_neg_integer(),
          max_columns: pos_integer(),
          head: iodata(),
          head_size: non_neg_integer(),
          tail: :queue.queue(binary()),
          tail_size: non_neg_integer(),
          column: non_neg_integer(),
          dropping_line?: boolean(),
          total_bytes: non_neg_integer(),
          elided_bytes: non_neg_integer(),
          column_dropped_bytes: non_neg_integer(),
          column_truncated_lines: non_neg_integer()
        }

  @enforce_keys [:max_bytes, :head_limit, :tail_limit, :max_columns]
  defstruct [
    :max_bytes,
    :head_limit,
    :tail_limit,
    :max_columns,
    head: [],
    head_size: 0,
    tail: :queue.new(),
    tail_size: 0,
    column: 0,
    dropping_line?: false,
    total_bytes: 0,
    elided_bytes: 0,
    column_dropped_bytes: 0,
    column_truncated_lines: 0
  ]

  @doc "Returns the default byte budget of the view."
  @spec default_max_bytes() :: pos_integer()
  def default_max_bytes, do: @default_max_bytes

  @doc "Returns the default size of the kept head."
  @spec default_head_bytes() :: pos_integer()
  def default_head_bytes, do: @default_head_bytes

  @doc "Returns the default per-line byte cap."
  @spec default_max_columns() :: pos_integer()
  def default_max_columns, do: @default_max_columns

  @doc "An empty sink. The head never takes more than half the budget."
  @spec new(opts()) :: t()
  def new(opts \\ []) do
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)
    head = min(Keyword.get(opts, :head_bytes, @default_head_bytes), div(max_bytes, 2))

    %__MODULE__{
      max_bytes: max_bytes,
      head_limit: head,
      tail_limit: max_bytes - head,
      max_columns: Keyword.get(opts, :max_columns, @default_max_columns)
    }
  end

  @doc "Adds raw command output."
  @spec write(t(), binary()) :: t()
  def write(%__MODULE__{} = sink, <<>>), do: sink

  def write(%__MODULE__{} = sink, data) when is_binary(data) do
    sink = %{sink | total_bytes: sink.total_bytes + byte_size(data)}
    {kept, sink} = cap_columns(data, sink)
    kept |> IO.iodata_to_binary() |> keep(sink)
  end

  @doc "True when the view leaves out any output."
  @spec truncated?(t()) :: boolean()
  def truncated?(%__MODULE__{elided_bytes: elided, column_dropped_bytes: dropped}),
    do: elided > 0 or dropped > 0

  @doc "Facts about what the view shows and leaves out."
  @spec summary(t()) :: summary()
  def summary(%__MODULE__{} = sink) do
    %{
      total_bytes: sink.total_bytes,
      shown_bytes: sink.head_size + sink.tail_size,
      elided_bytes: sink.elided_bytes,
      column_dropped_bytes: sink.column_dropped_bytes,
      column_truncated_lines: sink.column_truncated_lines
    }
  end

  @doc """
  The output as the model reads it: valid UTF-8, at most `max_bytes` of output plus the marker.

  When the middle was left out, the head and the tail are joined by `[... N bytes of output omitted ...]`.
  """
  @spec view(t()) :: String.t()
  def view(%__MODULE__{elided_bytes: 0} = sink),
    do: [sink.head, tail_binary(sink)] |> IO.iodata_to_binary() |> String.replace_invalid()

  def view(%__MODULE__{} = sink) do
    head = sink.head |> IO.iodata_to_binary() |> trim_partial_end()
    tail = sink |> tail_binary() |> trim_partial_start()

    String.replace_invalid(head) <>
      "\n\n[... #{sink.elided_bytes} bytes of output omitted ...]\n\n" <>
      String.replace_invalid(tail)
  end

  # ── Column cap ──────────────────────────────────────────────────────────────

  @spec cap_columns(binary(), t()) :: {iodata(), t()}
  defp cap_columns(data, sink) do
    data
    |> :binary.split("\n", [:global])
    |> segments()
    |> Enum.reduce({[], sink}, fn {segment, newline?}, {acc, sink} ->
      {kept, sink} = cap_segment(segment, sink)
      {kept, sink} = if newline?, do: end_line(kept, sink), else: {kept, sink}
      {[acc, kept], sink}
    end)
  end

  # Every part but the last was followed by a newline.
  @spec segments([binary()]) :: [{binary(), boolean()}]
  defp segments([last]), do: [{last, false}]
  defp segments([part | rest]), do: [{part, true} | segments(rest)]

  @spec cap_segment(binary(), t()) :: {iodata(), t()}
  defp cap_segment(<<>>, sink), do: {[], sink}

  defp cap_segment(segment, %__MODULE__{dropping_line?: true} = sink),
    do: {[], %{sink | column_dropped_bytes: sink.column_dropped_bytes + byte_size(segment)}}

  defp cap_segment(segment, sink) do
    room = sink.max_columns - sink.column

    if byte_size(segment) <= room do
      {segment, %{sink | column: sink.column + byte_size(segment)}}
    else
      kept = segment |> binary_part(0, room) |> trim_partial_end()

      {[kept, @ellipsis],
       %{
         sink
         | column: sink.max_columns,
           dropping_line?: true,
           column_dropped_bytes: sink.column_dropped_bytes + byte_size(segment) - byte_size(kept),
           column_truncated_lines: sink.column_truncated_lines + 1
       }}
    end
  end

  @spec end_line(iodata(), t()) :: {iodata(), t()}
  defp end_line(kept, sink), do: {[kept, "\n"], %{sink | column: 0, dropping_line?: false}}

  # ── Head and rolling tail ───────────────────────────────────────────────────

  @spec keep(binary(), t()) :: t()
  defp keep(<<>>, sink), do: sink

  defp keep(data, %__MODULE__{head_size: size, head_limit: limit} = sink) when size < limit do
    take = min(limit - size, byte_size(data))
    <<head::binary-size(^take), rest::binary>> = data
    keep(rest, %{sink | head: [sink.head, head], head_size: size + take})
  end

  defp keep(data, sink) do
    tail = :queue.in(data, sink.tail)
    drop_tail_front(%{sink | tail: tail, tail_size: sink.tail_size + byte_size(data)})
  end

  @spec drop_tail_front(t()) :: t()
  defp drop_tail_front(%__MODULE__{tail_size: size, tail_limit: limit} = sink) when size <= limit,
    do: sink

  defp drop_tail_front(sink) do
    over = sink.tail_size - sink.tail_limit
    {{:value, front}, rest} = :queue.out(sink.tail)

    if byte_size(front) <= over do
      drop_tail_front(%{
        sink
        | tail: rest,
          tail_size: sink.tail_size - byte_size(front),
          elided_bytes: sink.elided_bytes + byte_size(front)
      })
    else
      kept = binary_part(front, over, byte_size(front) - over)

      %{
        sink
        | tail: :queue.in_r(kept, rest),
          tail_size: sink.tail_size - over,
          elided_bytes: sink.elided_bytes + over
      }
    end
  end

  @spec tail_binary(t()) :: binary()
  defp tail_binary(sink), do: sink.tail |> :queue.to_list() |> IO.iodata_to_binary()

  # ── UTF-8 edges ─────────────────────────────────────────────────────────────

  @doc "Drops an incomplete UTF-8 sequence from the end of `bytes`."
  @spec trim_partial_end(binary()) :: binary()
  def trim_partial_end(bytes) do
    size = byte_size(bytes)
    cut = partial_end_length(bytes, size, min(size, 3))
    binary_part(bytes, 0, size - cut)
  end

  # Looks back at most three bytes for a lead byte whose sequence runs past the end.
  @spec partial_end_length(binary(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp partial_end_length(_bytes, _size, 0), do: 0

  defp partial_end_length(bytes, size, back) do
    Enum.find_value(1..back, 0, fn offset ->
      case :binary.at(bytes, size - offset) do
        byte when byte in 0x80..0xBF -> nil
        byte when byte >= 0xF0 -> offset
        byte when byte >= 0xE0 and offset < 3 -> offset
        byte when byte >= 0xC0 and offset < 2 -> offset
        _complete -> 0
      end
    end)
  end

  @doc "Drops UTF-8 continuation bytes from the start of `bytes`, where a cut split a character."
  @spec trim_partial_start(binary()) :: binary()
  def trim_partial_start(<<byte, rest::binary>>) when byte in 0x80..0xBF,
    do: trim_partial_start(rest)

  def trim_partial_start(bytes), do: bytes
end
