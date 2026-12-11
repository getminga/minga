defmodule Minga.Credo.NoShortAssertReceiveTimeoutCheck do
  @moduledoc """
  Flags an `assert_receive` in a test file whose explicit timeout is below the suite's default.

  `test/test_helper.exs` sets `assert_receive_timeout: 30_000`. The deadline only detects a failed test: a passing test returns as soon as its message arrives, so a long deadline costs nothing, while a shorter one fails a correct test on a busy machine. Leave the timeout out, or pass `Application.fetch_env!(:ex_unit, :assert_receive_timeout)` when a third argument (a custom failure message) needs one.

  The check reads integer literals and module attributes defined in the same file with an integer value.
  """

  use Credo.Check,
    id: "EX9017",
    base_priority: :high,
    category: :warning,
    param_defaults: [min_timeout: 30_000],
    explanations: [
      check: """
      An explicit `assert_receive` timeout below the suite default (`assert_receive_timeout: 30_000` in `test/test_helper.exs`) fails a correct test on a loaded machine and speeds up no passing test.

      Drop the timeout. When a custom failure message needs the timeout argument, pass `Application.fetch_env!(:ex_unit, :assert_receive_timeout)`.
      """,
      params: [min_timeout: "The suite's default `assert_receive` timeout in milliseconds."]
    ]

  @impl Credo.Check
  def run(%SourceFile{} = source_file, params) do
    if test_file?(source_file) do
      issue_meta = IssueMeta.for(source_file, params)
      min_timeout = Params.get(params, :min_timeout, __MODULE__)
      ast = SourceFile.ast(source_file)
      attributes = integer_attributes(ast)

      {_ast, issues} =
        Macro.prewalk(ast, [], fn node, issues ->
          {node, find_short_timeout(node, attributes, min_timeout, issue_meta) ++ issues}
        end)

      Enum.reverse(issues)
    else
      []
    end
  end

  defp find_short_timeout({:assert_receive, meta, [_pattern, timeout | _]}, attrs, min, issue_meta),
    do: short_timeout_issue(timeout, meta, attrs, min, issue_meta)

  defp find_short_timeout(
         {{:., _, [{:__aliases__, _, [:ExUnit, :Assertions]}, :assert_receive]}, meta,
          [_pattern, timeout | _]},
         attrs,
         min,
         issue_meta
       ),
       do: short_timeout_issue(timeout, meta, attrs, min, issue_meta)

  # `receive do after N -> ... end` with an empty `do:` block is a disguised Process.sleep/1.
  defp find_short_timeout({:receive, meta, [clauses]}, attrs, _min, issue_meta)
       when is_list(clauses) do
    with [] <- Keyword.get(clauses, :do),
         [{:->, _, [[timeout], _body]} | _] <- Keyword.get(clauses, :after),
         milliseconds when is_integer(milliseconds) and milliseconds > 0 <- resolve(timeout, attrs) do
      [
        format_issue(issue_meta,
          message:
            "`receive do after #{milliseconds}` is a disguised `Process.sleep/1`. Synchronize with a real signal or `:sys.get_state/1` instead.",
          trigger: "receive",
          line_no: meta[:line]
        )
      ]
    else
      _ -> []
    end
  end

  defp find_short_timeout(_node, _attrs, _min, _issue_meta), do: []

  defp short_timeout_issue(timeout, meta, attrs, min, issue_meta) do
    case resolve(timeout, attrs) do
      milliseconds when is_integer(milliseconds) and milliseconds < min ->
        [
          format_issue(issue_meta,
            message:
              "assert_receive waits #{milliseconds} ms, below the suite default of #{min} ms. " <>
                "Drop the timeout; a short one only fails a correct test on a busy machine.",
            trigger: "assert_receive",
            line_no: meta[:line]
          )
        ]

      _other ->
        []
    end
  end

  defp resolve(milliseconds, _attrs) when is_integer(milliseconds), do: milliseconds
  defp resolve({:@, _, [{name, _, context}]}, attrs) when is_atom(context), do: Map.get(attrs, name)
  defp resolve(_timeout, _attrs), do: nil

  defp integer_attributes(ast) do
    {_ast, attributes} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [value]}]} = node, acc when is_atom(name) and is_integer(value) ->
          {node, Map.put(acc, name, value)}

        node, acc ->
          {node, acc}
      end)

    attributes
  end

  defp test_file?(%SourceFile{} = source_file) do
    source_file.filename
    |> Path.expand()
    |> String.contains?("/test/")
  end
end
