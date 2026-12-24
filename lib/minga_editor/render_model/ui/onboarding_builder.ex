defmodule MingaEditor.RenderModel.UI.OnboardingBuilder do
  @moduledoc """
  Builds the semantic `Minga.RenderModel.UI.Onboarding` render model from `ModalOverlay` state (#6085).

  Resolves all displayed shortcuts exclusively through `Minga.Keymap.ShortcutDisplay` with the live leader trie so user-remapped leader keys are reflected accurately and non-macOS platforms receive `⌃` chords with zero `⌘` glyphs. Emits `font_zoom_hint` only when `platform == :macos`.
  """

  alias Minga.Config.OnboardingWriter
  alias Minga.Keymap.Active
  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Scope
  alias Minga.Keymap.ShortcutDisplay
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias Minga.RenderModel.UI.Onboarding, as: OnboardingModel
  alias Minga.RenderModel.UI.Onboarding.AppearanceSection
  alias Minga.RenderModel.UI.Onboarding.EditingModelOption
  alias Minga.RenderModel.UI.Onboarding.Header
  alias Minga.RenderModel.UI.Onboarding.KeyHint
  alias Minga.RenderModel.UI.Onboarding.KeysSection
  alias Minga.RenderModel.UI.Onboarding.Nav
  alias Minga.RenderModel.UI.Onboarding.PaletteItem
  alias Minga.RenderModel.UI.Onboarding.PreviewRow
  alias Minga.RenderModel.UI.Onboarding.Step
  alias Minga.RenderModel.UI.Onboarding.ThemeOption
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.Onboarding

  @theme_metadata %{
    catppuccin_frappe: {"Catppuccin Frappé", "Balanced low-glare dark (default)"},
    catppuccin_latte: {"Catppuccin Latte", "Warm daylight theme tuned for light contrast"},
    astrodark: {"AstroDark", "High-contrast deep charcoal canvas"}
  }

  @macos_font_zoom_hint "⌘+ and ⌘- zoom live anytime"
  @ligature_sample "|> -> != <= >= =>"

  @doc "Builds the onboarding render model for the current frame context."
  @spec build(Context.t()) :: OnboardingModel.t()
  def build(
        %Context{
          intent: %{
            frame: %{
              shell_state: %ShellState{modal: {:onboarding, %Onboarding{} = onboarding}}
            }
          }
        } = ctx
      ) do
    keymap_server = EmptyStateBuilder.keymap_server(ctx)
    trie = EmptyStateBuilder.leader_trie(keymap_server)
    plat = EmptyStateBuilder.platform(ctx)

    build_model(onboarding, trie, plat,
      cua_trie: editor_cua_trie(keymap_server),
      cua_overrides: editor_cua_overrides(keymap_server)
    )
  end

  def build(%Context{}), do: OnboardingModel.hidden()

  @doc "Builds a visible `Minga.RenderModel.UI.Onboarding` from onboarding state, live leader trie, platform, and optional effective CUA bindings."
  @spec build_model(
          Onboarding.t(),
          Bindings.node_t() | nil,
          ShortcutDisplay.platform(),
          keyword()
        ) ::
          OnboardingModel.t()
  def build_model(%Onboarding{} = onboarding, trie, platform, opts \\ []) do
    step_index = Onboarding.active_step_index(onboarding)
    total_steps = length(onboarding.steps)

    cua_opts = [
      cua_trie: Keyword.get_lazy(opts, :cua_trie, fn -> Scope.Editor.keymap(:cua, []) end),
      cua_overrides: Keyword.get(opts, :cua_overrides)
    ]

    %OnboardingModel{
      visible?: true,
      step_index: step_index,
      steps: build_steps(onboarding),
      header: build_header(onboarding, step_index, total_steps),
      keys: build_keys(onboarding, trie, platform, cua_opts),
      appearance: build_appearance(onboarding, platform),
      config_preview_lines:
        OnboardingWriter.preview_lines(
          Onboarding.draft_options(onboarding),
          onboarding.active_step
        ),
      nav: build_nav(onboarding, step_index)
    }
  end

  @spec build_steps(Onboarding.t()) :: [Step.t()]
  defp build_steps(%Onboarding{} = onboarding) do
    Enum.map(onboarding.steps, fn step ->
      %Step{
        id: Atom.to_string(step),
        label: step_label(step),
        subtitle: step_subtitle(onboarding, step),
        completed?: MapSet.member?(onboarding.completed_steps, step)
      }
    end)
  end

  @spec step_label(Onboarding.step_id()) :: String.t()
  defp step_label(:keys), do: "Keys"
  defp step_label(:appearance), do: "Appearance"

  @spec step_subtitle(Onboarding.t(), Onboarding.step_id()) :: String.t()
  defp step_subtitle(%Onboarding{active_step: :keys, editing_model: :vim}, :keys),
    do: "Vim · SPC"

  defp step_subtitle(%Onboarding{active_step: :keys, editing_model: :cua}, :keys),
    do: "CUA"

  defp step_subtitle(%Onboarding{editing_model: :vim}, :keys),
    do: "Vim · SPC"

  defp step_subtitle(%Onboarding{editing_model: :cua}, :keys),
    do: "CUA"

  defp step_subtitle(%Onboarding{active_step: :appearance} = onboarding, :appearance) do
    short_theme = short_theme_label(onboarding.theme)
    short_font = onboarding |> Onboarding.persisted_font_family() |> short_font_label()
    "#{short_theme} · #{short_font} #{onboarding.font_size}"
  end

  defp step_subtitle(%Onboarding{completed_steps: completed} = onboarding, :appearance) do
    if MapSet.member?(completed, :appearance) do
      short_theme = short_theme_label(onboarding.theme)
      short_font = onboarding |> Onboarding.persisted_font_family() |> short_font_label()
      "#{short_theme} · #{short_font} #{onboarding.font_size}"
    else
      "Up next"
    end
  end

  @spec short_theme_label(atom()) :: String.t()
  defp short_theme_label(:catppuccin_frappe), do: "Frappé"
  defp short_theme_label(:catppuccin_latte), do: "Latte"
  defp short_theme_label(:astrodark), do: "AstroDark"
  defp short_theme_label(other), do: Atom.to_string(other)

  @spec short_font_label(String.t()) :: String.t()
  defp short_font_label(name) do
    name |> String.split(" ") |> List.first() || name
  end

  @spec build_header(Onboarding.t(), non_neg_integer(), non_neg_integer()) :: Header.t()
  defp build_header(%Onboarding{} = onboarding, step_index, total_steps) do
    %Header{
      header_subtitle: "Set up once, edit anytime in #{onboarding.config_path_display}.",
      config_path_display: onboarding.config_path_display,
      save_error: onboarding.save_error,
      status_label: "#{step_index + 1} of #{total_steps}"
    }
  end

  @spec build_keys(
          Onboarding.t(),
          Bindings.node_t() | nil,
          ShortcutDisplay.platform(),
          [ShortcutDisplay.format_opt()]
        ) ::
          KeysSection.t()
  defp build_keys(%Onboarding{editing_model: model}, trie, platform, cua_opts) do
    vim_selected? = model == :vim
    cua_selected? = model == :cua

    find_file_cua = ShortcutDisplay.format(trie, :project_find_file, :cua, platform, cua_opts)
    palette_cua = ShortcutDisplay.format(trie, :command_palette, :cua, platform, cua_opts)
    new_project_cua = ShortcutDisplay.format(trie, :project_new, :cua, platform, cua_opts)
    keep_cua = ShortcutDisplay.format(trie, :keep_minga_change, :cua, platform, cua_opts)
    reject_cua = ShortcutDisplay.format(trie, :reject_minga_change, :cua, platform, cua_opts)
    review_cua = ShortcutDisplay.format(trie, :task_review, :cua, platform, cua_opts)
    tree_cua = ShortcutDisplay.format(trie, :toggle_file_tree, :cua, platform, cua_opts)

    new_project_vim = ShortcutDisplay.format(trie, :project_new, :vim, platform)
    review_vim = ShortcutDisplay.format(trie, :task_review, :vim, platform)

    cua_desc =
      if platform == :macos do
        "Type directly anywhere with native macOS shortcuts. Home focuses the prompt composer immediately on launch."
      else
        "Type directly anywhere with native Linux shortcuts. Home focuses the prompt composer immediately on launch."
      end

    vim_tone = if vim_selected?, do: :accent, else: :none
    cua_tone = if cua_selected?, do: :accent, else: :none

    options = [
      %EditingModelOption{
        id: :vim,
        title: "Vim and Doom leader",
        badge: "Recommended",
        description:
          "Modal editing in buffers, SPC as a discoverable mnemonic leader, and single-letter actions in review and agent lists.",
        selected?: vim_selected?,
        hints: [
          %KeyHint{key: "SPC", label: "leader", tone: vim_tone},
          %KeyHint{key: "i", label: "compose", tone: vim_tone},
          %KeyHint{key: "j/k", label: "navigate", tone: vim_tone},
          %KeyHint{key: "g.", label: "act menu", tone: vim_tone}
        ]
      },
      %EditingModelOption{
        id: :cua,
        title: "CUA (standard desktop)",
        badge: "No modes",
        description: cua_desc,
        selected?: cua_selected?,
        hints: [
          %KeyHint{key: find_file_cua, label: "files", tone: cua_tone},
          %KeyHint{key: palette_cua, label: "palette", tone: cua_tone},
          %KeyHint{key: new_project_cua, label: "new project", tone: cua_tone},
          %KeyHint{key: keep_cua, label: "keep edit", tone: cua_tone}
        ]
      }
    ]

    case model do
      :vim ->
        %KeysSection{
          editing_model: :vim,
          options: options,
          preview_title: "Live workflow preview",
          preview_badge: "NORMAL · VIM",
          preview_rows: [
            %PreviewRow{description: "Pause to open which-key with live counts", key: "SPC"},
            %PreviewRow{description: "Focus Home composer or enter Insert in a file", key: "i"},
            %PreviewRow{description: "Create a new project with git init", key: new_project_vim},
            %PreviewRow{description: "Open Minga review beside your code", key: review_vim},
            %PreviewRow{description: "Keep or reject Minga's edit at cursor", key: "y / n"}
          ],
          palette_title: "Docked which-key (SPC)",
          palette_crumb: "a agent ›",
          palette_items: [
            %PaletteItem{label: "Agent ›", key: "a", muted?: true},
            %PaletteItem{label: "Project ›", key: "p", muted?: true},
            %PaletteItem{label: "New project", key: strip_leader(new_project_vim), muted?: false},
            %PaletteItem{label: "Review", key: strip_leader(review_vim), muted?: false}
          ]
        }

      :cua ->
        %KeysSection{
          editing_model: :cua,
          options: options,
          preview_title: "Live workflow preview",
          preview_badge: "CUA · MODELESS",
          preview_rows: [
            %PreviewRow{description: "Find any file across the project", key: find_file_cua},
            %PreviewRow{description: "Open command palette", key: palette_cua},
            %PreviewRow{description: "Create a new project with git init", key: new_project_cua},
            %PreviewRow{
              description: "Keep or reject Minga's edit at cursor",
              key: join_pair_keys(keep_cua, reject_cua)
            }
          ],
          palette_title: cua_palette_title(palette_cua),
          palette_crumb: "Agent actions ›",
          palette_items: [
            %PaletteItem{label: "Find a file", key: find_file_cua, muted?: false},
            %PaletteItem{label: "New project", key: new_project_cua, muted?: false},
            %PaletteItem{label: "Review edits", key: review_cua, muted?: false},
            %PaletteItem{label: "File tree", key: tree_cua, muted?: false}
          ]
        }
    end
  end

  @spec build_appearance(Onboarding.t(), ShortcutDisplay.platform()) :: AppearanceSection.t()
  defp build_appearance(%Onboarding{} = onboarding, platform) do
    theme_options =
      Enum.map(Onboarding.bundled_themes(), fn theme_atom ->
        {label, desc} = Map.fetch!(@theme_metadata, theme_atom)

        %ThemeOption{
          id: Atom.to_string(theme_atom),
          label: label,
          description: desc,
          selected?: onboarding.theme == theme_atom
        }
      end)

    sample_lines =
      if onboarding.active_step == :appearance, do: Onboarding.sample_lines(), else: []

    %AppearanceSection{
      theme: Atom.to_string(onboarding.theme),
      theme_options: theme_options,
      font_family: onboarding.font_family,
      font_options: Onboarding.font_options(onboarding),
      custom_font_selected?: onboarding.custom_font_selected?,
      custom_font_text: onboarding.custom_font_text,
      custom_font_focused?: onboarding.custom_font_focused?,
      custom_font_status: onboarding.custom_font_status,
      custom_font_status_text: Onboarding.custom_font_status_text(onboarding.custom_font_status),
      font_size: onboarding.font_size,
      font_ligatures?: onboarding.font_ligatures?,
      font_zoom_hint: if(platform == :macos, do: @macos_font_zoom_hint, else: ""),
      ligature_sample: @ligature_sample,
      sample_lines: sample_lines
    }
  end

  @spec build_nav(Onboarding.t(), non_neg_integer()) :: Nav.t()
  defp build_nav(%Onboarding{} = onboarding, step_index) do
    final? = Onboarding.final_step?(onboarding)
    can_back? = step_index > 0

    next_label =
      if final? do
        "Finish"
      else
        next_step = Enum.at(onboarding.steps, step_index + 1)
        "Next: #{step_label(next_step)}"
      end

    footer_move_key = if onboarding.editing_model == :cua, do: "↑↓", else: "j/k"

    %Nav{
      can_back?: can_back?,
      can_next?: true,
      next_label: next_label,
      next_key: "↩",
      back_label: if(can_back?, do: "Back", else: ""),
      back_key: if(can_back?, do: "⌫", else: ""),
      skip_label: if(onboarding.origin == :first_run, do: "Skip with defaults", else: "Cancel"),
      skip_key: "esc",
      footer_move_key: footer_move_key,
      footer_move_label: "move",
      footer_next_key: "↩",
      footer_next_label: if(final?, do: "finish", else: "next")
    }
  end

  @spec strip_leader(String.t()) :: String.t()
  defp strip_leader("SPC " <> rest), do: rest
  defp strip_leader(other), do: other

  @spec join_pair_keys(String.t(), String.t()) :: String.t()
  defp join_pair_keys("", ""), do: ""
  defp join_pair_keys(first, ""), do: first
  defp join_pair_keys("", second), do: second
  defp join_pair_keys(first, second), do: "#{first} / #{second}"

  @spec cua_palette_title(String.t()) :: String.t()
  defp cua_palette_title(""), do: "Command palette"
  defp cua_palette_title(chord), do: "Command palette (#{chord})"

  @spec editor_cua_trie(GenServer.server()) :: Bindings.node_t()
  defp editor_cua_trie(keymap_server) do
    Scope.keymap_node(:editor, :cua, keymap_server: keymap_server)
  rescue
    ArgumentError -> Scope.Editor.keymap(:cua, [])
  catch
    :exit, _ -> Scope.Editor.keymap(:cua, [])
  end

  @spec editor_cua_overrides(GenServer.server()) :: Bindings.node_t()
  defp editor_cua_overrides(keymap_server) do
    Active.scope_trie(keymap_server, :editor, :cua)
  rescue
    ArgumentError -> Bindings.new()
  catch
    :exit, _ -> Bindings.new()
  end
end
