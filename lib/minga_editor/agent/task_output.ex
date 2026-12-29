defmodule MingaEditor.Agent.TaskOutput do
  @moduledoc "A bounded task output record and its exact recovery offer, shared by rendering and input."

  import Bitwise
  alias Minga.Project.Root
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.State.Conversation

  @type location :: {String.t(), String.t(), pos_integer(), String.t()}
  @type row :: {String.t(), [location()]}
  @type position :: {non_neg_integer(), non_neg_integer()}
  @type width :: pos_integer() | nil
  @typep scope :: {String.t(), String.t() | nil} | nil
  @type offer :: %{
          identity: pos_integer(),
          location: location() | nil,
          retry: Entry.retry_action() | nil,
          ask?: boolean()
        }
  @offer_bit 1 <<< 63
  @file_line ~r/([\w.\/-]+\.\w+):(\d+)/u
  # Two border cells and the two document insets in tasksDrawerViewLines.
  @terminal_insets 4
  @max_line_bytes 16_384
  @max_rows 65_535

  @doc "The original retained results, including the recorded tool identity and settlement."
  @spec text(Entry.t()) :: String.t()
  def text(entry) do
    entry |> sections() |> Enum.map_join("\n", &elem(&1, 0))
  end

  @doc "Terminal scrolling advances one authored row at a time, while native scroll views can wrap and scroll within a label."
  @spec width(MingaEditor.State.Frontend.t()) :: width()
  def width(%{capabilities: %{frontend_type: :tui}, terminal_viewport: %{cols: cols}}),
    do: max(cols - @terminal_insets, 1)

  def width(_frontend), do: nil

  @doc "The evidence identity binding pre-validated `file:line` references to the exact captured output and local scope."
  @spec evidence_key(Entry.t(), Conversation.t() | nil) :: term()
  def evidence_key(%Entry{} = entry, conversation) do
    do_evidence_key(entry, local_scope(entry, conversation))
  end

  @spec do_evidence_key(Entry.t(), scope()) :: term()
  defp do_evidence_key(entry, scope) do
    {entry.pid, entry.seq, entry.task_id, entry.outputs, entry.failure, entry.output_omitted?,
     scope}
  end

  @doc "Resolves local `file:line` references in the task output outside the render path."
  @spec resolve_refs(Entry.t(), Conversation.t() | nil) :: Entry.output_refs()
  def resolve_refs(%Entry{} = entry, conversation) do
    scope = local_scope(entry, conversation)
    key = do_evidence_key(entry, scope)
    refs_by_line = resolve_refs_by_line(entry, source_root(scope))
    {key, refs_by_line}
  end

  @spec resolve_refs_by_line(Entry.t(), Root.t() | nil) :: %{non_neg_integer() => [location()]}
  defp resolve_refs_by_line(_entry, nil), do: %{}

  defp resolve_refs_by_line(entry, %Root{} = source) do
    entry
    |> sections()
    |> Enum.flat_map(fn {text, references?} ->
      Enum.map(String.split(text, "\n"), &{&1, references?})
    end)
    |> Enum.with_index()
    |> Enum.reduce(%{}, &put_resolved_line_refs(&1, &2, source))
  end

  @spec put_resolved_line_refs(
          {{String.t(), boolean()}, non_neg_integer()},
          %{non_neg_integer() => [location()]},
          Root.t()
        ) :: %{non_neg_integer() => [location()]}
  defp put_resolved_line_refs({{_line, false}, _idx}, acc, _source), do: acc

  defp put_resolved_line_refs({{line, true}, idx}, acc, source) do
    case resolve_references(line, source) do
      [] -> acc
      refs -> Map.put(acc, idx, refs)
    end
  end

  @doc "Resolves local `file:line` references only when the entry does not already carry matching evidence."
  @spec resolve_refs_if_needed(Entry.t(), Conversation.t() | nil) ::
          {:ok, Entry.output_refs()} | :unchanged
  def resolve_refs_if_needed(%Entry{} = entry, conversation) do
    scope = local_scope(entry, conversation)

    if is_nil(scope) do
      :unchanged
    else
      key = do_evidence_key(entry, scope)

      case entry.output_refs do
        {^key, refs} when is_map(refs) -> :unchanged
        _missing_or_stale -> {:ok, resolve_refs(entry, conversation)}
      end
    end
  end

  @doc "Returns `entry` with validated local `file:line` references attached for its current output."
  @spec resolve_entry(Entry.t(), Conversation.t() | nil) :: Entry.t()
  def resolve_entry(%Entry{} = entry, conversation) do
    case resolve_refs_if_needed(entry, conversation) do
      {:ok, resolved} -> Entry.put_output_refs(entry, resolved)
      :unchanged -> entry
    end
  end

  @doc "Reading rows and their pre-validated references, shared by the frame and key dispatch without disk I/O."
  @spec rows(Entry.t(), Conversation.t() | nil, width()) :: [row()]
  def rows(entry, conversation \\ nil, width \\ nil) do
    scope = local_scope(entry, conversation)
    key = do_evidence_key(entry, scope)

    {refs_tag, refs_by_line} =
      case entry.output_refs do
        {^key, map} = tag when is_map(map) -> {tag, map}
        _missing_or_stale -> {nil, %{}}
      end

    # One cached record per editor process, bounded by the active drawer. Width changes
    # reflow the captured lines without touching disk or changing the source evidence.
    case Process.get(__MODULE__) do
      {^key, ^refs_tag, _raw, ^width, rows} ->
        rows

      {^key, ^refs_tag, raw, _old_width, _rows} ->
        cache_rows(key, refs_tag, raw, width)

      _ ->
        raw = raw_rows(entry, refs_by_line)
        cache_rows(key, refs_tag, raw, width)
    end
  end

  @spec cache_rows(term(), Entry.output_refs() | nil, [row()], width()) :: [row()]
  defp cache_rows(key, refs_tag, raw, width) do
    rows =
      Enum.flat_map(raw, fn {line, refs} ->
        [first | rest] = wrap(line, width)
        [{first, refs} | Enum.map(rest, &{&1, []})]
      end)

    rows = if length(rows) <= @max_rows, do: rows, else: fit_wire_rows(rows)
    Process.put(__MODULE__, {key, refs_tag, raw, width, rows})
    rows
  end

  @spec raw_rows(Entry.t(), %{non_neg_integer() => [location()]}) :: [row()]
  defp raw_rows(entry, refs_by_line) do
    entry
    |> sections()
    |> Enum.flat_map(fn {text, _references?} -> String.split(text, "\n") end)
    |> Enum.with_index(fn line, idx -> {line, Map.get(refs_by_line, idx, [])} end)
  end

  @spec resolve_references(String.t(), Root.t()) :: [location()]
  defp resolve_references(line, %Root{} = source) do
    for candidate <- Regex.scan(@file_line, line, capture: :all_but_first),
        location = resolve(source, candidate),
        not is_nil(location),
        do: location
  end

  # The wire uses a u16 row count. A result made almost entirely of blank
  # lines can exceed that count even within the byte retention limit. Keep
  # every nonblank reading row and describe the collapsed whitespace.
  @spec fit_wire_rows([row()]) :: [row()]
  defp fit_wire_rows(rows) do
    rows =
      rows
      |> Enum.chunk_by(&match?({"", []}, &1))
      |> Enum.flat_map(fn
        [{"", []} | _] = blanks -> [{"(#{length(blanks)} blank lines retained)", []}]
        nonblank -> nonblank
      end)

    if length(rows) <= @max_rows do
      rows
    else
      {shown, remaining} = Enum.split(rows, @max_rows - 1)
      # The bounded prefix gets one final summary row, not repeated appends.
      # credo:disable-for-next-line Credo.Check.Refactor.AppendSingleItem
      shown ++ [{"… #{length(remaining)} more reading rows in the conversation", []}]
    end
  end

  @doc "A recovery offer names the exact record and selected location, not the active project or list row."
  @spec offer(Entry.t(), position(), Conversation.t() | nil, [row()], Entry.retry_action() | nil) ::
          offer()
  def offer(entry, {offset, ordinal}, conversation, rows, retry) do
    offset = min(offset, max(length(rows) - 1, 0))
    scope = local_scope(entry, conversation)
    selected = Enum.find(references(rows), fn {position, _} -> position >= {offset, ordinal} end)
    location = if selected, do: elem(selected, 1)
    status = Entry.state(entry)
    ask? = status == :failed and not is_nil(scope)

    digest =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary(
          {entry.pid, entry.seq, entry.task_id, entry.changed_at, entry.outputs, entry.failure,
           scope, offset, ordinal, location, status, retry}
        )
      )

    <<identity::63, _::bitstring>> = digest
    %{identity: identity ||| @offer_bit, location: location, retry: retry, ask?: ask?}
  end

  @doc "Distinguishes output keys from list and approval keys even after a view is replaced."
  @spec output_offer?(non_neg_integer()) :: boolean()
  def output_offer?(identity), do: (identity &&& @offer_bit) != 0

  @doc "The next or previous valid local reference relative to the currently offered location."
  @spec jump([row()], position(), :next | :previous) :: position() | nil
  def jump(rows, position, direction) do
    positions = Stream.map(references(rows), &elem(&1, 0))

    case direction do
      :next ->
        case positions |> Stream.drop_while(&(&1 < position)) |> Enum.take(2) do
          [_, next | _] -> next
          _ -> nil
        end

      :previous ->
        positions |> Stream.take_while(&(&1 < position)) |> Enum.reduce(nil, fn ref, _ -> ref end)
    end
  end

  @spec references([row()]) :: Enumerable.t()
  defp references(rows) do
    rows
    |> Stream.with_index()
    |> Stream.flat_map(fn {{_line, refs}, index} ->
      Enum.with_index(refs, fn location, ordinal -> {{index, ordinal}, location} end)
    end)
  end

  @doc "Revalidates the exact captured path and line at activation, not during reading or scrolling."
  @spec valid_location?(Entry.t(), Conversation.t() | nil, location()) :: boolean()
  def valid_location?(entry, conversation, {path, _, line, _} = location) do
    case source_root(local_scope(entry, conversation)) do
      nil -> false
      root -> resolve(root, [path, Integer.to_string(line)]) == location
    end
  end

  @spec sections(Entry.t()) :: [{String.t(), boolean()}]
  defp sections(entry) do
    results =
      Enum.flat_map(Entry.outputs(entry), fn {name, result} ->
        [{"$ #{name}", false}, {result, true}, {"", false}]
      end)

    omission =
      if entry.output_omitted?,
        do: [
          {"Some earlier output or command text was omitted (last five tool results, up to 16 KiB each).",
           false}
        ],
        else: []

    failure = if entry.failure, do: [{"Failure:", false}, {entry.failure, true}], else: []
    result = omission ++ results ++ failure
    if result == [], do: [{"Nothing has run yet.", false}], else: result
  end

  @spec wrap(String.t(), width()) :: [String.t()]
  defp wrap(line, width) do
    if byte_size(line) <= @max_line_bytes and
         (is_nil(width) or Minga.Core.Unicode.display_width(line) <= width) do
      [line]
    else
      {rows, current, _width, _bytes} =
        Enum.reduce(String.graphemes(line), {[], [], 0, 0}, &append_grapheme(&1, &2, width))

      Enum.reverse([IO.iodata_to_binary(Enum.reverse(current)) | rows])
    end
  end

  @typep wrapping :: {[String.t()], [String.t()], non_neg_integer(), non_neg_integer()}
  @spec append_grapheme(String.t(), wrapping(), width()) :: wrapping()
  defp append_grapheme(grapheme, {rows, current, width, bytes}, limit) do
    next_width = Minga.Core.Unicode.grapheme_width(grapheme)
    next_bytes = byte_size(grapheme)

    if ((not is_nil(limit) and width + next_width > limit) or bytes + next_bytes > @max_line_bytes) and
         current != [] do
      {[IO.iodata_to_binary(Enum.reverse(current)) | rows], [grapheme], next_width, next_bytes}
    else
      {rows, [grapheme | current], width + next_width, bytes + next_bytes}
    end
  end

  @spec local_scope(Entry.t(), Conversation.t() | nil) :: {String.t(), String.t() | nil} | nil
  defp local_scope(%Entry{pid: pid, task_id: id}, %Conversation{
         id: id,
         session: pid,
         remote_session: nil,
         project_root: root
       })
       when node(pid) == node(), do: {id, root}

  defp local_scope(_entry, _conversation), do: nil

  @spec source_root(scope()) :: Root.t() | nil
  defp source_root({_id, root}) when is_binary(root) do
    case Root.directory(root) do
      {:ok, source} -> source
      _ -> nil
    end
  end

  defp source_root(_scope), do: nil

  @spec resolve(Root.t(), [String.t()]) :: location() | nil
  defp resolve(root, [path, line]) do
    relative = Path.relative_to(Path.expand(path, root.path), root.path)
    number = String.to_integer(line)

    with {:ok, resolved} <- Root.resolve_file(root, relative),
         {:ok, source_line} <- valid_line(resolved, number) do
      {path, resolved, number, source_line}
    else
      _ -> nil
    end
  end

  @spec valid_line(String.t(), integer()) :: {:ok, String.t()} | :error
  defp valid_line(path, number) when number > 0 do
    if File.regular?(path) do
      case Enum.at(File.stream!(path), number - 1) do
        nil -> :error
        source -> {:ok, String.trim_trailing(source, "\n")}
      end
    else
      :error
    end
  rescue
    File.Error -> :error
  end

  defp valid_line(_path, _number), do: :error
end
