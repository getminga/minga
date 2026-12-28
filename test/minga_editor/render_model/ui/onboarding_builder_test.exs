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
               {"Open Minga review beside your code", "SPC v r"},
               {"Keep or reject Minga's edit at cursor", "y / n"}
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
               {"Open Minga review beside your code", ""},
               {"Keep or reject Minga's edit at cursor", "y / n"}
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
               %PreviewRow{description: "Open Minga review beside your code", key: "SPC v r"},
               %PreviewRow{description: "Keep or reject Minga's edit at cursor", key: "y / n"}
             ] = model.keys.preview_rows

      assert [
               %PaletteItem{label: "Agent ›", key: "a"},
               %PaletteItem{label: "Project ›", key: "p"},
               %PaletteItem{label: "New project", key: ""},
               %PaletteItem{label: "Review", key: "v r"}
             ] = model.keys.palette_items
    end

    test "leaves a displaced CUA default blank on :gtk4 while preserving native macOS menu shortcuts" do
      keymap = start_keymap()
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")

      gtk4 =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :gtk4)
        )

      assert preview_keys(gtk4) == [
               {"Find any file across the project", "⌃P"},
               {"Open command palette", "⌃⇧P"},
               {"Create a new project with git init", ""},
               {"Keep or reject Minga's edit at cursor", "⌃↩ / ⌃⌫"}
             ]

      assert palette_keys(gtk4) == [
               {"Find a file", "⌃P"},
               {"New project", ""},
               {"Review edits", "⌃⇧R"},
               {"File tree", "⌃B"}
             ]

      assert option_hints(gtk4, :cua) == [
               {"files", "⌃P"},
               {"palette", "⌃⇧P"},
               {"new project", ""},
               {"keep edit", "⌃↩"}
             ]

      macos =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :macos)
        )

      assert preview_keys(macos) == [
               {"Find any file across the project", "⌘P"},
               {"Open command palette", "⇧⌘P"},
               {"Create a new project with git init", "⇧⌘N"},
               {"Keep or reject Minga's edit at cursor", "⌘↩ / ⌘⌫"}
             ]

      assert option_hints(macos, :cua) == [
               {"files", "⌘P"},
               {"palette", "⇧⌘P"},
               {"new project", "⇧⌘N"},
               {"keep edit", "⌘↩"}
             ]
    end

    test "shows a live CUA replacement in {:editor, :cua} when the default is displaced" do
      keymap = start_keymap()
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-k", :project_new, "New project")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-p", :new_buffer, "New buffer")

      gtk4 =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :gtk4)
        )

      assert gtk4.keys.palette_title == "Command palette"

      assert preview_keys(gtk4) == [
               {"Find any file across the project", "⌃P"},
               {"Open command palette", ""},
               {"Create a new project with git init", "⌃⇧K"},
               {"Keep or reject Minga's edit at cursor", "⌃↩ / ⌃⌫"}
             ]

      assert palette_keys(gtk4) == [
               {"Find a file", "⌃P"},
               {"New project", "⌃⇧K"},
               {"Review edits", "⌃⇧R"},
               {"File tree", "⌃B"}
             ]

      assert option_hints(gtk4, :cua) == [
               {"files", "⌃P"},
               {"palette", ""},
               {"new project", "⌃⇧K"},
               {"keep edit", "⌃↩"}
             ]
    end

    test "formats Keep/Reject CUA preview cleanly when editor-handled review chords are displaced" do
      cua_trie =
        Minga.Keymap.Scope.Editor.keymap(:cua, [])
        |> Bindings.bind([{13, 0x08}], :newline, "Newline")
        |> Bindings.bind([{13, 0x02}], :newline, "Newline")
        |> Bindings.bind([{127, 0x08}], :delete_before, "Delete")
        |> Bindings.bind([{127, 0x02}], :delete_before, "Delete")

      for platform <- [:macos, :gtk4] do
        model =
          OnboardingBuilder.build_model(
            onboarding(editing_model: :cua),
            nil,
            platform,
            cua_trie: cua_trie
          )

        assert {"Keep or reject Minga's edit at cursor", ""} in preview_keys(model)
      end

      only_reject_trie =
        Minga.Keymap.Scope.Editor.keymap(:cua, [])
        |> Bindings.bind([{13, 0x02}], :newline, "Newline")

      gtk4_only_reject =
        OnboardingBuilder.build_model(
          onboarding(editing_model: :cua),
          nil,
          :gtk4,
          cua_trie: only_reject_trie
        )

      assert {"Keep or reject Minga's edit at cursor", "⌃⌫"} in preview_keys(gtk4_only_reject)
    end

    test "ignores multi-key bindings in {:editor, :cua} when the single-key default is displaced" do
      keymap = start_keymap()
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-x p", :project_new, "New project")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-r p", :task_review, "Review edits")

      gtk4 =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :gtk4)
        )

      assert {"Create a new project with git init", ""} in preview_keys(gtk4)
      assert {"New project", ""} in palette_keys(gtk4)
      assert {"Review edits", ""} in palette_keys(gtk4)
      assert {"new project", ""} in option_hints(gtk4, :cua)
    end

    test "ignores GTK clipboard chords, uppercase modified letters on :gtk4, and Option+printable on :macos" do
      keymap = start_keymap()
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-c", :project_new, "New project")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-K", :project_new, "New project")
      :ok = Active.bind(keymap, {:editor, :cua}, "M-k", :keep_minga_change, "Keep")

      gtk4 =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :gtk4)
        )

      assert {"Create a new project with git init", ""} in preview_keys(gtk4)
      assert {"New project", ""} in palette_keys(gtk4)
      assert {"new project", ""} in option_hints(gtk4, :cua)
      assert {"Keep or reject Minga's edit at cursor", "⌥K / ⌃⌫"} in preview_keys(gtk4)
      assert {"keep edit", "⌥K"} in option_hints(gtk4, :cua)

      macos =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :macos)
        )

      assert {"Keep or reject Minga's edit at cursor", "⌘↩ / ⌘⌫"} in preview_keys(macos)
      assert {"keep edit", "⌘↩"} in option_hints(macos, :cua)
    end

    test "leaves Vim preview blank when SPC p shadows SPC p n and ignores C-g in {:editor, :cua}" do
      keymap = start_keymap()
      :ok = Active.bind(keymap, :normal, "SPC p", :new_buffer, "New buffer")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-g", :keep_minga_change, "Keep")

      vim_model =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :vim), keymap_server: keymap, platform: :gtk4)
        )

      assert {"Create a new project with git init", ""} in preview_keys(vim_model)
      assert {"New project", ""} in palette_keys(vim_model)
      assert {"keep edit", "⌃↩"} in option_hints(vim_model, :cua)

      cua_macos =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :macos)
        )

      assert {"Keep or reject Minga's edit at cursor", "⌘↩ / ⌘⌫"} in preview_keys(cua_macos)
    end

    test "preserves Shift in Vim SPC C-S-k and accepts plain x in {:editor, :cua} on :gtk4" do
      keymap = start_keymap()
      :ok = Active.unbind(keymap, :normal, "SPC p n")
      :ok = Active.bind(keymap, :normal, "SPC C-S-k", :project_new, "New project")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")
      :ok = Active.bind(keymap, {:editor, :cua}, "x", :project_new, "New project")

      vim_model =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :vim), keymap_server: keymap, platform: :gtk4)
        )

      assert {"Create a new project with git init", "SPC C-S-k"} in preview_keys(vim_model)
      assert {"New project", "C-S-k"} in palette_keys(vim_model)
      assert {"new project", "x"} in option_hints(vim_model, :cua)

      cua_gtk4 =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :gtk4)
        )

      assert {"Create a new project with git init", "x"} in preview_keys(cua_gtk4)
      assert {"New project", "x"} in palette_keys(cua_gtk4)
    end

    test "prefers reachable CUA overrides on :macos and filters Vim clipboard/Backspace/global/Escape and GTK IM/Unicode interceptions" do
      keymap = start_keymap()
      :ok = Active.unbind(keymap, :normal, "SPC p n")
      :ok = Active.bind(keymap, :normal, "SPC C-S-c", :project_new, "New project")
      :ok = Active.bind(keymap, :normal, "SPC C-s", :project_new, "New project")
      :ok = Active.bind(keymap, :normal, "SPC C-q", :project_new, "New project")
      :ok = Active.bind(keymap, :normal, "SPC ESC", :project_new, "New project")
      :ok = Active.unbind(keymap, :normal, "SPC a r")
      :ok = Active.bind(keymap, :normal, "SPC DEL", :task_review, "Review edits")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-u", :project_new, "New project")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-e", :task_review, "Review edits")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-É", :task_review, "Review edits")

      vim_gtk4_blocked =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :vim), keymap_server: keymap, platform: :gtk4)
        )

      assert {"Create a new project with git init", ""} in preview_keys(vim_gtk4_blocked)
      assert {"Open Minga review beside your code", ""} in preview_keys(vim_gtk4_blocked)

      cua_gtk4_blocked =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :gtk4)
        )

      assert {"Create a new project with git init", ""} in preview_keys(cua_gtk4_blocked)
      assert {"New project", ""} in palette_keys(cua_gtk4_blocked)
      assert {"Review edits", "⌃⇧R"} in palette_keys(cua_gtk4_blocked)

      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-k", :project_new, "New project")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-É", :keep_minga_change, "Keep")

      vim_gtk4 =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :vim), keymap_server: keymap, platform: :gtk4)
        )

      assert {"Create a new project with git init", ""} in preview_keys(vim_gtk4)
      assert {"Open Minga review beside your code", ""} in preview_keys(vim_gtk4)
      assert {"New project", ""} in palette_keys(vim_gtk4)
      assert {"Review", ""} in palette_keys(vim_gtk4)

      cua_macos =
        OnboardingBuilder.build(
          ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: :macos)
        )

      assert {"Create a new project with git init", "⌃⇧K"} in preview_keys(cua_macos)
      assert {"Keep or reject Minga's edit at cursor", "⌘↩ / ⌘⌫"} in preview_keys(cua_macos)
      assert {"New project", "⌃⇧K"} in palette_keys(cua_macos)
      assert {"new project", "⌃⇧K"} in option_hints(cua_macos, :cua)
    end

    test "preserves C-ß as ⌃ß in the onboarding preview on both :gtk4 and :macos" do
      keymap = start_keymap()
      :ok = Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")
      :ok = Active.bind(keymap, {:editor, :cua}, "C-ß", :project_new, "New project")

      for platform <- [:gtk4, :macos] do
        model =
          OnboardingBuilder.build(
            ctx(onboarding(editing_model: :cua), keymap_server: keymap, platform: platform)
          )

        assert {"Create a new project with git init", "⌃ß"} in preview_keys(model)
        assert {"New project", "⌃ß"} in palette_keys(model)
        assert {"new project", "⌃ß"} in option_hints(model, :cua)
      end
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
                 {"Open Minga review beside your code", "SPC a r"},
                 {"Keep or reject Minga's edit at cursor", "y / n"}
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
                 {"Open Minga review beside your code", ""},
                 {"Keep or reject Minga's edit at cursor", "y / n"}
               ]

        assert palette_keys(model) == [
                 {"Agent ›", "a"},
                 {"Project ›", "p"},
                 {"New project", ""},
                 {"Review", ""}
               ]
      end
    end

    test "builds verified gateway preview from existing_gateway_names without reading disk" do
      state =
        Onboarding.new(
          origin: :setup,
          config_path: "/nonexistent/minga/config.exs",
          gui_settings_path: "/nonexistent/minga/gui_settings.exs",
          steps: [:keys, :appearance, :ai, :integrations, :extras],
          existing_gateway_names: MapSet.new(["existing"]),
          rollback_snapshot: %{
            editing_model: :vim,
            theme: :catppuccin_frappe,
            font_family: "JetBrains Mono",
            font_size: 14,
            font_ligatures: true,
            font_size_override: nil
          }
        )
        |> Onboarding.select_step(:extras)
        |> Onboarding.set_gateway_name("company")
        |> Onboarding.set_gateway_base_url("https://gateway.example.com/v1")
        |> Onboarding.set_gateway_token("secret-token")
        |> then(fn s ->
          ref = make_ref()

          s
          |> Onboarding.start_gateway_verify(ref)
          |> Onboarding.apply_gateway_verify_result(
            ref,
            Onboarding.gateway_draft_fingerprint(s),
            {:ok, ["gpt-4.1"]}
          )
        end)

      changes = Onboarding.draft_changes(state)
      assert changes.new_gateway.name == "company"
      assert Onboarding.finish_plan_info(state).has_gateway? == true

      model = OnboardingBuilder.build_model(state, nil, :macos)
      assert Enum.any?(model.extras.finish_tasks, &String.contains?(&1.label, "gateway"))
    end
  end
end
