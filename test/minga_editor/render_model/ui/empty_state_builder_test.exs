defmodule MingaEditor.RenderModel.UI.EmptyStateBuilderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.EmptyStateEncoder
  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.EmptyState
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.RenderPipeline.WindowIntent
  alias MingaEditor.Renderer.RenderWindow
  alias MingaEditor.Renderer.WindowCache
  alias MingaEditor.Window
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.Windows

  defp ctx(launchpad, opts \\ []) do
    window = Keyword.get(opts, :window, render_window(Window.new_empty_state(1, 24, 80)))
    input = Input.from_editor_state(TestHelpers.base_state())

    frame =
      input.intent.frame
      |> maybe_put_editing_model(Keyword.get(opts, :editing_model))
      |> maybe_put_platform(Keyword.get(opts, :platform))

    %Context{
      intent: %{input.intent | frame: frame},
      workspace: %{input.workspace | launchpad: launchpad},
      windows: %Windows{tree: {:leaf, 1}, map: %{1 => window}, active: 1, next_id: 2},
      layout: input.layout,
      font_registry: input.font_registry,
      title: "Minga"
    }
  end

  defp maybe_put_editing_model(frame, nil), do: frame
  defp maybe_put_editing_model(frame, model), do: %{frame | editing_model: model}

  defp maybe_put_platform(frame, nil), do: frame

  defp maybe_put_platform(frame, platform) do
    %{frame | capabilities: %{frame.capabilities | platform: platform}}
  end

  defp render_window(window) do
    RenderWindow.materialize(window.id, WindowIntent.from_window(window, []), WindowCache.reset())
  end

  defp home(opts) do
    defaults = [project_root: "/work/minga", place: :project, git: nil, recents: [], projects: []]
    Launchpad.new(Keyword.merge(defaults, opts))
  end

  defp section(model, id), do: Enum.find(model.sections, &(&1.id == id))

  test "hidden when the workspace has no home" do
    assert %EmptyState{visible?: false} = EmptyStateBuilder.build(ctx(nil))
  end

  test "hidden when the active render window is agent chat" do
    agent_window =
      render_window(
        Window.new_agent_chat(1, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)
      )

    assert %EmptyState{visible?: false} =
             EmptyStateBuilder.build(ctx(home([]), window: agent_window))
  end

  test "a project home names the project, its git state and its recent files, numbered" do
    git = %{branch: "main", changed: 11, last_commit_at: System.os_time(:second) - 7_500}
    model = EmptyStateBuilder.build(ctx(home(git: git, recents: ["lib/a.ex", "README.md"])))

    assert model.visible?
    assert model.place == :project
    assert model.title == "minga"
    assert model.path == "/work/minga"
    assert model.git_branch == "main"
    assert model.git_changed_count == 11
    assert model.last_commit_age == "2 h ago"
    assert model.status == "main · 11 changed · last commit 2 h ago"
    assert model.focused_id == "recent-1"
    assert model.composer_target_label == "minga"
    refute model.composer_is_scratch?
    assert model.composer_focus_hint == "i"

    recent = section(model, :recent)
    assert recent.title == "Recent files"
    assert Enum.map(recent.items, & &1.label) == ["a.ex", "README.md"]
    assert Enum.map(recent.items, & &1.detail) == ["lib", ""]
    assert Enum.map(recent.items, & &1.dir_path) == ["lib", ""]
    assert Enum.map(recent.items, & &1.filename) == ["a.ex", "README.md"]
    assert Enum.map(recent.items, & &1.jump_key) == ["1", "2"]
  end

  test "recent metadata comes from actual visit times, not invented for unknown visits" do
    now = System.os_time(:second)

    model =
      EmptyStateBuilder.build(
        ctx(
          home(
            recent_visits: [{"lib/a.ex", now - 7_500}, {"test/a.ex", nil}],
            recents: ["lib/a.ex", "test/a.ex"]
          )
        )
      )

    assert Enum.map(section(model, :recent).items, &{&1.label, &1.detail, &1.meta}) == [
             {"a.ex", "lib", "2 h ago"},
             {"a.ex", "test", ""}
           ]
  end

  test "the project's next actions carry live leader keys in Vim and platform CUA chords in CUA" do
    vim_model = EmptyStateBuilder.build(ctx(home([]), editing_model: :vim, platform: :macos))

    assert Enum.map(section(vim_model, :next).items, &{&1.label, &1.chord}) == [
             {"Find a file", "SPC SPC"},
             {"File tree", "SPC o p"},
             {"Git status", ""},
             {"Switch project", "SPC p p"}
           ]

    cua_mac =
      EmptyStateBuilder.build(
        ctx(home(editing_model: :cua), editing_model: :cua, platform: :macos)
      )

    assert cua_mac.composer_focused?
    assert cua_mac.composer_focus_hint == ""

    assert Enum.map(section(cua_mac, :next).items, &{&1.label, &1.chord}) == [
             {"Find a file", "⌘P"},
             {"File tree", "⌘B"},
             {"Git status", ""},
             {"Switch project", ""}
           ]

    cua_gtk =
      EmptyStateBuilder.build(
        ctx(home(editing_model: :cua), editing_model: :cua, platform: :gtk4)
      )

    assert Enum.map(section(cua_gtk, :next).items, &{&1.label, &1.chord}) == [
             {"Find a file", "⌃P"},
             {"File tree", "⌃B"},
             {"Git status", ""},
             {"Switch project", ""}
           ]
  end

  test "a project with nothing recent says so and focuses the first action" do
    model = EmptyStateBuilder.build(ctx(home([])))

    assert %{items: [], empty: "Nothing opened here yet."} = section(model, :recent)
    assert model.focused_id == "action-project_find_file"
  end

  test "a folder without markers says so and offers Add as project" do
    model = EmptyStateBuilder.build(ctx(home(project_root: "/tmp/notes", place: :folder)))

    assert model.place == :folder
    assert model.title == "notes"
    assert model.folder_note == "Not a project folder · no .git or mix.exs marker found"
    assert model.status =~ "Not a project"
    assert section(model, :recent).title == "Recent files"

    assert Enum.map(section(model, :next).items, & &1.label) == [
             "File tree",
             "Find a file",
             "Add as project"
           ]
  end

  test "outside a project the home drops 'No project here.' and leads with New project" do
    now = System.os_time(:second)

    lp =
      home(
        project_root: nil,
        place: :outside,
        launch_directory: "/work/loose",
        projects: ["/work/minga", "/work/notes"],
        project_visits: [{"/work/minga", now}, {"/work/notes", now - 90_000}]
      )

    model = EmptyStateBuilder.build(ctx(lp))

    assert model.place == :outside
    assert model.title == "Minga"
    assert model.status == ""
    assert model.path == "/work/loose"
    assert model.composer_is_scratch?
    assert model.composer_target_label == "Scratch"
    assert section(model, :recent) == nil

    projects = section(model, :projects)

    assert Enum.map(projects.items, &{&1.jump_key, &1.label, &1.kind}) == [
             {"1", "minga", :project},
             {"2", "notes", :project}
           ]

    assert Enum.map(projects.items, & &1.meta) == ["today", "yesterday"]

    assert Enum.map(section(model, :next).items, &{&1.label, &1.chord}) == [
             {"New project", "SPC p n"},
             {"Switch project", "SPC p p"},
             {"Find a file", "SPC f f"}
           ]
  end

  test "review_label formats 0, 1, and N files" do
    assert EmptyStateBuilder.build(ctx(home(review_count: 0))).review_label == ""
    assert EmptyStateBuilder.build(ctx(home(review_count: 1))).review_label == "Review 1 file"
    assert EmptyStateBuilder.build(ctx(home(review_count: 3))).review_label == "Review 3 files"
  end

  test "installing_label formats installing counts cleanly" do
    assert EmptyStateBuilder.format_installing_label(0) == "Installing…"
    assert EmptyStateBuilder.format_installing_label(1) == "Installing 1 extension…"
    assert EmptyStateBuilder.format_installing_label(2) == "Installing 2 extensions…"
  end

  test "recent_chats groups active before earlier and adds All sessions footer" do
    lp =
      home(
        project_root: nil,
        place: :outside,
        recent_chats: [
          %{id: "c1", label: "Earlier chat", live_state: :done, group: :earlier},
          %{
            id: "c2",
            label: "Needs approval",
            live_state: :needs_you,
            group: :active,
            target_label: "minga",
            snippet: "Approval pending"
          }
        ]
      )

    chats = section(EmptyStateBuilder.build(ctx(lp)), :recent_chats)
    assert chats.active_count == 1
    assert Enum.map(chats.items, & &1.label) == ["Needs approval", "Earlier chat", "All sessions"]

    assert Enum.map(chats.items, & &1.jump_key) == ["1", "2", nil]
    assert Launchpad.numbered_activation(lp, 1) == {:conversation, "c2"}
    assert Launchpad.numbered_activation(lp, 2) == {:conversation, "c1"}
    assert Launchpad.ordered_chat_ids(lp, []) == ["task-c2", "task-c1"]
    assert List.last(chats.items).icon_kind == :sessions
  end

  @tag :tmp_dir
  test "a symlinked recent project counts its canonical working tasks", %{tmp_dir: dir} do
    project = Path.join(dir, "project")
    alias_root = Path.join(dir, "alias")
    File.mkdir_p!(project)
    File.ln_s!(project, alias_root)
    {:ok, canonical_root} = Minga.Project.Root.canonical_path(project)
    now = System.os_time(:second)

    lp =
      home(
        project_root: nil,
        place: :outside,
        projects: [alias_root],
        project_visits: [{alias_root, now - 7 * 86_400}]
      )

    entry =
      MingaEditor.Agent.Tasks.Entry.new(self(), 1, now)
      |> MingaEditor.Agent.Tasks.Entry.observe({:status_changed, :thinking}, now)

    context = ctx(lp)
    context = put_in(context.intent.frame.home_tasks, [{"task", entry, canonical_root}])

    assert [%{label: "alias", meta: "last week · ◐ 1 working", working_count: 1}] =
             section(EmptyStateBuilder.build(context), :projects).items
  end

  test "a recent project with unsaved text waiting says so on its row" do
    lp =
      home(project_root: nil, place: :outside, projects: ["/work/minga", "/work/notes"])
      |> Launchpad.mark_waiting([%{root: "/work/notes", files: 1}])

    projects = section(EmptyStateBuilder.build(ctx(lp)), :projects)

    assert Enum.map(projects.items, &{&1.label, &1.meta, &1.unsaved_recovery?}) == [
             {"minga", "", false},
             {"notes", "unsaved text to recover", true}
           ]
  end

  test "empty recent_chats shows calm empty-card copy and keeps All sessions footer" do
    chats = section(EmptyStateBuilder.build(ctx(home([]))), :recent_chats)

    assert [
             %{
               id: "action-agent_session_history",
               kind: :action,
               label: "All sessions",
               icon_kind: :sessions
             }
           ] =
             chats.items

    assert chats.empty == "No conversations in this folder yet."

    outside_chats =
      section(
        EmptyStateBuilder.build(ctx(home(project_root: nil, place: :outside))),
        :recent_chats
      )

    assert [
             %{
               id: "action-agent_session_history",
               kind: :action,
               label: "All sessions",
               icon_kind: :sessions
             }
           ] =
             outside_chats.items

    assert outside_chats.empty == "No conversations yet. Type a prompt to start in Scratch."
  end

  test "large recent chat lists are bounded, keep active chats first and All sessions last, and encode inside 65,535 bytes with a max draft" do
    chats =
      for i <- 1..300 do
        %{
          id: "chat-#{i}",
          label: "Conversation #{i}: " <> String.duplicate("w", 200),
          live_state: if(i in [280, 299], do: :needs_you, else: :done),
          group: if(i in [280, 299], do: :active, else: :earlier),
          target_label: "minga",
          recency_label: "2m",
          snippet: String.duplicate("s", 250)
        }
      end

    long_files = for i <- 1..50, do: "lib/" <> String.duplicate("nested/", 10) <> "file_#{i}.ex"

    lp =
      home(
        place: :project,
        project_root: "/work/" <> String.duplicate("long-project-", 10),
        git: %{branch: "feature/" <> String.duplicate("branch-", 20), changed: 42},
        recents: long_files,
        recent_chats: chats,
        composer_text: String.duplicate("λ", div(EmptyState.max_composer_bytes(), 2))
      )

    model = EmptyStateBuilder.build(ctx(lp))

    recent = section(model, :recent)
    assert length(recent.items) == EmptyState.max_primary_rows()

    chats_section = section(model, :recent_chats)
    assert length(chats_section.items) <= EmptyState.max_recent_chats() + 1
    assert length(chats_section.items) <= EmptyState.max_section_items()

    [first_chat, second_chat | _rest] = chats_section.items
    assert first_chat.id == "task-chat-280"
    assert second_chat.id == "task-chat-299"
    assert List.last(chats_section.items).id == "action-agent_session_history"
    assert List.last(chats_section.items).label == "All sessions"

    {cmd, _caches} = EmptyStateEncoder.encode(model, Caches.new())
    <<_op::8, len::16, _payload::binary-size(len)>> = cmd
    assert len <= EmptyState.max_payload_bytes()
  end

  describe "empty_list/4" do
    test "builds the anatomy with each action's key from the live keymap and its command as the id" do
      list =
        EmptyStateBuilder.empty_list(
          "No projects yet.",
          "Minga remembers folders you open.",
          [{:project_add, "Add a folder"}, {:find_file, "Open a file"}]
        )

      assert %EmptyList{
               glyph: "",
               title: "No projects yet.",
               why: "Minga remembers folders you open.",
               selected: 0,
               actions: [
                 %EmptyList.Action{id: "project_add", key: "SPC p a", label: "Add a folder"},
                 %EmptyList.Action{id: "find_file", key: "SPC f f", label: "Open a file"}
               ]
             } = list
    end

    test "a surface's own bare key, a glyph and a preselected action are kept as given" do
      list =
        EmptyStateBuilder.empty_list(
          "Nothing to commit on main.",
          "Up to date.",
          [
            {:git_log, "Show log", "l"},
            {:project_add, "Add a folder"}
          ],
          glyph: "●",
          selected: 1
        )

      assert list.glyph == "●"
      assert list.selected == 1
      assert [%{id: "git_log", key: "l"}, %{key: "SPC p a"}] = list.actions
    end
  end
end
