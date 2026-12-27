# These native integration suites start their own resources.
# Load the compiled app modules without booting Minga or the full test helper.
{options, [test_file]} = OptionParser.parse!(System.argv(), strict: [only: :string])

filters =
  case Keyword.fetch(options, :only) do
    {:ok, tag} -> [exclude: [:test], include: ExUnit.Filters.parse([tag])]
    :error -> []
  end

{:ok, _} = Application.ensure_all_started(:crypto)

ExUnit.start(
  [autorun: false, capture_log: true, trace: true, assert_receive_timeout: 30_000] ++ filters
)

case Kernel.ParallelCompiler.require([test_file], return_diagnostics: true) do
  {:ok, _, %{compile_warnings: [], runtime_warnings: []}} ->
    :ok

  _ ->
    IO.puts(:stderr, "Native helper test compilation failed or emitted warnings")
    System.halt(1)
end

case ExUnit.run() do
  %{total: total, excluded: excluded, failures: 0, skipped: 0} when total > excluded ->
    :ok

  _ ->
    IO.puts(
      :stderr,
      "Native helper checks require at least one executed test and no failures or skips"
    )

    System.halt(1)
end
