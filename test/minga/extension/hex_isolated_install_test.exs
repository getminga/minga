defmodule Minga.Extension.HexIsolatedInstallTest do
  # Spawns real `erl` OS processes that run Mix.install/2, appends to the global code path, and
  # plants OS environment variables, because the child inherits the OS environment under test.
  use ExUnit.Case, async: false

  alias Minga.Extension.ArtifactAdmission
  alias Minga.Extension.ArtifactGenerationState
  alias Minga.Extension.Entry
  alias Minga.Extension.HexIsolatedInstall
  alias Minga.Extension.Instance.Source

  @moduletag timeout: 300_000

  @sdk_path Path.expand("../../../sdk", __DIR__)

  # ExUnit's tmp_dir lives under the project directory, which has no symlinked components, so
  # the installer's resolved paths compare equal to it.
  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    %{root: root, install_dir: Path.join(root, "install")}
  end

  test "installs a package outside the Mix project and admits it through the Hex source path",
       %{root: root, install_dir: install_dir} do
    suffix = System.unique_integer([:positive])
    app = :"hex_iso_ext_#{suffix}"
    module = Module.concat([:"HexIsoExt#{suffix}"])

    package =
      write_package(root, app, """
      defmodule #{inspect(module)} do
        use Minga.Extension

        @impl true
        def name, do: #{inspect(app)}
        @impl true
        def description, do: "isolated hex fixture"
        @impl true
        def version, do: "0.1.0"
        @impl true
        def init(_config), do: {:ok, %{}}
      end
      """)

    host_extension_beam = :code.which(Minga.Extension)

    assert {:ok, ebins} =
             HexIsolatedInstall.install([{app, ">= 0.0.0", path: package}], [app],
               install_dir: install_dir
             )

    on_exit(fn -> Enum.each(ebins, &Code.delete_path/1) end)

    assert Enum.any?(ebins, &String.ends_with?(&1, "/#{app}/ebin"))
    assert Enum.all?(ebins, &String.starts_with?(&1, install_dir <> "/"))

    # The SDK detects the host modules on the child's code path and compiles no stubs.
    assert [sdk_ebin] = Path.wildcard(Path.join(install_dir, "*/*/_build/*/lib/minga_sdk/ebin"))
    assert Path.wildcard(Path.join(sdk_ebin, "*.beam")) == []
    assert :code.which(Minga.Extension) == host_extension_beam

    admission = start_admission()
    entry = %Entry{source: {:hex, %{package: "#{app}", version: nil, app: app}}}

    assert {:ok, artifact} = Source.prepare(app, entry, artifact_admission: admission)
    assert artifact.module == module
    assert List.to_string(:code.which(module)) =~ install_dir
  end

  test "with consolidated protocols it builds where an in-VM Mix.install of the same deps looks, and admits no consolidated code",
       %{root: root, install_dir: install_dir} do
    suffix = System.unique_integer([:positive])
    app = :"hex_iso_consolidated_#{suffix}"
    package = write_package(root, app, "defmodule HexIsoConsolidated#{suffix} do\nend\n")
    deps = [{app, ">= 0.0.0", path: package}]

    assert {:ok, ebins} =
             HexIsolatedInstall.install(deps, [app],
               install_dir: install_dir,
               consolidate_protocols: true
             )

    on_exit(fn -> Enum.each(ebins, &Code.delete_path/1) end)

    # Minga.Extension.Hex.installed?/1 and the next start's in-VM Mix.install/2 both look in this directory.
    project_dir = Minga.Extension.Hex.install_project_dir(deps, {install_dir, true})

    assert File.dir?(
             Path.join([project_dir, "_build", "dev", "lib", "mix_install", "consolidated"])
           )

    assert Path.join([project_dir, "_build", "dev", "lib", "#{app}", "ebin"]) in ebins
    refute Enum.any?(ebins, &(Path.basename(&1) == "consolidated"))
    refute project_dir == Minga.Extension.Hex.install_project_dir(deps, {install_dir, false})
  end

  test "refuses a dependency that would shadow a host module and adds no code path",
       %{root: root, install_dir: install_dir} do
    app = :"hex_iso_shadow_#{System.unique_integer([:positive])}"
    package = write_package(root, app, "defmodule Minga.UserPaths do\nend\n")
    host_beam = :code.which(Minga.UserPaths)

    assert {:error, message} =
             HexIsolatedInstall.install([{app, ">= 0.0.0", path: package}], [app],
               install_dir: install_dir
             )

    assert message =~ "would shadow host module Elixir.Minga.UserPaths"
    assert :code.which(Minga.UserPaths) == host_beam
    refute Enum.any?(:code.get_path(), &(List.to_string(&1) =~ install_dir))
  end

  test "reports a redacted Mix.install failure and adds no code path when the package does not compile",
       %{root: root, install_dir: install_dir} do
    app = :"hex_iso_broken_#{System.unique_integer([:positive])}"

    package =
      write_package(root, app, """
      defmodule HexIsoBroken do
        raise "fetch failed for https://deploy:s3cret-token@git.example.com/repo.git and https://ci:p@ss-tail@mirror.example.com/x"
      end
      """)

    assert {:error, message} =
             HexIsolatedInstall.install([{app, ">= 0.0.0", path: package}], [app],
               install_dir: install_dir
             )

    assert message =~ "Mix.install failed"
    assert message =~ "https://[REDACTED]@git.example.com/repo.git"
    refute message =~ "s3cret-token"
    assert message =~ "https://[REDACTED]@mirror.example.com/x"
    refute message =~ "ss-tail"
    refute Enum.any?(:code.get_path(), &(List.to_string(&1) =~ install_dir))
  end

  test "refuses a group- or world-writable install directory it cannot make private",
       %{install_dir: install_dir} do
    chflags = System.find_executable("chflags")

    # A user-immutable directory keeps its mode even for its owner; only macOS/BSD chflags does
    # this without root, so the check is exercised there.
    if chflags do
      File.mkdir_p!(install_dir)
      File.chmod!(install_dir, 0o777)
      {_out, 0} = System.cmd(chflags, ["uchg", install_dir])
      on_exit(fn -> System.cmd(chflags, ["nouchg", install_dir]) end)

      assert {:error, message} =
               HexIsolatedInstall.install([:not_a_dependency], [], install_dir: install_dir)

      assert message =~ "is group- or world-writable"
    end
  end

  test "the installer process does not see Minga provider secrets",
       %{root: root, install_dir: install_dir} do
    planted = %{
      "OPENAI_API_KEY" => "planted-openai",
      "ANTHROPIC_PLANTED_TOKEN" => "planted-anthropic",
      "MINGA_GATEWAY_TOKEN" => "planted-gateway",
      "RELEASE_COOKIE" => "planted-cookie",
      "HEX_PLANTED_SETTING" => "kept"
    }

    # The secret filter acts on the OS environment the child inherits, so the test plants there.
    previous = Map.new(planted, fn {name, _value} -> {name, System.get_env(name)} end)
    System.put_env(planted)

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    suffix = System.unique_integer([:positive])
    app = :"hex_iso_env_#{suffix}"
    module = Module.concat([:"HexIsoEnv#{suffix}"])
    names = Map.keys(planted) |> Enum.sort()

    package =
      write_package(root, app, """
      defmodule #{inspect(module)} do
        @seen Map.new(#{inspect(names)}, &{&1, System.get_env(&1)})
        def seen, do: @seen
      end
      """)

    assert {:ok, ebins} =
             HexIsolatedInstall.install([{app, ">= 0.0.0", path: package}], [app],
               install_dir: install_dir
             )

    on_exit(fn -> Enum.each(ebins, &Code.delete_path/1) end)

    assert module.seen() == %{
             "ANTHROPIC_PLANTED_TOKEN" => nil,
             "HEX_PLANTED_SETTING" => "kept",
             "MINGA_GATEWAY_TOKEN" => nil,
             "OPENAI_API_KEY" => nil,
             "RELEASE_COOKIE" => nil
           }
  end

  test "a later install in this VM keeps the same version and refuses a different one",
       %{root: root, install_dir: install_dir} do
    suffix = System.unique_integer([:positive])
    app = :"hex_iso_version_#{suffix}"
    module = Module.concat([:"HexIsoVersion#{suffix}"])
    source = "defmodule #{inspect(module)} do\n  def version, do: 1\nend\n"
    package = write_package(root, app, source, version: "0.1.0")

    assert {:ok, ebins} =
             HexIsolatedInstall.install([{app, ">= 0.0.0", path: package}], [app],
               install_dir: install_dir
             )

    on_exit(fn -> Enum.each(ebins, &Code.delete_path/1) end)

    assert first = Enum.find(ebins, &String.ends_with?(&1, "/#{app}/ebin"))

    # Version selection happens on the host after Mix reports build paths. Use the real installed
    # artifacts in two distinct build directories without booting Mix again for the comparison.
    same = copy_ebin(first, install_dir, app, "same")
    assert {:ok, []} = HexIsolatedInstall.admit_ebins([same], install_dir, [app])

    newer = copy_ebin(first, install_dir, app, "newer")
    app_file = Path.join(newer, "#{app}.app")
    assert {:ok, [{:application, ^app, properties}]} = :file.consult(app_file)
    properties = Keyword.replace!(properties, :vsn, ~c"0.2.0")
    File.write!(app_file, :io_lib.format("~tp.~n", [{:application, app, properties}]))

    assert {:error, message} = HexIsolatedInstall.admit_ebins([newer], install_dir, [app])

    assert message =~ "restart Minga to switch :#{app} from 0.1.0 to 0.2.0"
    assert List.to_string(:code.which(module)) =~ first

    assert [^first] =
             :code.get_path()
             |> Enum.map(&List.to_string/1)
             |> Enum.filter(&String.ends_with?(&1, "/#{app}/ebin"))
  end

  defp copy_ebin(source, install_dir, app, build) do
    target = Path.join([install_dir, "fixture", build, "_build", "prod", "lib", "#{app}", "ebin"])
    File.mkdir_p!(Path.dirname(target))
    File.cp_r!(source, target)
    target
  end

  defp write_package(root, app, source, opts \\ []) do
    dir = Path.join(root, Atom.to_string(app))
    File.mkdir_p!(Path.join(dir, "lib"))
    version = Keyword.get(opts, :version, "0.1.0")

    deps =
      Enum.join(
        ["{:minga_sdk, path: #{inspect(@sdk_path)}}" | Keyword.get(opts, :deps, [])],
        ", "
      )

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule #{Macro.camelize(Atom.to_string(app))}.MixProject do
      use Mix.Project

      def project do
        [app: #{inspect(app)}, version: #{inspect(version)}, deps: [#{deps}]]
      end

      def application, do: [extra_applications: [:logger]]
    end
    """)

    File.write!(Path.join([dir, "lib", "#{app}.ex"]), source)
    dir
  end

  defp start_admission do
    suffix = System.unique_integer([:positive])
    generation = :"hex_iso_generation_#{suffix}"
    admission = :"hex_iso_admission_#{suffix}"
    persistence_key = {__MODULE__, make_ref()}

    start_supervised!(
      {ArtifactGenerationState, name: generation, persistence_key: persistence_key}
    )

    start_supervised!({ArtifactAdmission, name: admission, state_owner: generation})
    on_exit(fn -> ArtifactGenerationState.reset_for_test(persistence_key) end)
    admission
  end
end
