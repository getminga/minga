#!/usr/bin/env elixir

Code.require_file("target_discovery/load.exs", __DIR__)

try do
  Drive.TargetDiscovery.Runner.main(System.argv())
rescue
  error in [ArgumentError, File.Error, RuntimeError, MatchError] ->
    IO.puts(:stderr, Exception.message(error))
    System.halt(if is_exception(error, ArgumentError), do: 2, else: 1)
end
