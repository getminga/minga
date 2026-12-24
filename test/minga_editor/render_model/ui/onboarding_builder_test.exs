defmodule MingaEditor.RenderModel.UI.OnboardingBuilderTest do
  use ExUnit.Case, async: true

  alias Minga.Keymap.Active
  alias Minga.Keymap.Bindings
  alias Minga.RenderModel.UI.Onboarding, as: OnboardingModel
  alias Minga.RenderModel.UI.Onboarding.KeyHint
  alias Minga.RenderModel.UI.Onboarding.PaletteItem
  alias Minga.RenderModel.UI.Onboarding.PreviewRow
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderModel.UI.OnboardingBuilder
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.Onboarding

  defp onboarding(opts) do
    editing_model = Keyword.get(opts, :editing_model, :vim)

    Onboarding.new(
      origin: :setup,
      config_path: "/work/minga/config.exs",
      gui_settings_path: "/work/minga/gui_settings.exs",
      rollback_snapshot: %{
        editing_model: editing_model,
        theme: :catppuccin_frappe,
        font_family: "JetBrains Mono",
        font_size: 14,
        font_ligatures: true,
        font_size_override: nil
      }
    )
  end

  defp ctx(onb, opts \\ []) do
    input = Input.from_editor_state(TestHelpers.base_state())
    platform = Keyword.get(opts, :platform, :macos)
    keymap_server = Keyword.get(opts, :keymap_server)

    shell_state =
      case onb do
        %Onboarding{} -> %ShellState{modal: {:onboarding, onb}}
        nil -> %ShellState{modal: nil}
      end

    frame = %{
      input.intent.frame
      | shell_state: shell_state,
        keymap_server: keymap_server,
        capabilities: %{input.intent.frame.capabilities | platform: platform}
    }

    %Context{
      intent: %{input.intent | frame: frame},
      workspace: input.workspace,
      windows: input.windows,
      layout: input.layout,
      font_registry: input.font_registry,
      title: "Minga"
    }
  end

  defp start_keymap do
    start_supervised!({Active, name: nil})
  end

  defp preview_keys(model), do: Enum.map(model.keys.preview_rows, &{&1.description, &1.key})
  defp palette_keys(model), do: Enum.map(model.keys.palette_items, &{&1.label, &1.key})

  defp option_hints(model, id) do
    model.keys.options
    |> Enum.find(&(&1.id == id))
    |> Map.fetch!(:hints)
    |> Enum.map(&{&1.label, &1.key})
  end

  describe "build/1" do
    test "returns hidden model when onboarding is not open" do
      assert %OnboardingModel{visible?: false} = OnboardingBuilder.build(ctx(nil))
    end

    test "resolves live custom Vim leader bindings from the frame keymap server" do
      keymap = start_keymap()
      :ok = Active.unbind(keymap, :normal, "SPC p n")
      :ok = Active.unbind(keymap, :normal, "SPC a r")
      :ok = Active.bind(keymap, :normal, "SPC n p", :project_new, "New project")
      :ok = Active.bind(keymap, :normal, "SPC v r", :task_review, "Review edits")

      model =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :vim), keymap_server: keymap, platform: :macos)
        )

      assert preview_keys(model) == [
               {"Pause to open which-key with live counts", "SPC"},
               {"Focus Home composer or enter Insert in a file", "i"},
               {"Create a new project with git init", "SPC n p"},
               {"Open Minga review beside your code", "SPC v r"}
             ]

      assert palette_keys(model) == [
               {"Agent ›", "a"},
               {"Project ›", "p"},
               {"New project", "n p"},
               {"Review", "v r"}
             ]
    end

    test "leaves deliberately unbound commands blank without inventing fallback shortcuts" do
      keymap = start_keymap()
      :ok = Active.unbind(keymap, :normal, "SPC p n")
      :ok = Active.unbind(keymap, :normal, "SPC a r")

      model =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :vim), keymap_server: keymap, platform: :macos)
        )

      assert preview_keys(model) == [
               {"Pause to open which-key with live counts", "SPC"},
               {"Focus Home composer or enter Insert in a file", "i"},
               {"Create a new project with git init", ""},
               {"Open Minga review beside your code", ""}
             ]

      assert palette_keys(model) == [
               {"Agent ›", "a"},
               {"Project ›", "p"},
               {"New project", ""},
               {"Review", ""}
             ]
    end

    test "leaves only the unbound command blank when one command is rebound and another is unbound" do
      keymap = start_keymap()
      :ok = Active.unbind(keymap, :normal, "SPC p n")
      :ok = Active.unbind(keymap, :normal, "SPC a r")
      :ok = Active.bind(keymap, :normal, "SPC v r", :task_review, "Review edits")

      model =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :vim), keymap_server: keymap, platform: :gtk4)
        )

      assert [
               %PreviewRow{key: "SPC"},
               %PreviewRow{key: "i"},
               %PreviewRow{description: "Create a new project with git init", key: ""},
               %PreviewRow{description: "Open Minga review beside your code", key: "SPC v r"}
             ] = model.keys.preview_rows

      assert [
               %PaletteItem{label: "Agent ›", key: "a"},
               %PaletteItem{label: "Project ›", key: "p"},
               %PaletteItem{label: "New project", key: ""},
               %PaletteItem{label: "Review", key: "v r"}
             ] = model.keys.palette_items
    end
  end

  describe "built-in Vim and CUA previews across platforms" do
    test "displays expected built-in Vim shortcuts on :macos and :gtk4" do
      keymap = start_keymap()

      for platform <- [:macos, :gtk4] do
        model =
          OnboardingBuilder.build(
            ctx(onboarding(editing_model: :vim), keymap_server: keymap, platform: platform)
          )

        assert preview_keys(model) == [
                 {"Pause to open which-key with live counts", "SPC"},
                 {"Focus Home composer or enter Insert in a file", "i"},
                 {"Create a new project with git init", "SPC p n"},
                 {"Open Minga review beside your code", "SPC a r"}
               ]

        assert palette_keys(model) == [
                 {"Agent ›", "a"},
                 {"Project ›", "p"},
                 {"New project", "p n"},
                 {"Review", "a r"}
               ]

        assert option_hints(model, :vim) == [
                 {"leader", "SPC"},
                 {"compose", "i"},
                 {"navigate", "j/k"},
                 {"act menu", "g."}
               ]
      end

      macos =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :vim), keymap_server: keymap, platform: :macos)
        )

      gtk4 =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :vim), keymap_server: keymap, platform: :gtk4)
        )

      assert option_hints(macos, :cua) == [
               {"files", "⌘P"},
               {"palette", "⇧⌘P"},
               {"new project", "⇧⌘N"},
               {"keep edit", "⌘↩"}
             ]

      assert option_hints(gtk4, :cua) == [
               {"files", "⌃P"},
               {"palette", "⌃⇧P"},
               {"new project", "⌃⇧N"},
               {"keep edit", "⌃↩"}
             ]
    end

    test "displays expected built-in CUA shortcuts on :macos and :gtk4" do
      keymap = start_keymap()

      macos =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :macos)
        )

      assert macos.keys.palette_title == "Command palette (⇧⌘P)"

      assert preview_keys(macos) == [
               {"Find any file across the project", "⌘P"},
               {"Open command palette", "⇧⌘P"},
               {"Create a new project with git init", "⇧⌘N"},
               {"Keep or reject Minga's edit at cursor", "⌘↩ / ⌘⌫"}
             ]

      assert palette_keys(macos) == [
               {"Find a file", "⌘P"},
               {"New project", "⇧⌘N"},
               {"Review edits", "⇧⌘R"},
               {"File tree", "⌘B"}
             ]

      assert [
               %KeyHint{key: "⌘P", label: "files", tone: :accent},
               %KeyHint{key: "⇧⌘P", label: "palette", tone: :accent},
               %KeyHint{key: "⇧⌘N", label: "new project", tone: :accent},
               %KeyHint{key: "⌘↩", label: "keep edit", tone: :accent}
             ] = Enum.find(macos.keys.options, &(&1.id == :cua)).hints

      gtk4 =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :gtk4)
        )

      assert gtk4.keys.palette_title == "Command palette (⌃⇧P)"

      assert preview_keys(gtk4) == [
               {"Find any file across the project", "⌃P"},
               {"Open command palette", "⌃⇧P"},
               {"Create a new project with git init", "⌃⇧N"},
               {"Keep or reject Minga's edit at cursor", "⌃↩ / ⌃⌫"}
             ]

      assert palette_keys(gtk4) == [
               {"Find a file", "⌃P"},
               {"New project", "⌃⇧N"},
               {"Review edits", "⌃⇧R"},
               {"File tree", "⌃B"}
             ]

      assert [
               %KeyHint{key: "⌃P", label: "files", tone: :accent},
               %KeyHint{key: "⌃⇧P", label: "palette", tone: :accent},
               %KeyHint{key: "⌃⇧N", label: "new project", tone: :accent},
               %KeyHint{key: "⌃↩", label: "keep edit", tone: :accent}
             ] = Enum.find(gtk4.keys.options, &(&1.id == :cua)).hints
    end
  end

  describe "build_model/3" do
    test "returns empty shortcut strings when trie is nil or empty" do
      for trie <- [nil, Bindings.new()], platform <- [:macos, :gtk4] do
        model = OnboardingBuilder.build_model(onboarding(editing_model: :vim), trie, platform)

        assert preview_keys(model) == [
                 {"Pause to open which-key with live counts", "SPC"},
                 {"Focus Home composer or enter Insert in a file", "i"},
                 {"Create a new project with git init", ""},
                 {"Open Minga review beside your code", ""}
               ]

        assert palette_keys(model) == [
                 {"Agent ›", "a"},
                 {"Project ›", "p"},
                 {"New project", ""},
                 {"Review", ""}
               ]
      end
    end
  end
end
