defmodule Minga.RenderModel.GuardrailsTest do
  use ExUnit.Case, async: true

  @repo_root Path.expand("../../..", __DIR__)
  @ui_model_root Path.join(@repo_root, "lib/minga/render_model/ui")
  @editor_render_model_root Path.join(@repo_root, "lib/minga_editor/render_model")
  @frame_intent_path Path.join(@repo_root, "lib/minga_editor/render_pipeline/frame_intent.ex")
  @lib_root Path.join(@repo_root, "lib")
  @caches_path Path.join(@repo_root, "lib/minga/frontend/adapter/gui/caches.ex")
  @purity_baseline_path Path.join(@repo_root, "test/fixtures/render_model/purity_baseline.tsv")

  @legacy_preencoded_ui_models MapSet.new([])

  @legacy_protocol_gui_builder_files MapSet.new([])

  @category1_table_owners %{
    MingaAgent.SessionCatalog => MingaAgent.SessionCatalog,
    Minga.Session.ReviewIndex => Minga.Session.ReviewIndex,
    Minga.Diagnostics => Minga.Diagnostics,
    :"Elixir.Minga.Diagnostics_ets" => Minga.Diagnostics,
    :"Elixir.Minga.Diagnostics_ets_uri_idx" => Minga.Diagnostics,
    :"Elixir.Minga.Diagnostics_ets_published" => Minga.Diagnostics,
    :"Elixir.Minga.Diagnostics_ets_lines" => Minga.Diagnostics,
    :"Elixir.Minga.Diagnostics_ets_version" => Minga.Diagnostics,
    Minga.Git.Tracker => Minga.Git.Tracker,
    Minga.Git.Tracker.Registry => Minga.Git.Tracker,
    Minga.Extension.Badge => Minga.Extension.Badge,
    Minga.Extension.Badge.Tabs => Minga.Extension.Badge,
    Minga.Extension.BackgroundInstall => Minga.Extension.BackgroundInstall,
    Minga.Tool.Manager => Minga.Tool.Manager,
    MingaAgent.ModelCatalog => MingaAgent.ModelCatalog
  }

  # Shrink-only baseline for pre-existing direct ETS writes outside Category 1 owners.
  # Format: MapSet.new([{"lib/path.ex", MyModule, TableName, :insert}])
  @legacy_category1_ets_writes MapSet.new([])

  @ets_write_functions [
    :insert,
    :insert_new,
    :delete,
    :delete_object,
    :delete_all_objects,
    :match_delete,
    :select_delete,
    :update_counter,
    :update_element,
    :take
  ]

  @category2_legacy_fp_fields %{
    file_tree: :last_file_tree_fp,
    picker: :last_picker_fp,
    empty_state: :last_empty_state_fp,
    tasks_drawer: :last_tasks_drawer_fp,
    sessions_sidebar: :last_sessions_sidebar_fp,
    structured_lists: :last_structured_lists_fp,
    diagnostics: :last_diagnostics_fp,
    quickfix: :last_quickfix_fp,
    output: :last_output_fp,
    install_output: :last_install_output_fp,
    extensions: :last_extensions_fp,
    tools: :last_tools_fp,
    observatory: :last_observatory_fp,
    edit_timeline: :last_edit_timeline_fp,
    extension_sidebars: :last_extension_sidebars_fp
  }

  # Add each Category 2 surface atom here as it moves to revision-gated dedup to forbid keeping last_*_fp.
  @revision_gated_category2_surfaces MapSet.new([
                                       :file_tree,
                                       :picker,
                                       :empty_state,
                                       :tasks_drawer,
                                       :sessions_sidebar,
                                       :structured_lists,
                                       :diagnostics,
                                       :quickfix,
                                       :output,
                                       :install_output,
                                       :extensions,
                                       :tools,
                                       :observatory,
                                       :edit_timeline,
                                       :extension_sidebars
                                     ])

  @skip_local_forms MapSet.new([
                      :|>,
                      :def,
                      :defp,
                      :defmacro,
                      :defmacrop,
                      :if,
                      :unless,
                      :case,
                      :cond,
                      :with,
                      :for,
                      :fn,
                      :try,
                      :receive,
                      :send,
                      :raise,
                      :throw,
                      :quote,
                      :unquote,
                      :unquote_splicing,
                      :alias,
                      :import,
                      :require,
                      :use,
                      :__aliases__,
                      :{},
                      :%{},
                      :%,
                      :"::",
                      :=,
                      :==,
                      :!=,
                      :===,
                      :!==,
                      :<,
                      :>,
                      :<=,
                      :>=,
                      :+,
                      :-,
                      :*,
                      :/,
                      :++,
                      :--,
                      :<>,
                      :and,
                      :or,
                      :not,
                      :&&,
                      :||,
                      :!,
                      :in,
                      :.,
                      :->,
                      :when,
                      :&,
                      :|,
                      :<<>>,
                      :elem,
                      :tuple_size,
                      :map_size,
                      :length,
                      :hd,
                      :tl,
                      :is_atom,
                      :is_binary,
                      :is_boolean,
                      :is_float,
                      :is_function,
                      :is_integer,
                      :is_list,
                      :is_map,
                      :is_nil,
                      :is_number,
                      :is_pid,
                      :is_port,
                      :is_reference,
                      :is_tuple,
                      :is_struct,
                      :is_map_key,
                      :div,
                      :rem,
                      :abs,
                      :min,
                      :max,
                      :node,
                      :self,
                      :to_string,
                      :inspect,
                      :exit,
                      :reraise,
                      :__MODULE__,
                      :__ENV__,
                      :__DIR__,
                      :__CALLER__,
                      :__STACKTRACE__,
                      :catch,
                      :after,
                      :else,
                      :rescue,
                      :do
                    ])

  setup_all do
    files =
      [@lib_root, "**", "*.ex"]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.sort()

    scanned = Enum.flat_map(files, &scan_module_file/1)
    {:ok, %{scanned_modules: scanned}}
  end

  test "only tracked legacy UI render models carry protocol payload fields" do
    violations = payload_field_violations()

    untracked =
      Enum.reject(violations, fn violation ->
        MapSet.member?(@legacy_preencoded_ui_models, violation.component)
      end)

    assert untracked == [], """
    New Minga.RenderModel.UI structs must be semantic models, not wrappers around protocol command binaries.

    Move encoding into Minga.Frontend.Adapter.GUI, or migrate the component deliberately and update the remediation allowlist in this test.

    Untracked protocol payload fields:
    #{format_payload_violations(untracked)}
    """

    stale =
      stale_allowlist_entries(@legacy_preencoded_ui_models, Enum.map(violations, & &1.component))

    assert stale == [], """
    These legacy pre-encoded UI model allowlist entries no longer define protocol payload fields.

    Remove them from @legacy_preencoded_ui_models so the guardrail records the remaining debt accurately:
    #{format_entries(stale)}
    """
  end

  test "only tracked legacy render model builders reference the editor GUI protocol" do
    reference_files = protocol_gui_reference_files()

    untracked =
      Enum.reject(reference_files, fn path ->
        MapSet.member?(@legacy_protocol_gui_builder_files, path)
      end)

    assert untracked == [], """
    New files under lib/minga_editor/render_model must not depend on MingaEditor.Frontend.Protocol.GUI.

    Builders should produce semantic render models. Core GUI adapter encoders should own protocol bytes.

    Untracked Protocol.GUI references:
    #{format_entries(untracked)}
    """

    stale = stale_allowlist_entries(@legacy_protocol_gui_builder_files, reference_files)

    assert stale == [], """
    These legacy Protocol.GUI builder allowlist entries no longer reference MingaEditor.Frontend.Protocol.GUI.

    Remove them from @legacy_protocol_gui_builder_files so the guardrail records the remaining debt accurately:
    #{format_entries(stale)}
    """
  end

  test "resolves literal module attributes in defstruct payload fields" do
    path =
      write_guardrail_fixture("""
      defmodule Minga.RenderModel.UI.GuardrailFixture do
        @fields [:encoded, :selection_encoded]
        defstruct @fields
      end
      """)

    fields =
      path
      |> payload_field_violations_for_file()
      |> Enum.map(& &1.field)
      |> Enum.sort_by(&Atom.to_string/1)

    assert fields == [:encoded, :selection_encoded]
  end

  test "detects grouped GUI aliases in render model builders" do
    path =
      write_guardrail_fixture("""
      defmodule MingaEditor.RenderModel.UI.GuardrailFixture do
        alias MingaEditor.Frontend.Protocol.{GUI}

        def render(text), do: GUI.encode_clipboard_write(text)
      end
      """)

    assert protocol_gui_reference_file?(path)
  end

  test "detects Protocol.GUI remote calls reached through a parent alias" do
    path =
      write_guardrail_fixture("""
      defmodule MingaEditor.RenderModel.UI.GuardrailFixture do
        alias MingaEditor.Frontend.Protocol

        def render(text), do: Protocol.GUI.encode_clipboard_write(text)
      end
      """)

    assert protocol_gui_reference_file?(path)
  end

  test "detects grouped GUI imports in render model builders" do
    path =
      write_guardrail_fixture("""
      defmodule MingaEditor.RenderModel.UI.GuardrailFixture do
        import MingaEditor.Frontend.Protocol.{GUI}
      end
      """)

    assert protocol_gui_reference_file?(path)
  end

  test "detects standalone fully-qualified GUI references in render model builders" do
    path =
      write_guardrail_fixture("""
      defmodule MingaEditor.RenderModel.UI.GuardrailFixture do
        import MingaEditor.Frontend.Protocol.GUI

        @payload %MingaEditor.Frontend.Protocol.GUI.ExamplePayload{}
        @spec render(MingaEditor.Frontend.Protocol.GUI.ExamplePayload.t()) :: term()
        def render(theme), do: theme
      end
      """)

    assert protocol_gui_reference_file?(path)
  end

  test "only tracked baseline entries make direct or transitive impure calls from FrameIntent or render_model",
       %{scanned_modules: scanned_modules} do
    entry_paths = purity_entry_paths()
    baseline = load_purity_baseline(@purity_baseline_path)
    actual = find_purity_violations(scanned_modules, entry_paths)

    {untracked, stale} = diff_purity_baseline(baseline, actual)

    assert untracked == [], """
    New direct or transitive calls to File.*, :file.*, MingaAgent.SessionStore.*, GenServer.call, or System.os_time are forbidden in FrameIntent and lib/minga_editor/render_model/.

    Move disk I/O, external store reads, GenServer calls, and wall-clock reads out of the render path (see ADR-0013 Decision 8).

    Untracked impure calls:
    #{format_purity_violations(untracked, actual)}
    """

    assert stale == [], """
    These shrink-only baseline entries in test/fixtures/render_model/purity_baseline.tsv no longer occur.

    Remove them so the baseline reflects only the remaining debt:
    #{format_purity_keys(stale)}
    """
  end

  test "only Category 1 store owners write directly to Category 1 ETS tables", %{
    scanned_modules: scanned_modules
  } do
    violations = find_category1_ets_write_violations(scanned_modules, @category1_table_owners)

    untracked =
      Enum.reject(violations, fn violation ->
        MapSet.member?(@legacy_category1_ets_writes, ets_violation_key(violation))
      end)

    assert untracked == [], """
    Category 1 ETS tables must only be written by their single owning module (ADR-0013 Decision 2 and Decision 8).

    Untracked non-owner ETS writes:
    #{format_ets_violations(untracked)}
    """

    stale =
      stale_allowlist_entries(
        @legacy_category1_ets_writes,
        Enum.map(violations, &ets_violation_key/1)
      )

    assert stale == [], """
    These legacy Category 1 ETS write entries no longer occur.

    Remove them from @legacy_category1_ets_writes:
    #{format_entries(Enum.map(stale, &inspect/1))}
    """
  end

  test "revision-gated Category 2 surfaces do not retain legacy last_*_fp fields in Adapter.GUI.Caches" do
    known_surfaces = MapSet.new(Map.keys(@category2_legacy_fp_fields))
    unknown = MapSet.difference(@revision_gated_category2_surfaces, known_surfaces) |> Enum.sort()

    assert unknown == [], """
    Unknown Category 2 surface atoms in @revision_gated_category2_surfaces:
    #{format_entries(Enum.map(unknown, &inspect/1))}
    """

    violations = find_duplicate_dedup_fields(@caches_path, @revision_gated_category2_surfaces)

    assert violations == [], """
    Revision-gated Category 2 surfaces must not retain a legacy last_*_fp hash field in Adapter.GUI.Caches (ADR-0013 Decision 4 and Decision 8).

    Remove the legacy fingerprint field(s):
    #{format_duplicate_dedup_violations(violations)}
    """
  end

  test "purity check catches direct forbidden calls in FrameIntent and render_model fixtures" do
    path =
      write_guardrail_fixture("""
      defmodule MingaEditor.RenderModel.UI.DirectPurityFixture do
        def read_disk(p), do: File.read(p)
        def raw_stat(p), do: :file.read_file_info(p)
        def list_sessions(dir), do: MingaAgent.SessionStore.list(dir)
        def call_proc(pid), do: GenServer.call(pid, :get)
        def now, do: System.os_time(:millisecond)
        def dynamic_read(p), do: apply(File, :read, [p])
        def captured_read, do: &File.read/1
      end
      """)

    violations = find_purity_violations(scan_module_file(path), MapSet.new([path]))
    keys = Map.keys(violations) |> Enum.sort()

    assert keys == [
             {"MingaEditor.RenderModel.UI.DirectPurityFixture.call_proc/1", "GenServer.call/2",
              "GenServer.call/2"},
             {"MingaEditor.RenderModel.UI.DirectPurityFixture.captured_read/0", "File.read/1",
              "File.read/1"},
             {"MingaEditor.RenderModel.UI.DirectPurityFixture.dynamic_read/1", "File.read/1",
              "File.read/1"},
             {"MingaEditor.RenderModel.UI.DirectPurityFixture.list_sessions/1",
              "MingaAgent.SessionStore.list/1", "MingaAgent.SessionStore.list/1"},
             {"MingaEditor.RenderModel.UI.DirectPurityFixture.now/0", "System.os_time/1",
              "System.os_time/1"},
             {"MingaEditor.RenderModel.UI.DirectPurityFixture.raw_stat/1",
              ":file.read_file_info/1", ":file.read_file_info/1"},
             {"MingaEditor.RenderModel.UI.DirectPurityFixture.read_disk/1", "File.read/1",
              "File.read/1"}
           ]
  end

  test "purity check catches aliased, grouped, parent-aliased, imported, and piped forbidden calls" do
    path =
      write_guardrail_fixture("""
      defmodule MingaEditor.RenderModel.UI.AliasPurityFixture do
        alias File, as: F
        alias MingaAgent.{SessionStore}
        alias System
        import GenServer, only: [call: 2]

        def aliased_read(p), do: F.read(p)
        def piped_sessions(dir), do: dir |> SessionStore.list()
        def imported_call(pid), do: call(pid, :ping)
        def clock, do: System.os_time(:second)

        def whole_import_read(p) do
          import File
          read(p)
        end

        def parent_alias(dir) do
          alias MingaAgent
          MingaAgent.SessionStore.list_recoverable(dir)
        end
      end
      """)

    violations = find_purity_violations(scan_module_file(path), MapSet.new([path]))
    keys = Map.keys(violations) |> Enum.sort()

    assert keys == [
             {"MingaEditor.RenderModel.UI.AliasPurityFixture.aliased_read/1", "File.read/1",
              "File.read/1"},
             {"MingaEditor.RenderModel.UI.AliasPurityFixture.clock/0", "System.os_time/1",
              "System.os_time/1"},
             {"MingaEditor.RenderModel.UI.AliasPurityFixture.imported_call/1", "GenServer.call/2",
              "GenServer.call/2"},
             {"MingaEditor.RenderModel.UI.AliasPurityFixture.parent_alias/1",
              "MingaAgent.SessionStore.list_recoverable/1",
              "MingaAgent.SessionStore.list_recoverable/1"},
             {"MingaEditor.RenderModel.UI.AliasPurityFixture.piped_sessions/1",
              "MingaAgent.SessionStore.list/1", "MingaAgent.SessionStore.list/1"},
             {"MingaEditor.RenderModel.UI.AliasPurityFixture.whole_import_read/1", "File.read/1",
              "File.read/1"}
           ]
  end

  test "purity check catches one-hop and multi-hop transitive helper calls without following callback captures" do
    builder_path =
      write_guardrail_fixture("""
      defmodule MingaEditor.RenderModel.UI.TransitiveFixtureBuilder do
        alias MingaEditor.FixtureHelper
        alias MingaEditor.CallbackSpec

        def build(path), do: FixtureHelper.load(path)
        def spec, do: CallbackSpec.descriptor()
      end
      """)

    helper_path =
      write_guardrail_fixture("""
      defmodule MingaEditor.FixtureHelper do
        def load(path), do: read_inner(path)
        defp read_inner(path), do: File.read(path)
        def callback(path), do: File.rm(path)
      end
      """)

    spec_path =
      write_guardrail_fixture("""
      defmodule MingaEditor.CallbackSpec do
        alias MingaEditor.FixtureHelper
        def descriptor, do: %{on_save: &FixtureHelper.callback/1}
      end
      """)

    scanned =
      [builder_path, helper_path, spec_path]
      |> Enum.flat_map(&scan_module_file/1)

    violations = find_purity_violations(scanned, MapSet.new([builder_path]))

    assert Map.keys(violations) == [
             {"MingaEditor.RenderModel.UI.TransitiveFixtureBuilder.build/1",
              "MingaEditor.FixtureHelper.load/1", "File.read/1"}
           ]

    [chain] = Map.values(violations)

    assert chain == [
             {MingaEditor.RenderModel.UI.TransitiveFixtureBuilder, :build, 1},
             {MingaEditor.FixtureHelper, :load, 1},
             {MingaEditor.FixtureHelper, :read_inner, 1},
             {File, :read, 1}
           ]
  end

  test "purity check follows calls across render modules and same-module helpers even when the callee read is baselined" do
    caller_path =
      write_guardrail_fixture("""
      defmodule MingaEditor.RenderPipeline.CallerFixture do
        alias MingaEditor.RenderModel.UI.CalleeFixture

        def capture, do: CalleeFixture.load_sessions()
      end
      """)

    callee_path =
      write_guardrail_fixture("""
      defmodule MingaEditor.RenderModel.UI.CalleeFixture do
        alias MingaAgent.SessionStore

        def fallback_load, do: load_sessions()
        def load_sessions, do: SessionStore.list(nil)
      end
      """)

    scanned = Enum.flat_map([caller_path, callee_path], &scan_module_file/1)
    actual = find_purity_violations(scanned, MapSet.new([caller_path, callee_path]))

    baseline =
      MapSet.new([
        {"MingaEditor.RenderModel.UI.CalleeFixture.load_sessions/0",
         "MingaAgent.SessionStore.list/1", "MingaAgent.SessionStore.list/1"}
      ])

    {untracked, stale} = diff_purity_baseline(baseline, actual)

    assert untracked == [
             {"MingaEditor.RenderModel.UI.CalleeFixture.fallback_load/0",
              "MingaEditor.RenderModel.UI.CalleeFixture.load_sessions/0",
              "MingaAgent.SessionStore.list/1"},
             {"MingaEditor.RenderPipeline.CallerFixture.capture/0",
              "MingaEditor.RenderModel.UI.CalleeFixture.load_sessions/0",
              "MingaAgent.SessionStore.list/1"}
           ]

    assert stale == []
  end

  test "purity baseline diff detects both new violations and stale entries" do
    baseline =
      MapSet.new([
        {"Builder.kept/1", "Helper.kept/1", "File.read/1"},
        {"Builder.fixed/1", "Helper.fixed/1", "System.os_time/1"}
      ])

    actual = %{
      {"Builder.kept/1", "Helper.kept/1", "File.read/1"} => [],
      {"Builder.added/1", "SessionStore.list/1", "MingaAgent.SessionStore.list/1"} => []
    }

    {untracked, stale} = diff_purity_baseline(baseline, actual)

    assert untracked == [
             {"Builder.added/1", "SessionStore.list/1", "MingaAgent.SessionStore.list/1"}
           ]

    assert stale == [{"Builder.fixed/1", "Helper.fixed/1", "System.os_time/1"}]
  end

  test "purity check honors local def shadowing over whole-module import" do
    path =
      write_guardrail_fixture("""
      defmodule MingaEditor.RenderModel.UI.ShadowImportFixture do
        import File
        def call_local(x), do: read(x)
        defp read(x), do: {:ok, x}
      end
      """)

    violations = find_purity_violations(scan_module_file(path), MapSet.new([path]))
    assert violations == %{}
  end

  test "Category 1 ETS ownership check catches non-owner writes across forms and allows the owner" do
    owner_path =
      write_guardrail_fixture("""
      defmodule Minga.Extension.Badge do
        @file_table __MODULE__
        @tab_table Module.concat(__MODULE__, Tabs)

        def write_own(k, v) do
          :ets.insert(@file_table, {k, v})
          :ets.delete(@tab_table, k)
        end
      end
      """)

    rogue_path =
      write_guardrail_fixture("""
      defmodule MingaEditor.RogueBadgeWriter do
        alias Minga.Extension.Badge
        alias Minga.Git.Tracker
        @diag_table :"Elixir.Minga.Diagnostics_ets"

        def write_all do
          :ets.insert(Badge, {:a, 1})
          :ets.insert_new(Minga.Extension.Badge.Tabs, {:b, 2})
          :ets.delete(Tracker.Registry, self())
          :ets.delete_all_objects(Minga.Session.ReviewIndex)
          :ets.match_delete(@diag_table, :_)
          :ets.select_delete(Minga.Tool.Manager, [])
          MingaAgent.SessionCatalog |> :ets.update_counter(:rev, 1)
          :ets.update_element(MingaAgent.ModelCatalog, :k, {2, :v})
          :ets.take(Minga.Extension.Badge, :a)
          Kernel.apply(:ets, :insert, [Minga.Extension.Badge, {:c, 3}])
          apply(:ets, :delete, [Minga.Extension.Badge, :c])
        end
      end
      """)

    scanned =
      [owner_path, rogue_path]
      |> Enum.flat_map(&scan_module_file/1)

    violations = find_category1_ets_write_violations(scanned, @category1_table_owners)
    pairs = Enum.map(violations, fn v -> {v.module, v.table, v.fun} end) |> Enum.sort()

    assert pairs == [
             {MingaEditor.RogueBadgeWriter, :"Elixir.Minga.Diagnostics_ets", :match_delete},
             {MingaEditor.RogueBadgeWriter, Minga.Extension.Badge, :delete},
             {MingaEditor.RogueBadgeWriter, Minga.Extension.Badge, :insert},
             {MingaEditor.RogueBadgeWriter, Minga.Extension.Badge, :insert},
             {MingaEditor.RogueBadgeWriter, Minga.Extension.Badge, :take},
             {MingaEditor.RogueBadgeWriter, Minga.Extension.Badge.Tabs, :insert_new},
             {MingaEditor.RogueBadgeWriter, Minga.Git.Tracker.Registry, :delete},
             {MingaEditor.RogueBadgeWriter, Minga.Session.ReviewIndex, :delete_all_objects},
             {MingaEditor.RogueBadgeWriter, Minga.Tool.Manager, :select_delete},
             {MingaEditor.RogueBadgeWriter, MingaAgent.ModelCatalog, :update_element},
             {MingaEditor.RogueBadgeWriter, MingaAgent.SessionCatalog, :update_counter}
           ]
  end

  test "one-layer dedup check rejects legacy last_*_fp fields on revision-gated Category 2 surfaces" do
    caches_with_legacy =
      write_guardrail_fixture("""
      defmodule Minga.Frontend.Adapter.GUI.Caches do
        defstruct last_file_tree_fp: nil,
                  last_picker_fp: nil,
                  last_empty_state_fp: nil,
                  last_tasks_drawer_fp: nil,
                  last_sessions_sidebar_fp: nil,
                  last_theme_fp: nil
      end
      """)

    assert find_duplicate_dedup_fields(caches_with_legacy, MapSet.new([:file_tree, :picker])) == [
             {:file_tree, :last_file_tree_fp},
             {:picker, :last_picker_fp}
           ]

    assert find_duplicate_dedup_fields(caches_with_legacy, MapSet.new([:sessions_sidebar])) == [
             {:sessions_sidebar, :last_sessions_sidebar_fp}
           ]

    caches_migrated =
      write_guardrail_fixture("""
      defmodule Minga.Frontend.Adapter.GUI.Caches do
        defstruct last_file_tree_dep_key: nil,
                  last_theme_fp: nil
      end
      """)

    assert find_duplicate_dedup_fields(caches_migrated, MapSet.new([:file_tree])) == []
  end

  defp payload_field_violations do
    [@ui_model_root, "**", "*.ex"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.flat_map(&payload_field_violations_for_file/1)
  end

  defp payload_field_violations_for_file(path) do
    path
    |> File.read!()
    |> Code.string_to_quoted!(file: path)
    |> struct_fields()
    |> Enum.filter(&protocol_payload_field?/1)
    |> Enum.map(fn field ->
      %{component: component_name(path), path: relative_path(path), field: field}
    end)
  end

  defp struct_fields(ast) do
    {_ast, {%{}, fields}} = Macro.prewalk(ast, {%{}, []}, &collect_struct_fields/2)
    Enum.reverse(fields)
  end

  defp collect_struct_fields(
         {:@, _meta, [{name, _attr_meta, [value_ast]}]} = node,
         {attrs, fields}
       )
       when is_atom(name) do
    attrs =
      if Macro.quoted_literal?(value_ast) do
        Map.put(attrs, name, value_ast)
      else
        attrs
      end

    {node, {attrs, fields}}
  end

  defp collect_struct_fields({:defstruct, _meta, [fields_ast]} = node, {attrs, fields}) do
    resolved_fields = resolve_defstruct_fields(fields_ast, attrs)
    {node, {attrs, resolved_fields ++ fields}}
  end

  defp collect_struct_fields(node, acc), do: {node, acc}

  defp resolve_defstruct_fields({:@, _meta, [{attr_name, _, nil}]}, attrs)
       when is_atom(attr_name) do
    attrs
    |> Map.get(attr_name, [])
    |> extract_struct_fields()
  end

  defp resolve_defstruct_fields(fields_ast, _attrs), do: extract_struct_fields(fields_ast)

  defp extract_struct_fields(fields) when is_list(fields) do
    Enum.flat_map(fields, &extract_struct_field/1)
  end

  defp extract_struct_fields(_other), do: []

  defp extract_struct_field(field) when is_atom(field), do: [field]

  defp extract_struct_field({field, _default}) when is_atom(field), do: [field]

  defp extract_struct_field(_other), do: []

  defp protocol_payload_field?(field) do
    name = Atom.to_string(field)

    exact_protocol_payload_field?(name) or encoded_protocol_payload_field?(name) or
      command_protocol_payload_field?(name)
  end

  defp exact_protocol_payload_field?("encoded"), do: true
  defp exact_protocol_payload_field?("selection_encoded"), do: true
  defp exact_protocol_payload_field?("cmd"), do: true
  defp exact_protocol_payload_field?(_name), do: false

  defp encoded_protocol_payload_field?(name), do: String.ends_with?(name, "_encoded")

  defp command_protocol_payload_field?(name) do
    name in ["command", "commands", "cmds"] or String.ends_with?(name, "_cmd") or
      String.ends_with?(name, "_cmds") or String.ends_with?(name, "_command") or
      String.ends_with?(name, "_commands")
  end

  defp protocol_gui_reference_files do
    [@editor_render_model_root, "**", "*.ex"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.filter(&protocol_gui_reference_file?/1)
    |> Enum.map(&relative_path/1)
  end

  defp protocol_gui_reference_file?(path) do
    path
    |> File.read!()
    |> Code.string_to_quoted!(file: path)
    |> protocol_gui_reference_ast?()
  end

  defp protocol_gui_reference_ast?(ast) do
    {_ast, {_aliases, found}} =
      Macro.prewalk(ast, {%{}, false}, &collect_protocol_gui_references/2)

    found
  end

  defp collect_protocol_gui_references({:alias, _meta, [target_ast]} = node, {aliases, found}) do
    {aliases, alias_found?} = register_aliases(target_ast, nil, aliases)
    {node, {aliases, found or alias_found?}}
  end

  defp collect_protocol_gui_references(
         {:alias, _meta, [target_ast, opts]} = node,
         {aliases, found}
       ) do
    {aliases, alias_found?} = register_aliases(target_ast, opts, aliases)
    {node, {aliases, found or alias_found?}}
  end

  defp collect_protocol_gui_references(
         {{:., _meta1, [module_ast, :{}]}, _meta2, children} = node,
         {aliases, found}
       ) do
    {node, {aliases, found or grouped_remote_gui_reference?(module_ast, children, aliases)}}
  end

  defp collect_protocol_gui_references({:__aliases__, _meta, _segments} = node, {aliases, found}) do
    {node, {aliases, found or module_path_has_gui_prefix?(node, aliases)}}
  end

  defp collect_protocol_gui_references(node, acc), do: {node, acc}

  defp register_aliases({{:., _, [base_ast, :{}]}, _, children}, _opts, aliases) do
    base_paths = resolve_module_paths(base_ast, aliases)

    Enum.reduce(base_paths, {aliases, false}, fn base_path, {alias_map, found} ->
      Enum.reduce(children, {alias_map, found}, fn child_ast, {alias_map_acc, found_acc} ->
        child_segments = alias_segments(child_ast)
        path = base_path ++ child_segments
        alias_key = [Enum.at(path, -1)]

        {Map.put(alias_map_acc, alias_key, path), found_acc or gui_module_path?(path)}
      end)
    end)
  end

  defp register_aliases(target_ast, opts, aliases) do
    alias_name = alias_name_from_opts(opts)

    resolve_module_paths(target_ast, aliases)
    |> Enum.reduce({aliases, false}, fn path, {alias_map, found} ->
      alias_key = alias_name || [Enum.at(path, -1)]
      {Map.put(alias_map, alias_key, path), found or gui_module_path?(path)}
    end)
  end

  defp resolve_module_paths({:__aliases__, _, segments}, aliases) do
    [resolve_module_segments(segments, aliases)]
  end

  defp resolve_module_paths(other, _aliases), do: [alias_segments(other)]

  defp resolve_module_segments([:MingaEditor | _] = segments, _aliases), do: segments

  defp resolve_module_segments(segments, aliases) do
    resolve_module_segments(segments, aliases, Enum.count(segments))
  end

  defp resolve_module_segments(segments, _aliases, 0), do: segments

  defp resolve_module_segments(segments, aliases, prefix_length) do
    prefix = Enum.take(segments, prefix_length)

    case Map.get(aliases, prefix) do
      nil -> resolve_module_segments(segments, aliases, prefix_length - 1)
      resolved_prefix -> resolved_prefix ++ Enum.drop(segments, prefix_length)
    end
  end

  defp alias_segments({:__aliases__, _, segments}), do: segments
  defp alias_segments(_other), do: []

  defp alias_name_from_opts(opts) when is_list(opts) do
    case Keyword.get(opts, :as) do
      nil -> nil
      as_ast -> alias_segments(as_ast)
    end
  end

  defp alias_name_from_opts(_opts), do: nil

  defp module_path_has_gui_prefix?(module_ast, aliases) do
    module_ast
    |> resolve_module_paths(aliases)
    |> Enum.any?(&gui_module_path?/1)
  end

  defp grouped_remote_gui_reference?(module_ast, children, aliases) do
    module_ast
    |> resolve_module_paths(aliases)
    |> Enum.any?(fn base_path ->
      Enum.any?(children, fn child_ast ->
        gui_module_path?(base_path ++ alias_segments(child_ast))
      end)
    end)
  end

  defp gui_module_path?(module_path) do
    Enum.take(module_path, 4) == [:MingaEditor, :Frontend, :Protocol, :GUI]
  end

  defp write_guardrail_fixture(contents) do
    path =
      Path.join(
        System.tmp_dir!(),
        "minga_render_model_guardrail_#{System.unique_integer([:positive])}.ex"
      )

    File.write!(path, contents)
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp stale_allowlist_entries(allowlist, actual_entries) do
    actual = MapSet.new(actual_entries)

    allowlist
    |> MapSet.difference(actual)
    |> MapSet.to_list()
    |> Enum.sort()
  end

  defp component_name(path), do: Path.basename(path, ".ex")

  defp relative_path(path), do: Path.relative_to(path, @repo_root)

  defp format_payload_violations([]), do: "none"

  defp format_payload_violations(violations) do
    Enum.map_join(violations, "\n", fn violation ->
      "- #{violation.path}: #{inspect(violation.field)}"
    end)
  end

  defp format_entries([]), do: "none"

  defp format_entries(entries) do
    Enum.map_join(entries, "\n", fn entry -> "- #{entry}" end)
  end

  # ── Render-path purity & Category 1 ETS ownership scanner ───────────────

  defp purity_entry_paths do
    render_model_paths =
      [@editor_render_model_root, "**", "*.ex"]
      |> Path.join()
      |> Path.wildcard()

    MapSet.new([@frame_intent_path | render_model_paths])
  end

  defp scan_module_file(path) do
    path
    |> File.read!()
    |> Code.string_to_quoted!(file: path)
    |> extract_modules(path, [])
  end

  defp extract_modules({:defmodule, _meta, [mod_ast, opts]}, path, acc) when is_list(opts) do
    mod = static_module_name(mod_ast)
    body = Keyword.get(opts, :do)

    if mod do
      {defs, ets_writes} = extract_module_body(body, mod, path)
      [%{module: mod, path: path, defs: defs, ets_writes: ets_writes} | acc]
    else
      acc
    end
  end

  defp extract_modules({:__block__, _meta, exprs}, path, acc) when is_list(exprs) do
    Enum.reduce(exprs, acc, &extract_modules(&1, path, &2))
  end

  defp extract_modules(_node, _path, acc), do: acc

  defp static_module_name({:__aliases__, _meta, segments}) do
    if Enum.all?(segments, &is_atom/1), do: Module.concat(segments), else: nil
  end

  defp static_module_name(atom) when is_atom(atom), do: atom
  defp static_module_name(_other), do: nil

  defp extract_module_body(body, current_mod, path) do
    exprs =
      case body do
        {:__block__, _meta, list} when is_list(list) -> list
        single -> [single]
      end

    initial = {%{}, [], %{}, [], []}

    {_aliases, _imports, _attrs, defs, ets_writes} =
      Enum.reduce(exprs, initial, fn expr, acc ->
        extract_module_expr(expr, current_mod, path, acc)
      end)

    {defs, ets_writes}
  end

  defp extract_module_expr(
         {:alias, _meta, [target]},
         current_mod,
         _path,
         {aliases, imports, attrs, defs, ets}
       ) do
    {put_alias(aliases, target, nil, current_mod), imports, attrs, defs, ets}
  end

  defp extract_module_expr(
         {:alias, _meta, [target, opts]},
         current_mod,
         _path,
         {aliases, imports, attrs, defs, ets}
       )
       when is_list(opts) do
    {put_alias(aliases, target, opts, current_mod), imports, attrs, defs, ets}
  end

  defp extract_module_expr(
         {:import, _meta, [target | rest]},
         current_mod,
         _path,
         {aliases, imports, attrs, defs, ets}
       ) do
    opts = List.first(rest) || []
    updated_imports = put_imports(imports, target, opts, aliases, current_mod)
    {aliases, updated_imports, attrs, defs, ets}
  end

  defp extract_module_expr(
         {:@, _meta, [{attr_name, _attr_meta, [value_ast]}]},
         current_mod,
         _path,
         {aliases, imports, attrs, defs, ets}
       )
       when is_atom(attr_name) do
    attrs =
      case resolve_table_expr(value_ast, current_mod, aliases, attrs) do
        nil -> attrs
        resolved -> Map.put(attrs, attr_name, resolved)
      end

    {aliases, imports, attrs, defs, ets}
  end

  defp extract_module_expr(
         {def_kind, _meta, [head | rest]},
         current_mod,
         path,
         {aliases, imports, attrs, defs, ets}
       )
       when def_kind in [:def, :defp] do
    {fun, arities, guard_ast, body_ast} = parse_def_clause(head, rest)
    ctx = %{mod: current_mod, path: path, aliases: aliases, imports: imports, attrs: attrs}
    {calls, new_ets} = walk_ast({guard_ast, body_ast}, ctx, {[], []})
    {aliases, imports, attrs, [{fun, arities, calls} | defs], new_ets ++ ets}
  end

  defp extract_module_expr(
         {:defdelegate, _meta, [head, opts]},
         current_mod,
         _path,
         {aliases, imports, attrs, defs, ets}
       )
       when is_list(opts) do
    {fun, arities, _guards, _body} = parse_def_clause(head, [])
    to_mod = opts |> Keyword.get(:to) |> resolve_call_module(aliases, current_mod)
    as_fun = Keyword.get(opts, :as, fun)

    calls =
      if to_mod, do: Enum.map(arities, fn arity -> {:remote, to_mod, as_fun, arity} end), else: []

    {aliases, imports, attrs, [{fun, arities, calls} | defs], ets}
  end

  defp extract_module_expr(_expr, _current_mod, _path, acc), do: acc

  defp parse_def_clause({:when, _meta, [inner | guards]}, rest) do
    {fun, arities, _guards, body} = parse_def_clause(inner, rest)
    {fun, arities, guards, body}
  end

  defp parse_def_clause({fun, _meta, args}, rest) when is_atom(fun) do
    args_list = if is_list(args), do: args, else: []
    max_arity = length(args_list)
    defaults = Enum.count(args_list, &match?({:\\, _, _}, &1))
    arities = Enum.to_list((max_arity - defaults)..max_arity)

    body =
      case rest do
        [opts] when is_list(opts) -> opts
        _other -> nil
      end

    {fun, arities, nil, body}
  end

  defp parse_def_clause(_other, _rest), do: {:__unknown__, [], nil, nil}

  defp put_alias(aliases, {{:., _, [base_ast, :{}]}, _, children}, _opts, current_mod) do
    base = resolve_mod_segments(base_ast, aliases, current_mod)

    Enum.reduce(children, aliases, fn child, acc ->
      segments = base ++ raw_child_segments(child, current_mod)

      case last_atom_segment(segments) do
        nil -> acc
        last_seg -> Map.put(acc, last_seg, segments)
      end
    end)
  end

  defp put_alias(aliases, target, opts, current_mod) do
    segments = resolve_mod_segments(target, aliases, current_mod)

    case last_atom_segment(segments) do
      nil ->
        aliases

      last_seg ->
        key =
          case opts && Keyword.get(opts, :as) do
            {:__aliases__, _, [as_seg]} -> as_seg
            _other -> last_seg
          end

        Map.put(aliases, key, segments)
    end
  end

  defp last_atom_segment(segments) do
    case Enum.reverse(segments) do
      [last_seg | _] = reversed when is_atom(last_seg) ->
        if Enum.all?(reversed, &is_atom/1), do: last_seg

      _other ->
        nil
    end
  end

  defp put_imports(imports, {{:., _, [base_ast, :{}]}, _, children}, opts, aliases, current_mod) do
    base = resolve_mod_segments(base_ast, aliases, current_mod)

    Enum.reduce(children, imports, fn child, acc ->
      segments = base ++ raw_child_segments(child, current_mod)

      if segments != [] and Enum.all?(segments, &is_atom/1) do
        [{Module.concat(segments), opts} | acc]
      else
        acc
      end
    end)
  end

  defp put_imports(imports, target, opts, aliases, current_mod) do
    case resolve_call_module(target, aliases, current_mod) do
      nil -> imports
      mod -> [{mod, opts} | imports]
    end
  end

  defp raw_child_segments({:__aliases__, _, [{:__MODULE__, _, nil} | rest]}, current_mod) do
    module_atom_segments(current_mod) ++ rest
  end

  defp raw_child_segments({:__aliases__, _, segments}, _current_mod), do: segments
  defp raw_child_segments(_other, _current_mod), do: []

  defp resolve_mod_segments(
         {:__aliases__, _, [{:__MODULE__, _, nil} | rest]},
         _aliases,
         current_mod
       ) do
    module_atom_segments(current_mod) ++ rest
  end

  defp resolve_mod_segments({:__aliases__, _, [first | rest] = segments}, aliases, _current_mod)
       when is_atom(first) do
    case Map.get(aliases, first) do
      nil -> segments
      resolved -> resolved ++ rest
    end
  end

  defp resolve_mod_segments({:__MODULE__, _, nil}, _aliases, current_mod) do
    module_atom_segments(current_mod)
  end

  defp resolve_mod_segments(atom, _aliases, _current_mod) when is_atom(atom), do: [atom]
  defp resolve_mod_segments(_other, _aliases, _current_mod), do: []

  defp module_atom_segments(mod) when is_atom(mod) do
    mod |> Module.split() |> Enum.map(&String.to_existing_atom/1)
  end

  defp resolve_call_module({:__aliases__, _, _} = ast, aliases, current_mod) do
    segments = resolve_mod_segments(ast, aliases, current_mod)

    if segments != [] and Enum.all?(segments, &is_atom/1) do
      Module.concat(segments)
    else
      nil
    end
  end

  defp resolve_call_module({:__MODULE__, _, nil}, _aliases, current_mod), do: current_mod
  defp resolve_call_module(atom, _aliases, _current_mod) when is_atom(atom), do: atom
  defp resolve_call_module(_other, _aliases, _current_mod), do: nil

  defp resolve_table_expr({:__aliases__, _, _} = ast, current_mod, aliases, _attrs) do
    resolve_call_module(ast, aliases, current_mod)
  end

  defp resolve_table_expr({:__MODULE__, _, nil}, current_mod, _aliases, _attrs), do: current_mod

  defp resolve_table_expr({:@, _, [{attr_name, _, nil}]}, _current_mod, _aliases, attrs)
       when is_atom(attr_name) do
    Map.get(attrs, attr_name)
  end

  defp resolve_table_expr(
         {{:., _, [mod_ast, :concat]}, _, [base_ast, suffix_ast]},
         current_mod,
         aliases,
         attrs
       ) do
    with Module <- resolve_call_module(mod_ast, aliases, current_mod),
         base when is_atom(base) <- resolve_table_expr(base_ast, current_mod, aliases, attrs),
         suffix when is_atom(suffix) <-
           resolve_table_expr(suffix_ast, current_mod, aliases, attrs) do
      Module.concat(base, suffix)
    else
      _other -> nil
    end
  end

  defp resolve_table_expr(atom, _current_mod, _aliases, _attrs) when is_atom(atom), do: atom
  defp resolve_table_expr(_other, _current_mod, _aliases, _attrs), do: nil

  defp walk_ast({:__block__, _meta, exprs}, ctx, acc) when is_list(exprs) do
    {_ctx, acc} =
      Enum.reduce(exprs, {ctx, acc}, fn expr, {cur_ctx, cur_acc} ->
        case expr do
          {:alias, _, [target]} ->
            {%{cur_ctx | aliases: put_alias(cur_ctx.aliases, target, nil, cur_ctx.mod)}, cur_acc}

          {:alias, _, [target, opts]} when is_list(opts) ->
            {%{cur_ctx | aliases: put_alias(cur_ctx.aliases, target, opts, cur_ctx.mod)}, cur_acc}

          {:import, _, [target | rest]} ->
            opts = List.first(rest) || []

            {%{
               cur_ctx
               | imports: put_imports(cur_ctx.imports, target, opts, cur_ctx.aliases, cur_ctx.mod)
             }, cur_acc}

          _other ->
            {cur_ctx, walk_ast(expr, cur_ctx, cur_acc)}
        end
      end)

    acc
  end

  defp walk_ast({:|>, meta, [lhs, right]}, ctx, acc) do
    acc = walk_ast(lhs, ctx, acc)
    walk_piped_right(right, lhs, meta, ctx, acc)
  end

  defp walk_ast({:&, _meta, [{:/, _smeta, [{{:., _, [mod_ast, fun]}, _, []}, arity]}]}, ctx, acc)
       when is_atom(fun) and is_integer(arity) do
    case resolve_call_module(mod_ast, ctx.aliases, ctx.mod) do
      nil ->
        acc

      mod ->
        calls =
          if purity_sink?({mod, fun, arity}),
            do: [{:remote, mod, fun, arity} | elem(acc, 0)],
            else: elem(acc, 0)

        {calls, elem(acc, 1)}
    end
  end

  defp walk_ast({:&, _meta, [{:/, _smeta, [{fun, _, fctx}, arity]}]}, ctx, acc)
       when is_atom(fun) and is_atom(fctx) and is_integer(arity) do
    {calls, ets} = acc
    {[{:local_capture, fun, arity, ctx.imports} | calls], ets}
  end

  defp walk_ast({{:., _, [mod_ast, fun]}, meta, args}, ctx, acc)
       when is_atom(fun) and is_list(args) do
    acc = record_remote_call(mod_ast, fun, args, nil, meta, ctx, acc)
    acc = walk_mod_target(mod_ast, ctx, acc)
    walk_list(args, ctx, acc)
  end

  defp walk_ast({:apply, meta, [mod_ast, fun_ast, args_ast]}, ctx, acc) do
    acc = record_apply_call(mod_ast, fun_ast, args_ast, meta, ctx, acc)
    walk_list([mod_ast, fun_ast, args_ast], ctx, acc)
  end

  defp walk_ast({fun, _meta, args}, ctx, {calls, ets} = acc)
       when is_atom(fun) and is_list(args) do
    acc =
      if MapSet.member?(@skip_local_forms, fun) do
        acc
      else
        {[{:local, fun, length(args), ctx.imports} | calls], ets}
      end

    walk_list(args, ctx, acc)
  end

  defp walk_ast({left, right}, ctx, acc) do
    acc = walk_ast(left, ctx, acc)
    walk_ast(right, ctx, acc)
  end

  defp walk_ast(list, ctx, acc) when is_list(list), do: walk_list(list, ctx, acc)

  defp walk_ast({_name, _meta, args}, ctx, acc) when is_list(args), do: walk_list(args, ctx, acc)
  defp walk_ast(_other, _ctx, acc), do: acc

  defp walk_list(list, ctx, acc) do
    Enum.reduce(list, acc, &walk_ast(&1, ctx, &2))
  end

  defp walk_mod_target({:__aliases__, _, _}, _ctx, acc), do: acc
  defp walk_mod_target(atom, _ctx, acc) when is_atom(atom), do: acc
  defp walk_mod_target(expr, ctx, acc), do: walk_ast(expr, ctx, acc)

  defp walk_piped_right({{:., _, [mod_ast, fun]}, meta, args}, lhs, _pmeta, ctx, acc)
       when is_atom(fun) and is_list(args) do
    acc = record_remote_call(mod_ast, fun, args, lhs, meta, ctx, acc)
    acc = walk_mod_target(mod_ast, ctx, acc)
    walk_list(args, ctx, acc)
  end

  defp walk_piped_right({fun, _meta, args}, _lhs, _pmeta, ctx, {calls, ets})
       when is_atom(fun) and is_list(args) do
    acc =
      if MapSet.member?(@skip_local_forms, fun) do
        {calls, ets}
      else
        {[{:local, fun, length(args) + 1, ctx.imports} | calls], ets}
      end

    walk_list(args, ctx, acc)
  end

  defp walk_piped_right(right, _lhs, _pmeta, ctx, acc), do: walk_ast(right, ctx, acc)

  defp record_remote_call(mod_ast, fun, args, piped_lhs, meta, ctx, {calls, ets}) do
    arity = length(args) + if(piped_lhs == nil, do: 0, else: 1)
    mod = resolve_call_module(mod_ast, ctx.aliases, ctx.mod)

    if mod do
      calls = [{:remote, mod, fun, arity} | calls]
      all_args = if piped_lhs == nil, do: args, else: [piped_lhs | args]

      {calls, ets} =
        case {mod, fun, all_args} do
          {Kernel, :apply, [m_ast, f_ast, a_ast]} ->
            record_apply_call(m_ast, f_ast, a_ast, meta, ctx, {calls, ets})

          _other ->
            {calls, ets}
        end

      ets = maybe_record_ets_write(mod, fun, all_args, meta, ctx, ets)
      {calls, ets}
    else
      {calls, ets}
    end
  end

  defp record_apply_call(mod_ast, fun_ast, args_ast, meta, ctx, {calls, ets}) do
    mod = resolve_call_module(mod_ast, ctx.aliases, ctx.mod)
    arity = if is_list(args_ast), do: length(args_ast), else: 0

    calls =
      if mod && is_atom(fun_ast) && purity_sink?({mod, fun_ast, arity}) do
        [{:remote, mod, fun_ast, arity} | calls]
      else
        calls
      end

    ets =
      if mod == :ets and is_atom(fun_ast) and is_list(args_ast) do
        maybe_record_ets_write(:ets, fun_ast, args_ast, meta, ctx, ets)
      else
        ets
      end

    {calls, ets}
  end

  defp maybe_record_ets_write(:ets, fun, [table_ast | _rest], meta, ctx, ets)
       when fun in @ets_write_functions do
    case resolve_table_expr(table_ast, ctx.mod, ctx.aliases, ctx.attrs) do
      nil ->
        ets

      table ->
        [
          %{
            path: relative_path(ctx.path),
            module: ctx.mod,
            table: table,
            fun: fun,
            line: meta[:line]
          }
          | ets
        ]
    end
  end

  defp maybe_record_ets_write(_mod, _fun, _args, _meta, _ctx, ets), do: ets

  defp build_call_graph(scanned_modules) do
    defined_mfas =
      for %{module: mod, defs: defs} <- scanned_modules,
          {fun, arities, _calls} <- defs,
          arity <- arities,
          into: MapSet.new() do
        {mod, fun, arity}
      end

    Enum.reduce(scanned_modules, {%{}, %{}}, fn %{module: mod, path: path, defs: defs},
                                                {graph, mod_files} ->
      graph = add_module_edges(graph, mod, defs, defined_mfas)
      {graph, Map.put(mod_files, mod, path)}
    end)
  end

  defp add_module_edges(graph, mod, defs, defined_mfas) do
    Enum.reduce(defs, graph, fn {fun, arities, raw_calls}, g_acc ->
      resolved = resolve_raw_calls(raw_calls, mod, defined_mfas)

      Enum.reduce(arities, g_acc, fn arity, g_inner ->
        Map.update(g_inner, {mod, fun, arity}, resolved, &MapSet.union(&1, resolved))
      end)
    end)
  end

  defp resolve_raw_calls(raw_calls, current_mod, defined_mfas) do
    Enum.reduce(raw_calls, MapSet.new(), fn call, acc ->
      resolve_raw_call(call, current_mod, defined_mfas, acc)
    end)
  end

  defp resolve_raw_call({:remote, mod, fun, arity}, _current_mod, _defined_mfas, acc) do
    MapSet.put(acc, {mod, fun, arity})
  end

  defp resolve_raw_call({:local, fun, arity, imports}, current_mod, defined_mfas, acc) do
    case resolve_local_target(fun, arity, current_mod, imports, defined_mfas) do
      nil -> acc
      target -> MapSet.put(acc, target)
    end
  end

  defp resolve_raw_call({:local_capture, fun, arity, imports}, current_mod, defined_mfas, acc) do
    case resolve_local_target(fun, arity, current_mod, imports, defined_mfas) do
      nil -> acc
      target -> if(purity_sink?(target), do: MapSet.put(acc, target), else: acc)
    end
  end

  defp resolve_local_target(fun, arity, current_mod, imports, defined_mfas) do
    if MapSet.member?(defined_mfas, {current_mod, fun, arity}) do
      {current_mod, fun, arity}
    else
      find_imported_target(imports, fun, arity, defined_mfas)
    end
  end

  defp find_imported_target(imports, fun, arity, defined_mfas) do
    Enum.find_value(imports, fn {mod, opts} ->
      if import_allows?(mod, fun, arity, opts, defined_mfas), do: {mod, fun, arity}
    end)
  end

  defp import_allows?(mod, fun, arity, opts, defined_mfas) do
    only = Keyword.get(opts, :only)
    except = Keyword.get(opts, :except)

    cond do
      is_list(only) ->
        {fun, arity} in only

      is_list(except) ->
        {fun, arity} not in except and
          (purity_sink?({mod, fun, arity}) or MapSet.member?(defined_mfas, {mod, fun, arity}))

      true ->
        purity_sink?({mod, fun, arity}) or MapSet.member?(defined_mfas, {mod, fun, arity})
    end
  end

  defp purity_sink?({mod, fun, _arity}) do
    mod in [File, :file, MingaAgent.SessionStore] or
      (mod == GenServer and fun == :call) or
      (mod == System and fun == :os_time)
  end

  defp find_purity_violations(scanned_modules, entry_paths) do
    {graph, mod_files} = build_call_graph(scanned_modules)

    entry_mods =
      for {mod, path} <- mod_files,
          MapSet.member?(entry_paths, path),
          into: MapSet.new() do
        mod
      end

    for {{mod, _fun, _arity} = entry_mfa, _callees} <- graph,
        MapSet.member?(entry_mods, mod),
        reduce: %{} do
      acc ->
        entry_mfa
        |> bfs_sink_paths(graph)
        |> Enum.reduce(acc, &record_shortest_violation/2)
    end
  end

  defp bfs_sink_paths(entry_mfa, graph) do
    queue = :queue.from_list([{entry_mfa, [entry_mfa]}])
    visited = MapSet.new([entry_mfa])
    do_bfs_sink_paths(queue, visited, graph, [])
  end

  defp do_bfs_sink_paths(queue, visited, graph, hits) do
    case :queue.out(queue) do
      {:empty, _} ->
        hits

      {{:value, {cur, path}}, rest_queue} ->
        callees = Map.get(graph, cur, MapSet.new())
        new_hits = for callee <- callees, purity_sink?(callee), do: [callee | path]

        {next_queue, next_visited} =
          enqueue_callees(callees, path, rest_queue, visited, graph)

        do_bfs_sink_paths(next_queue, next_visited, graph, new_hits ++ hits)
    end
  end

  defp enqueue_callees(callees, path, queue, visited, graph) do
    Enum.reduce(callees, {queue, visited}, fn callee, {q_acc, vis_acc} ->
      if expand_callee?(callee, vis_acc, graph) do
        {:queue.in({callee, [callee | path]}, q_acc), MapSet.put(vis_acc, callee)}
      else
        {q_acc, vis_acc}
      end
    end)
  end

  defp expand_callee?(callee, visited, graph) do
    not purity_sink?(callee) and not MapSet.member?(visited, callee) and
      Map.has_key?(graph, callee)
  end

  defp record_shortest_violation([sink | _] = reversed_path, acc) do
    path = Enum.reverse(reversed_path)
    [entry, first_hop | _] = path
    key = {format_mfa(entry), format_mfa(first_hop), format_mfa(sink)}
    put_shorter_path(acc, key, path)
  end

  defp put_shorter_path(acc, key, path) do
    case Map.get(acc, key) do
      nil ->
        Map.put(acc, key, path)

      existing ->
        if length(path) < length(existing), do: Map.put(acc, key, path), else: acc
    end
  end

  defp format_mfa({mod, fun, arity}), do: "#{inspect(mod)}.#{fun}/#{arity}"

  defp load_purity_baseline(path) do
    if File.exists?(path) do
      path
      |> File.stream!()
      |> Stream.map(&String.trim/1)
      |> Stream.reject(&(&1 == "" or String.starts_with?(&1, "#")))
      |> Enum.reduce(MapSet.new(), fn line, acc ->
        [entry, first_hop, sink] = String.split(line, "\t", parts: 3)
        MapSet.put(acc, {entry, first_hop, sink})
      end)
    else
      MapSet.new()
    end
  end

  defp diff_purity_baseline(baseline, actual) do
    actual_keys = actual |> Map.keys() |> MapSet.new()
    untracked = actual_keys |> MapSet.difference(baseline) |> MapSet.to_list() |> Enum.sort()
    stale = baseline |> MapSet.difference(actual_keys) |> MapSet.to_list() |> Enum.sort()
    {untracked, stale}
  end

  defp format_purity_violations([], _actual), do: "none"

  defp format_purity_violations(keys, actual) do
    Enum.map_join(keys, "\n", fn {entry, first_hop, sink} = key ->
      chain =
        actual
        |> Map.get(key, [])
        |> Enum.map_join(" -> ", &format_mfa/1)

      "- #{entry}\t#{first_hop}\t#{sink}\n  path: #{chain}"
    end)
  end

  defp format_purity_keys([]), do: "none"

  defp format_purity_keys(keys) do
    Enum.map_join(keys, "\n", fn {entry, first_hop, sink} ->
      "- #{entry}\t#{first_hop}\t#{sink}"
    end)
  end

  defp find_category1_ets_write_violations(scanned_modules, table_owners) do
    scanned_modules
    |> Enum.flat_map(& &1.ets_writes)
    |> Enum.filter(fn write ->
      case Map.fetch(table_owners, write.table) do
        {:ok, owner} -> write.module != owner
        :error -> false
      end
    end)
    |> Enum.sort_by(fn w -> {w.path, w.line || 0, w.table, w.fun} end)
  end

  defp ets_violation_key(violation) do
    {violation.path, violation.module, violation.table, violation.fun}
  end

  defp format_ets_violations([]), do: "none"

  defp format_ets_violations(violations) do
    Enum.map_join(violations, "\n", fn v ->
      "- #{v.path}:#{v.line || "?"} (#{inspect(v.module)}): :ets.#{v.fun} on #{inspect(v.table)}"
    end)
  end

  defp find_duplicate_dedup_fields(caches_path, revision_gated_surfaces) do
    fields =
      caches_path
      |> File.read!()
      |> Code.string_to_quoted!(file: caches_path)
      |> struct_fields()

    fields_by_name = Map.new(fields, &{Atom.to_string(&1), &1})

    revision_gated_surfaces
    |> Enum.sort()
    |> Enum.flat_map(fn surface ->
      mapped = Map.get(@category2_legacy_fp_fields, surface)

      candidate_names =
        [mapped && Atom.to_string(mapped), "last_#{surface}_fp"]
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      for name <- candidate_names,
          field = Map.get(fields_by_name, name),
          field != nil,
          do: {surface, field}
    end)
  end

  defp format_duplicate_dedup_violations([]), do: "none"

  defp format_duplicate_dedup_violations(violations) do
    Enum.map_join(violations, "\n", fn {surface, field} ->
      "- #{inspect(surface)}: #{inspect(field)}"
    end)
  end
end
