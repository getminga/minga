Code.require_file(Path.expand("../../mix/release_erts.ex", __DIR__))
Code.require_file(Path.expand("../../mix/tasks/release.headless.ex", __DIR__))

defmodule Minga.ReleaseTest do
  # Source collection opens an OS port for a standalone SDK Mix build.
  use ExUnit.Case, async: false

  alias Minga.Help.Reference

  @moduletag :tmp_dir
  @native_artifacts ~w(minga-mcp minga-parser minga-hook-runner minga-shell-output-reader minga-lsp-guard minga-run minga-atomic-save minga-read-file minga-prepare-image)
  @resources ~w(queries/elixir/highlights.scm tree_sitter/parser.h tutor.txt)

  setup %{tmp_dir: external_dir} do
    dir = Path.join([Mix.Project.build_path(), "release-tests", Path.basename(external_dir)])
    on_exit(fn -> File.rm_rf!(dir) end)
    %{tmp_dir: dir, external_dir: external_dir}
  end

  setup_all do
    [host, sdk] = Minga.Test.HelpArtifacts.sources()
    ebin = host.ebin

    sdk_host_beams =
      for sdk_beam <- sdk.modules,
          host_beam = Path.join(ebin, Path.basename(sdk_beam)),
          File.regular?(host_beam),
          do: host_beam

    %{help_beams: Enum.uniq(host.modules ++ sdk_host_beams)}
  end

  for name <- [:minga, :minga_macos] do
    @release_name name

    test "#{name} refuses shared output paths without deleting their contents", %{
      external_dir: dir
    } do
      release = %{release(@release_name, dir) | path: dir}
      files = Enum.map(~w(bin/tool lib/other-1.0/data), &write_file(dir, &1))

      assert_raise Mix.Error, ~r/Release output must be inside/, fn ->
        before_assemble(release)
      end

      for file <- files, do: assert(File.read!(file) == "runtime asset")
    end

    test "#{name} starts assembly without previous runtime or application versions", %{
      tmp_dir: dir
    } do
      release = release(@release_name, dir)

      stale =
        ~w(erts-old/bin/beam.smp lib/minga-old/priv/minga-parser lib/removed-1/ebin/old.beam releases/old/start.boot lib/minga-1.0.0/priv/help-reference.json lib/minga-1.0.0/help-reference.sha256 lib/minga-1.0.0/help-reference.inventory.json)

      Enum.each(stale, &write_file(release.path, &1))

      stale_receipt =
        write_file(Path.dirname(release.path), "#{@release_name}.help-inventory.sha256")

      source = write_file(dir, "source/priv/minga-test-harness")
      unrelated = write_file(release.path, "notes.txt")

      before_assemble(release)

      for path <- stale, do: refute(File.exists?(Path.join(release.path, path)))
      refute File.exists?(stale_receipt)
      assert File.read!(source) == "runtime asset"
      assert File.read!(unrelated) == "runtime asset"
    end

    test "#{name} ships runtime assets without development leftovers", %{
      tmp_dir: dir,
      help_beams: beams
    } do
      release = assembled_release(@release_name, dir, beams)
      priv = Path.join(release.path, "lib/minga-1.0.0/priv")

      leftovers =
        ~w(minga-test-harness minga-renderer minga-renderer-go minga-renderer-gui minga-renderer-gtk scratch/output.dSYM/Contents/debug extensions/example/extension.ex)

      Enum.each(leftovers, &write_file(priv, &1))
      watcher_priv = Path.join(release.path, "lib/file_system-1.1.1/priv")
      windows_watcher = write_file(watcher_priv, "inotifywait.exe")
      macos_watcher = write_file(watcher_priv, "mac_listener")

      assert after_assemble(@release_name).(release) == release
      assert verify_reference(@release_name).(release) == release

      for path <- @native_artifacts ++ @resources do
        assert File.read!(Path.join(priv, path)) == "runtime asset"
      end

      for path <- leftovers, do: refute(File.exists?(Path.join(priv, path)))
      refute File.exists?(windows_watcher)
      assert File.read!(macos_watcher) == "runtime asset"

      {reference_path, receipt_path, inventory_path} = reference_paths(release)
      bytes = File.read!(reference_path)
      receipt = File.read!(receipt_path)
      inventory_bytes = File.read!(inventory_path)
      inventory = JSON.decode!(inventory_bytes)
      assert %{"format_version" => 3, "app_version" => "1.0.0"} = payload = JSON.decode!(bytes)
      ebin = Path.join(priv, "../ebin")
      module_names = Enum.map(payload["modules"], & &1["module"])
      assert {:ok, digests} = Reference.module_digests(ebin, module_names)
      assert {:ok, reference} = Reference.validate(payload, "1.0.0", digests, inventory)

      for id <- ["Minga.Extension.Editor.command/3", "MingaEditor.Extension.Picker.open/3"] do
        assert {:ok, %{"context" => "extension", "prerequisite" => prerequisite}} =
                 Reference.lookup(reference, id)

        assert prerequisite == "Restart Minga to install or change extension code"
      end

      assert receipt == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) <> "\n"

      assert File.read!(help_inventory_receipt(release)) ==
               Reference.digest(inventory_bytes) <> "\n"

      refute File.exists?(Path.join(dir, "development-priv/help-reference.json"))
      refute File.exists?(Path.join(dir, "source/help-reference.sha256"))

      for module <- module_names do
        assert {:error, :chunk_not_found} =
                 Code.fetch_docs(Path.join(ebin, "Elixir.#{module}.beam"))
      end

      rebuilt = assembled_release(@release_name, dir, beams)
      assert after_assemble(@release_name).(rebuilt) == rebuilt
      assert verify_reference(@release_name).(rebuilt) == rebuilt
      assert File.read!(reference_path) == bytes
      assert File.read!(receipt_path) == receipt
      assert File.read!(inventory_path) == inventory_bytes
    end

    test "#{name} refuses an older Help reference and receipt for code-identical modules", %{
      tmp_dir: dir,
      help_beams: beams
    } do
      release = assembled_release(@release_name, dir, beams)
      assert after_assemble(@release_name).(release) == release
      {reference_path, receipt_path, _inventory_path} = reference_paths(release)
      old_bytes = File.read!(reference_path)
      old_receipt = File.read!(receipt_path)

      update_command_docs!(config_beam(release))
      assert after_assemble(@release_name).(release) == release
      assert verify_reference(@release_name).(release) == release

      new_bytes = File.read!(reference_path)
      assert new_bytes =~ "Updated nonblank lines:"
      refute new_bytes == old_bytes
      assert JSON.decode!(old_bytes)["modules"] == JSON.decode!(new_bytes)["modules"]

      File.write!(reference_path, old_bytes)
      File.write!(receipt_path, old_receipt)

      assert_raise Mix.Error, ~r/Packaged Help reference differs from the unstripped build/, fn ->
        verify_reference(@release_name).(release)
      end
    end

    test "#{name} reports missing public entries even when all packaged receipts were updated", %{
      tmp_dir: dir,
      help_beams: beams
    } do
      release = assembled_release(@release_name, dir, beams)
      assert after_assemble(@release_name).(release) == release
      {reference_path, receipt_path, inventory_path} = reference_paths(release)
      ids = ["guide:minga/reference", "MingaEditor.Extension.Sidebar.register/2"]

      payload = reference_path |> File.read!() |> JSON.decode!()
      bytes = payload |> remove_entries!(ids) |> JSON.encode!()
      digest = Reference.digest(bytes)

      inventory = inventory_path |> File.read!() |> JSON.decode!()
      forged = inventory |> remove_entries!(ids) |> Map.put("sha256", digest)

      File.write!(reference_path, bytes)
      File.write!(receipt_path, digest <> "\n")
      File.write!(inventory_path, JSON.encode!(forged))

      error = assert_raise Mix.Error, fn -> verify_reference(@release_name).(release) end
      for id <- ids, do: assert(Exception.message(error) =~ id)
      refute File.exists?(help_inventory_receipt(release))
    end

    test "#{name} rejects missing current native artifacts even when an old version has them", %{
      tmp_dir: dir
    } do
      release = release(@release_name, dir)
      current_priv = Path.join(release.path, "lib/minga-1.0.0/priv")
      old_priv = Path.join(release.path, "lib/minga-0.9.0/priv")
      Enum.each(@native_artifacts, &write_file(old_priv, &1))
      Enum.each(@native_artifacts -- ["minga-parser"], &write_file(current_priv, &1))

      assert_raise Mix.Error, ~r/Missing native release artifacts: minga-parser/, fn ->
        after_assemble(@release_name).(release)
      end
    end
  end

  defp release(name, dir) do
    %Mix.Release{
      name: name,
      path: Path.join([dir, "[release]", Atom.to_string(name)]),
      version: "1.0.0",
      erts_source: Path.join(dir, "qualified-otp/erts-17.1.1"),
      options: [strip_beams: true],
      applications: %{
        minga: [vsn: ~c"1.0.0", path: Path.join(dir, "source")],
        file_system: [vsn: ~c"1.1.1", path: Path.join(dir, "file_system")]
      }
    }
  end

  defp assembled_release(name, dir, beams) do
    release = release(name, dir)
    source_dir = release.applications.minga[:path]
    source_priv = Path.join(dir, "development-priv")
    ebin = Path.join(source_dir, "ebin")

    File.mkdir_p!(ebin)

    for beam <- beams do
      File.cp!(beam, Path.join(ebin, Path.basename(beam)))
    end

    Enum.each(@native_artifacts ++ @resources, &write_file(source_priv, &1))

    if not File.exists?(Path.join(source_dir, "priv")) do
      File.ln_s!(source_priv, Path.join(source_dir, "priv"))
    end

    before_assemble(release)
    assert Mix.Release.copy_app(release, :minga)
    release
  end

  defp config_beam(release) do
    Path.join(release.applications.minga[:path], "ebin/Elixir.Minga.Config.beam")
  end

  defp reference_paths(release) do
    dir = Path.join(release.path, "lib/minga-1.0.0")

    {Path.join(dir, "priv/help-reference.json"), Path.join(dir, "help-reference.sha256"),
     Path.join(dir, "help-reference.inventory.json")}
  end

  defp help_inventory_receipt(release), do: release.path <> ".help-inventory.sha256"

  defp remove_entries!(%{"entries" => entries} = doc, ids) do
    {removed, remaining} = Enum.split_with(entries, &(&1["id"] in ids))
    assert Enum.sort(Enum.map(removed, & &1["id"])) == Enum.sort(ids)
    %{doc | "entries" => remaining}
  end

  defp update_command_docs!(beam) do
    assert {:ok, Minga.Config, chunks} = :beam_lib.all_chunks(File.read!(beam))
    {~c"Docs", docs_chunk} = List.keyfind(chunks, ~c"Docs", 0)

    {:docs_v1, anno, language, format, module_doc, metadata, definitions} =
      :erlang.binary_to_term(docs_chunk)

    definitions =
      Enum.map(definitions, fn
        {{:macro, :command, 3} = key, at, signatures, %{"en" => markdown} = docs, meta} ->
          updated = String.replace(markdown, "Nonblank lines:", "Updated nonblank lines:")
          assert updated != markdown
          {key, at, signatures, %{docs | "en" => updated}, meta}

        definition ->
          definition
      end)

    updated_docs = {:docs_v1, anno, language, format, module_doc, metadata, definitions}

    chunks =
      List.keyreplace(chunks, ~c"Docs", 0, {~c"Docs", :erlang.term_to_binary(updated_docs)})

    assert {:ok, updated_beam} = :beam_lib.build_module(chunks)
    File.write!(beam, updated_beam)
  end

  defp steps(name), do: Minga.MixProject.project()[:releases][name][:steps]

  defp before_assemble(release) do
    release.name
    |> steps()
    |> Enum.take_while(&(&1 != :assemble))
    |> Enum.reduce(release, fn step, release -> step.(release) end)
  end

  defp after_assemble(name) do
    [_assemble, step | _] = Enum.drop_while(steps(name), &(&1 != :assemble))
    step
  end

  defp verify_reference(name) do
    case Enum.drop_while(steps(name), &(&1 != :assemble)) do
      [:assemble, _prepare, verify] -> verify
      [:assemble, _prepare, _install_launcher, verify] -> verify
    end
  end

  defp write_file(root, path) do
    path = Path.join(root, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "runtime asset")
    path
  end
end
