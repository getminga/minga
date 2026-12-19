# From the repository root, with Elan on PATH:
# MIX_ENV=test mix deps.get && MIX_ENV=test mix compile && elixir scripts/lynx/check.exs
# Optionally run a deterministic slice with `--partition K/N` (e.g., `--partition 1/2`), or warm Mix.install and build the Lean runner with `--prepare-only`.
mode =
  case System.argv() do
    [] ->
      :all

    ["--prepare-only"] ->
      :prepare_only

    ["--partition", spec] ->
      case String.split(spec, "/", parts: 2) do
        [part_str, total_str] ->
          with {part, ""} <- Integer.parse(part_str),
               {total, ""} <- Integer.parse(total_str),
               true <- total >= 1 and part >= 1 and part <= total do
            {:partition, part, total}
          else
            _ -> raise ArgumentError, "invalid --partition #{inspect(spec)}, expected K/N with 1 <= K <= N"
          end

        _ ->
          raise ArgumentError, "invalid --partition #{inspect(spec)}, expected K/N"
      end

    other ->
      raise ArgumentError, "unexpected arguments: #{inspect(other)}"
  end

root = Path.expand("../..", __DIR__)
toolchain = root |> Path.join("lean-toolchain") |> File.read!() |> String.trim()

Mix.install(
  [{:lynx, github: "josevalim/lynx", ref: "97be49143f975f9c5b1373e5d5f8713972d9ab16"}],
  system_env: [{"ELAN_TOOLCHAIN", toolchain}]
)

if mode == :prepare_only do
  # Lynx fixes its Lean project directory at compile time, so partitions that run on a copy of this Mix.install cache still run `lake exe` in this one directory. Build the runner here, once, so parallel partitions only read it instead of racing to build it.
  lean_dir = Path.join(Mix.install_project_dir(), "deps/lynx/Lean")

  case Lynx.Commands.lake(lean_dir, ["build", "Lynx/Lynx.Runner"]) do
    {0, _output} ->
      System.halt(0)

    {status, output} ->
      IO.puts(:stderr, output)
      System.halt(status)
  end
end

for ebin <- Path.wildcard(Path.join(root, "_build/test/lib/*/ebin")), do: Code.append_path(ebin)

ExUnit.start()

files =
  root
  |> Path.join("test/**/*_laws.exs")
  |> Path.wildcard()
  |> Enum.sort()

selected =
  case mode do
    :all ->
      files

    {:partition, part, total} ->
      buckets = List.duplicate({0, []}, total)

      files
      |> Enum.sort_by(fn file -> {-File.stat!(file).size, file} end)
      |> Enum.reduce(buckets, fn file, acc ->
        size = File.stat!(file).size

        {{min_bytes, min_files}, min_idx} =
          acc
          |> Enum.with_index()
          |> Enum.min_by(fn {{bytes, _files}, idx} -> {bytes, idx} end)

        List.replace_at(acc, min_idx, {min_bytes + size, [file | min_files]})
      end)
      |> Enum.at(part - 1)
      |> elem(1)
      |> Enum.reverse()
  end

case selected do
  [] -> raise "no Lynx laws found under test/"
  _ -> Enum.each(selected, &Code.require_file/1)
end
