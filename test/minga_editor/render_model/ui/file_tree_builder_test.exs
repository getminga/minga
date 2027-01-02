defmodule MingaEditor.RenderModel.UI.FileTreeBuilderTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.FileTree, as: FileTreeModel
  alias Minga.Project.FileTree, as: ProjectFileTree
  alias MingaEditor.RenderModel.UI.FileTreeBuilder
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderPipeline.TestHelpers

  describe "build/1" do
    test "returns hidden semantic file tree when context has no file_tree" do
      ctx = build_minimal_context()
      model = FileTreeBuilder.build(ctx)

      assert %FileTreeModel{} = model
      assert model.status == :hidden
      assert model.root_path == nil
      assert model.rows == []
    end

    test "returns hidden file tree with project root" do
      ctx = build_minimal_context(file_tree: %FileTreeState{project_root: "/tmp/my-project"})
      model = FileTreeBuilder.build(ctx)

      assert model.status == :hidden
      assert model.root_path == "/tmp/my-project"
    end

    test "maps ready tree rows to semantic model" do
      path = "/project/lib"

      tree = %ProjectFileTree{
        root: "/project",
        width: 32,
        cursor: 0,
        expanded: MapSet.new(["/project", path]),
        git_status: %{path => :modified},
        entries: [
          %{
            path: path,
            name: "lib",
            dir?: true,
            depth: 1,
            last_child?: true,
            guides: [true]
          }
        ]
      }

      file_tree =
        %FileTreeState{}
        |> FileTreeState.open(tree, nil)
        |> Map.put(
          :interaction,
          {:editing,
           %{
             index: 0,
             type: :rename,
             text: "renamed",
             original_name: "lib",
             source_path: path,
             token: 42
           }}
        )

      ctx = build_minimal_context(file_tree: file_tree)
      model = FileTreeBuilder.build(ctx)

      assert %FileTreeModel{status: :ready, focused?: true, tree_width: 32} = model
      refute model.local_navigation?
      assert model.selected_id == path

      assert [row] = model.rows
      assert row.id == path
      assert row.path == path
      assert row.name == "lib"
      assert row.flags.directory?
      assert row.flags.expanded?
      assert row.flags.last_child?
      assert row.git_status == :modified
      assert row.depth == 1
      assert row.guides == [true]
      assert row.editing.type == :rename
      assert row.editing.text == "renamed"
      assert row.editing.token == 42
      # Named folders resolve to per-folder Devicon colors ("lib" = source blue).
      assert row.icon_color == 0x42A5F5
    end

    test "builds the full tree with rows even when the sidebar is hidden" do
      path = "/project/lib"

      tree = %ProjectFileTree{
        root: "/project",
        width: 32,
        cursor: 0,
        expanded: MapSet.new(["/project", path]),
        git_status: %{path => :modified},
        entries: [
          %{path: path, name: "lib", dir?: true, depth: 1, last_child?: true, guides: [true]}
        ]
      }

      # `visibility: :hidden` keeps the loaded tree alive; the sidebar is just toggled off.
      file_tree =
        %FileTreeState{}
        |> FileTreeState.open(tree, nil)
        |> FileTreeState.hide()

      model = FileTreeBuilder.build(build_minimal_context(file_tree: file_tree))

      # Visibility flag still reports hidden so the frontend skips rendering...
      assert model.status == :hidden
      refute model.focused?
      refute model.local_navigation?
      # ...but the data is always present in the frame (AC1/AC2).
      assert [row] = model.rows
      assert row.id == path
      assert row.name == "lib"
      assert row.git_status == :modified
      assert model.root_path == "/project"
      assert model.tree_width == 32
    end

    test "disables local navigation while filtering" do
      tree = %ProjectFileTree{
        root: "/project",
        width: 32,
        cursor: 0,
        expanded: MapSet.new(["/project"]),
        git_status: %{},
        entries: [
          %{
            path: "/project/main.rs",
            name: "main.rs",
            dir?: false,
            depth: 1,
            last_child?: true,
            guides: []
          }
        ]
      }

      file_tree =
        %FileTreeState{}
        |> FileTreeState.open(tree, nil)
        |> Map.put(:interaction, :filtering)

      model = FileTreeBuilder.build(build_minimal_context(file_tree: file_tree))

      assert model.status == :ready
      refute model.local_navigation?
    end

    test "disables local navigation while help is visible" do
      tree = %ProjectFileTree{
        root: "/project",
        width: 32,
        cursor: 0,
        expanded: MapSet.new(["/project"]),
        git_status: %{},
        entries: [
          %{
            path: "/project/main.rs",
            name: "main.rs",
            dir?: false,
            depth: 1,
            last_child?: true,
            guides: []
          }
        ]
      }

      file_tree =
        %FileTreeState{}
        |> FileTreeState.open(tree, nil)
        |> Map.put(:interaction, :help)

      model = FileTreeBuilder.build(build_minimal_context(file_tree: file_tree))

      assert model.status == :ready
      refute model.local_navigation?
    end

    test "disables local navigation when file tree is not focused" do
      tree = %ProjectFileTree{
        root: "/project",
        width: 32,
        cursor: 0,
        expanded: MapSet.new(["/project"]),
        git_status: %{},
        entries: [
          %{
            path: "/project/main.rs",
            name: "main.rs",
            dir?: false,
            depth: 1,
            last_child?: true,
            guides: []
          }
        ]
      }

      file_tree = %FileTreeState{} |> FileTreeState.open(tree, nil) |> FileTreeState.unfocus()
      model = FileTreeBuilder.build(build_minimal_context(file_tree: file_tree))

      assert model.status == :ready
      refute model.local_navigation?
    end

    test "resolves per-filetype icon colors from the active theme" do
      path = "/project/main.rs"

      tree = %ProjectFileTree{
        root: "/project",
        width: 32,
        cursor: 0,
        expanded: MapSet.new(["/project"]),
        git_status: %{},
        entries: [
          %{path: path, name: "main.rs", dir?: false, depth: 1, last_child?: true, guides: []}
        ]
      }

      file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)

      astrodark =
        FileTreeBuilder.build(build_minimal_context(file_tree: file_tree, theme: :astrodark))

      frappe =
        FileTreeBuilder.build(
          build_minimal_context(file_tree: file_tree, theme: :catppuccin_frappe)
        )

      assert astrodark.local_navigation?
      assert frappe.local_navigation?
      assert [%{icon_color: astrodark_color}] = astrodark.rows
      assert [%{icon_color: frappe_color}] = frappe.rows

      # astrodark overrides Rust's icon color; catppuccin_frappe keeps the language default.
      assert astrodark_color == 0xDEA584
      assert frappe_color == Minga.Language.Devicon.color(:rust)
    end

    test "loading and error content with retained tree emit state-only models" do
      tree =
        "/project"
        |> ProjectFileTree.new()
        |> ProjectFileTree.put_entries([
          %{
            path: "/project/main.rs",
            name: "main.rs",
            dir?: false,
            depth: 1,
            last_child?: true,
            guides: []
          }
        ])

      loading = %FileTreeState{} |> FileTreeState.open(tree, nil) |> FileTreeState.loading()
      loading_model = FileTreeBuilder.build(build_minimal_context(file_tree: loading))

      assert loading_model.status == :loading
      assert loading_model.rows == []
      assert loading_model.root_path == "/project"

      hidden_loading_model =
        FileTreeBuilder.build(build_minimal_context(file_tree: FileTreeState.hide(loading)))

      assert hidden_loading_model.status == :hidden
      assert [%{name: "main.rs"}] = hidden_loading_model.rows

      errored = FileTreeState.error(FileTreeState.open(%FileTreeState{}, tree, nil), :eacces)
      error_model = FileTreeBuilder.build(build_minimal_context(file_tree: errored))

      assert error_model.status == {:error, "permission denied"}
      assert error_model.rows == []
      assert error_model.root_path == "/project"

      hidden_error_model =
        FileTreeBuilder.build(build_minimal_context(file_tree: FileTreeState.hide(errored)))

      assert hidden_error_model.status == :hidden
      assert [%{name: "main.rs"}] = hidden_error_model.rows
    end

    test "empty tree hints reflect Vim and CUA's actual file-tree bindings" do
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      tree = ProjectFileTree.new("/project") |> ProjectFileTree.put_entries([])
      file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)

      for {editing_model, close_key, action_keys} <- [
            {:vim, "q", ["a", "A"]},
            {:cua, "esc", ["", ""]}
          ] do
        model =
          build_minimal_context(
            file_tree: file_tree,
            editing_model: editing_model,
            keymap_server: keymap
          )
          |> FileTreeBuilder.build()

        assert model.status == :empty
        assert model.close_hint.key == close_key

        assert Enum.map(model.empty.actions, &{&1.id, &1.key}) ==
                 Enum.zip(["tree_new_file", "tree_new_folder"], action_keys)
      end
    end

    test "empty tree hints follow rebinding and omit keys for unbound commands" do
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      tree = ProjectFileTree.new("/project") |> ProjectFileTree.put_entries([])
      file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)
      ctx = build_minimal_context(file_tree: file_tree, keymap_server: keymap)

      Minga.Keymap.Active.bind(keymap, {:file_tree, :normal}, "q", :tree_refresh, "Refresh")
      Minga.Keymap.Active.bind(keymap, {:file_tree, :normal}, "ESC", :tree_refresh, "Refresh")
      Minga.Keymap.Active.bind(keymap, {:file_tree, :normal}, "a", :tree_refresh, "Refresh")
      Minga.Keymap.Active.bind(keymap, {:file_tree, :normal}, "A", :tree_refresh, "Refresh")
      Minga.Keymap.Active.bind(keymap, {:file_tree, :normal}, "x", :tree_close, "Close")
      Minga.Keymap.Active.bind(keymap, {:file_tree, :normal}, "C-n", :tree_new_file, "New file")

      model = FileTreeBuilder.build(ctx)
      assert model.close_hint.key == "x"

      assert [%{key: "⌃N", label: "New file"}, %{key: "", label: "New folder"}] =
               model.empty.actions

      Minga.Keymap.Active.bind(keymap, {:file_tree, :normal}, "x", :tree_refresh, "Refresh")
      assert %{key: "", label: "close"} = FileTreeBuilder.build(ctx).close_hint
    end

    test "semantic model is consistent for same hidden state" do
      ctx = build_minimal_context()
      model1 = FileTreeBuilder.build(ctx)
      model2 = FileTreeBuilder.build(ctx)

      assert model1 == model2
    end
  end

  defp build_minimal_context(opts \\ []) do
    file_tree = Keyword.get(opts, :file_tree, nil)
    theme = Keyword.get(opts, :theme, :catppuccin_frappe)

    state = TestHelpers.base_state(port_manager: nil)

    workspace =
      MingaEditor.Session.State.set_file_tree(state.workspace, file_tree || %FileTreeState{})

    ctx = Context.from_editor_state(%{state | workspace: workspace})

    frame = %{
      ctx.intent.frame
      | theme: MingaEditor.UI.Theme.get!(theme),
        editing_model: Keyword.get(opts, :editing_model, :vim),
        keymap_server: Keyword.get(opts, :keymap_server, ctx.intent.frame.keymap_server)
    }

    %{ctx | intent: %{ctx.intent | frame: frame}}
  end
end
