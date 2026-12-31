defmodule Minga.Extension.HexIsolatedInstallTest do
  # Spawns real `erl` OS processes that run Mix.install/2, appends to the global code path, and
  # plants OS environment variables, because the child inherits the OS environment under test.
  use ExUnit.Case, async: false

  alias Minga.Extension.ArtifactAdmission
  alias Minga.Extension.ArtifactGenerationState
  alias Minga.Extension.CodeLease
  alias Minga.Extension.Entry
  alias Minga.Extension.HexIsolatedInstall
  alias Minga.Extension.Instance.Source
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.Supervisor, as: ExtSupervisor
  alias Minga.Test.HexInstallReport

  @moduletag timeout: 300_000

  @sdk_path Path.expand("../../../sdk", __DIR__)

  # ExUnit's tmp_dir lives under the project directory, which has no symlinked components, so
  # the installer's resolved paths compare equal to it.
  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    %{root: root, install_dir: Path.join(root, "install")}
  end

  test "builds and records a Hex package that stays admitted until Minga restarts",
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
        def init(_config) do
          with :ok <- MingaEditor.Extension.Sidebar.register({:extension, name()},
                 id: "hex-modern",
                 display_name: "Hex modern",
                 action_handler: {__MODULE__, :action}
               ) do
            {:ok, %{}}
          end
        end

        def action(state, _id, _context), do: state
      end
      """)

    host_extension_beam = :code.which(Minga.Extension)
    deps = [{app, ">= 0.0.0", path: package}]

    assert {:ok, ebins} = HexIsolatedInstall.install(deps, [app], install_dir: install_dir)
    on_exit(fn -> Enum.each(ebins, &Code.delete_path/1) end)

    assert [first] = Enum.filter(ebins, &String.ends_with?(&1, "/#{app}/ebin"))

    assert {:ok, "~> 0.3.0"} = HexIsolatedInstall.installed_sdk_requirement(app)

    assert Enum.all?(ebins, &String.starts_with?(&1, install_dir <> "/"))
    assert HexIsolatedInstall.installed?(deps, [app], install_dir: install_dir)

    # The SDK detects the host modules on the child's code path and compiles no stubs.
    assert [sdk_ebin] =
             Path.wildcard(
               Path.join(install_dir, "generations/*/*/*/_build/*/lib/minga_sdk/ebin")
             )

    assert Path.wildcard(Path.join(sdk_ebin, "*.beam")) == []
    assert :code.which(Minga.Extension) == host_extension_beam

    # Version selection must keep the admitted build even before the application starts.
    refute List.keymember?(Application.started_applications(), app, 0)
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

    admission = start_admission()
    entry = %Entry{source: {:hex, %{package: "#{app}", version: nil, app: app}}}
    assert {:ok, artifact} = Source.prepare(app, entry, artifact_admission: admission)
    assert artifact.module == module
    assert artifact.sidebar_policy == :unrestricted
    assert List.to_string(:code.which(module)) =~ first

    registry = :"hex_probe_registry_#{suffix}"
    roots = :"hex_probe_roots_#{suffix}"
    start_supervised!({ExtRegistry, name: registry})
    {:ok, _root} = ExtSupervisor.start_link(name: roots)
    lease = start_supervised!({CodeLease, name: nil})
    assert :ok = ExtRegistry.register_hex(registry, app, Atom.to_string(app), app: app)
    assert {:ok, declaration} = ExtRegistry.get(registry, app)

    opts = [artifact_admission: admission, code_lease: lease, publication_owner: :editorless]
    assert {:ok, runtime} = ExtSupervisor.start_extension(roots, registry, app, declaration, opts)
    assert Process.alive?(runtime)
    assert :ok = ExtSupervisor.stop_extension(roots, registry, app, declaration, opts)
  end

  test "reads a computed SDK dependency only from the matching admitted build", %{
    root: root,
    install_dir: install_dir
  } do
    app = :"hex_iso_sdk_#{System.unique_integer([:positive])}"

    package =
      write_package(root, app, "defmodule #{Macro.camelize(Atom.to_string(app))}, do: nil")

    deps = [{app, ">= 0.0.0", path: package}]

    assert {:ok, ebins} = HexIsolatedInstall.install(deps, [app], install_dir: install_dir)
    on_exit(fn -> Enum.each(ebins, &Code.delete_path/1) end)

    assert [ebin] = Enum.filter(ebins, &String.ends_with?(&1, "/#{app}/ebin"))
    project = ebin |> Path.split() |> Enum.drop(-5) |> Path.join()
    admitted = Path.join(project, ".minga-admitted.json")
    record = admitted |> File.read!() |> JSON.decode!()
    name = Atom.to_string(app)

    # The dependency was evaluated by Mix, not read from the package's now-mutable manifest.
    File.rm!(Path.join(package, "mix.exs"))
    assert {:ok, "~> 0.3.0"} = HexIsolatedInstall.installed_sdk_requirement(app)

    for {field, value, error} <- [
          {"requirement", "~> 99.0", "requires minga_sdk ~> 99.0"},
          {"requirement", "not a version", "declares invalid minga_sdk requirement"},
          {"version", "9.9.9", "no SDK metadata for the selected build"},
          {"ebin", Path.join(project, "other/ebin"), "no SDK metadata for the selected build"}
        ] do
      changed = put_in(record, ["sdk_requirements", name, field], value)
      File.write!(admitted, JSON.encode!(changed))
      assert {:error, message} = HexIsolatedInstall.installed_sdk_requirement(app)
      assert message =~ error
    end

    without_sdk = put_in(record, ["sdk_requirements", name, "requirement"], nil)
    File.write!(admitted, JSON.encode!(without_sdk))
    assert {:ok, nil} = HexIsolatedInstall.installed_sdk_requirement(app)
  end

  test "retains a computed SDK declaration pruned from the production graph", %{
    root: root,
    install_dir: install_dir
  } do
    app = :"hex_iso_authoring_sdk_#{System.unique_integer([:positive])}"
    mod = Macro.camelize(Atom.to_string(app))

    package =
      write_package(root, app, "defmodule #{mod}, do: nil", only: [:dev, :test])

    deps = [{app, ">= 0.0.0", path: package}]

    assert {:ok, ebins} = HexIsolatedInstall.install(deps, [app], install_dir: install_dir)
    on_exit(fn -> Enum.each(ebins, &Code.delete_path/1) end)

    refute Enum.any?(ebins, &String.ends_with?(&1, "/minga_sdk/ebin"))
    assert {:ok, "~> 0.3.0"} = HexIsolatedInstall.installed_sdk_requirement(app)
  end

  test "a same-version staged generation cannot replace a resident lazy module", %{
    root: root,
    install_dir: install_dir
  } do
    app = :"hex_iso_lazy_#{System.unique_integer([:positive])}"
    mod = Module.concat([Macro.camelize(Atom.to_string(app))])
    source = fn value -> "defmodule #{inspect(mod)}, do: def(value, do: #{inspect(value)})" end
    package = write_package(root, app, source.(:first))
    deps = [{app, ">= 0.0.0", path: package}]

    assert {:ok, paths} = HexIsolatedInstall.install(deps, [app], install_dir: install_dir)
    on_exit(fn -> Enum.each(paths, &Code.delete_path/1) end)
    assert [old] = Enum.filter(paths, &String.ends_with?(&1, "/#{app}/ebin"))
    refute :code.is_loaded(mod)

    write_package(root, app, source.(:second))

    assert {:ok, staged} =
             HexIsolatedInstall.install(deps, [app],
               install_dir: install_dir,
               stage_only: true,
               force: true
             )

    assert [new] = Enum.filter(staged, &String.ends_with?(&1, "/#{app}/ebin"))
    refute new == old
    assert File.dir?(old) and File.dir?(new)
    assert HexIsolatedInstall.installed?(deps, [app], install_dir: install_dir)
    assert {:ok, []} = HexIsolatedInstall.admit_cached(deps, [app], install_dir: install_dir)

    refute :code.is_loaded(mod)
    assert :first == mod.value()
    assert {:ok, "~> 0.3.0"} = HexIsolatedInstall.installed_sdk_requirement(app)
  end

  test "refuses a reported build that would shadow a host module and adds no code path", %{
    root: root
  } do
    install_dir = Path.join(root, ~s(install with 'single' and "double" quotes))
    app = :"hex_iso_shadow_#{System.unique_integer([:positive])}"
    deps = [{app, ">= 0.0.0", hex: Atom.to_string(app)}]
    project_dir = HexIsolatedInstall.project_dir(install_dir, deps)
    ebin = Path.join([project_dir, "_build", "dev", "lib", Atom.to_string(app), "ebin"])
    File.mkdir_p!(ebin)
    File.write!(Path.join(ebin, "Elixir.Minga.UserPaths.beam"), "")
    on_exit(fn -> Code.delete_path(ebin) end)
    host_beam = :code.which(Minga.UserPaths)

    assert {:error, message} =
             HexIsolatedInstall.install(deps, [app],
               install_dir: install_dir,
               executable:
                 HexInstallReport.executable(
                   root,
                   %{"status" => "ok", "ebin_paths" => [ebin]},
                   install_dir
                 )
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

  defp copy_ebin(source, install_dir, app, build) do
    target = Path.join([install_dir, "fixture", build, "_build", "prod", "lib", "#{app}", "ebin"])
    File.mkdir_p!(Path.dirname(target))
    File.cp_r!(source, target)
    target
  end

  defp write_package(root, app, source, sdk_opts \\ []) do
    dir = Path.join(root, Atom.to_string(app))
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule #{Macro.camelize(Atom.to_string(app))}.MixProject do
      use Mix.Project

      @sdk_requirement "~> 0.3.0"

      def project do
        [app: #{inspect(app)}, version: "0.1.0", deps: [{:minga_sdk, @sdk_requirement, #{inspect([{:path, @sdk_path} | sdk_opts])}}]]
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
