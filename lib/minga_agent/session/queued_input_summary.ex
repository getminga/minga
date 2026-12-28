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
    {preview, more_lines} = source |> text_preview(content) |> bounded_lines()
    labels = Enum.map(attachments, &attachment_label/1) ++ image_labels(content)

    %__MODULE__{
      identity: {id, revision},
      kind: kind,
      preview: preview,
      more_lines: more_lines,
      attachments: labels,
      attachment_count: length(labels),
      images: extract_images(content, preview)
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

  @spec extract_images(TurnExecution.content(), String.t()) :: [image()]
  defp extract_images(parts, preview) when is_list(parts) do
    images =
      for %ReqLLM.Message.ContentPart{type: type, metadata: metadata} <- parts,
          type in [:image, :image_url],
          is_map(metadata),
          is_binary(metadata[:label]),
          is_binary(metadata[:sha256]),
          is_binary(metadata[:media_type]),
          is_integer(metadata[:byte_size]) do
        %{
          start_byte: 0,
          end_byte: 0,
          label: metadata[:label],
          filename: Path.basename(metadata[:filename] || "image"),
          media_type: metadata[:media_type],
          byte_size: metadata[:byte_size],
          sha256: metadata[:sha256],
          available?: Map.get(metadata, :available?, true) == true,
          reference: match_reference(metadata[:reference])
        }
      end

    locate_image_spans(images, preview)
  end

  defp extract_images(_text, _preview), do: []

  @spec match_reference(term()) :: Reference.t() | nil
  defp match_reference(%Reference{} = reference), do: reference
  defp match_reference(_other), do: nil

  # The first lines as typed, without trailing blank lines, cut at a character boundary when a line is very long.
  @spec bounded_lines(String.t()) :: {String.t(), non_neg_integer()}
  defp bounded_lines(text) do
    lines =
      text
      |> String.split(["\r\n", "\n"])
      |> Enum.reverse()
      |> Enum.drop_while(&(String.trim(&1) == ""))
      |> Enum.reverse()

    {shown, rest} = Enum.split(lines, @preview_lines)
    {shown |> Enum.join("\n") |> truncate(@max_preview_bytes), length(rest)}
  end

  @spec truncate(String.t(), pos_integer()) :: String.t()
  defp truncate(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp truncate(text, max_bytes) do
    kept =
      text
      |> String.byte_slice(0, max_bytes - 3)
      |> String.graphemes()
      |> Enum.drop(-1)
      |> Enum.join()

    kept <> "…"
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
