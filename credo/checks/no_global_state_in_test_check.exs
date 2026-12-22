defmodule Minga.Credo.NoGlobalStateInTestCheck do
  @moduledoc """
  Flags global-state mutations inside test modules.

  Tests that mutate Application env, system env, persistent terms,
  or the process registry create ordering-dependent failures and prevent safe
  parallelism. Isolate the state instead: inject it as a parameter, use
  `start_supervised!` with a unique name, or use a test-local ETS table.

  ETS mutations are flagged only when the first argument is a literal atom
  (a named global table). Variable references are assumed to be test-local
  tables created with `:ets.new` and a unique name per test.
  """

  @baseline_path Path.join(__DIR__, "no_global_state_in_test_baseline.tsv")
  @external_resource @baseline_path
  @baseline @baseline_path
            |> File.stream!()
            |> Stream.map(&String.trim/1)
            |> Stream.reject(&(&1 == "" or String.starts_with?(&1, "#")))
            |> Enum.reduce(%{}, fn line, files ->
              [filename, trigger, count] = String.split(line, "\t", parts: 3)

              Map.update(files, filename, %{trigger => String.to_integer(count)}, fn triggers ->
                Map.update(triggers, trigger, String.to_integer(count), &(&1 + String.to_integer(count)))
              end)
            end)

  use Credo.Check,
    id: "EX9011",
    base_priority: :high,
    category: :warning,
    param_defaults: [legacy: @baseline],
    explanations: [
      check: """
      Global-state mutations in tests cause intermittent failures that depend
      on test execution order. The fix is to isolate the state source: pass it
      as a parameter, use `start_supervised!` with a unique name, or use a
      test-local ETS table.
      """
    ]

  @global_state_calls [
    {[:Application], :put_env, "Application.put_env"},
    {[:Application], :delete_env, "Application.delete_env"},
    {[:System], :put_env, "System.put_env"},
    {[:System], :delete_env, "System.delete_env"},
    {[:persistent_term], :put, ":persistent_term.put"},
    {[:persistent_term], :erase, ":persistent_term.erase"},
    {[:Process], :register, "Process.register"},
    {[:EventBus], :broadcast, "EventBus.broadcast"},
    {[:Minga, :EventBus], :broadcast, "Minga.EventBus.broadcast"}
  ]

  @ets_mutation_funcs ~w(insert delete delete_object delete_all_objects)a

  @impl Credo.Check
  def run(%SourceFile{} = source_file, params) do
    if test_file?(source_file) do
      issue_meta = IssueMeta.for(source_file, params)
      legacy = Map.get(Params.get(params, :legacy, __MODULE__), source_file.filename, %{})

      {issues, unused} =
        source_file
        |> Credo.Code.prewalk(&find_global_state_calls/2)
        |> Enum.sort_by(fn {_trigger, line} -> line end)
        |> Enum.reduce({[], legacy}, fn {trigger, line}, {issues, unused} ->
          case unused do
            %{^trigger => 1} ->
              {issues, Map.delete(unused, trigger)}

            %{^trigger => count} when count > 1 ->
              {issues, %{unused | trigger => count - 1}}

            %{} ->
              {[make_issue(issue_meta, trigger, line) | issues], unused}
          end
        end)

      Enum.reduce(unused, issues, fn {trigger, count}, acc ->
        issue =
          format_issue(issue_meta,
            message:
              "Remove #{count} stale baseline count(s) for #{trigger} from credo/checks/no_global_state_in_test_baseline.tsv.",
            trigger: Issue.no_trigger()
          )

        [issue | acc]
      end)
    else
      []
    end
  end

  # ETS mutations on a named table (literal atom): :ets.insert(:my_table, ...)
  # Flagged because named tables are global singletons.
  defp find_global_state_calls(
         {{:., _, [:ets, func]}, meta, [first_arg | _rest]} = ast,
         findings
       )
       when func in @ets_mutation_funcs and is_atom(first_arg) do
    {ast, [{":ets.#{func}", meta[:line]} | findings]}
  end

  # ETS mutations on a variable reference: :ets.insert(table, ...)
  # Allowed because the table is assumed test-local (created per-test).
  defp find_global_state_calls(
         {{:., _, [:ets, func]}, _meta, _args} = ast,
         findings
       )
       when func in @ets_mutation_funcs do
    {ast, findings}
  end

  # Erlang module calls: :persistent_term.put(...)
  defp find_global_state_calls(
         {{:., _, [mod_atom, func]}, meta, _args} = ast,
         findings
       )
       when is_atom(mod_atom) and is_atom(func) do
    case find_match([mod_atom], func) do
      nil -> {ast, findings}
      trigger -> {ast, [{trigger, meta[:line]} | findings]}
    end
  end

  # Elixir module calls: Application.put_env(...), EventBus.broadcast(...)
  defp find_global_state_calls(
         {{:., _, [{:__aliases__, _, mod_parts}, func]}, meta, _args} = ast,
         findings
       )
       when is_atom(func) do
    case find_match(mod_parts, func) do
      nil -> {ast, findings}
      trigger -> {ast, [{trigger, meta[:line]} | findings]}
    end
  end

  defp find_global_state_calls(ast, findings), do: {ast, findings}

  defp find_match(mod_parts, func) do
    Enum.find_value(@global_state_calls, fn {expected_parts, expected_func, trigger} ->
      if mod_parts == expected_parts and func == expected_func, do: trigger
    end)
  end

  defp make_issue(issue_meta, trigger, line_no) do
    format_issue(issue_meta,
      message: "#{trigger} mutates global state in a test. Isolate the state source instead.",
      trigger: trigger,
      line_no: line_no
    )
  end

  defp test_file?(%SourceFile{} = source_file) do
    filename = Path.expand(source_file.filename)
    String.contains?(filename, "/test/") and not String.ends_with?(filename, "/test_helper.exs")
  end
end
