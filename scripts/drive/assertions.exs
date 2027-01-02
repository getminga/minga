defmodule Drive.Assertions do
  @moduledoc false

  @type captures :: %{optional(String.t() | nil) => map()}
  @typep problem :: String.t() | nil

  @comparison_ops ~w(== != < <= > >=)
  @word_separator ~r/(*UCP)[\s\x{1C}-\x{1F}]+/u
  # AppKit keeps a sliver of a titled window on screen even when parked.
  @most_off_screen 0.1

  @spec stays_behind(map()) :: problem()
  def stays_behind(%{"ok" => true} = report) do
    windows = report["windows"] || []

    cond do
      report["active"] == true ->
        "the instance is the active app"

      report["activationPolicy"] != "prohibited" ->
        "the activation policy is #{repr(report["activationPolicy"])}, so the instance can become active and shows in the Dock"

      get_in(report, ["frontmost", "pid"]) == report["pid"] ->
        "the instance is the frontmost app"

      windows == [] ->
        "the instance shows no window, so there is nothing to prove behind the frontmost app"

      true ->
        Enum.find_value(windows, &parked_window_problem/1)
    end
  end

  def stays_behind(report), do: "placement failed: #{display(report["error"])}"

  defp parked_window_problem(window) do
    name = "window #{display(window["number"])} (#{display(window["class"])})"
    shown = Map.get(window, "onScreenFraction", 1)

    cond do
      shown > @most_off_screen ->
        percent = shown * 100
        rounded = round(percent)

        rounded =
          if rounded - percent == 0.5 and rem(rounded, 2) == 1, do: rounded - 1, else: rounded

        "#{rounded}% of #{name} is on a screen, at #{repr(window["frame"])}"

      window["inFrontOfFrontmost"] == true ->
        "#{name} is in front of a window of the frontmost app"

      window["key"] == true ->
        "#{name} is the key window"

      true ->
        nil
    end
  end

  @spec check(map(), captures(), tuple(), Path.t()) :: {problem(), captures()}
  def check(action, captures, file_lines, out_dir) do
    name = action["capture"]

    case Map.fetch(captures, name) do
      :error ->
        {"no capture named #{repr(name)}", captures}

      {:ok, _snapshot} ->
        check_capture(action["that"], action, name, captures, file_lines, out_dir)
    end
  end

  defp check_capture("accessibilityElement", action, name, captures, _lines, out_dir) do
    captures = capture_layout(name, captures, out_dir)
    {accessibility_problem(action, Map.fetch!(captures[name], "elements")), captures}
  end

  defp check_capture(that, action, name, captures, file_lines, out_dir) do
    captures = maybe_capture_layout(that, name, captures, out_dir)

    case captures[name]["active"] do
      nil ->
        {"capture #{repr(name)} shows no active editor pane", captures}

      pane ->
        case that do
          "rowsMatchFile" -> {rows_match_file(rows(pane), file_lines), captures}
          "fillsViewport" -> {fills_viewport(pane), captures}
          "showsLastLine" -> {shows_last_line(pane, file_lines), captures}
          "showsEnd" -> {shows_end(pane), captures}
          _ -> check_capture_value(action, captures, out_dir)
        end
    end
  end

  defp check_capture_value(action, captures, out_dir) do
    {reference, captures} =
      case action["value"] do
        <<"$", reference::binary>> ->
          {other, path} =
            case String.split(reference, ".", parts: 2) do
              [other, path] -> {other, path}
              [other] -> {other, ""}
            end

          {{other, path}, maybe_capture_layout(path, other, captures, out_dir)}

        _ ->
          {nil, captures}
      end

    {compare_capture_values(action, captures, reference)["problem"], captures}
  end

  defp maybe_capture_layout("grid." <> _field, name, captures, out_dir),
    do: capture_layout(name, captures, out_dir)

  defp maybe_capture_layout(_path, _name, captures, _out_dir), do: captures

  defp capture_layout(name, captures, out_dir) do
    case Map.fetch(captures, name) do
      {:ok, %{"grid" => _}} ->
        captures

      {:ok, snapshot} ->
        frame = out_dir |> Path.join("#{name}.json") |> File.read!() |> JSON.decode!()

        snapshot =
          Map.merge(snapshot, %{
            "elements" => Map.fetch!(frame, "elements"),
            "grid" => Map.fetch!(frame, "grid")
          })

        Map.put(captures, name, snapshot)

      :error ->
        captures
    end
  end

  defp rows(pane), do: Map.get(pane, "rows", [])

  defp fills_viewport(pane) do
    wanted = pane |> Map.fetch!("viewport") |> Map.fetch!("rows")
    shown = length(rows(pane))
    if shown != wanted, do: "the pane shows #{shown} rows of its #{wanted}"
  end

  defp shows_last_line(pane, file_lines) do
    last = tuple_size(file_lines) - 1
    rows = rows(pane)

    unless Enum.any?(rows, &(Map.fetch!(&1, "line") == last)) do
      first_line = end_line(List.first(rows))
      last_line = end_line(List.last(rows))
      "line #{last} is not shown; lines #{first_line}..#{last_line} are"
    end
  end

  defp end_line(nil), do: "[]"
  defp end_line(%{"line" => line}), do: "[#{line}]"

  defp shows_end(pane) do
    bottom = pane["bottomRank"]
    last = (pane |> Map.fetch!("viewport") |> Map.fetch!("totalVisualRows")) - 1
    if bottom != last, do: "the bottom row is visual row #{display(bottom)}, the last is #{last}"
  end

  defp rows_match_file(rows, file_lines) do
    groups =
      rows
      |> Stream.with_index()
      |> Enum.reduce([], &group_row/2)
      |> Enum.reverse()

    check_row_groups(groups, file_lines, true)
  end

  defp group_row({%{"kind" => kind}, _index}, groups) when kind in ["virtualLine", "block"],
    do: groups

  defp group_row({%{"line" => line, "text" => text, "kind" => "wrapContinuation"}, _index}, [
         {index, line, kind, texts} | rest
       ]),
       do: [{index, line, kind, [text | texts]} | rest]

  defp group_row({%{"line" => line, "text" => text} = row, index}, groups),
    do: [{index, line, Map.get(row, "kind", "normal"), [text]} | groups]

  defp check_row_groups([], _file_lines, _first), do: nil

  defp check_row_groups([{index, line, kind, texts} | rest], file_lines, first?) do
    count = tuple_size(file_lines)

    if line >= count or line < 0 do
      "row #{index} names line #{line}, past the file's #{count} lines"
    else
      shown = shown_text(texts)
      expected = elem(file_lines, line)
      shown_words = Regex.split(@word_separator, shown, trim: true)
      expected_words = Regex.split(@word_separator, expected, trim: true)

      if row_group_matches?(kind, texts, shown_words, expected_words, first?, rest == []) do
        check_row_groups(rest, file_lines, false)
      else
        "row #{index} shows #{repr(shown)} for line #{line}, which is #{repr(expected)}"
      end
    end
  end

  defp shown_text([text]), do: text
  defp shown_text(texts), do: texts |> Enum.reverse() |> IO.iodata_to_binary()

  defp row_group_matches?("normal", [_], shown, expected, _first, false), do: shown == expected

  defp row_group_matches?(kind, _texts, shown, expected, first?, last?) do
    # Wrap points may fall in whitespace. The first line can be clipped at the top,
    # the last can be clipped at the bottom, and a fold header can append a summary.
    text = Enum.join(shown)
    whole = Enum.join(expected)

    case kind do
      "foldStart" ->
        (text != "" and String.contains?(whole, text)) or String.contains?(text, whole)

      "wrapContinuation" when first? and not last? ->
        String.ends_with?(whole, text)

      "normal" when last? ->
        String.starts_with?(whole, text) and (text != "" or whole == "")

      _ when last? ->
        String.contains?(whole, text)

      _ ->
        text == whole
    end
  end

  defp accessibility_problem(action, elements) do
    expected = action["value"]
    op = Map.get(action, "op", "==")

    cond do
      not is_map(expected) or map_size(expected) == 0 ->
        "accessibilityElement needs a nonempty object of element fields as its value"

      op not in ["==", "!="] ->
        "accessibilityElement supports only == (present) or != (absent)"

      true ->
        found? = Enum.any?(elements, &element_matches?(&1, expected))

        if found? != (op == "=="),
          do:
            "accessibility element #{repr(expected)} is #{if found?, do: "present", else: "absent"}"
    end
  end

  @predicate_keys ~w(contains prefix gt gte lt lte)

  defp element_matches?(element, expected) do
    Enum.all?(expected, fn {path, value} ->
      case field(element, path) do
        {:ok, actual} -> matches_expected?(actual, value)
        :error -> false
      end
    end)
  end

  defp matches_expected?(actual, expected) when is_map(expected) do
    if map_size(expected) > 0 and Enum.all?(Map.keys(expected), &(&1 in @predicate_keys)) do
      Enum.all?(expected, &matches_predicate?(actual, &1))
    else
      equal?(actual, expected)
    end
  end

  defp matches_expected?(actual, expected), do: equal?(actual, expected)

  defp matches_predicate?(actual, {"contains", substring})
       when is_binary(actual) and is_binary(substring),
       do: String.contains?(actual, substring)

  defp matches_predicate?(actual, {"prefix", prefix})
       when is_binary(actual) and is_binary(prefix),
       do: String.starts_with?(actual, prefix)

  defp matches_predicate?(actual, {"gt", bound})
       when (is_number(actual) or is_boolean(actual)) and is_number(bound),
       do: number(actual) > bound

  defp matches_predicate?(actual, {"gte", bound})
       when (is_number(actual) or is_boolean(actual)) and is_number(bound),
       do: number(actual) >= bound

  defp matches_predicate?(actual, {"lt", bound})
       when (is_number(actual) or is_boolean(actual)) and is_number(bound),
       do: number(actual) < bound

  defp matches_predicate?(actual, {"lte", bound})
       when (is_number(actual) or is_boolean(actual)) and is_number(bound),
       do: number(actual) <= bound

  defp matches_predicate?(_actual, _predicate), do: false

  @spec compare_capture_values(map(), captures(), {String.t(), String.t()} | nil) :: map()
  def compare_capture_values(action, captures, reference \\ nil) do
    that = action["that"]
    op = Map.get(action, "op", "==")

    cond do
      not is_binary(that) or that == "" ->
        %{"problem" => ~s("that" names a field path or a check)}

      op not in @comparison_ops ->
        %{"problem" => "unknown op #{repr(op)}; use ==, !=, <, <=, > or >="}

      true ->
        with {:ok, actual} <- actual_value(action, captures, that),
             {:ok, expected} <- expected_value(action, captures, reference),
             {:ok, expected} <- add_offset(action, expected, that) do
          comparison_result(actual, op, expected, that)
        else
          {:error, problem} -> %{"problem" => problem}
        end
    end
  end

  defp actual_value(action, captures, that) do
    with {:ok, name} <- fetch_field(action, "capture"),
         {:ok, snapshot} <- fetch_field(captures, name) do
      capture_field(snapshot, that)
    end
  end

  defp expected_value(action, _captures, nil), do: fetch_field(action, "value")

  defp expected_value(_action, captures, {other, path}) do
    case Map.fetch(captures, other) do
      {:ok, snapshot} -> capture_field(snapshot, path)
      :error -> {:error, "no capture named #{repr(other)}"}
    end
  end

  defp capture_field(snapshot, "windows"), do: fetch_field(snapshot, "windows")
  defp capture_field(snapshot, "focus.committedResponder" = path), do: fetch_path(snapshot, path)
  defp capture_field(snapshot, "grid." <> _field = path), do: fetch_path(snapshot, path)
  defp capture_field(snapshot, path), do: fetch_path(snapshot["active"], path)

  defp fetch_path(snapshot, path) do
    case field(snapshot, path) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, "no field #{repr(path)}"}
    end
  end

  defp fetch_field(data, key) do
    case Map.fetch(data, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, "no field #{repr(key)}"}
    end
  end

  defp field(value, path), do: walk_path(value, String.split(path, "."))
  defp walk_path(value, []), do: {:ok, value}

  defp walk_path(value, [part | rest]) when is_map(value) do
    with {:ok, nested} <- Map.fetch(value, part), do: walk_path(nested, rest)
  end

  defp walk_path(value, [part | rest]) when is_list(value) do
    if Regex.match?(~r/\A[0-9]+\z/, part) do
      case Enum.fetch(value, String.to_integer(part)) do
        {:ok, nested} -> walk_path(nested, rest)
        :error -> :error
      end
    else
      :error
    end
  end

  defp walk_path(_value, _parts), do: :error

  defp add_offset(action, expected, that) do
    case Map.fetch(action, "plus") do
      :error -> {:ok, expected}
      {:ok, plus} -> offset_value(expected, plus, that)
    end
  end

  defp offset_value(expected, plus, _that)
       when (is_number(expected) or is_boolean(expected)) and
              (is_number(plus) or is_boolean(plus)),
       do: {:ok, number(expected) + number(plus)}

  defp offset_value(expected, plus, _that) when is_binary(expected) and is_binary(plus),
    do: {:ok, expected <> plus}

  defp offset_value(expected, plus, _that) when is_list(expected) and is_list(plus),
    do: {:ok, expected ++ plus}

  defp offset_value(expected, plus, that),
    do: {:error, "#{that}: cannot add plus #{repr(plus)} to #{repr(expected)}"}

  defp comparison_result(actual, op, expected, that) do
    case holds?(actual, op, expected) do
      :incomparable ->
        %{
          "problem" =>
            "#{that} is #{repr(actual)}, which cannot be compared with #{op} #{repr(expected)}"
        }

      holds? ->
        result = %{"actual" => actual, "expected" => expected, "op" => op}

        if holds? do
          result
        else
          Map.put(
            result,
            "problem",
            "#{that} is #{display(actual)}, expected #{op} #{display(expected)}"
          )
        end
    end
  end

  defp holds?(left, "==", right), do: equal?(left, right)
  defp holds?(left, "!=", right), do: not equal?(left, right)

  defp holds?(left, op, right) do
    case order(left, right) do
      :incomparable -> :incomparable
      :lt -> op in ["<", "<="]
      :gt -> op in [">", ">="]
      :eq -> op in ["<=", ">="]
    end
  end

  defp equal?(left, right) when left == right, do: true

  defp equal?(left, right)
       when (is_number(left) or is_boolean(left)) and (is_number(right) or is_boolean(right)),
       do: number(left) == number(right)

  defp equal?([left | left_tail], [right | right_tail]),
    do: equal?(left, right) and equal?(left_tail, right_tail)

  defp equal?(left, right)
       when is_map(left) and is_map(right) and map_size(left) == map_size(right) do
    Enum.all?(left, fn {key, value} ->
      case Map.fetch(right, key) do
        {:ok, other} -> equal?(value, other)
        :error -> false
      end
    end)
  end

  defp equal?(_left, _right), do: false

  defp order(left, right)
       when (is_number(left) or is_boolean(left)) and (is_number(right) or is_boolean(right)),
       do: term_order(number(left), number(right))

  defp order(left, right) when is_binary(left) and is_binary(right), do: term_order(left, right)
  defp order([], []), do: :eq
  defp order([], [_ | _]), do: :lt
  defp order([_ | _], []), do: :gt

  defp order([left | left_tail], [right | right_tail]) do
    if equal?(left, right), do: order(left_tail, right_tail), else: order(left, right)
  end

  defp order(_left, _right), do: :incomparable

  defp term_order(left, right) when left < right, do: :lt
  defp term_order(left, right) when left > right, do: :gt
  defp term_order(_left, _right), do: :eq

  defp number(true), do: 1
  defp number(false), do: 0
  defp number(number), do: number

  defp display(value) when is_binary(value), do: value
  defp display(value), do: repr(value)

  # Keep assertion diagnostics in the script runner's existing value notation.
  defp repr(nil), do: "None"
  defp repr(true), do: "True"
  defp repr(false), do: "False"

  defp repr(value) when is_binary(value) do
    if String.contains?(value, "'") and not String.contains?(value, "\"") do
      JSON.encode!(value)
    else
      escapes = %{"\\" => "\\\\", "'" => "\\'", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t"}
      value = String.replace(value, ~r/[\\'\n\r\t]/u, &Map.fetch!(escapes, &1))
      "'#{value}'"
    end
  end

  defp repr(value) when is_list(value), do: "[" <> Enum.map_join(value, ", ", &repr/1) <> "]"

  defp repr(value) when is_map(value),
    do:
      "{" <>
        Enum.map_join(value, ", ", fn {key, item} -> "#{repr(key)}: #{repr(item)}" end) <> "}"

  defp repr(value), do: to_string(value)
end
