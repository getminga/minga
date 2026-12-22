defmodule Minga.Extension.SdkTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.ArtifactAdmission
  alias Minga.Extension.Entry
  alias Minga.Extension.Instance.Source
  alias Minga.Extension.Sdk

  @moduletag :tmp_dir

  test "version/0 matches sdk/mix.exs" do
    mix_exs = Path.expand("../../../sdk/mix.exs", __DIR__) |> File.read!()
    [_, expected] = Regex.run(~r/@version\s+"([^"]+)"/, mix_exs)
    assert Sdk.version() == expected
  end

  describe "check_requirement/3" do
    test "returns :ok when provided version satisfies requirement" do
      assert :ok == Sdk.check_requirement(:my_ext, "~> 0.2", "0.2.1")
      assert :ok == Sdk.check_requirement(:my_ext, ">= 0.2.0", "0.2.1")
    end

    test "returns error naming required and provided versions when incompatible" do
      assert {:error, msg} = Sdk.check_requirement(:my_ext, "~> 0.3", "0.2.1")
      assert msg =~ "my_ext"
      assert msg =~ "~> 0.3"
      assert msg =~ "0.2.1"
    end
  end

  describe "read_mix_exs_requirement/1" do
    test "extracts minga_sdk requirement from mix.exs", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), """
      defmodule SampleExt.MixProject do
        use Mix.Project
        def project, do: [app: :sample_ext, version: "0.1.0", deps: deps()]
        defp deps do
          [
            {:minga_sdk, "~> 0.3", only: [:dev, :test], runtime: false}
          ]
        end
      end
      """)

      assert Sdk.read_mix_exs_requirement(dir) == "~> 0.3"
    end

    test "returns nil when mix.exs has no minga_sdk string requirement", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), """
      defmodule SampleExt.MixProject do
        use Mix.Project
        def project, do: [app: :sample_ext, version: "0.1.0", deps: []]
      end
      """)

      assert Sdk.read_mix_exs_requirement(dir) == nil
    end
  end

  describe "Instance.Source SDK enforcement for path and git extensions" do
    test "refuses path extension whose mix.exs requires newer minga_sdk", %{tmp_dir: dir} do
      ext_dir = Path.join(dir, "future_ext")
      File.mkdir_p!(ext_dir)

      File.write!(Path.join(ext_dir, "mix.exs"), """
      defmodule FutureExt.MixProject do
        use Mix.Project
        def project, do: [app: :future_ext, version: "0.1.0", deps: [{:minga_sdk, ">= 99.0.0", runtime: false}]]
      end
      """)

      File.write!(Path.join(ext_dir, "extension.ex"), """
      defmodule FutureExt do
        def name, do: :future_ext
        def version, do: "0.1.0"
        def init(_), do: {:ok, %{}}
      end
      """)

      admission = start_supervised!({ArtifactAdmission, name: nil})
      entry = Entry.from_path(ext_dir, [])

      assert {:error, msg} = Source.prepare(:future_ext, entry, artifact_admission: admission)
      assert msg =~ "future_ext"
      assert msg =~ ">= 99.0.0"
      assert msg =~ Sdk.version()
    end

    test "refuses git extension whose mix.exs requires newer minga_sdk", %{tmp_dir: dir} do
      ext_dir = Path.join(dir, "future_git_ext")
      File.mkdir_p!(ext_dir)

      File.write!(Path.join(ext_dir, "mix.exs"), """
      defmodule FutureGitExt.MixProject do
        use Mix.Project
        def project, do: [app: :future_git_ext, version: "0.1.0", deps: [{:minga_sdk, "~> 99.0", only: [:dev, :test]}]]
      end
      """)

      admission = start_supervised!({ArtifactAdmission, name: nil})

      entry =
        Entry.from_git("https://example.com/repo.git", [])
        |> Entry.resolve_git_path(ext_dir)

      assert {:error, msg} = Source.prepare(:future_git_ext, entry, artifact_admission: admission)
      assert msg =~ "future_git_ext"
      assert msg =~ "~> 99.0"
      assert msg =~ Sdk.version()
    end
  end

  test "docs/EXTENSION_API.md documents declaring SDK compatibility" do
    docs = Path.expand("../../../docs/EXTENSION_API.md", __DIR__) |> File.read!()
    assert docs =~ "minga_sdk"
    assert docs =~ "sdk_version"
  end
end
