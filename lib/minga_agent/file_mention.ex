defmodule MingaAgent.FileMention do
  @moduledoc """
  Handles `@file` mentions in chat input.

  Users type `@path/to/file.ex` in the chat input to attach file
  content as context to their prompt. This module extracts those
  references and resolves them to content blocks prepended to the
  prompt text.

  ## Mention format

  A mention is `@` followed by a file path. The `@` must appear at the
  start of the input or after whitespace (not mid-word). The path
  extends until the next whitespace or end of string.

  ## Resolution

  Each `@path` is:
  1. Resolved relative to the project root, with the same containment checks for files and folders
  2. Read from disk
  3. Prepended to the prompt as a fenced block

  A file mention is replaced by the file's contents. A folder mention, with or without a trailing `/`, stays in the text and attaches the folder's top-level listing (files and subfolders, honouring ignore rules, at most 100 entries and then a "+N more" line), not file contents; the agent reads the files it needs with its own tools.

  If any mentioned path does not exist or lies outside the project, resolution fails with an error message listing them.
  """

  @typedoc "A single extracted mention: the file path and its grapheme-column range in the text."
  @type mention :: %{
          required(:path) => String.t(),
          required(:start_col) => non_neg_integer(),
          required(:end_col) => non_neg_integer(),
          optional(:start) => non_neg_integer(),
          optional(:stop) => non_neg_integer()
        }

  @typedoc "A mention token around the caret, used for completion and full-token replacement."
  @type token_at_cursor :: %{
          required(:anchor_line) => non_neg_integer(),
          required(:anchor_col) => non_neg_integer(),
          required(:end_col) => non_neg_integer(),
          required(:prefix) => String.t(),
          required(:token) => String.t()
        }

  @typedoc "A byte range `[start_byte, end_byte)` inside inline or fenced code."
  @type code_range :: {non_neg_integer(), non_neg_integer()}

  alias Minga.Project.Root
  alias MingaAgent.ImageInput
  alias MingaAgent.ModelSelection
  alias MingaAgent.Tools.DirectoryListing
  alias ReqLLM.Message.ContentPart

  @max_file_size 256 * 1024
  @max_folder_entries 100

  # ── Extraction ──────────────────────────────────────────────────────────────

  @doc """
  Extracts `@path` mentions from prompt text.

  Returns a list of mention maps with the file path and its grapheme-column
  range. `start_col` and `end_col` are the explicit fields; `start` and `stop`
  are retained as compatibility aliases for existing callers.

  ## Examples

      iex> MingaAgent.FileMention.extract_mentions("@lib/foo.ex what does this do?")
      [%{path: "lib/foo.ex", start_col: 0, end_col: 11, start: 0, stop: 11}]

      iex> MingaAgent.FileMention.extract_mentions("look at @a.ex and @b.ex")
      [
        %{path: "a.ex", start_col: 8, end_col: 13, start: 8, stop: 13},
        %{path: "b.ex", start_col: 18, end_col: 23, start: 18, stop: 23}
      ]

      iex> MingaAgent.FileMention.extract_mentions("no mentions here")
      []

      iex> MingaAgent.FileMention.extract_mentions("email@example.com is not a mention")
      []

  """
  @spec extract_mentions(String.t()) :: [mention()]
  def extract_mentions(text), do: extract_mentions(text, include_unclosed: false)

  @doc """
  Extracts `@path` mentions from prompt text, skipping inline backtick spans and fenced code blocks.

  Pass `include_unclosed: true` for live composer editing and preview so an unclosed opening backtick
  on the current line suppresses popups and missing-file underlines before the closing backtick is typed.
  """
  @spec extract_mentions(String.t(), keyword()) :: [mention()]
  def extract_mentions(text, opts) when is_binary(text) and is_list(opts) do
    ranges = code_ranges(text, opts)

    # Match @ at start of string or after whitespace, followed by non-whitespace
    Regex.scan(~r/(?:^|(?<=\s))@(\S+)/, text, return: :index)
    |> Enum.reject(fn [{_match_start, _match_len}, {path_start, _path_len}] ->
      in_ranges?(ranges, path_start - 1)
    end)
    |> Enum.map(fn [{_match_start, _match_len}, {path_start, path_len}] ->
      mention_start = path_start - 1
      mention_stop = path_start + path_len
      path = binary_part(text, path_start, path_len)

      start_col = byte_offset_to_col(text, mention_start)
      end_col = byte_offset_to_col(text, mention_stop)

      %{
        path: path,
        start: start_col,
        stop: end_col,
        start_col: start_col,
        end_col: end_col
      }
    end)
  end

  @doc """
  Converts a 0-indexed `{line, byte_col}` cursor (UTF-8 byte offset within `line`)
  to a 0-indexed grapheme column on that line.
  """
  @spec byte_col_to_grapheme_col(String.t(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  def byte_col_to_grapheme_col(text, line, byte_col)
      when is_binary(text) and is_integer(line) and line >= 0 and is_integer(byte_col) and
             byte_col >= 0 do
    case line_slice(text, line) do
      {:ok, _start, line_text} -> byte_offset_to_col(line_text, byte_col)
      :error -> byte_col
    end
  end

  @doc """
  Returns true when `{line, col}` (0-indexed line and grapheme column) falls inside an inline
  backtick code span or fenced code block.
  """
  @spec in_code?(String.t(), non_neg_integer(), non_neg_integer(), keyword()) :: boolean()
  def in_code?(text, line, col, opts \\ [])
      when is_binary(text) and is_integer(line) and line >= 0 and is_integer(col) and col >= 0 do
    ranges = code_ranges(text, opts)

    case line_and_col_byte_offset(text, line, col) do
      {:ok, byte_offset} -> in_ranges?(ranges, byte_offset)
      :error -> false
    end
  end

  @doc """
  Returns true when a newly typed `@` at `{line, col}` (the position immediately before `@`)
  should open file-mention completion: at start of line or after whitespace, and outside code.
  """
  @spec should_trigger_at?(String.t(), non_neg_integer(), non_neg_integer()) :: boolean()
  def should_trigger_at?(text, line, col)
      when is_binary(text) and is_integer(line) and line >= 0 and is_integer(col) and col >= 0 do
    current_line = text |> String.split("\n") |> Enum.at(line, "")
    boundary? = col == 0 or String.at(current_line, col - 1) in [" ", "\t", nil]
    boundary? and not in_code?(text, line, col, include_unclosed: true)
  end

  @doc """
  Returns the unescaped, non-code `@...` mention token containing `{line, col}` (grapheme column),
  or `nil` if the caret is not inside or immediately after a mention token.

  Includes bare `@` (`prefix: ""`, `token: ""`).
  """
  @spec mention_token_at_cursor(String.t(), non_neg_integer(), non_neg_integer(), keyword()) ::
          token_at_cursor() | nil
  def mention_token_at_cursor(text, line, col, opts \\ [include_unclosed: true])
      when is_binary(text) and is_integer(line) and line >= 0 and is_integer(col) and col >= 0 do
    case line_slice(text, line) do
      {:ok, line_start_byte, line_text} ->
        ranges = code_ranges(text, opts)

        Regex.scan(~r/(?:^|(?<=\s))@(\S*)/, line_text, return: :index)
        |> Enum.find_value(
          &match_token_at_cursor(&1, line, col, line_start_byte, line_text, ranges)
        )

      :error ->
        nil
    end
  end

  @spec match_token_at_cursor(
          [{non_neg_integer(), non_neg_integer()}],
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          [code_range()]
        ) :: token_at_cursor() | nil
  defp match_token_at_cursor(
         [{_m_start, _m_len}, {path_start, path_len}],
         line,
         col,
         line_start_byte,
         line_text,
         ranges
       ) do
    at_byte = path_start - 1
    token_end_byte = path_start + path_len
    anchor_col = byte_offset_to_col(line_text, at_byte)
    end_col = byte_offset_to_col(line_text, token_end_byte)

    if col > anchor_col and col <= end_col and not in_ranges?(ranges, line_start_byte + at_byte) do
      token = binary_part(line_text, path_start, path_len)
      prefix_len = max(col - anchor_col - 1, 0)
      prefix = String.slice(token, 0, prefix_len)

      %{
        anchor_line: line,
        anchor_col: anchor_col,
        end_col: end_col,
        prefix: prefix,
        token: token
      }
    end
  end

  @doc """
  Returns sorted, non-overlapping `[start_byte, end_byte)` byte ranges covering fenced code blocks
  and inline backtick spans in `text`.
  """
  @spec code_ranges(String.t(), keyword()) :: [code_range()]
  def code_ranges(text, opts \\ []) when is_binary(text) and is_list(opts) do
    include_unclosed? = Keyword.get(opts, :include_unclosed, false)
    scan_code_ranges(text, 0, byte_size(text), nil, include_unclosed?, [])
  end

  @spec scan_code_ranges(
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          {byte(), pos_integer(), non_neg_integer()} | nil,
          boolean(),
          [code_range()]
        ) :: [code_range()]
  defp scan_code_ranges(_text, pos, size, nil, _include_unclosed?, acc) when pos >= size,
    do: Enum.reverse(acc)

  defp scan_code_ranges(_text, _pos, size, {_ch, _len, fence_start}, _include_unclosed?, acc)
       when size == 0,
       do: Enum.reverse([{fence_start, 1} | acc])

  defp scan_code_ranges(text, pos, size, {ch, len, fence_start}, include_unclosed?, acc) do
    if pos >= size do
      Enum.reverse([{fence_start, size + 1} | acc])
    else
      {line_end, next_pos} = next_line_bounds(text, pos, size)
      line = binary_part(text, pos, line_end - pos)

      if closing_fence?(line, ch, len) do
        scan_code_ranges(
          text,
          next_pos,
          size,
          nil,
          include_unclosed?,
          [{fence_start, next_pos} | acc]
        )
      else
        scan_code_ranges(text, next_pos, size, {ch, len, fence_start}, include_unclosed?, acc)
      end
    end
  end

  defp scan_code_ranges(text, pos, size, nil, include_unclosed?, acc) do
    {line_end, next_pos} = next_line_bounds(text, pos, size)
    line = binary_part(text, pos, line_end - pos)

    case opening_fence(line) do
      {ch, len} ->
        scan_code_ranges(text, next_pos, size, {ch, len, pos}, include_unclosed?, acc)

      nil ->
        scan_inline_line(text, pos, line_end, next_pos, size, include_unclosed?, acc)
    end
  end

  @spec scan_inline_line(
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          boolean(),
          [code_range()]
        ) :: [code_range()]
  defp scan_inline_line(text, pos, line_end, next_pos, size, include_unclosed?, acc) do
    {line_ranges, resume_pos} =
      scan_inline_from(text, pos, line_end, size, include_unclosed?, acc)

    if resume_pos > next_pos do
      resume_after_multiline_span(text, resume_pos, size, include_unclosed?, line_ranges)
    else
      scan_code_ranges(text, next_pos, size, nil, include_unclosed?, line_ranges)
    end
  end

  @spec resume_after_multiline_span(
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          boolean(),
          [code_range()]
        ) :: [code_range()]
  defp resume_after_multiline_span(text, resume_pos, size, include_unclosed?, line_ranges) do
    # A closed multi-line inline backtick span consumed past this line; continue from the next line boundary.
    {_, after_span_next} = next_line_bounds(text, resume_pos - 1, size)
    {_end, line_resume} = next_line_bounds(text, resume_pos, size)

    cond do
      resume_pos >= size ->
        Enum.reverse(line_ranges)

      binary_part(text, resume_pos - 1, 1) == "\n" ->
        scan_code_ranges(text, resume_pos, size, nil, include_unclosed?, line_ranges)

      true ->
        {rest_ranges, final_pos} =
          scan_inline_from(text, resume_pos, line_resume, size, include_unclosed?, line_ranges)

        next_line_start = max(after_span_next, final_pos)
        scan_code_ranges(text, next_line_start, size, nil, include_unclosed?, rest_ranges)
    end
  end

  @spec scan_inline_from(
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          boolean(),
          [code_range()]
        ) :: {[code_range()], non_neg_integer()}
  defp scan_inline_from(_text, pos, line_end, _size, _include_unclosed?, acc)
       when pos >= line_end,
       do: {acc, pos}

  defp scan_inline_from(text, pos, line_end, size, include_unclosed?, acc) do
    byte = :binary.at(text, pos)

    cond do
      byte == ?\\ and pos + 1 < line_end ->
        # Backslash escapes the next ASCII character (outside code spans).
        scan_inline_from(text, pos + 2, line_end, size, include_unclosed?, acc)

      byte == ?` ->
        scan_backtick_run(text, pos, line_end, size, include_unclosed?, acc)

      true ->
        scan_inline_from(text, pos + 1, line_end, size, include_unclosed?, acc)
    end
  end

  @spec scan_backtick_run(
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          boolean(),
          [code_range()]
        ) :: {[code_range()], non_neg_integer()}
  defp scan_backtick_run(text, pos, line_end, size, include_unclosed?, acc) do
    tick_len = count_run(text, pos, size, ?`)
    after_open = pos + tick_len
    limit = paragraph_end(text, after_open, size)

    case find_closing_ticks(text, after_open, limit, tick_len) do
      {:ok, close_end} ->
        new_acc = [{pos, close_end} | acc]

        if close_end <= line_end do
          scan_inline_from(text, close_end, line_end, size, include_unclosed?, new_acc)
        else
          {new_acc, close_end}
        end

      :error ->
        if include_unclosed? do
          {[{pos, line_end + 1} | acc], line_end}
        else
          scan_inline_from(text, min(after_open, line_end), line_end, size, false, acc)
        end
    end
  end

  @spec opening_fence(binary()) :: {byte(), pos_integer()} | nil
  defp opening_fence(line) do
    trimmed = strip_up_to_three_spaces(line)

    case trimmed do
      <<ch, _::binary>> when ch in [?`, ?~] ->
        len = count_run(trimmed, 0, byte_size(trimmed), ch)
        info = binary_part(trimmed, len, byte_size(trimmed) - len)

        if len >= 3 and (ch == ?~ or :binary.match(info, "`") == :nomatch) do
          {ch, len}
        end

      _other ->
        nil
    end
  end

  @spec closing_fence?(binary(), byte(), pos_integer()) :: boolean()
  defp closing_fence?(line, ch, min_len) do
    trimmed = strip_up_to_three_spaces(line)

    if byte_size(trimmed) >= min_len and :binary.at(trimmed, 0) == ch do
      len = count_run(trimmed, 0, byte_size(trimmed), ch)
      rest = binary_part(trimmed, len, byte_size(trimmed) - len)
      len >= min_len and only_spaces_or_tabs?(rest)
    else
      false
    end
  end

  @spec strip_up_to_three_spaces(binary()) :: binary()
  defp strip_up_to_three_spaces(<<"   ", rest::binary>>), do: rest
  defp strip_up_to_three_spaces(<<"  ", rest::binary>>), do: rest
  defp strip_up_to_three_spaces(<<" ", rest::binary>>), do: rest
  defp strip_up_to_three_spaces(line), do: line

  @spec only_spaces_or_tabs?(binary()) :: boolean()
  defp only_spaces_or_tabs?(<<>>), do: true
  defp only_spaces_or_tabs?(<<?\s, rest::binary>>), do: only_spaces_or_tabs?(rest)
  defp only_spaces_or_tabs?(<<?\t, rest::binary>>), do: only_spaces_or_tabs?(rest)
  defp only_spaces_or_tabs?(_other), do: false

  @spec count_run(binary(), non_neg_integer(), non_neg_integer(), byte()) :: non_neg_integer()
  defp count_run(text, pos, size, ch) do
    do_count_run(text, pos, size, ch, 0)
  end

  @spec do_count_run(binary(), non_neg_integer(), non_neg_integer(), byte(), non_neg_integer()) ::
          non_neg_integer()
  defp do_count_run(_text, pos, size, _ch, count) when pos >= size, do: count

  defp do_count_run(text, pos, size, ch, count) do
    if :binary.at(text, pos) == ch do
      do_count_run(text, pos + 1, size, ch, count + 1)
    else
      count
    end
  end

  # CommonMark inline code spans cannot cross a blank line or a fenced code block opener.
  @spec paragraph_end(binary(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp paragraph_end(_text, pos, size) when pos >= size, do: size

  defp paragraph_end(text, pos, size) do
    {line_end, next_pos} = next_line_bounds(text, pos, size)
    scan_paragraph_lines(text, next_pos, size, line_end)
  end

  @spec scan_paragraph_lines(binary(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp scan_paragraph_lines(_text, pos, size, prev_end) when pos >= size, do: max(size, prev_end)

  defp scan_paragraph_lines(text, pos, size, prev_end) do
    {line_end, next_pos} = next_line_bounds(text, pos, size)
    line = binary_part(text, pos, line_end - pos)

    if only_spaces_or_tabs?(line) or opening_fence(line) != nil do
      prev_end
    else
      scan_paragraph_lines(text, next_pos, size, line_end)
    end
  end

  @spec find_closing_ticks(binary(), non_neg_integer(), non_neg_integer(), pos_integer()) ::
          {:ok, non_neg_integer()} | :error
  defp find_closing_ticks(_text, pos, limit, _len) when pos >= limit, do: :error

  defp find_closing_ticks(text, pos, limit, len) do
    case :binary.match(text, "`", scope: {pos, limit - pos}) do
      :nomatch ->
        :error

      {tick_pos, 1} ->
        run_len = count_run(text, tick_pos, limit, ?`)

        if run_len == len do
          {:ok, tick_pos + run_len}
        else
          find_closing_ticks(text, tick_pos + run_len, limit, len)
        end
    end
  end

  @spec next_line_bounds(binary(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp next_line_bounds(_text, pos, size) when pos >= size, do: {size, size}

  defp next_line_bounds(text, pos, size) do
    case :binary.match(text, "\n", scope: {pos, size - pos}) do
      {nl_pos, 1} -> {nl_pos, nl_pos + 1}
      :nomatch -> {size, size}
    end
  end

  @spec in_ranges?([code_range()], non_neg_integer()) :: boolean()
  defp in_ranges?(ranges, byte_offset) do
    Enum.any?(ranges, fn {start_byte, end_byte} ->
      byte_offset >= start_byte and byte_offset < end_byte
    end)
  end

  @spec line_slice(String.t(), non_neg_integer()) ::
          {:ok, non_neg_integer(), String.t()} | :error
  defp line_slice(text, target_line) do
    do_line_slice(text, 0, byte_size(text), 0, target_line)
  end

  @spec do_line_slice(
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {:ok, non_neg_integer(), String.t()} | :error
  defp do_line_slice(text, pos, size, current_line, target_line)
       when current_line == target_line do
    {line_end, _next} = next_line_bounds(text, pos, size)
    {:ok, pos, binary_part(text, pos, line_end - pos)}
  end

  defp do_line_slice(_text, pos, size, _current_line, _target_line) when pos >= size,
    do: :error

  defp do_line_slice(text, pos, size, current_line, target_line) do
    {_line_end, next_pos} = next_line_bounds(text, pos, size)

    if next_pos > pos and next_pos <= size do
      do_line_slice(text, next_pos, size, current_line + 1, target_line)
    else
      :error
    end
  end

  @spec line_and_col_byte_offset(String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | :error
  defp line_and_col_byte_offset(text, line, col) do
    with {:ok, line_start, line_text} <- line_slice(text, line) do
      prefix = String.slice(line_text, 0, col)
      {:ok, line_start + byte_size(prefix)}
    end
  end

  @doc "Returns the grapheme-column start for a mention, supporting legacy and explicit keys."
  @spec mention_start_col(mention()) :: non_neg_integer()
  def mention_start_col(%{start_col: start_col}), do: start_col
  def mention_start_col(%{start: start}), do: start

  @doc "Returns the grapheme-column end for a mention, supporting legacy and explicit keys."
  @spec mention_end_col(mention()) :: non_neg_integer()
  def mention_end_col(%{end_col: end_col}), do: end_col
  def mention_end_col(%{stop: stop}), do: stop

  @spec byte_offset_to_col(String.t(), non_neg_integer()) :: non_neg_integer()
  defp byte_offset_to_col(_text, 0), do: 0

  defp byte_offset_to_col(text, byte_offset) do
    text
    |> binary_part(0, byte_offset)
    |> String.length()
  end

  @doc """
  Resolves all `@path` mentions in the text and returns an augmented prompt.

  Each mentioned text file is prepended as a fenced code block.
  Image files (PNG, JPEG, GIF, WebP) are returned as ContentPart structs
  for multi-modal API requests.

  Returns:
  - `{:ok, String.t()}` when only text files are mentioned
  - `{:ok, [ContentPart.t()]}` when images are present (mixed text + image parts)
  - `{:error, message}` if any file doesn't exist or can't be read
  """
  @spec resolve_prompt(String.t(), Root.t() | nil) ::
          {:ok, String.t()} | {:ok, [ContentPart.t()]} | {:error, String.t()}
  def resolve_prompt(text, workspace_root) do
    resolve_prompt(text, workspace_root, [])
  end

  @doc """
  Resolves mentions with options.

  Options:
    - `:model_selection` - the resolved selection used for exact image capability admission
    - `:images_supported?` - explicit image support boolean for external providers that have no `ModelSelection`
  """
  @spec resolve_prompt(String.t(), Root.t() | nil, keyword()) ::
          {:ok, String.t()} | {:ok, [ContentPart.t()]} | {:error, String.t()}
  def resolve_prompt(text, nil, opts) do
    case Keyword.get(opts, :mentions, extract_mentions(text)) do
      [] -> {:ok, text}
      _mentions -> {:error, "Cannot resolve file mentions without an active directory workspace"}
    end
  end

  def resolve_prompt(text, %Root{} = workspace_root, opts) do
    mentions = Keyword.get(opts, :mentions, extract_mentions(text))

    if mentions == [] do
      {:ok, text}
    else
      maybe_check_vision(mentions, text, workspace_root, opts)
    end
  end

  @spec maybe_check_vision([mention()], String.t(), Root.t(), keyword()) ::
          {:ok, String.t()} | {:ok, [ContentPart.t()]} | {:error, String.t()}
  defp maybe_check_vision(mentions, text, workspace_root, opts) do
    has_images = Enum.any?(mentions, fn %{path: path} -> image_path?(path) end)
    selection = Keyword.get(opts, :model_selection)

    if has_images and not image_capable?(selection, opts) do
      route = selection_label(selection)

      {:error,
       "#{route} does not explicitly support image input. Pick a route with verified image capability."}
    else
      resolve_all(mentions, text, workspace_root)
    end
  end

  @spec image_capable?(ModelSelection.t() | nil, keyword()) :: boolean()
  defp image_capable?(%ModelSelection{} = selection, _opts), do: ModelSelection.images?(selection)
  defp image_capable?(nil, opts), do: Keyword.get(opts, :images_supported?, false) == true
  defp image_capable?(_selection, _opts), do: false

  @spec selection_label(ModelSelection.t() | nil) :: String.t()
  defp selection_label(%ModelSelection{} = selection),
    do: "Selected route #{selection.route.model_provider}:#{selection.route.model_id}"

  defp selection_label(nil), do: "The selected route"

  @doc "Returns true if the path has an image file extension."
  @spec image_path?(String.t()) :: boolean()
  def image_path?(path), do: ImageInput.image_path?(path)

  @spec resolve_all([mention()], String.t(), Root.t()) ::
          {:ok, String.t()} | {:ok, [ContentPart.t()]} | {:error, String.t()}
  defp resolve_all(mentions, text, root) do
    results = Enum.map(mentions, &resolve_mention(&1, root))

    errors = Enum.filter(results, fn {_path, result} -> match?({:error, _}, result) end)

    if errors != [] do
      missing = Enum.map(errors, fn {path, {:error, reason}} -> "  #{path}: #{reason}" end)
      {:error, "Cannot resolve file mentions:\n#{Enum.join(missing, "\n")}"}
    else
      has_images =
        Enum.any?(results, fn {_path, result} -> match?({:ok, {:image, _, _, _}}, result) end)

      # A folder mention stays in the text; only file mentions become their contents.
      folders = for {path, {:ok, {:folder, _listing}}} <- results, into: MapSet.new(), do: path
      body = remove_mentions(text, Enum.reject(mentions, &MapSet.member?(folders, &1.path)))

      if has_images do
        build_multimodal_parts(results, body)
      else
        build_text_prompt(results, body)
      end
    end
  end

  @typep resolved ::
           {:ok, String.t()}
           | {:ok, {:folder, String.t()}}
           | {:ok, {:image, binary(), String.t(), non_neg_integer()}}
           | {:error, String.t()}

  @spec resolve_mention(mention(), Root.t()) :: {String.t(), resolved()}
  defp resolve_mention(%{path: path}, root) do
    case Root.resolve_file(root, resolvable(path)) do
      {:ok, abs_path} -> {path, read_mention(path, abs_path)}
      {:error, reason} -> {path, {:error, resolution_error(reason)}}
    end
  end

  # `@design/boards/` names the same folder as `@design/boards`.
  @spec resolvable(String.t()) :: String.t()
  defp resolvable(path) do
    case String.trim_trailing(path, "/") do
      "" -> path
      trimmed -> trimmed
    end
  end

  @spec read_mention(String.t(), String.t()) :: resolved()
  defp read_mention(path, abs_path) do
    cond do
      File.dir?(abs_path) -> list_folder(abs_path)
      image_path?(path) -> read_image_safe(path, abs_path)
      true -> read_file_safe(abs_path)
    end
  end

  @spec list_folder(String.t()) :: {:ok, {:folder, String.t()}} | {:error, String.t()}
  defp list_folder(abs_path) do
    case File.ls(abs_path) do
      {:ok, entries} ->
        {lines, more} = DirectoryListing.top_level(abs_path, entries, @max_folder_entries)
        lines = if more > 0, do: Enum.concat(lines, ["+#{more} more"]), else: lines
        {:ok, {:folder, Enum.join(lines, "\n")}}

      {:error, reason} ->
        {:error, "#{reason}"}
    end
  end

  @spec resolution_error(Root.file_error()) :: String.t()
  defp resolution_error(:absolute_path),
    do: "absolute paths are outside the active workspace"

  defp resolution_error(:parent_traversal),
    do: "path is outside the active workspace (parent traversal is not allowed)"

  defp resolution_error(:outside_workspace),
    do: "path is outside the active workspace"

  defp resolution_error(:enoent), do: "file not found"

  defp resolution_error(:not_a_directory_root),
    do: "active workspace root is not an authorized directory"

  defp resolution_error(:broad_root_confirmation_required),
    do: "active workspace root requires broad-root confirmation"

  defp resolution_error(:invalid_broad_root_confirmation),
    do: "active workspace root has invalid broad-root confirmation"

  defp resolution_error(:root_changed),
    do: "active workspace root changed after authorization"

  defp resolution_error(reason), do: "cannot resolve path (#{reason})"

  @spec build_text_prompt([{String.t(), resolved()}], String.t()) :: {:ok, String.t()}
  defp build_text_prompt(results, body) do
    context_blocks = Enum.map_join(results, "\n\n", &context_block/1)

    prompt = context_blocks <> "\n\n" <> String.trim(body)
    {:ok, prompt}
  end

  @spec build_multimodal_parts(
          [
            {String.t(),
             {:ok, String.t()} | {:ok, {:image, binary(), String.t(), non_neg_integer()}}}
          ],
          String.t()
        ) :: {:ok, [ContentPart.t()]}
  defp build_multimodal_parts(results, body) do
    # Build text context for non-image files
    text_parts =
      results
      |> Enum.reject(fn {_path, result} -> match?({:ok, {:image, _, _, _}}, result) end)
      |> Enum.map(&context_block/1)

    # Build image parts
    image_parts =
      results
      |> Enum.filter(fn {_path, result} -> match?({:ok, {:image, _, _, _}}, result) end)
      |> Enum.map(fn {path, {:ok, {:image, data, media_type, size}}} ->
        size_kb = div(size, 1024)
        metadata = %{filename: Path.basename(path), size_display: "#{size_kb}KB"}
        ContentPart.image(data, media_type, metadata)
      end)

    # Combine: text context first, then the user's prompt, then images
    text_context = Enum.join(text_parts, "\n\n")

    prompt_text =
      if text_context == "" do
        String.trim(body)
      else
        text_context <> "\n\n" <> String.trim(body)
      end

    parts = [ContentPart.text(prompt_text) | image_parts]
    {:ok, parts}
  end

  @spec context_block({String.t(), {:ok, String.t() | {:folder, String.t()}}}) :: String.t()
  defp context_block({path, {:ok, {:folder, listing}}}) do
    folder = String.trim_trailing(path, "/") <> "/"

    "Top level of folder #{folder} (read the files you need with your tools):\n```\n#{listing}\n```"
  end

  defp context_block({path, {:ok, content}}) do
    ext = Path.extname(path) |> String.trim_leading(".")
    "Contents of #{path}:\n```#{ext}\n#{content}\n```"
  end

  @spec read_image_safe(String.t(), String.t()) ::
          {:ok, {:image, binary(), String.t(), non_neg_integer()}} | {:error, String.t()}
  defp read_image_safe(mention_path, abs_path) do
    case ImageInput.read(abs_path) do
      {:ok, image} ->
        if Map.get(image, :resized?, false) do
          Minga.Log.message(
            :info,
            :agent,
            "Attached @#{mention_path} · #{ImageInput.attachment_details(image)}"
          )
        end

        {:ok, {:image, image.bytes, image.media_type, image.byte_size}}

      {:error, {:too_large, size}} ->
        max = ImageInput.max_raw_bytes()
        {:error, "image too large (#{div(size, 1024)}KB, max #{div(max, 1024)}KB)"}

      {:error, {:too_large, size, limit}} ->
        {:error, "image too large (#{div(size, 1024)}KB, max #{div(limit, 1024)}KB)"}

      {:error, :unsupported} ->
        {:error, "not a PNG, JPEG, GIF or WebP image"}

      {:error, :not_found} ->
        {:error, "file not found"}

      {:error, {:unreadable, reason}} ->
        {:error, reason}
    end
  end

  @spec read_file_safe(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp read_file_safe(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} when size > @max_file_size ->
        {:error, "file too large (#{div(size, 1024)}KB, max #{div(@max_file_size, 1024)}KB)"}

      {:ok, %{type: :regular}} ->
        read_text_file(path)

      {:ok, %{type: type}} ->
        {:error, "not a regular file (#{type})"}

      {:error, :enoent} ->
        {:error, "file not found"}

      {:error, reason} ->
        {:error, "#{reason}"}
    end
  end

  @spec read_text_file(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp read_text_file(path) do
    case File.read(path) do
      {:ok, content} when is_binary(content) ->
        validate_text_content(content)

      {:error, reason} ->
        {:error, "#{reason}"}
    end
  end

  @spec validate_text_content(binary()) :: {:ok, String.t()} | {:error, String.t()}
  defp validate_text_content(content) do
    if String.valid?(content) do
      {:ok, content}
    else
      {:error, "binary file, not text"}
    end
  end

  @spec remove_mentions(String.t(), [mention()]) :: String.t()
  defp remove_mentions(text, mentions) do
    # Remove mentions in reverse order so positions stay valid
    mentions
    |> Enum.sort_by(&mention_start_col/1, :desc)
    |> Enum.reduce(text, fn mention, acc ->
      before = String.slice(acc, 0, mention_start_col(mention))
      # Skip any trailing space after the mention
      after_mention = String.slice(acc, mention_end_col(mention), String.length(acc))
      after_trimmed = String.trim_leading(after_mention, " ")
      before <> after_trimmed
    end)
  end
end
