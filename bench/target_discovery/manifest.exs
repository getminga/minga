defmodule Drive.TargetDiscovery.Manifest do
  @moduledoc false

  alias Drive.TargetDiscovery.Evaluator

  @app "macos/DerivedData/Build/Products/Debug/Minga.app/Contents/MacOS/Minga"

  @spec frozen(Path.t(), Path.t(), String.t(), [String.t()]) :: map()
  def frozen(root, claude, version, agent_flags) do
    fixtures =
      for trial_case <- Evaluator.cases(false) ++ Evaluator.cases(true),
          {path, launch, _setup, _goal} = Evaluator.fixture(root, trial_case),
          source <- [path | Map.values(launch["copy"])],
          do: source

    evaluator =
      Enum.map(
        ~w(bench/target_discovery.exs lib/mcp/bridge.json lib/mcp/protocol.ex),
        &Path.join(root, &1)
      ) ++
        Path.wildcard(Path.join(root, "bench/target_discovery/*.exs"))

    checksums = Map.new(Enum.uniq(evaluator ++ fixtures), &{Path.relative_to(&1, root), sha(&1)})

    %{
      "sha256" => checksums,
      "agent_flags" => agent_flags,
      "agent_version" => version,
      "agent_sha256" => sha(claude),
      "trials_per_case" => Evaluator.trials(),
      "budget" => Evaluator.budget()
    }
  end

  @spec write!(Path.t(), Path.t(), Path.t() | nil, boolean(), map()) :: :ok
  def write!(out, checkout, baseline, holdout, frozen) do
    if baseline do
      recorded = baseline |> Path.join("manifest.json") |> File.read!() |> JSON.decode!()

      unless recorded["frozen"] === frozen do
        raise ArgumentError, "The evaluator, fixtures or agent settings differ from the baseline"
      end
    end

    File.mkdir_p!(Path.dirname(out))
    File.mkdir!(out)
    File.chmod!(out, 0o700)

    server_files =
      for glob <- ~w(scripts/drive/**/*.{exs,json} lib/mcp/{bridge.json,protocol.ex}),
          path <- Path.wildcard(Path.join(checkout, glob)),
          into: %{},
          do: {Path.relative_to(path, checkout), sha(path)}

    manifest = %{
      "frozen" => frozen,
      "checkout" => checkout,
      "server_sha256" => sha(Path.join(checkout, "scripts/minga-drive")),
      "server_files_sha256" => server_files,
      "app_sha256" => sha(Path.join(checkout, @app)),
      "holdout" => holdout
    }

    File.write!(Path.join(out, "manifest.json"), [JSON.encode_to_iodata!(manifest), ?\n])
  end

  defp sha(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end
end
