defmodule MingaEditor.Agent.TaskOutput do
  @moduledoc "A bounded task output record and its exact recovery offer, shared by rendering and input."

  import Bitwise
  alias Minga.Project.Root
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.State.Conversation

  @type location :: {String.t(), String.t(), pos_integer(), String.t()}
  @type row :: {String.t(), [list(String.t())]}
  @type offer :: %{
          identity: pos_integer(),
          location: location() | nil,
          retry?: boolean(),
          ask?: boolean()
        }
  @offer_bit 1 <<< 63
  @file_line ~r/([\w.\/-]+\.\w+):(\d+)/u
  @line_width 70
  @max_line_bytes 16_384
  @max_rows 65_535

  @doc "The original retained results, including the recorded tool identity and settlement."
  @spec text(Entry.t()) :: String.t()
  def text(entry) do
    entry |> sections() |> Enum.map_join("\n", &elem(&1, 0))
  end

  @doc "Readable rows, with presentation-only wrapping and original reference candidates."
  @spec rows(Entry.t()) :: [row()]
  def rows(entry) do
    rows = Enum.flat_map(sections(entry), &section_rows/1)

    if length(rows) <= @max_rows, do: rows, else: fit_wire_rows(rows)
  end

  @spec section_rows({String.t(), boolean()}) :: [row()]
  defp section_rows({text, references?}) do
    text |> String.split("\n") |> Enum.flat_map(&line_rows(&1, references?))
  end

  @spec line_rows(String.t(), boolean()) :: [row()]
  defp line_rows(line, references?) do
    candidates =
      if references?, do: Regex.scan(@file_line, line, capture: :all_but_first), else: []

    [first | rest] = wrap(line)
    [{first, candidates} | Enum.map(rest, &{&1, []})]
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
      shown ++ [{"… #{length(remaining)} more reading rows in the conversation", []}]
    end
  end

  @doc "A recovery offer names the exact record and selected location, not the active project or list row."
  @spec offer(Entry.t(), non_neg_integer(), Conversation.t() | nil, [row()] | nil) :: offer()
  def offer(entry, offset, conversation, rows \\ nil) do
    rows = rows || rows(entry)
    offset = min(offset, max(length(rows) - 1, 0))
    scope = local_scope(entry, conversation)
    location = location(rows, offset, scope)
    status = Entry.state(entry)
    retry? = node(entry.pid) == node() and status in [:failed, :waiting, :stopped]
    ask? = status == :failed and not is_nil(scope)

    digest =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary(
          {entry.pid, entry.seq, entry.task_id, entry.changed_at, entry.outputs, entry.failure,
           scope, offset, location, status}
        )
      )

    <<identity::63, _::bitstring>> = digest
    %{identity: identity ||| @offer_bit, location: location, retry?: retry?, ask?: ask?}
  end

  @doc "Distinguishes output keys from list and approval keys even after a view is replaced."
  @spec output_offer?(non_neg_integer()) :: boolean()
  def output_offer?(identity), do: (identity &&& @offer_bit) != 0

  @doc "The next or previous valid local reference relative to the currently offered location."
  @spec jump(Entry.t(), non_neg_integer(), Conversation.t() | nil, :next | :previous) ::
          non_neg_integer() | nil
  def jump(entry, offset, conversation, direction) do
    with {_id, root} when is_binary(root) <- local_scope(entry, conversation),
         {:ok, source} <- Root.directory(root) do
      indices = reference_indices(rows(entry), source)

      case direction do
        :next ->
          current = Enum.find(indices, &(&1 >= offset))
          Enum.find(indices, &(current && &1 > current))

        :previous ->
          indices |> Enum.take_while(&(&1 < offset)) |> List.last()
      end
    else
      _ -> nil
    end
  end

  @spec reference_indices([row()], Root.t()) :: [non_neg_integer()]
  defp reference_indices(rows, source) do
    rows
    |> Enum.with_index()
    |> Enum.flat_map(fn {{_line, refs}, index} ->
      if Enum.any?(refs, &resolve(source, &1)), do: [index], else: []
    end)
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

  @spec wrap(String.t()) :: [String.t()]
  defp wrap(line) do
    if Minga.Core.Unicode.display_width(line) <= @line_width and
         byte_size(line) <= @max_line_bytes do
      [line]
    else
      {rows, current, _width, _bytes} =
        Enum.reduce(String.codepoints(line), {[], [], 0, 0}, &append_codepoint/2)

      Enum.reverse([IO.iodata_to_binary(Enum.reverse(current)) | rows])
    end
  end

  @typep wrapping :: {[String.t()], [String.t()], non_neg_integer(), non_neg_integer()}
  @spec append_codepoint(String.t(), wrapping()) :: wrapping()
  defp append_codepoint(cp, {rows, current, width, bytes}) do
    next_width = Minga.Core.Unicode.grapheme_width(cp)
    next_bytes = byte_size(cp)

    if (width + next_width > @line_width or bytes + next_bytes > @max_line_bytes) and
         current != [] do
      {[IO.iodata_to_binary(Enum.reverse(current)) | rows], [cp], next_width, next_bytes}
    else
      {rows, [cp | current], width + next_width, bytes + next_bytes}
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

  @spec location([row()], non_neg_integer(), {String.t(), String.t() | nil} | nil) ::
          location() | nil
  defp location(rows, offset, {_id, root}) when is_binary(root) do
    case Root.directory(root) do
      {:ok, source} ->
        rows
        |> Enum.drop(offset)
        |> Enum.find_value(fn {_line, refs} -> Enum.find_value(refs, &resolve(source, &1)) end)

      _ ->
        nil
    end
  end

  defp location(_rows, _offset, _scope), do: nil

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
