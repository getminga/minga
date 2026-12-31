defmodule MingaAgent.DraftFileMentions do
  @moduledoc """
  The locked `@file` mentions in one composer draft, and the markers that place them in its text.

  Each matched file mention sits in the prompt text as one marker character, the codepoint `U+F8000 + local_id` from Plane 15 Supplementary Private Use Area-A (above Nerd Fonts v3 `U+F0001..U+F1AF0`, disjoint from `MingaAgent.DraftImages` in `U+100001..U+10FFFD`, and below noncharacters `U+FFFFE..U+FFFFF`). Because a marker is one character, one Backspace, Delete, Visual delete, undo/redo step, or capsule remove action deletes the whole pill atomically.

  Wire `object_id` values start at `0x20001` (`0x20001..0x27FFD`), disjoint from images (`1..0xFFFD`) and collapsed pastes (`0x10000..0x1FFFF`).

  A mention is in the message exactly when its marker is in the text. The table only grows until the draft is sent or cleared, so deleting a marker and undoing that delete brings the pill back without extra bookkeeping. On send, each marker expands back to `"@\#{path}"` so the file is read freshly at send time rather than snapshotted early.
  """

  alias MingaAgent.FileMention

  @marker_base 0xF8000
  @object_id_base 0x20000
  @max_entries 0x7FFD
  @min_object_id @object_id_base + 1
  @max_object_id @object_id_base + @max_entries
  @icon "󰈔"
  @marker_pattern ~r/[\x{F8001}-\x{FFFFD}]/u

  @typedoc "A wire inline-object id for a locked file mention."
  @type object_id :: 0x20001..0x27FFD

  @type t :: %__MODULE__{
          next_object_id: pos_integer(),
          mentions: %{object_id() => String.t()}
        }

  defstruct next_object_id: @min_object_id, mentions: %{}

  @doc "Returns an empty table."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Returns true when `object_id` falls in the locked file-mention id range."
  @spec object_id_in_range?(non_neg_integer()) :: boolean()
  def object_id_in_range?(id) when is_integer(id),
    do: id >= @min_object_id and id <= @max_object_id

  def object_id_in_range?(_id), do: false

  @doc "Returns the marker character for a locked file-mention object id."
  @spec marker(object_id()) :: String.t()
  def marker(object_id)
      when is_integer(object_id) and object_id >= @min_object_id and object_id <= @max_object_id do
    <<@marker_base + (object_id - @object_id_base)::utf8>>
  end

  @doc "Returns `{:ok, object_id}` when `codepoint` is a file-mention marker, or `:error`."
  @spec object_id(non_neg_integer()) :: {:ok, object_id()} | :error
  def object_id(codepoint)
      when is_integer(codepoint) and codepoint > @marker_base and
             codepoint <= @marker_base + @max_entries do
    {:ok, @object_id_base + (codepoint - @marker_base)}
  end

  def object_id(_codepoint), do: :error

  @doc "Returns true if `text` contains any file-mention marker character, known or not."
  @spec markers?(String.t()) :: boolean()
  def markers?(text) when is_binary(text), do: Regex.match?(@marker_pattern, text)

  @doc "Removes every file-mention marker character, so pasted text can never smuggle one in."
  @spec strip(String.t()) :: String.t()
  def strip(text) when is_binary(text), do: Regex.replace(@marker_pattern, text, "")

  @doc "Adds `path` under a fresh object id, or returns `:exhausted` when all ids are used."
  @spec add(t(), String.t()) :: {:ok, object_id(), t()} | :exhausted
  def add(%__MODULE__{next_object_id: next} = table, path)
      when is_binary(path) and next <= @max_object_id do
    updated = %{
      table
      | next_object_id: next + 1,
        mentions: Map.put(table.mentions, next, path)
    }

    {:ok, next, updated}
  end

  def add(%__MODULE__{}, path) when is_binary(path), do: :exhausted

  @doc "Looks up the project-relative path for `object_id`."
  @spec fetch(t(), object_id()) :: {:ok, String.t()} | :error
  def fetch(%__MODULE__{mentions: mentions}, object_id), do: Map.fetch(mentions, object_id)

  @doc "Returns true if the table holds no locked file mentions."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{mentions: mentions}), do: map_size(mentions) == 0

  @doc "Starts the next draft: clears stored paths while keeping object ids counting forward so old markers stay unknown."
  @spec reset(t()) :: t()
  def reset(%__MODULE__{} = table), do: %{table | mentions: %{}}

  @doc "Returns the text a marker expands to in prompts, history, and the clipboard."
  @spec label(String.t()) :: String.t()
  def label(path) when is_binary(path), do: "@" <> path

  @doc "Returns what the composer draws for a locked file mention, such as `󰈔  lib/minga/buffer/author.ex`."
  @spec display_label(String.t()) :: String.t()
  def display_label(path) when is_binary(path), do: @icon <> "  " <> path

  @doc "Returns the screen-reader label for a locked file mention, naming it as a file reference rather than a snapshot."
  @spec spoken_label(String.t()) :: String.t()
  def spoken_label(path) when is_binary(path), do: "File mention: #{path}"

  @doc "Returns the object ids whose markers appear in `text`, in order, each once."
  @spec live_ids(t(), String.t()) :: [object_id()]
  def live_ids(%__MODULE__{} = table, text) when is_binary(text) do
    @marker_pattern
    |> Regex.scan(text)
    |> Enum.reduce([], fn [<<cp::utf8>>], acc ->
      with {:ok, id} <- object_id(cp),
           {:ok, _path} <- fetch(table, id),
           false <- id in acc do
        [id | acc]
      else
        _skip -> acc
      end
    end)
    |> Enum.reverse()
  end

  @doc "Replaces each known marker with `@path` and drops unknown markers."
  @spec expand(t(), String.t()) :: String.t()
  def expand(%__MODULE__{} = table, text) when is_binary(text) do
    if markers?(text) do
      Regex.replace(@marker_pattern, text, &expand_marker(table, &1))
    else
      text
    end
  end

  @doc """
  Expands known markers to `@path` and returns `{expanded_text, mentions}` with exact path
  boundaries for locked pills and normal send-time extraction for plain `@path` text.

  Surrounding punctuation (such as a trailing comma) never merges into a locked pill's path,
  and spaces inside a locked pill's filename never truncate it.
  """
  @spec extract_prompt_mentions(t(), String.t()) ::
          {String.t(), [FileMention.mention()]}
  def extract_prompt_mentions(%__MODULE__{} = table, text) when is_binary(text) do
    if markers?(text) do
      code_ranges = FileMention.code_ranges(text, include_unclosed: false)

      {expanded_parts, mask_parts, pill_mentions, _col, _raw_byte} =
        @marker_pattern
        |> Regex.split(text, include_captures: true)
        |> Enum.reduce({[], [], [], 0, 0}, &accumulate_prompt_part(table, code_ranges, &1, &2))

      expanded = IO.iodata_to_binary(Enum.reverse(expanded_parts))
      plain_mask = IO.iodata_to_binary(Enum.reverse(mask_parts))
      plain_mentions = FileMention.extract_mentions(plain_mask)

      all_mentions =
        (pill_mentions ++ plain_mentions)
        |> Enum.sort_by(& &1.start_col)

      {expanded, all_mentions}
    else
      {text, FileMention.extract_mentions(text)}
    end
  end

  @spec accumulate_prompt_part(
          t(),
          [FileMention.code_range()],
          String.t(),
          {iodata(), iodata(), [FileMention.mention()], non_neg_integer(), non_neg_integer()}
        ) ::
          {iodata(), iodata(), [FileMention.mention()], non_neg_integer(), non_neg_integer()}
  defp accumulate_prompt_part(
         table,
         code_ranges,
         <<cp::utf8>> = part,
         {expanded, mask, pills, col, raw_byte}
       )
       when cp > @marker_base and cp <= @marker_base + @max_entries do
    next_raw_byte = raw_byte + byte_size(part)

    with {:ok, id} <- object_id(cp),
         {:ok, path} <- fetch(table, id) do
      text = label(path)
      len = String.length(text)

      next_pills =
        if byte_in_ranges?(code_ranges, raw_byte) do
          pills
        else
          [%{path: path, start: col, stop: col + len, start_col: col, end_col: col + len} | pills]
        end

      {[text | expanded], [String.duplicate(" ", len) | mask], next_pills, col + len,
       next_raw_byte}
    else
      _unknown ->
        {expanded, mask, pills, col, next_raw_byte}
    end
  end

  defp accumulate_prompt_part(_table, _code_ranges, segment, {expanded, mask, pills, col, byte}) do
    {[segment | expanded], [segment | mask], pills, col + String.length(segment),
     byte + byte_size(segment)}
  end

  @spec byte_in_ranges?([FileMention.code_range()], non_neg_integer()) :: boolean()
  defp byte_in_ranges?(ranges, byte_offset) do
    Enum.any?(ranges, fn {start_byte, end_byte} ->
      byte_offset >= start_byte and byte_offset < end_byte
    end)
  end

  @spec expand_marker(t(), String.t()) :: String.t()
  defp expand_marker(table, <<cp::utf8>>) do
    with {:ok, id} <- object_id(cp),
         {:ok, path} <- fetch(table, id) do
      label(path)
    else
      _unknown -> ""
    end
  end

  @doc "Expands markers to `@path` and shifts `{line, byte_col}` on the same line so saved drafts keep the caret aligned."
  @spec expand_with_cursor(t(), String.t(), {non_neg_integer(), non_neg_integer()}) ::
          {String.t(), {non_neg_integer(), non_neg_integer()}}
  def expand_with_cursor(%__MODULE__{} = table, text, {cursor_line, cursor_col} = cursor)
      when is_binary(text) do
    if markers?(text) do
      {expanded_lines, new_col} =
        text
        |> String.split("\n")
        |> Enum.with_index()
        |> Enum.map_reduce(cursor_col, &expand_cursor_line(table, &1, &2, cursor_line))

      {Enum.join(expanded_lines, "\n"), {cursor_line, new_col}}
    else
      {text, cursor}
    end
  end

  @spec expand_cursor_line(
          t(),
          {String.t(), non_neg_integer()},
          non_neg_integer(),
          non_neg_integer()
        ) :: {String.t(), non_neg_integer()}
  defp expand_cursor_line(table, {line_text, cursor_line}, col, cursor_line),
    do: expand_line_with_col(table, line_text, col)

  defp expand_cursor_line(table, {line_text, _idx}, col, _cursor_line),
    do: {expand(table, line_text), col}

  @spec expand_line_with_col(t(), String.t(), non_neg_integer()) ::
          {String.t(), non_neg_integer()}
  defp expand_line_with_col(table, line_text, cursor_col) do
    cursor_col = min(cursor_col, byte_size(line_text))
    before_cursor = binary_part(line_text, 0, cursor_col)
    after_cursor = binary_part(line_text, cursor_col, byte_size(line_text) - cursor_col)
    expanded_before = expand(table, before_cursor)
    expanded_after = expand(table, after_cursor)
    {expanded_before <> expanded_after, byte_size(expanded_before)}
  end
end
