defmodule MingaEditor.Indent do
  @moduledoc "Acquires syntax indentation and commits it only at the retained editing origin."

  alias Minga.Buffer
  alias Minga.Buffer.Operation
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.ParserQuery
  alias MingaEditor.State

  @timeout 200

  @typep line_range :: {non_neg_integer(), non_neg_integer()}
  @typep plan :: {Operation.reindent_plan(), non_neg_integer()}
  @typep commit :: (State.t(), String.t() -> {Ordered.outcome(), State.t()})

  @doc "Resolves one indentation string, falling back only while the origin is current."
  @spec request_line(State.t(), ParserQuery.origin(), non_neg_integer(), String.t(), commit()) ::
          State.t()
  def request_line(state, origin, row, fallback, commit) do
    ParserQuery.ask(state, origin, {:indent, row}, @timeout, fn
      state, {:error, :stale} ->
        {:abort, state}

      state, {:ok, level} when is_integer(level) and level >= 0 ->
        commit.(state, String.duplicate(indent_unit(origin.buffer), level))

      state, _miss ->
        commit.(state, fallback)
    end)
  end

  @doc "Collects a whole reindent plan at one revision before applying any edits."
  @spec reindent(State.t(), ParserQuery.origin(), line_range()) :: State.t()
  def reindent(state, origin, range) do
    {_, state} = reindent_plan(state, origin, range)
    state
  end

  @doc "Continues an operator by resolving and applying the entire indentation plan."
  @spec reindent_plan(State.t(), ParserQuery.origin(), line_range()) ::
          {Ordered.outcome(), State.t()}
  def reindent_plan(
        state,
        %{buffer: buffer, marker: {_, _, {cursor_row, _}}} = origin,
        {first, last} = range
      ) do
    lines = Buffer.lines(buffer, first, last - first + 1)
    fallback = copy_previous(buffer, first)

    cursor_col =
      if cursor_row in first..last, do: 0, else: byte_size(line_indent(buffer, cursor_row))

    reindent_next(
      state,
      origin,
      range,
      first,
      lines,
      indent_unit(buffer),
      fallback,
      {%{}, cursor_col}
    )
  end

  @spec reindent_next(
          State.t(),
          ParserQuery.origin(),
          line_range(),
          non_neg_integer(),
          [String.t()],
          String.t(),
          String.t(),
          plan()
        ) :: {Ordered.outcome(), State.t()}
  defp reindent_next(state, origin, range, _row, [], _unit, _previous, plan),
    do: commit_reindent(state, origin, range, plan)

  defp reindent_next(state, origin, range, row, [line | rest], unit, previous, plan) do
    ParserQuery.step(state, origin, {:indent, row}, @timeout, fn
      state, {:error, :stale} ->
        {:abort, state}

      state, {:error, reason} when reason in [:timeout, :unavailable] ->
        {_, _, cursor} = origin.marker

        plan =
          [line | rest]
          |> Enum.with_index(row)
          |> Enum.reduce(plan, fn {text, row}, acc ->
            stage_line(acc, row, cursor, text, previous)
          end)

        commit_reindent(state, origin, range, plan)

      state, {:ok, _} = result ->
        {_, _, cursor} = origin.marker
        desired = whitespace(result, unit, previous)
        plan = stage_line(plan, row, cursor, line, desired)
        reindent_next(state, origin, range, row + 1, rest, unit, desired, plan)
    end)
  end

  @spec stage_line(plan(), non_neg_integer(), Buffer.position(), String.t(), String.t()) :: plan()
  defp stage_line({edits, cursor_col}, row, {cursor_row, _}, text, desired) do
    current = extract_leading_ws(text)

    edits =
      if current == desired, do: edits, else: Map.put(edits, row, {byte_size(current), desired})

    {edits, if(row == cursor_row, do: byte_size(desired), else: cursor_col)}
  end

  @spec commit_reindent(State.t(), ParserQuery.origin(), line_range(), plan()) ::
          {Ordered.outcome(), State.t()}
  defp commit_reindent(
         state,
         %{buffer: buffer, marker: {_, _, {row, _}} = marker},
         range,
         {edits, col}
       ) do
    case Buffer.shift_lines_at_marker(buffer, marker, range, {:reindent, edits}, {row, col}) do
      :ok ->
        {:resume, state}

      {:error, :stale} ->
        {:abort, state}

      {:error, :read_only} ->
        {:abort,
         MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Buffer is read-only")}
    end
  end

  @doc "Copies the indentation of the preceding line, or nothing at the start of the buffer."
  @spec copy_previous(pid(), non_neg_integer()) :: String.t()
  def copy_previous(_buf, 0), do: ""
  def copy_previous(buf, row), do: line_indent(buf, row - 1)

  @doc "Reads the current leading whitespace of a buffer line."
  @spec line_indent(pid(), non_neg_integer()) :: String.t()
  def line_indent(buf, row) do
    case Buffer.lines(buf, row, 1) do
      [text] -> extract_leading_ws(text)
      [] -> ""
    end
  end

  @doc "Extracts leading indentation, excluding line terminators."
  @spec extract_leading_ws(String.t()) :: String.t()
  def extract_leading_ws(text) do
    case Regex.run(~r/^([^\S\r\n]*)/, text) do
      [_, ws] -> ws
      _ -> ""
    end
  end

  @spec whitespace(ParserQuery.result(), String.t(), String.t()) :: String.t()
  defp whitespace({:ok, level}, unit, _fallback) when is_integer(level) and level >= 0,
    do: String.duplicate(unit, level)

  defp whitespace(_miss, _unit, fallback), do: fallback

  @spec indent_unit(pid()) :: String.t()
  defp indent_unit(buf) do
    if Buffer.get_option(buf, :indent_with) == :tabs,
      do: "\t",
      else: String.duplicate(" ", Buffer.get_option(buf, :tab_width))
  end
end
