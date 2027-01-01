defmodule Mix.Tasks.Protocol.Golden do
  @moduledoc """
  Writes the cross-language protocol golden fixtures.

  `manifest.json` encodes fixture editor state with the production GUI adapter encoders and records, per fixture, the payload bytes and the field values the generated decoders must produce. It is consumed by the Go and Rust cross-language golden tests (`go/internal/protocol/golden_cross_lang_test.go` and `rust/minga-wire/src/golden_tests.rs`), which decode each payload with their schema-generated decoder and compare it field-by-field. Together they make payload drift between the Elixir encoders and the generated decoders a CI failure.

  `beam_to_frontend.json` and `overlay_collection_commands.json` hold whole-message inbound fixtures, and `frontend_to_beam.json` holds fixtures for messages a frontend encodes by hand (`Minga.Test.ProtocolGolden.Messages`). The reserved overlay commands are committed before their runtime codec, alongside the packet and prefix examples in `overlay_collection_packets.json`. `beam_to_parser.json` and `parser_to_beam.json` hold the corresponding fixtures for the BEAM <-> `minga-parser` protocol (`Minga.Test.ProtocolGolden.Parser`).

  This task lives under `test/support` because its fixtures do: it is compiled
  only under `MIX_ENV=test`, so the test-support dependency is structural
  rather than guarded. In other envs the task does not exist.

      MIX_ENV=test mix protocol.golden
      MIX_ENV=test mix protocol.golden --check
  """

  use Mix.Task

  alias Minga.Test.ProtocolGolden.Messages
  alias Minga.Test.ProtocolGolden.OverlayCollection
  alias Minga.Test.ProtocolGolden.Parser

  @shortdoc "Writes the cross-language protocol golden manifest"

  # Shared by the Go test (`go/internal/protocol/golden_cross_lang_test.go`) and the Rust test (`rust/minga-wire/src/golden_tests.rs`).
  @manifest_path "test/fixtures/protocol_golden/manifest.json"
  @beam_to_frontend_path "test/fixtures/protocol_golden/beam_to_frontend.json"
  @frontend_to_beam_path "test/fixtures/protocol_golden/frontend_to_beam.json"
  @beam_to_parser_path "test/fixtures/protocol_golden/beam_to_parser.json"
  @parser_to_beam_path "test/fixtures/protocol_golden/parser_to_beam.json"
  @overlay_commands_path "test/fixtures/protocol_golden/overlay_collection_commands.json"
  @overlay_packets_path "test/fixtures/protocol_golden/overlay_collection_packets.json"

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    Mix.Task.run("app.config")
    Mix.Task.run("loadpaths")

    {opts, _argv, _invalid} = OptionParser.parse(args, strict: [check: :boolean])

    files = [
      {@manifest_path, manifest_json()},
      {@beam_to_frontend_path, Messages.json(Messages.beam_to_frontend_file())},
      {@overlay_commands_path, Messages.json(OverlayCollection.commands())},
      {@overlay_packets_path, JSON.encode!(OverlayCollection.packets()) <> "\n"},
      {@frontend_to_beam_path, Messages.json(Messages.frontend_to_beam())},
      {@beam_to_parser_path, Messages.json(Parser.beam_to_parser())},
      {@parser_to_beam_path, Messages.json(Parser.parser_to_beam())}
    ]

    case Keyword.get(opts, :check, false) do
      true -> check_files!(files)
      false -> Enum.each(files, &write_manifest!/1)
    end
  end

  @spec manifest_json() :: String.t()
  defp manifest_json do
    Minga.Test.ProtocolGolden.manifest()
    |> JSON.encode!()
    |> Kernel.<>("\n")
  end

  @spec write_manifest!({Path.t(), String.t()}) :: :ok
  defp write_manifest!({path, content}) do
    path |> Path.dirname() |> File.mkdir_p!()
    File.write!(path, content)
    Mix.shell().info("Wrote #{path}")
  end

  @spec check_files!([{Path.t(), String.t()}]) :: :ok
  defp check_files!(files) do
    case Enum.reject(files, fn {path, expected} -> File.read(path) == {:ok, expected} end) do
      [] ->
        :ok

      stale ->
        Mix.raise(
          "Golden fixtures are out of date. Run `MIX_ENV=test mix protocol.golden` to regenerate.\n" <>
            Enum.map_join(stale, "\n", fn {path, _} -> "  - #{path}" end)
        )
    end
  end
end
