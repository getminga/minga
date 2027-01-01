defmodule Minga.Extension.UpdaterTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.Hex
  alias Minga.Extension.HexClient
  alias Minga.Extension.HexIsolatedInstall
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.Updater
  alias Minga.Test.ElixirSubprocess

  setup do
    suffix = System.unique_integer([:positive])
    name = :"updater_test_registry_#{suffix}"
    event_bus = :"updater_test_events_#{suffix}"

    start_supervised!({ExtRegistry, name: name})
    start_supervised!({Minga.Events, name: event_bus})

    {:ok, registry: name, event_bus: event_bus}
  end

  describe "check_all/1 and apply_accepted/2 for Hex extensions" do
    @tag :tmp_dir
    test "check_all/1 broadcasts the verified version of a completed Hex build off the code path",
         %{
           registry: r,
           event_bus: bus,
           tmp_dir: dir
         } do
      Minga.Events.subscribe(:extension_updates_available, registry: bus)
      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", version: "~> 0.3")

      {ebin, _selector} = write_cached_build(r, dir, :minga_snippets, "0.3.0")
      assert {:ok, %{manifest: nil}} = ExtRegistry.get(r, :minga_snippets)
      assert {:error, :bad_name} = :code.lib_dir(:minga_snippets)
      assert Application.spec(:minga_snippets) == nil

      hex_checker = fn "minga_snippets", "0.3.0", "~> 0.3", _opts ->
        {:ok, %{latest_version: "0.3.2"}}
      end

      assert :ok =
               Updater.check_all(
                 registry: r,
                 event_bus: bus,
                 install_dir: dir,
                 hex_checker: hex_checker
               )

      assert_receive {:minga_event, :extension_updates_available,
                      %Minga.Extension.UpdatesAvailableEvent{
                        updates: [
                          %{
                            name: :minga_snippets,
                            source_type: :hex,
                            old_ref: "0.3.0",
                            new_ref: "0.3.2",
                            pinned: false
                          }
                        ]
                      }}

      refute String.to_charlist(ebin) in :code.get_path()
      assert Application.spec(:minga_snippets) == nil
    end

    @tag :tmp_dir
    test "check_single/2 finds an already-current extension in the shared Hex build", %{
      registry: r,
      event_bus: bus,
      tmp_dir: dir
    } do
      Minga.Events.subscribe(:extension_updates_available, registry: bus)
      Minga.Events.subscribe(:log_message, registry: bus)
      ExtRegistry.register_hex(r, :current_extension, "current_package", app: :current_app)
      ExtRegistry.register_hex(r, :another_extension, "another_extension", [])

      write_cached_build(r, dir, :current_app, "0.3.2")

      plug = fn conn ->
        assert conn.request_path == "/api/packages/current_package"
        Req.Test.json(conn, %{"releases" => [%{"version" => "0.3.2", "requirements" => %{}}]})
      end

      hex_checker = fn "current_package", "0.3.2", nil, opts ->
        HexClient.latest_compatible("current_package", "0.3.2", nil, opts)
      end

      assert :ok =
               Updater.check_single(:current_extension,
                 registry: r,
                 event_bus: bus,
                 install_dir: dir,
                 hex_checker: hex_checker,
                 plug: plug
               )

      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{
                        text: "current_extension: already up to date.",
                        level: :info
                      }}

      refute_received {:minga_event, :extension_updates_available, _event}
    end

    @tag :tmp_dir
    test "check_all/1 reports that the installed version cannot be verified without a selected build",
         %{
           registry: r,
           event_bus: bus,
           tmp_dir: dir
         } do
      Minga.Events.subscribe(:extension_updates_available, registry: bus)
      Minga.Events.subscribe(:log_message, registry: bus)
      ExtRegistry.register_hex(r, :unverified_extension, "unverified_extension", version: "1.0.0")

      {_ebin, selector} = write_cached_build(r, dir, :unverified_extension, "1.0.0")
      File.rm!(selector)

      assert :ok =
               Updater.check_all(
                 registry: r,
                 event_bus: bus,
                 install_dir: dir,
                 hex_checker: fn _package, _installed, _constraint, _opts ->
                   flunk("must verify the installed version before checking for an upgrade")
                 end
               )

      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{
                        text:
                          "Extension update check failed: unverified_extension: could not verify the installed Hex version",
                        level: :warning
                      }}

      refute_received {:minga_event, :extension_updates_available, _event}
    end

    @tag :tmp_dir
    test "an invalid selected application file does not block another Hex update", %{
      registry: registry,
      tmp_dir: dir
    } do
      ExtRegistry.register_hex(registry, :invalid_app, "invalid_app", [])
      ExtRegistry.register_hex(registry, :valid_app, "valid_app", [])

      {%{invalid_app: invalid_ebin}, _selector} =
        write_cached_build(registry, dir, invalid_app: "0.1.0", valid_app: "0.1.0")

      File.write!(
        Path.join(invalid_ebin, "invalid_app.app"),
        "{application,invalid_app,[{description,\"Invalid properties\"}|invalid_tail]}."
      )

      hex_checker = fn "valid_app", "0.1.0", nil, _opts ->
        {:ok, %{latest_version: "0.2.0"}}
      end

      assert %{
               updates: [%{name: :valid_app, old_ref: "0.1.0", new_ref: "0.2.0"}],
               errors: [invalid_app: "could not verify the installed Hex version"]
             } =
               Updater.check_updates(ExtRegistry.all(registry),
                 install_dir: dir,
                 hex_checker: hex_checker
               )
    end

    @tag :tmp_dir
    test "a resident or loaded Hex application keeps its version after a newer build is staged",
         %{
           registry: r,
           tmp_dir: dir
         } do
      ExtRegistry.register_hex(r, :staged_extension, "staged_extension", [])

      {staged_ebin, _selector} = write_cached_build(r, dir, :staged_extension, "0.2.0")
      resident_ebin = Path.join([dir, "resident", "staged_extension", "ebin"])
      write_app(resident_ebin, :staged_extension, "0.1.0")

      code = """
      alias Minga.Extension.{Entry, Updater}

      [dir, resident_ebin, staged_ebin] = System.argv()
      app = :staged_extension
      entries = [{app, Entry.from_hex("staged_extension", app, [])}]
      opts = [
        install_dir: dir,
        hex_checker: fn "staged_extension", "0.1.0", nil, _opts ->
          {:ok, %{latest_version: "0.2.0"}}
        end
      ]

      {:error, :bad_name} = :code.lib_dir(app)
      true = Code.append_path(resident_ebin)
      nil = Application.spec(app, :vsn)
      %{updates: [%{old_ref: "0.1.0", new_ref: "0.2.0"}], errors: []} = Updater.check_updates(entries, opts)

      :ok = Application.load(app)
      ~c"0.1.0" = Application.spec(app, :vsn)
      malformed = ~S({application,staged_extension,[{description,"Invalid properties"}|invalid_tail]}.)
      File.write!(Path.join(staged_ebin, "staged_extension.app"), malformed)
      %{updates: [%{old_ref: "0.1.0", new_ref: "0.2.0"}], errors: []} = Updater.check_updates(entries, opts)
      false = String.to_charlist(staged_ebin) in :code.get_path()
      """

      assert {"", 0} =
               ElixirSubprocess.eval(code, [dir, resident_ebin, staged_ebin],
                 stderr_to_stdout: true
               )
    end

    @tag :tmp_dir
    test "check_all/1 does not report up to date when Hex check fails", %{
      registry: r,
      event_bus: bus,
      tmp_dir: dir
    } do
      Minga.Events.subscribe(:log_message, registry: bus)
      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", [])

      write_cached_build(r, dir, :minga_snippets, "0.3.0")
      hex_checker = fn _pkg, _installed, _req, _opts -> {:error, "timeout"} end

      assert :ok =
               Updater.check_all(
                 registry: r,
                 event_bus: bus,
                 install_dir: dir,
                 hex_checker: hex_checker
               )

      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{
                        text: "Extension update check failed: minga_snippets: timeout",
                        level: :warning
                      }}
    end

    test "apply_accepted/2 stages accepted Hex updates and broadcasts restart required", %{
      registry: r,
      event_bus: bus
    } do
      Minga.Events.subscribe(:extension_restart_required, registry: bus)
      Minga.Events.subscribe(:log_message, registry: bus)

      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", version: "~> 0.3")

      ms = %Minga.Mode.ExtensionConfirmState{
        updates: [
          %{
            name: :minga_snippets,
            source_type: :hex,
            old_ref: "0.3.0",
            new_ref: "0.3.2",
            commit_count: 0,
            branch: nil,
            pinned: false
          }
        ],
        accepted: [0]
      }

      reinstaller = fn _reg, _opts -> :ok end

      assert :ok =
               Updater.apply_accepted(ms,
                 registry: r,
                 event_bus: bus,
                 hex_reinstaller: reinstaller
               )

      assert_receive {:minga_event, :extension_restart_required,
                      %Minga.Events.ExtensionRestartRequiredEvent{
                        extension: :minga_snippets,
                        reason: :updated,
                        old_ref: "0.3.0",
                        new_ref: "0.3.2"
                      }}

      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{
                        text: msg,
                        level: :info
                      }}

      assert msg =~ "minga_snippets: staged 0.3.0 -> 0.3.2; restart Minga to activate"
    end
  end

  defp write_cached_build(registry, dir, app, version) do
    {%{^app => ebin}, selector} = write_cached_build(registry, dir, [{app, version}])
    {ebin, selector}
  end

  defp write_cached_build(registry, dir, versions) do
    deps = [Hex.sdk_dep() | Hex.collect_hex_deps(registry)]
    generation = "fixture_selected"
    selected = Path.join([dir, "generations", generation])
    project = HexIsolatedInstall.project_dir(selected, deps)

    ebins =
      Map.new(versions, fn {app, version} ->
        ebin = Path.join([project, "_build", "dev", "lib", Atom.to_string(app), "ebin"])
        write_app(ebin, app, version)
        {app, ebin}
      end)

    requirements =
      Map.new(versions, fn {app, version} ->
        {Atom.to_string(app),
         %{"ebin" => Map.fetch!(ebins, app), "version" => version, "requirement" => nil}}
      end)

    record = %{"ebins" => Map.values(ebins), "sdk_requirements" => requirements}
    File.write!(Path.join(project, ".minga-admitted.json"), JSON.encode!(record))
    selector = Path.join(HexIsolatedInstall.project_dir(dir, deps), ".minga-admitted.json")
    File.mkdir_p!(Path.dirname(selector))
    File.write!(selector, JSON.encode!(%{"generation" => generation}))
    {ebins, selector}
  end

  defp write_app(ebin, app, version) do
    File.mkdir_p!(ebin)
    properties = [vsn: String.to_charlist(version), modules: [], applications: [:kernel, :stdlib]]

    File.write!(
      Path.join(ebin, "#{app}.app"),
      :io_lib.format("~tp.~n", [{:application, app, properties}])
    )
  end
end
