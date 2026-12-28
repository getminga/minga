defmodule MingaAgent.Session.QueuedInputSummary do
  @moduledoc """
  The displayed identity and bounded preview of one pending Agent input.

  The preview keeps the message's own line breaks and indentation: its first `preview_lines/0` lines, with `more_lines` counting the lines left out. `attachments` names what goes with the message, in order: each attached snapshot by its label, then one "Image" per image.
  """

  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Session.TurnExecution
  alias MingaAgent.Tool.Output.Reference

  @preview_lines 4
  @max_preview_bytes 2_048
  @max_attachment_label_bytes 120

  @enforce_keys [:identity, :kind, :preview, :attachment_count]
  defstruct [
    :identity,
    :kind,
    :preview,
    :attachment_count,
    more_lines: 0,
    attachments: [],
    images: []
  ]

  @type image :: %{
          start_byte: non_neg_integer(),
          end_byte: non_neg_integer(),
          label: String.t(),
          filename: String.t(),
          media_type: String.t(),
          byte_size: non_neg_integer(),
          sha256: String.t(),
          available?: boolean(),
          reference: Reference.t() | nil
        }

  @type identity :: {pos_integer(), pos_integer()}
  @type t :: %__MODULE__{
          identity: identity(),
          kind: TurnExecution.prompt_kind(),
          preview: String.t(),
          more_lines: non_neg_integer(),
          attachments: [String.t()],
          attachment_count: non_neg_integer(),
          images: [image()]
        }

  @doc "How many lines of a queued message its preview shows."
  @spec preview_lines() :: pos_integer()
  def preview_lines, do: @preview_lines

  @spec new(TurnExecution.queued_input(), TurnExecution.prompt_kind()) :: t()
  def new({id, revision, content, attachments, source}, kind) do
    {raw_text, raw_images} = extract_text_and_images(source, content)
    {preview, more_lines, images} = bounded_lines_with_images(raw_text, raw_images)
    labels = Enum.map(attachments, &attachment_label/1) ++ image_labels(content)

    %__MODULE__{
      identity: {id, revision},
      kind: kind,
      preview: preview,
      more_lines: more_lines,
      attachments: labels,
      attachment_count: length(labels),
      images: images
    }
  end

  @doc "Locates each image's label byte span sequentially inside `text` (`{0, 0}` if absent)."
  @spec locate_image_spans([image()], String.t()) :: [image()]
  def locate_image_spans(images, text) when is_list(images) and is_binary(text) do
    text_bytes = byte_size(text)

    {located, _cursor} =
      Enum.map_reduce(images, 0, fn image, cursor ->
        label = image.label

        case find_label(text, label, cursor, text_bytes) do
          {start_byte, end_byte} ->
            {%{image | start_byte: start_byte, end_byte: end_byte}, end_byte}

          :nomatch ->
            {%{image | start_byte: 0, end_byte: 0}, cursor}
        end
      end)

    located
  end

  @spec find_label(String.t(), String.t(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()} | :nomatch
  defp find_label(_text, "", _cursor, _text_bytes), do: :nomatch
  defp find_label(_text, _label, cursor, text_bytes) when cursor >= text_bytes, do: :nomatch

  defp find_label(text, label, cursor, text_bytes) do
    case :binary.match(text, label, scope: {cursor, text_bytes - cursor}) do
      {start_byte, length} -> {start_byte, start_byte + length}
      :nomatch -> :nomatch
    end
  end

  @spec extract_text_and_images(TurnExecution.queued_source(), TurnExecution.content()) ::
          {String.t(), [image()]}
  defp extract_text_and_images(source, parts) when is_list(parts) do
    {parts_text, part_images} = collect_parts_text_and_images(parts)

    if is_binary(source) do
      {source, resolve_source_images(source, parts_text, part_images)}
    else
      {parts_text, Enum.map(part_images, &elem(&1, 0))}
    end
  end

  defp extract_text_and_images(source, content) do
    {text_preview(source, content), []}
  end

  @spec resolve_source_images(
          String.t(),
          String.t(),
          [{image(), {non_neg_integer(), non_neg_integer()} | nil}]
        ) :: [image()]
  defp resolve_source_images(_source, _parts_text, []), do: []

  defp resolve_source_images(source, parts_text, annotated_images) do
    cond do
      Enum.all?(annotated_images, &valid_authored_span?(source, &1)) ->
        Enum.map(annotated_images, fn {img, {s, e}} -> %{img | start_byte: s, end_byte: e} end)

      String.starts_with?(parts_text, source) ->
        source_bytes = byte_size(source)
        Enum.map(annotated_images, &clip_to_prefix(elem(&1, 0), source_bytes))

      true ->
        annotated_images |> Enum.map(&elem(&1, 0)) |> locate_image_spans(source)
    end
  end

  @spec valid_authored_span?(
          String.t(),
          {image(), {non_neg_integer(), non_neg_integer()} | nil}
        ) :: boolean()
  defp valid_authored_span?(source, {img, {s, e}})
       when is_integer(s) and is_integer(e) and e > s do
    e <= byte_size(source) and binary_part(source, s, e - s) == img.label
  end

  defp valid_authored_span?(_source, _other), do: false

  @spec clip_to_prefix(image(), non_neg_integer()) :: image()
  defp clip_to_prefix(%{start_byte: s, end_byte: e} = img, limit) when e > s and e <= limit,
    do: img

  defp clip_to_prefix(img, _limit), do: %{img | start_byte: 0, end_byte: 0}

  @spec collect_parts_text_and_images([ReqLLM.Message.ContentPart.t()]) ::
          {String.t(), [{image(), {non_neg_integer(), non_neg_integer()} | nil}]}
  defp collect_parts_text_and_images(parts) do
    {chunks, images, _offset} = Enum.reduce(parts, {[], [], 0}, &accumulate_part/2)
    {chunks |> Enum.reverse() |> IO.iodata_to_binary(), Enum.reverse(images)}
  end

  @spec accumulate_part(
          ReqLLM.Message.ContentPart.t(),
          {[String.t()], [{image(), {non_neg_integer(), non_neg_integer()} | nil}],
           non_neg_integer()}
        ) ::
          {[String.t()], [{image(), {non_neg_integer(), non_neg_integer()} | nil}],
           non_neg_integer()}
  defp accumulate_part(
         %ReqLLM.Message.ContentPart{type: :text, text: text},
         {chunks, images, offset}
       )
       when is_binary(text) do
    {[text | chunks], images, offset + byte_size(text)}
  end

  defp accumulate_part(
         %ReqLLM.Message.ContentPart{type: type, metadata: metadata},
         {chunks, images, offset}
       )
       when type in [:image, :image_url] and is_map(metadata) do
    case build_image(metadata, chunks, offset) do
      {:ok, annotated} -> {chunks, [annotated | images], offset}
      :skip -> {chunks, images, offset}
    end
  end

  defp accumulate_part(_other, acc), do: acc

  @spec build_image(map(), [String.t()], non_neg_integer()) ::
          {:ok, {image(), {non_neg_integer(), non_neg_integer()} | nil}} | :skip
  defp build_image(metadata, chunks, offset) do
    with label when is_binary(label) <- metadata[:label],
         sha256 when is_binary(sha256) <- metadata[:sha256],
         media_type when is_binary(media_type) <- metadata[:media_type],
         byte_size when is_integer(byte_size) <- metadata[:byte_size] do
      {start_byte, end_byte} = trailing_label_span(chunks, offset, label)
      authored_span = authored_span_from_metadata(metadata)

      image = %{
        start_byte: start_byte,
        end_byte: end_byte,
        label: label,
        filename: Path.basename(metadata[:filename] || "image"),
        media_type: media_type,
        byte_size: byte_size,
        sha256: sha256,
        available?: Map.get(metadata, :available?, true) == true,
        reference: match_reference(metadata[:reference])
      }

      {:ok, {image, authored_span}}
    else
      _incomplete -> :skip
    end
  end

  @spec authored_span_from_metadata(map()) :: {non_neg_integer(), non_neg_integer()} | nil
  defp authored_span_from_metadata(%{start_byte: s, end_byte: e})
       when is_integer(s) and is_integer(e) and s >= 0 and e > s,
       do: {s, e}

  defp authored_span_from_metadata(_metadata), do: nil

  @spec trailing_label_span([String.t()], non_neg_integer(), String.t()) ::
          {non_neg_integer(), non_neg_integer()}
  defp trailing_label_span([last | _rest], current_offset, label)
       when is_binary(last) and is_binary(label) and label != "" do
    if String.ends_with?(last, label) do
      {current_offset - byte_size(label), current_offset}
    else
      last_match_span(last, current_offset - byte_size(last), label)
    end
  end

  defp trailing_label_span(_chunks, _current_offset, _label), do: {0, 0}

  @spec last_match_span(String.t(), non_neg_integer(), String.t()) ::
          {non_neg_integer(), non_neg_integer()}
  defp last_match_span(chunk, chunk_start, label) do
    case :binary.matches(chunk, label) |> Enum.reverse() do
      [{pos, len} | _rest] -> {chunk_start + pos, chunk_start + pos + len}
      [] -> {0, 0}
    end
  end

  @spec match_reference(term()) :: Reference.t() | nil
  defp match_reference(%Reference{} = reference), do: reference
  defp match_reference(_other), do: nil

  # The first lines as typed, without trailing blank lines, cut at a character boundary when a line is very long.
  # Preserves exact image spans that remain inside the bounded prefix and clears clipped ones to `{0, 0}`.
  @spec bounded_lines_with_images(String.t(), [image()]) ::
          {String.t(), non_neg_integer(), [image()]}
  defp bounded_lines_with_images(text, images) do
    {normalized, shifted_images} = normalize_crlf_with_images(text, images)

    lines =
      normalized
      |> String.split("\n")
      |> Enum.reverse()
      |> Enum.drop_while(&(String.trim(&1) == ""))
      |> Enum.reverse()

    {shown, rest} = Enum.split(lines, @preview_lines)
    joined = Enum.join(shown, "\n")
    {preview, kept_bytes} = truncate_with_kept_bytes(joined, @max_preview_bytes)

    bounded_images =
      Enum.map(shifted_images, fn image ->
        if image.end_byte > image.start_byte and image.end_byte <= kept_bytes do
          image
        else
          %{image | start_byte: 0, end_byte: 0}
        end
      end)

    {preview, length(rest), bounded_images}
  end

  @spec normalize_crlf_with_images(String.t(), [image()]) :: {String.t(), [image()]}
  defp normalize_crlf_with_images(text, []) do
    {String.replace(text, "\r\n", "\n"), []}
  end

  defp normalize_crlf_with_images(text, images) do
    case for {pos, _len} <- :binary.matches(text, "\r\n"), do: pos do
      [] ->
        {text, images}

      positions ->
        {String.replace(text, "\r\n", "\n"), Enum.map(images, &shift_crlf_image(&1, positions))}
    end
  end

  @spec shift_crlf_image(image(), [non_neg_integer()]) :: image()
  defp shift_crlf_image(%{start_byte: s, end_byte: e} = image, positions) when e > s do
    start_shift = Enum.count(positions, &(&1 < s))
    end_shift = Enum.count(positions, &(&1 < e))
    %{image | start_byte: s - start_shift, end_byte: e - end_shift}
  end

  defp shift_crlf_image(image, _positions), do: image

  @spec truncate_with_kept_bytes(String.t(), pos_integer()) :: {String.t(), non_neg_integer()}
  defp truncate_with_kept_bytes(text, max_bytes) when byte_size(text) <= max_bytes,
    do: {text, byte_size(text)}

  defp truncate_with_kept_bytes(text, max_bytes) do
    kept =
      text
      |> String.byte_slice(0, max_bytes - 3)
      |> String.graphemes()
      |> Enum.drop(-1)
      |> Enum.join()

    {kept <> "…", byte_size(kept)}
  end

  @spec truncate(String.t(), pos_integer()) :: String.t()
  defp truncate(text, max_bytes) do
    {truncated, _kept} = truncate_with_kept_bytes(text, max_bytes)
    truncated
  end

  @spec attachment_label(DraftSnapshot.attachment()) :: String.t()
  defp attachment_label({_kind, _source, label, _revision, _content}) when is_binary(label),
    do: truncate(label, @max_attachment_label_bytes)

  @spec image_labels(TurnExecution.content()) :: [String.t()]
  defp image_labels(parts) when is_list(parts) do
    for %ReqLLM.Message.ContentPart{type: type} <- parts,
        type in [:image, :image_url],
        do: "Image"
  end

  defp image_labels(_text), do: []

  @spec text_preview(TurnExecution.queued_source(), TurnExecution.content()) :: String.t()
  defp text_preview(source, _content) when is_binary(source), do: source
  defp text_preview(_source, text) when is_binary(text), do: text

  defp text_preview(_source, parts) do
    parts
    |> Enum.filter(
      &match?(%ReqLLM.Message.ContentPart{type: :text, text: text} when is_binary(text), &1)
    )
    |> Enum.map_join("", & &1.text)
  end
end
