defmodule MingaEditor.Shell.Traditional.InstallOutputDrawer do
  @moduledoc """
  The Show output drawer's own state: which extension's install it shows, the run it shows, its lines, the selected line and the failing line.

  `offer` names one run, so a retry, which starts the output over, is a new offer. Lines are numbered from 1 for each offer, and a line's id and text never change (`docs/GUI_PROTOCOL.md`, 0xBA). The drawer keeps the newest lines under the retention rule of `Minga.Extension.InstallOutputLines`; when it drops older ones, `first_id` moves up and the frontend drops them too. Only finished lines are shown: text after the last line end waits until its line ends or the run ends.

  Output arrives from `Minga.Extension.BackgroundInstall` as numbered chunks of one install run (`run`, `seq`); a chunk of another run, including a run of a restarted installer, or one already included, is ignored. While the install runs the drawer follows the newest line. A failure marks the line that says why and selects it (`docs/design/surfaces.md`, "Install output"). Moving the selection stops following until a new run starts.
  """

  alias Minga.Extension.InstallJob
  alias Minga.Extension.InstallOutputLines

  # The protocol's retention cap (`Minga.Extension.InstallOutputLines.max_lines/0`), as a constant for the guard below.
  @max_lines 10_000

  @typedoc "The identity of one shown run of one install."
  @type offer :: pos_integer()

  @typedoc "A line's id within its offer, from 1."
  @type line_id :: pos_integer()

  @typedoc "Which subsystem owns the install output shown in this drawer."
  @type source :: :extension | :tool

  @type t :: %__MODULE__{
          name: atom(),
          source: source(),
          stage: atom() | nil,
          offer: offer(),
          run: InstallJob.run(),
          seq: non_neg_integer(),
          first_id: line_id(),
          lines: :queue.queue(String.t()),
          count: non_neg_integer(),
          bytes: non_neg_integer(),
          rest: binary(),
          selected: line_id() | nil,
          marked: line_id() | nil,
          failed?: boolean(),
          follow?: boolean(),
          max_bytes: pos_integer()
        }

  # `lines` has no default: a queue is opaque, so each drawer builds its own at run time.
  @enforce_keys [:name, :offer, :run, :lines]
  defstruct [
    :name,
    :offer,
    :run,
    :lines,
    source: :extension,
    stage: nil,
    seq: 0,
    first_id: 1,
    count: 0,
    bytes: 0,
    rest: "",
    selected: nil,
    marked: nil,
    failed?: false,
    follow?: true,
    max_bytes: 64 * 1024
  ]

  @doc """
  A drawer that shows `name`'s install run `run` as offer `offer`, starting from the output kept so far (`text`, which includes the output chunks up to `seq`), following its newest line. `:max_bytes` replaces the byte budget in tests.
  """
  @spec new(atom(), offer(), InstallJob.run(), non_neg_integer(), binary(), keyword()) :: t()
  def new(name, offer, {installer, attempt} = run, seq, text, opts \\ [])
      when is_atom(name) and is_integer(offer) and offer > 0 and is_reference(installer) and
             is_integer(attempt) and is_integer(seq) and is_binary(text) do
    max_bytes = Keyword.get(opts, :max_bytes, InstallOutputLines.max_bytes())
    source = Keyword.get(opts, :source, :extension)
    stage = Keyword.get(opts, :stage, nil)

    append(
      %__MODULE__{
        name: name,
        source: source,
        stage: stage,
        offer: offer,
        run: run,
        seq: seq,
        lines: :queue.new(),
        max_bytes: max_bytes
      },
      text
    )
  end

  @doc "Updates the live stage displayed in the header for tool install output."
  @spec set_stage(t(), atom() | nil) :: t()
  def set_stage(%__MODULE__{} = drawer, stage), do: %{drawer | stage: stage}

  @doc "Adds output chunk `seq` of `run`, unless it belongs to another run or the drawer already has it."
  @spec output(t(), InstallJob.run(), pos_integer(), binary()) :: t()
  def output(%__MODULE__{run: run, seq: held} = drawer, run, seq, text)
      when seq > held,
      do: %{append(drawer, text) | seq: seq}

  def output(%__MODULE__{} = drawer, _run, _seq, _text), do: drawer

  @doc "Starts showing a new run, `run`, as `offer`: no lines, no selection or mark, following again."
  @spec restart(t(), offer(), InstallJob.run()) :: t()
  def restart(%__MODULE__{} = drawer, offer, {installer, attempt} = run)
      when is_integer(offer) and offer > 0 and is_reference(installer) and is_integer(attempt),
      do: %__MODULE__{
        name: drawer.name,
        source: drawer.source,
        stage: if(drawer.source == :tool, do: :installing, else: nil),
        offer: offer,
        run: run,
        lines: :queue.new(),
        max_bytes: drawer.max_bytes
      }

  @doc "Ends the run: an unfinished last line becomes a line of its own."
  @spec finish(t()) :: t()
  def finish(%__MODULE__{rest: ""} = drawer), do: drawer
  def finish(%__MODULE__{rest: rest} = drawer), do: push(%{drawer | rest: ""}, [rest])

  @doc """
  Marks the run failed for `reason`: marks the line that says it, selects it and stops following.

  The failing line is the last line that carries the reason's words; when no line does, the last line that is not blank. A run with no output is still failed, with no line to mark.
  """
  @spec failed(t(), String.t()) :: t()
  def failed(%__MODULE__{} = drawer, reason) when is_binary(reason) do
    drawer = finish(drawer)
    marked = failing_line(drawer, String.trim(reason))
    %{drawer | marked: marked, selected: marked, failed?: true, follow?: false}
  end

  @doc "True once the drawer shows its run's failure."
  @spec failed?(t()) :: boolean()
  def failed?(%__MODULE__{failed?: failed?}), do: failed?

  @doc "The id of the newest line, or nil before the first."
  @spec last_id(t()) :: line_id() | nil
  def last_id(%__MODULE__{count: 0}), do: nil
  def last_id(%__MODULE__{first_id: first, count: count}), do: first + count - 1

  @doc "The kept lines in id order, each with its id."
  @spec lines(t()) :: [{line_id(), String.t()}]
  def lines(%__MODULE__{first_id: first, lines: lines}) do
    lines
    |> :queue.to_list()
    |> Enum.with_index(first)
    |> Enum.map(fn {text, id} -> {id, text} end)
  end

  @doc "The text of line `id`, or nil when it is not kept."
  @spec line(t(), line_id()) :: String.t() | nil
  def line(%__MODULE__{first_id: first, count: count, lines: lines}, id)
      when is_integer(id) and id >= first and id < first + count,
      do: lines |> :queue.to_list() |> Enum.at(id - first)

  def line(%__MODULE__{}, _id), do: nil

  @doc "Moves the selection one line, starting from the newest line when nothing is selected. It stops following."
  @spec move(t(), :next | :previous) :: t()
  def move(%__MODULE__{count: 0} = drawer, _direction), do: drawer

  def move(%__MODULE__{} = drawer, direction) do
    last = last_id(drawer)
    from = drawer.selected || last

    selected =
      case direction do
        :next -> min(from + 1, last)
        :previous -> max(from - 1, drawer.first_id)
      end

    %{drawer | selected: selected, follow?: false}
  end

  @doc "Selects line `id` when the drawer still keeps it. It stops following."
  @spec select(t(), line_id()) :: t()
  def select(%__MODULE__{} = drawer, id) when is_integer(id) do
    case line(drawer, id) do
      nil -> drawer
      _text -> %{drawer | selected: id, follow?: false}
    end
  end

  @spec append(t(), binary()) :: t()
  defp append(%__MODULE__{} = drawer, ""), do: drawer

  defp append(%__MODULE__{} = drawer, text) do
    {finished, rest} = InstallOutputLines.split(drawer.rest <> text)
    push(%{drawer | rest: rest}, finished)
  end

  @spec push(t(), [binary()]) :: t()
  defp push(drawer, []), do: drawer

  defp push(drawer, raw_lines) do
    raw_lines
    |> Enum.reduce(drawer, fn raw, acc ->
      text = InstallOutputLines.clean(raw)

      %{
        acc
        | lines: :queue.in(text, acc.lines),
          count: acc.count + 1,
          bytes: acc.bytes + byte_size(text) + 1
      }
    end)
    |> prune()
  end

  # Drops the oldest lines past the line or byte limit, always keeping the newest line.
  @spec prune(t()) :: t()
  defp prune(%__MODULE__{count: count, bytes: bytes, max_bytes: max} = drawer)
       when count > 1 and (count > @max_lines or bytes > max) do
    {{:value, oldest}, lines} = :queue.out(drawer.lines)

    prune(%{
      drawer
      | lines: lines,
        count: count - 1,
        bytes: bytes - byte_size(oldest) - 1,
        first_id: drawer.first_id + 1
    })
  end

  defp prune(drawer), do: keep_selection(drawer)

  @spec keep_selection(t()) :: t()
  defp keep_selection(%__MODULE__{selected: selected, first_id: first} = drawer)
       when is_integer(selected) and selected < first,
       do: %{drawer | selected: first}

  defp keep_selection(drawer), do: drawer

  @spec failing_line(t(), String.t()) :: line_id() | nil
  defp failing_line(drawer, reason) do
    newest_first = drawer |> lines() |> Enum.reverse()

    Enum.find_value(newest_first, fn {id, text} -> if carries?(text, reason), do: id end) ||
      Enum.find_value(newest_first, fn {id, text} -> if String.trim(text) != "", do: id end)
  end

  @spec carries?(String.t(), String.t()) :: boolean()
  defp carries?(_line, ""), do: false

  defp carries?(line, reason) do
    trimmed = String.trim(line)

    # A short line such as "*" or "ok" sits inside almost any reason, so only a sentence counts that way.
    String.contains?(trimmed, reason) or
      (String.length(trimmed) >= 12 and String.contains?(reason, trimmed))
  end
end
