# From the repository root, with Elan on PATH:
# MIX_ENV=test mix deps.get && MIX_ENV=test mix compile && elixir scripts/lynx/check.exs
# Optionally run a deterministic slice with `--partition K/N` (e.g., `--partition 1/2`), or warm Mix.install with `--prepare-only`.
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

if mode == :prepare_only, do: System.halt(0)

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
      files
      |> Enum.with_index()
      |> Enum.filter(fn {_file, idx} -> rem(idx, total) == part - 1 end)
      |> Enum.map(&elem(&1, 0))
  end

case selected do
  [] -> raise "no Lynx laws found under test/"
  _ -> Enum.each(selected, &Code.require_file/1)
end
