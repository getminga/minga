defmodule MingaAgent.DraftImages do
  @moduledoc """
  The images attached to one composer draft, and the markers that place them in its text.

  Each image sits in the prompt text as one marker character, the codepoint `U+100000 + object_id` from Supplementary Private Use Area-B. Area-A is avoided because the Nerd Font icons live there. Because a marker is one character, every motion, operator and undo step already treats it as one unit.

  An image is in the message exactly when its marker is in the text. The table only grows until the draft is sent or cleared, so deleting a marker, undoing that delete or putting it back needs no bookkeeping here. A marker whose object is not in the table (from an old register, say) is shown as plain text and dropped on send.

  `object_id` and the display number are separate. Object ids are never reused within one conversation's composer, so an old marker from that composer never points at a newer image, and numbers start again at 1 in each draft. Each conversation counts its own ids, so a marker yanked in one conversation and put in another can stand for a different image there; the label it shows is the image that would be sent.
  """

  alias MingaAgent.Tool.Output.Reference
  alias ReqLLM.Message.ContentPart

  @base 0x100000
  @max_object_id 0xFFFD
  @icon "󰋩"
  @marker_pattern ~r/[\x{100000}-\x{10FFFD}]/u

  defmodule Image do
    @moduledoc "One image in a draft: its display number, where its copied bytes live, and the name it was attached from."

    @enforce_keys [:number, :reference, :media_type, :byte_size, :sha256, :name]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            number: pos_integer(),
            reference: Reference.t(),
            media_type: String.t(),
            byte_size: non_neg_integer(),
            sha256: String.t(),
            name: String.t()
          }

    @doc "Builds an image entry from its stored reference."
    @spec new(pos_integer(), Reference.t(), String.t()) :: t()
    def new(number, %Reference{} = reference, name)
        when is_integer(number) and number > 0 and is_binary(name) do
      %__MODULE__{
        number: number,
        reference: reference,
        media_type: reference.media_type,
        byte_size: reference.bytes,
        sha256: reference.sha256,
        name: name
      }
    end
  end

  @type object_id :: 1..0xFFFD
  @type t :: %__MODULE__{
          next_object_id: pos_integer(),
          next_number: pos_integer(),
          images: %{object_id() => Image.t()}
        }

  defstruct next_object_id: 1, next_number: 1, images: %{}

  @typedoc "A piece of prompt text in order: plain text, or the image a marker stands for."
  @type segment :: {:text, String.t()} | {:image, object_id(), Image.t()}

  @doc "Returns an empty table."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Returns the marker character for an object."
  @spec marker(object_id()) :: String.t()
  def marker(object_id) when object_id in 1..@max_object_id, do: <<@base + object_id::utf8>>

  @doc "Returns the object a codepoint marks, or `:error` when it is not a marker."
  @spec object_id(non_neg_integer()) :: {:ok, object_id()} | :error
  def object_id(codepoint)
      when is_integer(codepoint) and codepoint > @base and codepoint <= @base + @max_object_id,
      do: {:ok, codepoint - @base}

  def object_id(_codepoint), do: :error

  @doc "Returns true if the text holds any marker character, known or not."
  @spec markers?(String.t()) :: boolean()
  def markers?(text) when is_binary(text), do: Regex.match?(@marker_pattern, text)

  @doc "Removes every marker character, so pasted text can never smuggle one in."
  @spec strip(String.t()) :: String.t()
  def strip(text) when is_binary(text), do: Regex.replace(@marker_pattern, text, "")

  @doc "Takes `count` fresh object ids, or answers `:exhausted` when the conversation has used them all. Ids are used up even if the attach that took them fails."
  @spec reserve(t(), pos_integer()) :: {[object_id()], t()} | :exhausted
  def reserve(%__MODULE__{next_object_id: next} = images, count)
      when is_integer(count) and count > 0 and next + count - 1 <= @max_object_id do
    {Enum.to_list(next..(next + count - 1)), %{images | next_object_id: next + count}}
  end

  def reserve(%__MODULE__{}, count) when is_integer(count) and count > 0, do: :exhausted

  @doc "Returns the numbers the next `count` images would get, without using them up."
  @spec upcoming_numbers(t(), pos_integer()) :: [pos_integer()]
  def upcoming_numbers(%__MODULE__{next_number: next}, count) when count > 0,
    do: Enum.to_list(next..(next + count - 1))

  @doc "Adds an image under its object id. The next number moves past it, so numbers are never reused."
  @spec put(t(), object_id(), Image.t()) :: t()
  def put(%__MODULE__{} = images, object_id, %Image{number: number} = image) do
    %{
      images
      | images: Map.put(images.images, object_id, image),
        next_number: max(images.next_number, number + 1),
        next_object_id: max(images.next_object_id, object_id + 1)
    }
  end

  @doc "Merges another table's images and counters into this one."
  @spec merge(t(), t()) :: t()
  def merge(%__MODULE__{} = into, %__MODULE__{} = from) do
    %{
      into
      | images: Map.merge(into.images, from.images),
        next_number: max(into.next_number, from.next_number),
        next_object_id: max(into.next_object_id, from.next_object_id)
    }
  end

  @doc "Returns the image an object id names."
  @spec fetch(t(), object_id()) :: {:ok, Image.t()} | :error
  def fetch(%__MODULE__{images: images}, object_id), do: Map.fetch(images, object_id)

  @doc "Returns true if the table holds no image."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{images: images}), do: map_size(images) == 0

  @doc "Starts the next draft: no images and numbers from 1. Object ids keep counting, so old markers stay unknown."
  @spec reset(t()) :: t()
  def reset(%__MODULE__{} = images), do: %{images | images: %{}, next_number: 1}

  @doc "Returns the label text a marker shows and copies as, such as `[Image 1]`."
  @spec label(Image.t()) :: String.t()
  def label(%Image{number: number}), do: "[Image #{number}]"

  @doc "Returns what the composer draws for a marker, such as `󰋩 [Image 1]`."
  @spec display_label(Image.t()) :: String.t()
  def display_label(%Image{} = image), do: @icon <> " " <> label(image)

  @doc "Returns what a screen reader says for a marker, such as `Image 2, shot.png, PNG, 412 kilobytes`."
  @spec spoken_label(Image.t()) :: String.t()
  def spoken_label(%Image{} = image) do
    format = MingaAgent.ImageInput.format_name(image.media_type)
    "Image #{image.number}, #{image.name}, #{format}, #{spoken_size(image.byte_size)}"
  end

  @spec spoken_size(non_neg_integer()) :: String.t()
  defp spoken_size(bytes) do
    bytes
    |> MingaAgent.ImageInput.format_size()
    |> String.replace_suffix(" MB", " megabytes")
    |> String.replace_suffix(" KB", " kilobytes")
  end

  @doc "Returns the object ids whose markers are in the text, in order, each once. Unknown markers are skipped."
  @spec live_ids(t(), String.t()) :: [object_id()]
  def live_ids(%__MODULE__{} = images, text) do
    for {:image, object_id, _image} <- segments(images, text), do: object_id
  end

  @doc "Returns only the images whose markers are in the text."
  @spec live(t(), String.t()) :: t()
  def live(%__MODULE__{} = images, text),
    do: %{images | images: Map.take(images.images, live_ids(images, text))}

  @doc "Replaces each marker with its label, as history and the clipboard keep it. Unknown markers are dropped."
  @spec labelled(t(), String.t()) :: String.t()
  def labelled(%__MODULE__{} = images, text) do
    if markers?(text),
      do:
        Enum.map_join(segments(images, text, :all), fn
          {:text, piece} -> piece
          {:image, _id, image} -> label(image)
        end),
      else: text
  end

  @doc """
  Replaces each live marker with its label and returns `{labelled_text, %{object_id => {start_byte, end_byte}}}`
  where each span records the first occurrence of that marker in `labelled_text`.
  """
  @spec labelled_with_spans(t(), String.t()) ::
          {String.t(), %{object_id() => {non_neg_integer(), non_neg_integer()}}}
  def labelled_with_spans(%__MODULE__{} = images, text) when is_binary(text) do
    if markers?(text) do
      {chunks, spans, _offset} =
        Enum.reduce(segments(images, text, :all), {[], %{}, 0}, fn
          {:text, piece}, {acc, spans, offset} ->
            {[piece | acc], spans, offset + byte_size(piece)}

          {:image, object_id, image}, {acc, spans, offset} ->
            marker_label = label(image)
            end_byte = offset + byte_size(marker_label)
            {[marker_label | acc], Map.put_new(spans, object_id, {offset, end_byte}), end_byte}
        end)

      {chunks |> Enum.reverse() |> IO.iodata_to_binary(), spans}
    else
      {text, %{}}
    end
  end

  @doc """
  Splits text at its markers, in order.

  An unknown marker is dropped. A marker that appears again after its first place is dropped too, so a message never carries the same image twice.
  """
  @spec segments(t(), String.t()) :: [segment()]
  def segments(%__MODULE__{} = images, text), do: segments(images, text, :first)

  @spec segments(t(), String.t(), :first | :all) :: [segment()]
  defp segments(images, text, occurrences) do
    {segments, _seen} =
      @marker_pattern
      |> Regex.split(text, include_captures: true, trim: true)
      |> Enum.flat_map_reduce(MapSet.new(), fn piece, seen ->
        piece |> segment(images) |> keep_segment(seen, occurrences)
      end)

    merge_text(segments)
  end

  @spec segment(String.t(), t()) :: segment() | :unknown
  defp segment(<<codepoint::utf8>> = piece, images) do
    with {:ok, object_id} <- object_id(codepoint),
         {:ok, image} <- fetch(images, object_id) do
      {:image, object_id, image}
    else
      :error -> if markers?(piece), do: :unknown, else: {:text, piece}
    end
  end

  defp segment(piece, _images), do: {:text, piece}

  @spec keep_segment(segment() | :unknown, MapSet.t(), :first | :all) ::
          {[segment()], MapSet.t()}
  defp keep_segment(:unknown, seen, _occurrences), do: {[], seen}
  defp keep_segment({:text, _} = segment, seen, _occurrences), do: {[segment], seen}

  defp keep_segment({:image, object_id, _} = segment, seen, :first) do
    if MapSet.member?(seen, object_id),
      do: {[], seen},
      else: {[segment], MapSet.put(seen, object_id)}
  end

  defp keep_segment({:image, _, _} = segment, seen, :all), do: {[segment], seen}

  @spec merge_text([segment()]) :: [segment()]
  defp merge_text(segments) do
    segments
    |> Enum.chunk_by(&match?({:text, _}, &1))
    |> Enum.flat_map(fn
      [{:text, _} | _] = texts -> [{:text, Enum.map_join(texts, fn {:text, t} -> t end)}]
      images -> images
    end)
  end

  @doc """
  Builds the message parts for text that holds markers: text and images interleaved at the markers.

  `bytes` maps each live object id to its copied image bytes. Each image follows its label (`[Image 1]`) in the text, so the model can tell which image the words refer to.
  """
  @spec parts(
          t(),
          String.t(),
          %{object_id() => binary()},
          %{object_id() => {non_neg_integer(), non_neg_integer()}}
        ) :: [ContentPart.t()]
  def parts(%__MODULE__{} = images, text, bytes, authored_spans \\ %{})
      when is_map(bytes) and is_map(authored_spans) do
    {items, _offset} =
      images
      |> segments(text)
      |> Enum.reduce({[], 0}, fn
        {:text, piece}, {acc, offset} ->
          {[{:text, piece} | acc], offset + byte_size(piece)}

        {:image, object_id, image}, {acc, offset} ->
          marker_label = label(image)
          end_byte = offset + byte_size(marker_label)
          {span_start, span_end} = Map.get(authored_spans, object_id, {offset, end_byte})
          data = Map.fetch!(bytes, object_id)

          {[{:image, data, image, span_start, span_end}, {:text, marker_label} | acc], end_byte}
      end)

    items
    |> Enum.reverse()
    |> merge_text()
    |> Enum.flat_map(fn
      {:text, ""} ->
        []

      {:text, piece} ->
        [ContentPart.text(piece)]

      {:image, data, image, start_byte, end_byte} ->
        [
          ContentPart.image(data, image.media_type, %{
            label: label(image),
            filename: Path.basename(image.name),
            number: image.number,
            reference: image.reference,
            sha256: image.sha256,
            media_type: image.media_type,
            byte_size: image.byte_size,
            start_byte: start_byte,
            end_byte: end_byte
          })
        ]
    end)
  end

  @doc "Returns the stored bytes every image in the table needs kept."
  @spec references(t()) :: [Reference.t()]
  def references(%__MODULE__{images: images}),
    do: images |> Map.values() |> Enum.map(& &1.reference)
end
