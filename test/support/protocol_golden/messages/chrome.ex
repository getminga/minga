defmodule Minga.Test.ProtocolGolden.Messages.Chrome do
  @moduledoc """
  Message golden fixtures for the hand-decoded chrome opcodes: theme, separators, file tree, sidebars, observatory, settings, menu bar, status bar, picker, hover, completion and empty state.
  """

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.CompletionEncoder
  alias Minga.Frontend.Adapter.GUI.ConfigStateEncoder
  alias Minga.Frontend.Adapter.GUI.CursorAnimationEncoder
  alias Minga.Frontend.Adapter.GUI.EmptyStateEncoder
  alias Minga.Frontend.Adapter.GUI.FileTreeEncoder
  alias Minga.Frontend.Adapter.GUI.HoverPopupEncoder
  alias Minga.Frontend.Adapter.GUI.LineSpacingEncoder
  alias Minga.Frontend.Adapter.GUI.MenuBarEncoder
  alias Minga.Frontend.Adapter.GUI.ObservatoryEncoder
  alias Minga.Frontend.Adapter.GUI.PickerEncoder
  alias Minga.Frontend.Adapter.GUI.SidebarsEncoder
  alias Minga.Frontend.Adapter.GUI.SplitSeparatorsEncoder
  alias Minga.Frontend.Adapter.GUI.StatusBarEncoder
  alias Minga.Frontend.Adapter.GUI.ThemeEncoder
  alias Minga.RenderModel.UI.Completion
  alias Minga.RenderModel.UI.ConfigState
  alias Minga.RenderModel.UI.CursorAnimation
  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.EmptyState
  alias Minga.RenderModel.UI.FileTree
  alias Minga.RenderModel.UI.FileTree.Editing
  alias Minga.RenderModel.UI.FileTree.Flags
  alias Minga.RenderModel.UI.FileTree.Row
  alias Minga.RenderModel.UI.HoverPopup
  alias Minga.RenderModel.UI.LineSpacing
  alias Minga.RenderModel.UI.Observatory
  alias Minga.RenderModel.UI.Picker
  alias Minga.RenderModel.UI.Sidebars
  alias Minga.RenderModel.UI.SplitSeparators
  alias Minga.RenderModel.UI.StatusBar
  alias Minga.RenderModel.UI.Theme
  alias Minga.Test.ProtocolGolden.Messages
  alias Minga.Test.ProtocolGolden.Schema

  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    theme_fixtures() ++
      split_separator_fixtures() ++
      line_spacing_fixtures() ++
      cursor_animation_fixtures() ++
      menu_bar_fixtures() ++
      file_tree_fixtures() ++
      sidebar_fixtures() ++
      observatory_fixtures() ++
      config_state_fixtures() ++
      hover_action_fixtures() ++
      empty_state_fixtures() ++
      completion_selection_fixtures() ++
      picker_fixtures() ++
      status_bar_fixtures()
  end

  @spec encoded({binary() | nil, Caches.t()}) :: binary()
  defp encoded({bytes, _caches}) when is_binary(bytes), do: bytes

  # ── gui_theme ─────────────────────────────────────────────────────────────

  defp theme_fixtures do
    for {label, slots} <- [
          {"empty", []},
          {"typical", [{0x01, 0x282C34}, {0x02, 0xABB2BF}, {0x40, 0x61AFEF}]},
          {"max_count", for(slot <- 0..254, do: {slot, slot * 0x010101})}
        ] do
      Messages.inbound(
        "gui_theme",
        label,
        encoded(ThemeEncoder.encode(%Theme{name: :golden, color_slots: slots}, Caches.new())),
        record(
          slots:
            list(
              8,
              for {slot, color} <- slots do
                <<r, g, b>> = <<color::24>>
                record(slot_id: u8(slot), r: u8(r), g: u8(g), b: u8(b))
              end
            )
        )
      )
    end
  end

  # ── gui_split_separators ──────────────────────────────────────────────────

  defp split_separator_fixtures do
    for {label, verticals, horizontals} <- [
          {"no_splits", [], []},
          {"vertical_and_horizontal", [{40, 0, 23}, {81, 1, 22}], [{12, 0, 40}]},
          {"max_values", [{0xFFFF, 0xFFFF, 0xFFFF}], [{0xFFFF, 0xFFFF, 0xFFFF}]}
        ] do
      model = %SplitSeparators{
        border_color_rgb: 0x3E4451,
        verticals: verticals,
        horizontals: horizontals
      }

      Messages.inbound(
        "gui_split_separators",
        label,
        encoded(SplitSeparatorsEncoder.encode(model, Caches.new())),
        record(
          bg: rgb(0x3E4451),
          verticals:
            list(
              8,
              for(
                {col, s, e} <- verticals,
                do: record(col: u16(col), start_row: u16(s), end_row: u16(e))
              )
            ),
          horizontals:
            list(
              8,
              for(
                {row, col, w} <- horizontals,
                do: record(row: u16(row), col: u16(col), width: u16(w))
              )
            )
        )
      )
    end
  end

  # ── gui_line_spacing and gui_cursor_animation ─────────────────────────────

  defp line_spacing_fixtures do
    for {label, multiplier, x100} <- [
          {"default", 1.0, 100},
          {"relaxed", 1.25, 125},
          {"tight", 0.8, 80}
        ] do
      Messages.inbound(
        "gui_line_spacing",
        label,
        LineSpacingEncoder.encode_command(%LineSpacing{multiplier: multiplier}),
        record(spacing_x100: u16(x100))
      )
    end
  end

  defp cursor_animation_fixtures do
    for {label, enabled, byte} <- [{"enabled", true, 1}, {"disabled", false, 0}] do
      Messages.inbound(
        "gui_cursor_animation",
        label,
        CursorAnimationEncoder.encode_command(%CursorAnimation{enabled?: enabled}),
        record(enabled: u8(byte))
      )
    end
  end

  # ── gui_menu_bar ──────────────────────────────────────────────────────────

  defp menu_bar_fixtures do
    group = %{path: "f", label: "File", section: "", kind: :group, command: "", platform_key: ""}

    save = %{
      path: "f s",
      label: "Save file",
      section: "Files",
      kind: :command,
      command: "save",
      platform_key: "⌘S"
    }

    unicode = %{
      path: "a λ",
      label: "Ask λ — café",
      section: "Agent",
      kind: :command,
      command: "",
      platform_key: ""
    }

    for {label, items} <- [{"empty", []}, {"group_and_commands", [group, save, unicode]}] do
      Messages.inbound(
        "gui_menu_bar",
        label,
        MenuBarEncoder.encode_command(items),
        record(
          items:
            list(
              16,
              for item <- items do
                record(
                  path: str16(item.path),
                  label: str16(item.label),
                  section: str16(item.section),
                  kind: u8(if(item.kind == :group, do: 1, else: 0)),
                  command: str16(item.command),
                  platform_key: str8(item.platform_key)
                )
              end
            )
        )
      )
    end
  end

  # ── gui_file_tree and gui_file_tree_selection ─────────────────────────────

  defp file_tree_fixtures do
    root = "/home/me/src/minga"

    dir = %Row{
      id: "lib",
      path: root <> "/lib",
      name: "lib",
      icon: "",
      icon_color: 0x61AFEF,
      depth: 0,
      guides: [],
      flags: %Flags{directory?: true, expanded?: true},
      git_status: :modified,
      diagnostics: {1, 2, 3, 4},
      heat_level: 4
    }

    file = %Row{
      id: "lib/café λ.ex",
      path: root <> "/lib/café λ.ex",
      name: "café λ.ex",
      icon: "",
      depth: 1,
      guides: [true, false],
      flags: %Flags{active?: true, dirty?: true, last_child?: true},
      git_status: :untracked,
      heat_level: 0
    }

    editing = %Row{
      id: "lib/new",
      path: root <> "/lib/new",
      name: "new",
      icon: "",
      depth: 1,
      guides: [true],
      editing: %Editing{type: :rename, text: "renamed.ex", token: 0xFFFF_FFFF},
      git_status: :deleted
    }

    invalid = %Row{
      id: "bin",
      path: root <> "/" <> @invalid_utf8,
      name: @invalid_utf8,
      icon: "",
      depth: 0,
      guides: []
    }

    empty = %EmptyList{
      glyph: "◇",
      title: "This folder is empty",
      why: "",
      selected: 1,
      actions: [
        %EmptyList.Action{id: "new_file", key: "a", label: "New file"},
        %EmptyList.Action{id: "new_folder", key: "A", label: "New folder"}
      ]
    }

    close = %EmptyList.Action{id: "close", key: "q", label: "Close"}

    models = [
      {"hidden", %FileTree{status: :hidden, root_path: root, generation: 1}},
      {"hidden_no_root", %FileTree{status: :hidden}},
      {"loading",
       %FileTree{status: :loading, root_path: root, generation: 2, tree_width: 30, focused?: true}},
      {"empty_with_close_hint",
       %FileTree{
         status: :empty,
         root_path: root,
         generation: 3,
         tree_width: 30,
         focused?: true,
         empty: empty,
         close_hint: close
       }},
      {"empty_without_actions",
       %FileTree{
         status: :empty,
         root_path: root,
         generation: 3,
         empty: %EmptyList{title: "Nothing here"}
       }},
      {"error",
       %FileTree{status: {:error, "permission denied: /root"}, root_path: "/root", generation: 4}},
      {"ready_rows",
       %FileTree{
         status: :ready,
         root_path: root,
         generation: 0xFFFF_FFFF,
         tree_width: 0xFFFF,
         focused?: true,
         local_navigation?: true,
         selected_id: "lib/café λ.ex",
         rows: [dir, file, editing]
       }},
      {"ready_invalid_utf8",
       %FileTree{status: :ready, root_path: root, generation: 5, rows: [invalid]}}
    ]

    trees =
      for {label, model} <- models do
        Messages.inbound(
          "gui_file_tree",
          label,
          FileTreeEncoder.encode_command(model),
          file_tree_body(model)
        )
      end

    # The BEAM sends a selection-only update when the rows are unchanged and only the selection moved.
    base = %FileTree{
      status: :ready,
      root_path: root,
      generation: 9,
      rows: [dir, file],
      selected_id: "lib"
    }

    {_full, caches} = FileTreeEncoder.encode(base, Caches.new())

    selections =
      for {label, selected, focused} <- [
            {"focused", "lib/café λ.ex", true},
            {"unfocused_empty_id", "", false}
          ] do
        Messages.inbound(
          "gui_file_tree_selection",
          label,
          encoded(
            FileTreeEncoder.encode(%{base | selected_id: selected, focused?: focused}, caches)
          ),
          record(
            flags: u8(if(focused, do: 1, else: 0)),
            generation: u32(9),
            selected_id: str16(selected)
          )
        )
      end

    trees ++ selections
  end

  defp file_tree_body(%FileTree{} = model) do
    root = model.root_path || ""

    {state, reason} =
      case model.status do
        :hidden -> {0, ""}
        :loading -> {1, ""}
        :empty -> {2, ""}
        :ready -> {3, ""}
        {:error, reason} -> {4, reason}
      end

    flags =
      Enum.sum([
        if(model.status != :hidden, do: 0x01, else: 0),
        if(model.focused?, do: 0x02, else: 0),
        if(model.status == :empty, do: 0x10, else: 0),
        if(model.local_navigation?, do: 0x20, else: 0)
      ])

    trailing =
      Enum.reject(
        [
          model.empty && {:empty_list, Schema.structure("empty_list", empty_wire(model.empty))},
          model.close_hint &&
            {:close_hint,
             Schema.structure(
               "empty_list_action",
               Map.take(Map.from_struct(model.close_hint), [:id, :key, :label])
             )}
        ],
        &(&1 in [nil, false])
      )

    record(
      [
        version: u8(4),
        tree_flags: u8(flags),
        tree_state: u8(state),
        generation: u32(model.generation),
        selected_id: str16(model.selected_id),
        root: str16(root),
        tree_width: u16(model.tree_width),
        row_count: u16(length(model.rows)),
        error_reason: str16(reason),
        rows: list(nil, Enum.map(model.rows, &file_tree_row(&1, root, model)))
      ]
      |> Enum.map(fn
        {:row_count, node} -> {nil, node}
        other -> other
      end)
      |> Kernel.++(trailing)
    )
  end

  defp empty_wire(%EmptyList{} = empty) do
    %{
      glyph: empty.glyph,
      title: empty.title,
      why: empty.why,
      selected: empty.selected,
      actions: Enum.map(empty.actions, &%{id: &1.id, key: &1.key, label: &1.label})
    }
  end

  defp file_tree_row(%Row{} = row, root, %FileTree{} = model) do
    {errors, warnings, info, hints} = row.diagnostics

    row_flags =
      Enum.sum([
        if(row.flags.directory?, do: 0x01, else: 0),
        if(row.flags.expanded?, do: 0x02, else: 0),
        if(row.id == model.selected_id, do: 0x04, else: 0),
        if(model.focused?, do: 0x08, else: 0),
        if(row.flags.active?, do: 0x10, else: 0),
        if(row.flags.dirty?, do: 0x20, else: 0),
        if(row.editing != nil, do: 0x40, else: 0),
        if(row.flags.last_child?, do: 0x80, else: 0)
      ])

    git = %{nil: 0, modified: 1, staged: 2, untracked: 3, conflict: 4, renamed: 5, deleted: 6}
    editing_types = %{new_file: 0, new_folder: 1, rename: 2}

    record(
      path_hash: u32(:erlang.phash2(row.id, 0xFFFFFFFF)),
      row_flags: u16(row_flags),
      depth: u8(row.depth),
      git_status: u8(Map.fetch!(git, row.git_status)),
      diagnostic_error_count: u16(errors),
      diagnostic_warning_count: u16(warnings),
      diagnostic_info_count: u16(info),
      diagnostic_hint_count: u16(hints),
      guides: list(8, Enum.map(row.guides, &u8(if(&1, do: 1, else: 0)))),
      id: str16(row.id),
      path: str16(row.path),
      rel_path: str16(Path.relative_to(row.path, root)),
      name: str16(row.name),
      icon: str8(row.icon),
      editing_type:
        u8(if(row.editing, do: Map.fetch!(editing_types, row.editing.type), else: 0xFF)),
      editing_token: u32(if(row.editing, do: row.editing.token, else: 0)),
      editing_text: str16(if(row.editing, do: row.editing.text, else: "")),
      icon_color: rgb(row.icon_color),
      heat_level: u8(if(row.heat_level, do: row.heat_level, else: 0xFF))
    )
  end

  # ── gui_sidebars ──────────────────────────────────────────────────────────

  defp sidebar_fixtures do
    tree = %Sidebars.Sidebar{
      id: "file_tree",
      display_name: "Files",
      semantic_kind: "file_tree",
      icon: "",
      order: 1,
      visible?: true,
      focused?: true,
      preferred_width: 30,
      badge_count: nil
    }

    git = %Sidebars.Sidebar{
      id: "git_status",
      display_name: "Git — café",
      semantic_kind: "git_status",
      icon: "",
      order: 0,
      preferred_width: 0xFFFF,
      badge_count: 12
    }

    unknown = %Sidebars.Sidebar{
      id: "x.λ",
      display_name: "",
      semantic_kind: "someday",
      order: 0xFFFF,
      badge_count: 0
    }

    for {label, model} <- [
          {"empty", %Sidebars{active_id: nil, sidebars: []}},
          {"sorted_by_order", %Sidebars{active_id: "file_tree", sidebars: [tree, git, unknown]}}
        ] do
      Messages.inbound(
        "gui_sidebars",
        label,
        SidebarsEncoder.encode_command(model),
        record(
          version: u8(1),
          sidebars_count: {:hidden_count, length(model.sidebars)},
          active_id: str16(model.active_id || ""),
          sidebars: list(nil, model.sidebars |> Enum.sort_by(& &1.order) |> Enum.map(&sidebar/1))
        )
        |> hoist_counts()
      )
    end
  end

  defp sidebar(%Sidebars.Sidebar{} = s) do
    record(
      id: str16(s.id),
      display_name: str16(s.display_name),
      semantic_kind: str16(s.semantic_kind),
      icon: str16(s.icon || ""),
      order: u16(s.order),
      flags: u8(if(s.visible?, do: 1, else: 0) + if(s.focused?, do: 2, else: 0)),
      preferred_width: u16(s.preferred_width),
      badge_count: u16(s.badge_count || 0xFFFF)
    )
  end

  # A `{:hidden_count, n}` entry is a u16 element count that is separated from its list by other fields: framing, not a value.
  defp hoist_counts({:record, entries}) do
    {:record,
     Enum.map(entries, fn
       {_name, {:hidden_count, n}} -> {nil, u16(n)}
       other -> other
     end)}
  end

  # ── gui_observatory ───────────────────────────────────────────────────────

  @observatory_chunk_bytes 65_000

  defp observatory_fixtures do
    root = :erlang.list_to_pid(~c"<0.100.0>")
    child = :erlang.list_to_pid(~c"<0.101.0>")

    node = fn pid, parent, name, class, depth, sparkline ->
      %Observatory.Node{
        pid: pid,
        parent_pid: parent,
        name: name,
        process_class: class,
        depth: depth,
        memory: 0xFFFF_FFFF,
        message_queue_len: 7,
        reductions: 123_456,
        sparkline_values: sparkline
      }
    end

    typical = [
      node.(root, nil, "Minga.Supervisor", :supervisor, 0, []),
      node.(child, root, "Buffer café.ex", :buffer, 1, [0.0, 0.5, 1.0])
    ]

    classes =
      for {class, n} <-
            Enum.with_index([
              :supervisor,
              :buffer,
              :agent_session,
              :lsp,
              :service,
              :worker,
              :unknown_class
            ]) do
        node.(:erlang.list_to_pid(~c"<0.#{200 + n}.0>"), root, "p#{n}", class, 2, [0.25])
      end

    # Three nodes with 30,000-byte names pass one section's 65,000-byte cap, so the nodes section repeats.
    many =
      for n <- 1..3,
          do:
            node.(
              :erlang.list_to_pid(~c"<0.#{1000 + n}.0>"),
              root,
              String.duplicate("#{n}", 30_000),
              :worker,
              3,
              []
            )

    hidden =
      Messages.inbound(
        "gui_observatory",
        "hidden",
        ObservatoryEncoder.encode_command(%Observatory{visible?: false, nodes: typical}),
        record(header: section(1, 16, record(visible: u8(0), node_count: u16(0))))
      )

    visible =
      for {label, nodes} <- [
            {"empty", []},
            {"typical", typical},
            {"every_class", classes},
            {"repeated_sections", many},
            # The sample count is a u8, so 255 samples is the most one node carries.
            {"max_sparkline_samples",
             [node.(root, nil, "Root", :supervisor, 0, for(n <- 0..254, do: n / 254))]}
          ] do
        Messages.inbound(
          "gui_observatory",
          label,
          ObservatoryEncoder.encode_command(%Observatory{visible?: true, nodes: nodes}),
          record(
            header: section(1, 16, record(visible: u8(1), node_count: u16(length(nodes)))),
            nodes: concat(chunked_sections(2, Enum.map(nodes, &observatory_node/1))),
            sparklines: concat(chunked_sections(3, Enum.map(nodes, &observatory_sparkline/1)))
          )
        )
      end

    [hidden | visible]
  end

  defp chunked_sections(id, entries) do
    entries
    |> Enum.chunk_while(
      {[], 0},
      fn entry, {current, size} ->
        entry_size = byte_size(bytes(entry))

        if current != [] and size + entry_size > @observatory_chunk_bytes,
          do: {:cont, Enum.reverse(current), {[entry], entry_size}},
          else: {:cont, {[entry | current], size + entry_size}}
      end,
      fn
        {[], _} -> {:cont, {[], 0}}
        {current, _} -> {:cont, Enum.reverse(current), {[], 0}}
      end
    )
    |> Enum.map(&section(id, 16, list(nil, &1)))
  end

  defp observatory_node(%Observatory.Node{} = n) do
    class = %{supervisor: 0, buffer: 1, agent_session: 2, lsp: 3, service: 4, worker: 5}

    record(
      pid: str8(pid_text(n.pid)),
      parent_pid: str8(pid_text(n.parent_pid)),
      name: str16(n.name),
      class: u8(Map.get(class, n.process_class, 5)),
      depth: u8(n.depth),
      memory: u32(n.memory),
      message_queue_len: u16(n.message_queue_len),
      reductions: u32(n.reductions)
    )
  end

  defp observatory_sparkline(%Observatory.Node{} = n) do
    record(
      pid: str8(pid_text(n.pid)),
      samples: list(8, Enum.map(n.sparkline_values, &u16(round(&1 * 65_535.0))))
    )
  end

  defp pid_text(nil), do: ""
  defp pid_text(pid), do: pid |> :erlang.pid_to_list() |> List.to_string()

  # ── gui_config_state ──────────────────────────────────────────────────────

  defp config_state_fixtures do
    options = [
      {"line_numbers", true},
      {"wrap", false},
      {"tab_width", 4},
      {"scroll_margin", -3},
      {"font_family", "JetBrains Mono λ"},
      {"theme", :doom_one},
      {"line_spacing", 1.25}
    ]

    previews = [
      %{
        name: "Doom One",
        atom: "doom_one",
        editor_bg: 0x282C34,
        editor_fg: 0xBBC2CF,
        accent: 0x51AFEF
      }
    ]

    bindings = [
      %{mode: "normal", key: "SPC f f", command: "find_file", description: "Find file"},
      %{mode: "insert", key: "C-λ", command: "", description: ""}
    ]

    for {label, model} <- [
          {"empty", %ConfigState{options: []}},
          {"every_value_type",
           %ConfigState{options: options, theme_previews: previews, keybindings: bindings}}
        ] do
      Messages.inbound(
        "gui_config_state",
        label,
        ConfigStateEncoder.encode_command(model),
        record(
          options: list(16, Enum.map(model.options, &config_option/1)),
          theme_previews:
            list(
              16,
              for p <- model.theme_previews do
                record(
                  display_name: str8(p.name),
                  atom: str8(p.atom),
                  editor_bg: rgb(p.editor_bg),
                  editor_fg: rgb(p.editor_fg),
                  accent: rgb(p.accent)
                )
              end
            ),
          keybindings:
            list(
              16,
              for b <- model.keybindings do
                record(
                  mode: str8(b.mode),
                  key: str16(b.key),
                  command: str16(b.command),
                  description: str16(b.description)
                )
              end
            )
        )
      )
    end
  end

  defp config_option({name, value}) do
    {tag, node} =
      cond do
        is_boolean(value) -> {1, u8(if(value, do: 1, else: 0))}
        is_integer(value) -> {2, i32(value)}
        is_binary(value) -> {3, str16(value)}
        is_atom(value) -> {4, str16(Atom.to_string(value))}
        is_float(value) -> {5, f64(value)}
      end

    record(name: str8(name), type_tag: u8(tag), value: node)
  end

  # ── gui_hover_action ──────────────────────────────────────────────────────

  defp hover_action_fixtures do
    popup = %HoverPopup{visible?: true, anchor_row: 3, anchor_col: 4, content_lines: []}

    cases = [
      {"no_offer", popup},
      {"every_flag",
       %{
         popup
         | offer_id: 0xFFFF_FFFF_FFFF_FFFF,
           actions?: true,
           actions_key: "SPC a .",
           focus_document?: true,
           copy_document?: true,
           close_document?: true,
           document_links?: true,
           open_label: "Open docs",
           open_key: "gd"
       }},
      {"inline_only", %{popup | offer_id: 9}},
      # A key without a label is never sent alone, and the actions key is sent only with Actions.
      {"key_without_label", %{popup | offer_id: 10, open_key: "gd", actions_key: "SPC a ."}}
    ]

    for {label, model} <- cases do
      Messages.inbound(
        "gui_hover_action",
        label,
        hover_action_bytes(model),
        hover_action_body(model)
      )
    end
  end

  defp hover_action_bytes(%HoverPopup{} = model) do
    full = HoverPopupEncoder.encode_command(model)

    bare =
      HoverPopupEncoder.encode_command(%{
        model
        | offer_id: nil,
          actions?: false,
          focus_document?: false,
          open_label: nil
      })

    popup_size = byte_size(bare) - 4
    binary_part(full, popup_size, byte_size(full) - popup_size)
  end

  defp hover_action_body(%HoverPopup{offer_id: nil}), do: record(valid: u8(0))

  defp hover_action_body(%HoverPopup{} = m) do
    flags =
      Enum.sum([
        if(m.actions?, do: 1, else: 0),
        if(m.focus_document?, do: 2, else: 0),
        if(m.copy_document?, do: 4, else: 0),
        if(m.close_document?, do: 8, else: 0),
        if(m.document_links?, do: 16, else: 0)
      ])

    labelled? = is_binary(m.open_label) and m.open_label != ""

    record(
      valid: u8(1),
      offer_id: u64(m.offer_id),
      flags: u8(flags),
      open_label: str16(m.open_label || ""),
      open_key: str16(if(labelled? and is_binary(m.open_key), do: m.open_key, else: "")),
      actions_key: str16(if(m.actions?, do: m.actions_key, else: ""))
    )
  end

  # ── gui_empty_state ───────────────────────────────────────────────────────

  defp empty_state_fixtures do
    recent = %EmptyState.Item{
      id: "file:lib/minga.ex",
      kind: :recent_file,
      label: "minga.ex",
      detail: "lib",
      meta: "2m",
      jump_key: "1",
      icon: "",
      icon_color: 0x9B59B6
    }

    action = %EmptyState.Item{id: "find", kind: :action, label: "Find file", chord: "SPC SPC"}

    project = %EmptyState.Item{
      id: "project:λ",
      kind: :project,
      label: "λ project",
      detail: "~/src/λ"
    }

    task = %EmptyState.Item{
      id: "task:7",
      kind: :task,
      label: "Fix tests",
      detail: "Needs you",
      state: :needs_you
    }

    visible = %EmptyState{
      visible?: true,
      focused_id: "find",
      title: "minga",
      path: "~/src/minga",
      status: "main · 3 changes",
      note: "",
      sections: [
        %EmptyState.Section{id: :recent, title: "Recent", items: [recent]},
        %EmptyState.Section{id: :projects, title: "Projects", items: [project]},
        %EmptyState.Section{id: :tasks, title: "Tasks", empty: "No tasks yet", items: [task]},
        %EmptyState.Section{id: :next, title: "Next", items: [action]}
      ]
    }

    bare = %EmptyState{
      visible?: true,
      title: "Minga",
      sections: [%EmptyState.Section{id: :recent, title: "Recent", empty: "Nothing yet"}]
    }

    hidden =
      Messages.inbound(
        "gui_empty_state",
        "hidden",
        EmptyStateEncoder.encode_command(%EmptyState{}),
        record(version: u8(0))
      )

    shown =
      for {label, model} <- [
            {"every_section_and_kind", visible},
            {"empty_section_no_focus", bare}
          ] do
        Messages.inbound(
          "gui_empty_state",
          label,
          EmptyStateEncoder.encode_command(model),
          empty_state_body(model)
        )
      end

    [hidden | shown] ++ empty_state_v3_fixtures()
  end

  defp empty_state_v3_item(overrides) do
    defaults = %{
      kind: 1,
      id: "",
      label: "",
      detail: "",
      meta: "",
      jump_key: "",
      chord: "",
      icon: "",
      icon_color: 0,
      icon_kind: 0,
      state: 0,
      group: 0,
      flags: 0,
      needs_you_count: 0,
      working_count: 0,
      branch: "",
      changed_count: 0,
      open_files_count: 0,
      git_status: "",
      line_hint: "",
      dir_path: "",
      filename: "",
      error_count: 0,
      recency_label: "",
      target_label: "",
      snippet: ""
    }

    i = Map.merge(defaults, overrides)

    record(
      kind: u8(i.kind),
      id: str8(i.id),
      label: str16(i.label),
      detail: str16(i.detail),
      meta: str16(i.meta),
      jump_key: str8(i.jump_key),
      chord: str8(i.chord),
      icon: str8(i.icon),
      icon_color: u32(i.icon_color),
      icon_kind: u8(i.icon_kind),
      state: u8(i.state),
      group: u8(i.group),
      flags: u8(i.flags),
      needs_you_count: u16(i.needs_you_count),
      working_count: u16(i.working_count),
      branch: str8(i.branch),
      changed_count: u32(i.changed_count),
      open_files_count: u16(i.open_files_count),
      git_status: str8(i.git_status),
      line_hint: str8(i.line_hint),
      dir_path: str16(i.dir_path),
      filename: str16(i.filename),
      error_count: u16(i.error_count),
      recency_label: str8(i.recency_label),
      target_label: str8(i.target_label),
      snippet: str16(i.snippet)
    )
  end

  defp empty_state_v3_section(id, title, empty, active_count, items) do
    record(
      section_id: u8(id),
      title: str8(title),
      empty: str16(empty),
      active_count: u16(active_count),
      items: list(8, Enum.map(items, &empty_state_v3_item/1))
    )
  end

  defp empty_state_v3_body(overrides) do
    defaults = %{
      place: 0,
      title: "Minga",
      path: "",
      project_icon: "",
      git_branch: "",
      git_changed_count: 0,
      last_commit_age: "",
      folder_note: "",
      needs_you_count: 0,
      working_count: 0,
      review_label: "",
      review_shortcut: "",
      status: "",
      note: "",
      focused_id: "",
      composer_focused: 0,
      composer_text: "",
      composer_target_label: "Scratch",
      composer_is_scratch: 1,
      composer_placeholder: "Ask Minga anything, explore an idea, or start a Scratch task…",
      composer_focus_hint: "i",
      model_label: "Sonnet 5",
      thinking_label: "Low",
      provider_status: 1,
      installing_label: "",
      sections: []
    }

    m = Map.merge(defaults, overrides)

    record(
      version: u8(3),
      place: u8(m.place),
      title: str16(m.title),
      path: str16(m.path),
      project_icon: str8(m.project_icon),
      git_branch: str16(m.git_branch),
      git_changed_count: u32(m.git_changed_count),
      last_commit_age: str8(m.last_commit_age),
      folder_note: str16(m.folder_note),
      needs_you_count: u16(m.needs_you_count),
      working_count: u16(m.working_count),
      review_label: str16(m.review_label),
      review_shortcut: str8(m.review_shortcut),
      status: str16(m.status),
      note: str16(m.note),
      focused_id: str8(m.focused_id),
      composer_focused: u8(m.composer_focused),
      composer_text: str16(m.composer_text),
      composer_target_label: str8(m.composer_target_label),
      composer_is_scratch: u8(m.composer_is_scratch),
      composer_placeholder: str16(m.composer_placeholder),
      composer_focus_hint: str8(m.composer_focus_hint),
      model_label: str16(m.model_label),
      thinking_label: str8(m.thinking_label),
      provider_status: u8(m.provider_status),
      installing_label: str16(m.installing_label),
      sections: list(8, m.sections)
    )
  end

  defp empty_state_v3_fixtures do
    outside_actions = [
      %{kind: 2, id: "action:project_new", label: "New project", chord: "SPC p n", icon_kind: 6},
      %{
        kind: 2,
        id: "action:project_switch",
        label: "Switch project",
        chord: "SPC p p",
        icon_kind: 10
      },
      %{kind: 2, id: "action:find_file", label: "Find a file", chord: "SPC f f", icon_kind: 8}
    ]

    outside_projects = [
      %{
        kind: 4,
        id: "project:~/code/minga",
        label: "minga",
        detail: "~/code/minga",
        jump_key: "1",
        icon_kind: 3,
        needs_you_count: 1,
        working_count: 1,
        branch: "main",
        changed_count: 11,
        open_files_count: 3,
        recency_label: "today"
      },
      %{
        kind: 4,
        id: "project:~/Documents/notes",
        label: "notes",
        detail: "~/Documents/notes",
        jump_key: "2",
        icon_kind: 3,
        flags: 0x01,
        recency_label: "last week"
      }
    ]

    outside_chats = [
      %{
        kind: 6,
        id: "chat:1",
        label: "Add tests for the usage-limit classifier",
        jump_key: "3",
        icon_kind: 4,
        state: 1,
        group: 1,
        recency_label: "2m",
        target_label: "minga",
        snippet: "Approval pending: create test/minga_agent/usage_limit_test.exs (+86)"
      },
      %{
        kind: 6,
        id: "chat:2",
        label: "Draft a CLI for parsing CSV billing exports",
        icon_kind: 4,
        state: 2,
        group: 1,
        flags: 0x08,
        recency_label: "now",
        target_label: "Scratch",
        snippet: "Running mix test on scratch/billing_parser_test.exs · step 2 of 4"
      },
      %{
        kind: 6,
        id: "chat:3",
        label: "Compare SQLite WAL checkpoint tradeoffs",
        icon_kind: 4,
        state: 3,
        group: 2,
        flags: 0x08,
        recency_label: "2h",
        target_label: "Scratch",
        snippet: "Summarized passive vs. truncate modes for SessionStore durability"
      }
    ]

    project_actions = [
      %{
        kind: 2,
        id: "action:project_find_file",
        label: "Find a file",
        chord: "SPC SPC",
        icon_kind: 8
      },
      %{
        kind: 2,
        id: "action:toggle_file_tree",
        label: "File tree",
        chord: "SPC o p",
        icon_kind: 9
      },
      %{kind: 2, id: "action:git_status", label: "Git status", chord: "SPC g g", icon_kind: 7},
      %{
        kind: 2,
        id: "action:project_switch",
        label: "Switch project",
        chord: "SPC p p",
        icon_kind: 10
      }
    ]

    project_files = [
      %{
        kind: 1,
        id: "file:lib/minga_editor/render_model/ui/empty_state_builder.ex",
        label: "empty_state_builder.ex",
        detail: "lib/minga_editor/render_model/ui",
        jump_key: "1",
        icon: "",
        icon_color: 0x9B59B6,
        icon_kind: 1,
        flags: 0x06,
        git_status: "M",
        line_hint: "Ln 142",
        dir_path: "lib/minga_editor/render_model/ui",
        filename: "empty_state_builder.ex",
        recency_label: "20m"
      },
      %{
        kind: 1,
        id: "file:lib/minga_editor/state/launchpad.ex",
        label: "launchpad.ex",
        detail: "lib/minga_editor/state",
        jump_key: "2",
        icon_kind: 1,
        line_hint: "Ln 219",
        dir_path: "lib/minga_editor/state",
        filename: "launchpad.ex",
        error_count: 1,
        recency_label: "2h"
      }
    ]

    folder_actions = [
      %{
        kind: 2,
        id: "action:toggle_file_tree",
        label: "File tree",
        chord: "SPC o p",
        icon_kind: 9
      },
      %{
        kind: 2,
        id: "action:project_find_file",
        label: "Find a file",
        chord: "SPC SPC",
        icon_kind: 8
      },
      %{
        kind: 2,
        id: "action:project_add",
        label: "Add as project",
        chord: "SPC p a",
        icon_kind: 6
      }
    ]

    for {label, body} <- [
          {"v3_outside_home",
           empty_state_v3_body(%{
             place: 0,
             title: "Minga",
             needs_you_count: 1,
             working_count: 1,
             focused_id: "project:~/code/minga",
             sections: [
               empty_state_v3_section(6, "Next", "", 0, outside_actions),
               empty_state_v3_section(4, "Recent projects", "", 0, outside_projects),
               empty_state_v3_section(7, "Recent chats", "", 2, outside_chats)
             ]
           })},
          {"v3_project_home",
           empty_state_v3_body(%{
             place: 1,
             title: "minga",
             path: "~/code/minga",
             project_icon: "minga",
             git_branch: "main",
             git_changed_count: 11,
             last_commit_age: "2 h ago",
             needs_you_count: 1,
             working_count: 0,
             review_label: "Review 2 files",
             review_shortcut: "SPC a r",
             focused_id: "file:lib/minga_editor/render_model/ui/empty_state_builder.ex",
             composer_focused: 0,
             composer_target_label: "minga",
             composer_is_scratch: 0,
             composer_placeholder: "Ask Minga about minga, plan a refactor, or fix a bug…",
             sections: [
               empty_state_v3_section(6, "Next", "", 0, project_actions),
               empty_state_v3_section(1, "Recent files", "", 0, project_files),
               empty_state_v3_section(7, "Recent chats", "", 1, [hd(outside_chats)])
             ]
           })},
          {"v3_plain_folder",
           empty_state_v3_body(%{
             place: 2,
             title: "scratch-notes",
             path: "~/Documents/scratch-notes",
             folder_note: "Not a project folder · no .git or mix.exs marker found",
             composer_target_label: "scratch-notes",
             composer_is_scratch: 0,
             composer_placeholder:
               "Ask Minga about scratch-notes, plan a refactor, or fix a bug…",
             sections: [
               empty_state_v3_section(6, "Next", "", 0, folder_actions),
               empty_state_v3_section(1, "Recent files", "Nothing opened here yet.", 0, []),
               empty_state_v3_section(
                 7,
                 "Recent chats",
                 "No conversations in this folder yet.",
                 0,
                 []
               )
             ]
           })},
          {"v3_empty_fresh",
           empty_state_v3_body(%{
             place: 0,
             title: "Minga",
             provider_status: 2,
             installing_label: "Installing 2 extensions…",
             model_label: "",
             thinking_label: "",
             sections: [
               empty_state_v3_section(6, "Next", "", 0, outside_actions),
               empty_state_v3_section(
                 4,
                 "Recent projects",
                 "No projects opened yet. Create or switch to a project above.",
                 0,
                 []
               ),
               empty_state_v3_section(
                 7,
                 "Recent chats",
                 "No conversations yet. Type a prompt to start in Scratch.",
                 0,
                 []
               )
             ]
           })},
          {"v3_no_provider",
           empty_state_v3_body(%{
             place: 0,
             title: "Minga",
             composer_placeholder: "Ask Minga anything (connects a provider when you send)…",
             provider_status: 0,
             model_label: "",
             thinking_label: "",
             sections: [
               empty_state_v3_section(6, "Next", "", 0, outside_actions),
               empty_state_v3_section(
                 4,
                 "Recent projects",
                 "No projects opened yet. Create or switch to a project above.",
                 0,
                 []
               ),
               empty_state_v3_section(
                 7,
                 "Recent chats",
                 "No conversations yet. Type a prompt to start in Scratch.",
                 0,
                 []
               )
             ]
           })}
        ] do
      Messages.documented_inbound("gui_empty_state", label, body)
    end
  end

  defp empty_state_body(%EmptyState{} = m) do
    sections = %{recent: 1, projects: 4, tasks: 5, next: 6}
    kinds = %{recent_file: 1, action: 2, project: 4, task: 5}

    record(
      version: u8(2),
      title: str16(m.title),
      path: str16(m.path),
      status: str16(m.status),
      note: str16(m.note),
      focused_id: str8(m.focused_id || ""),
      sections:
        list(
          8,
          for s <- m.sections do
            record(
              section_id: u8(Map.fetch!(sections, s.id)),
              title: str8(s.title),
              empty: str16(s.empty),
              items:
                list(
                  8,
                  for i <- s.items do
                    record(
                      kind: u8(Map.fetch!(kinds, i.kind)),
                      id: str8(i.id),
                      label: str16(i.label),
                      detail: str16(i.detail),
                      meta: str16(i.meta),
                      jump_key: str8(i.jump_key || ""),
                      chord: str8(i.chord),
                      icon: str8(i.icon),
                      icon_color: u32(i.icon_color),
                      state: str8(if(i.state, do: Atom.to_string(i.state), else: ""))
                    )
                  end
                )
            )
          end
        )
    )
  end

  # ── gui_completion_selection ──────────────────────────────────────────────

  defp completion_selection_fixtures do
    item = %Completion.Item{
      kind: :function,
      label: "foo",
      detail: "",
      id: "foo-id",
      source: "lsp",
      match_ranges: []
    }

    other = %Completion.Item{
      kind: :variable,
      label: "café",
      detail: "",
      id: "café-λ",
      source: "lsp",
      match_ranges: []
    }

    base = %Completion{
      visible?: true,
      generation: 0xFFFF_FFFF,
      items: [item, other],
      selected_item_id: "foo-id",
      documentation: [],
      total_count: 2,
      matched_count: 2
    }

    {_full, caches} = CompletionEncoder.encode(base, Caches.new())

    styled = [
      %HoverPopup.Line{
        line_type: :text,
        segments: [%HoverPopup.Segment{text: "Returns λ.", style: :plain}]
      },
      %HoverPopup.Line{
        line_type: :code,
        segments: [%HoverPopup.Segment{text: "foo()", style: :code}]
      }
    ]

    # Wire bytes per `RichLineEncoder`: line type 0 is text and 1 is code; segment style 0 is plain and 4 is code.
    expected = [{0, [{0, "Returns λ."}]}, {1, [{4, "foo()"}]}]

    for {label, id, docs, lines} <- [
          {"multibyte_id_with_docs", "café-λ", styled, expected},
          {"empty_id", "", [], []}
        ] do
      Messages.inbound(
        "gui_completion_selection",
        label,
        encoded(
          CompletionEncoder.encode(%{base | selected_item_id: id, documentation: docs}, caches)
        ),
        record(
          generation: u32(0xFFFF_FFFF),
          selected_item_id: str8(id),
          documentation: str16(documentation_field(lines))
        )
      )
    end
  end

  # The documentation field's own bytes: empty for none, else a counted list of styled lines.
  defp documentation_field([]), do: ""

  defp documentation_field(lines), do: bytes(list(16, Enum.map(lines, &documentation_line/1)))

  defp documentation_line({line_type, segments}) do
    record(
      line_type: u8(line_type),
      segments:
        list(16, for({style, text} <- segments, do: record(style: u8(style), text: str16(text))))
    )
  end

  # ── gui_picker_selection and gui_picker_preview ───────────────────────────

  defp picker_fixtures do
    base = %Picker{
      visible?: true,
      title: "Files",
      activation_generation: 7,
      selected_item_id: 1,
      has_preview?: true,
      preview_lines: nil
    }

    {_full, caches} = PickerEncoder.encode(base, Caches.new())

    selections =
      for {label, generation, id} <- [{"typical", 7, 42}, {"max", 7, 0xFFFF_FFFF}] do
        Messages.inbound(
          "gui_picker_selection",
          label,
          encoded(
            PickerEncoder.encode(
              %{base | activation_generation: generation, selected_item_id: id},
              caches
            )
          ),
          record(
            activation_generation: u32(generation),
            selected_item_id: u32(id),
            reserved_zero: u32(0)
          )
        )
      end

    # A closed picker sends a hidden picker and then a hidden preview.
    closed = PickerEncoder.encode_command(%Picker{visible?: false})
    hidden_preview = binary_part(closed, byte_size(closed) - 2, 2)

    preview_cases = [
      {"empty_lines", []},
      {"styled_lines",
       [
         [{"defmodule ", 0xC678DD, true}, {"Café", 0xE5C07B, false}],
         [],
         [{"  λ -> :ok", 0xABB2BF, false}]
       ]},
      {"invalid_utf8", [[{@invalid_utf8, 0xFFFFFF, false}]]},
      # The segment count is a u8, so 255 segments is the most one line carries.
      {"max_segments_per_line", [for(n <- 1..255, do: {"s#{n}", n, rem(n, 2) == 0})]}
    ]

    previews =
      for {label, lines} <- preview_cases do
        Messages.inbound(
          "gui_picker_preview",
          label,
          encoded(PickerEncoder.encode(%{base | preview_lines: lines}, caches)),
          record(
            visible: u8(1),
            lines:
              list(
                16,
                for line <- lines do
                  record(
                    segments:
                      list(
                        8,
                        for {text, fg, bold} <- line do
                          record(
                            fg: rgb(fg),
                            flags: u8(if(bold, do: 1, else: 0)),
                            text: str16(text)
                          )
                        end
                      )
                  )
                end
              )
          )
        )
      end

    selections ++
      [
        Messages.inbound("gui_picker_preview", "hidden", hidden_preview, record(visible: u8(0)))
        | previews
      ]
  end

  # ── gui_status_bar ────────────────────────────────────────────────────────

  defp status_bar_fixtures do
    alias StatusBar.{
      Agent,
      Cursor,
      Data,
      Diagnostics,
      File,
      Git,
      Indent,
      Language,
      Operation,
      Review,
      Segment,
      Selection
    }

    minimal = %Data{}

    full = %Data{
      mode: :visual_line,
      safe_mode?: true,
      cua_document_input?: true,
      dirty?: true,
      cursor: %Cursor{line: 0xFFFF_FFFE, col: 0, line_count: 0xFFFF_FFFF},
      diagnostics: %Diagnostics{counts: {1, 2, 3, 0xFFFF}},
      language: %Language{lsp_status: :error, parser_status: :restarting},
      git: %Git{branch: "feat/café", diff_summary: {10, 20, 30}},
      file: %File{name: "naïve λ.ex", filetype: :elixir, icon: "", icon_color: 0x9B59B6},
      message: "No code actions at 3:7",
      message_actions: [%EmptyList.Action{id: "ask", key: "SPC a ?", label: "ask Minga"}],
      recording: {true, "q"},
      indent: %Indent{type: :tabs, size: 8},
      selection: %Selection{mode: :lines, size: 3},
      agent: %Agent{
        agent_status: :tool_executing,
        background_count: 2,
        background_label: "tests",
        active_tool_name: "grep"
      },
      modeline_segments: %{
        left: [
          %Segment{
            id: :mode,
            text: "NORMAL",
            fg: 0x000000,
            bg: 0x51AFEF,
            style: [bold: true],
            drop: 0
          },
          %Segment{
            id: :minga,
            text: "2 agents",
            fg: 0xFFFFFF,
            bg: 0,
            style: [italic: true, underline: true],
            target: {:toggle_agent_conversation, "conv-1"},
            drop: 2,
            compact: "2/3",
            state: :needs_you,
            key: "SPC a l",
            label: "2 agents need you",
            icon: :minga,
            detail: "lib/café"
          }
        ],
        right: [
          %Segment{
            id: :position,
            text: "1:1",
            fg: 0xABB2BF,
            bg: 0,
            target: :goto_line,
            drop: 1,
            compact: ""
          }
        ],
        inspection_key: "SPC h m"
      },
      pending_keys: "\"a2d",
      needs_you_count: 2
    }

    operation = %Operation{
      id: 0xFFFF_FFFF_FFFF_FFFF,
      kind: :git_commit,
      status: :running,
      message: "Committing…",
      queue_position: 1,
      queue_total: 3,
      progress_current: 5,
      progress_total: 10,
      cancelable?: true
    }

    review = %Review{
      path: "lib/café.ex",
      freshness: :stale,
      generation: 4,
      item_id: "hunk-1",
      conflict_index: 2,
      keep_mine_key: "x",
      use_agent_key: "y"
    }

    agent = %{
      full
      | agent: %Agent{
          model_name: "claude λ",
          message_count: 12,
          session_status: :needs_you,
          agent_status: :approval_waiting,
          background_count: 0,
          background_label: nil,
          active_tool_name: nil
        },
        modeline_segments: %{left: [], right: []}
    }

    cases = [
      {"minimal_buffer", %StatusBar{content_kind: :buffer, data: minimal}},
      {"every_section_buffer",
       %StatusBar{content_kind: :buffer, data: full, operation: operation, review: review}},
      {"review_without_conflict",
       %StatusBar{
         content_kind: :buffer,
         data: minimal,
         review: %{review | conflict_index: nil, freshness: :current}
       }},
      {"agent_variant_empty_modeline", %StatusBar{content_kind: :agent, data: agent}},
      # The message action count is a u8, so 255 actions is the most one status bar carries.
      {"max_message_actions",
       %StatusBar{
         content_kind: :buffer,
         data: %{
           minimal
           | message: "Many actions",
             message_actions:
               for(
                 n <- 1..255,
                 do: %EmptyList.Action{id: "a#{n}", key: "k#{n}", label: "Action #{n}"}
               )
         }
       }}
    ]

    for {label, model} <- cases do
      Messages.inbound(
        "gui_status_bar",
        label,
        StatusBarEncoder.encode_command(model),
        status_bar_body(model)
      )
    end
  end

  defp status_bar_body(%StatusBar{content_kind: kind, data: d} = model) do
    modes = %{
      normal: 0,
      insert: 1,
      visual: 2,
      visual_line: 2,
      command: 3,
      operator_pending: 4,
      search: 5,
      replace: 6
    }

    {e, w, i, h} = d.diagnostics.counts
    {added, modified, deleted} = d.git.diff_summary || {0, 0, 0}

    flags =
      Enum.sum([
        if(d.language.lsp_status not in [nil, :none], do: 0x01, else: 0),
        if(d.git.branch not in [nil, ""], do: 0x02, else: 0),
        if(d.dirty?, do: 0x04, else: 0),
        if(d.safe_mode?, do: 0x08, else: 0),
        if(d.cua_document_input?, do: 0x10, else: 0)
      ])

    lsp = %{none: 0, ready: 1, initializing: 2, starting: 3, error: 4}
    parser = %{available: 0, unavailable: 1, restarting: 2}

    recording =
      case d.recording do
        {true, <<c, _::binary>>} when c in ?a..?z -> c - ?a + 1
        _ -> 0
      end

    {sel_mode, sel_size} =
      case d.selection do
        %{mode: :chars, size: n} -> {1, n}
        %{mode: :lines, size: n} -> {2, n}
        _ -> {0, 0}
      end

    s = &Schema.section_entry("gui_status_bar", &1, &2)

    sections =
      [
        s.("identity", %{
          content_kind: if(kind == :agent, do: 1, else: 0),
          mode: Map.fetch!(modes, d.mode),
          flags: flags
        }),
        s.("cursor", %{
          line: d.cursor.line + 1,
          col: d.cursor.col + 1,
          line_count: d.cursor.line_count
        }),
        s.("diagnostics", %{errors: e, warnings: w, info: i, hints: h}),
        s.("language", %{
          lsp_status: Map.fetch!(lsp, d.language.lsp_status),
          parser_status: Map.fetch!(parser, d.language.parser_status)
        }),
        s.("git", %{
          branch: d.git.branch || "",
          added: added,
          modified: modified,
          deleted: deleted
        }),
        s.("file", %{
          icon: d.file.icon,
          icon_color: d.file.icon_color,
          filename: d.file.name,
          filetype: Atom.to_string(d.file.filetype)
        }),
        s.("message", %{text: d.message || ""}),
        s.("recording", %{macro_register: recording}),
        s.("indent", %{
          indent_type: if(d.indent.type == :tabs, do: 1, else: 0),
          indent_size: d.indent.size
        })
      ] ++
        modeline_sections(d.modeline_segments) ++
        if(d.pending_keys in [nil, ""],
          do: [],
          else: [s.("pending_keys", %{keys: d.pending_keys})]
        ) ++
        if(d.message_actions == [],
          do: [],
          else: [
            s.(
              "message_actions",
              Enum.map(d.message_actions, &%{id: &1.id, key: &1.key, label: &1.label})
            )
          ]
        ) ++
        if(d.needs_you_count > 0,
          do: [{0x14, "needs_you", record(needs_you_count: u16(d.needs_you_count))}],
          else: []
        ) ++
        [s.("selection", %{selection_mode: sel_mode, selection_size: sel_size})] ++
        operation_sections(model.operation) ++
        review_sections(model.review) ++
        [{0x09, "agent", agent_section(kind, d.agent)}]

    sections(16, sections)
  end

  defp modeline_sections(nil), do: []

  defp modeline_sections(%{left: left, right: right} = modeline) do
    inspection =
      case Map.get(modeline, :inspection_key, "") do
        "" ->
          []

        key ->
          [
            %{
              name: "modeline_inspection",
              fg: 0,
              bg: 0,
              attrs: 0,
              text: "",
              target: "inspect_modeline",
              drop: 1,
              flags: 0,
              state: 0,
              compact: "",
              key: key,
              label: "",
              icon: "",
              detail: ""
            }
          ]
      end

    right = Enum.map(right, &modeline_segment/1) ++ inspection

    # The schema describes this section as two counted arrays, but the encoder writes both counts before either list (docs/GUI_PROTOCOL.md, ModelineSegments), so it is typed here by hand with the schema's field names.
    [
      {Schema.section_id("gui_status_bar", "modeline"), "modeline",
       record([
         {:format, u8(4)},
         {nil, u16(length(left))},
         {nil, u16(length(right))},
         {:left_segments,
          list(nil, Enum.map(left, &Schema.structure("modeline_segment", modeline_segment(&1))))},
         {:right_segments, list(nil, Enum.map(right, &Schema.structure("modeline_segment", &1)))}
       ])}
    ]
  end

  defp modeline_segment(segment) do
    attrs =
      Enum.sum([
        if(Keyword.get(segment.style, :bold, false), do: 1, else: 0),
        if(Keyword.get(segment.style, :underline, false), do: 2, else: 0),
        if(Keyword.get(segment.style, :italic, false), do: 4, else: 0)
      ])

    states = %{nil: 0, working: 1, needs_you: 2, waiting: 3, stopped: 4, failed: 5, done: 6}

    target =
      case segment.target do
        nil -> ""
        {:toggle_agent_conversation, id} -> "toggle_agent_conversation:" <> id
        atom when is_atom(atom) -> Atom.to_string(atom)
      end

    %{
      name: Atom.to_string(segment.id),
      fg: segment.fg,
      bg: segment.bg,
      attrs: attrs,
      text: segment.text,
      target: target,
      drop: segment.drop,
      flags: if(segment.compact == nil, do: 0, else: 1),
      state: Map.fetch!(states, segment.state),
      compact: segment.compact || "",
      key: segment.key,
      label: segment.label,
      icon: if(segment.icon, do: Atom.to_string(segment.icon), else: ""),
      detail: segment.detail || ""
    }
  end

  defp operation_sections(nil), do: []

  defp operation_sections(op) do
    kinds = %{
      external_format: 1,
      git_stage: 2,
      git_unstage: 3,
      git_discard: 4,
      git_stage_all: 5,
      git_unstage_all: 6,
      git_commit: 7,
      lsp_references: 8,
      lsp_rename: 9
    }

    statuses = %{
      pending: 1,
      queued: 2,
      running: 3,
      success: 4,
      error: 5,
      timeout: 6,
      canceled: 7,
      stale: 8
    }

    flags =
      Enum.sum([
        if(op.cancelable?, do: 1, else: 0),
        if(is_integer(op.queue_position), do: 2, else: 0),
        if(is_integer(op.progress_current), do: 4, else: 0)
      ])

    [
      Schema.section_entry("gui_status_bar", "operation", %{
        operation_id: op.id,
        kind: Map.fetch!(kinds, op.kind),
        status: Map.fetch!(statuses, op.status),
        flags: flags,
        message: op.message,
        queue_position: op.queue_position || 0,
        queue_total: op.queue_total || 0,
        progress_current: op.progress_current || 0,
        progress_total: op.progress_total || 0
      })
    ]
  end

  defp review_sections(nil), do: []

  defp review_sections(review) do
    base =
      Schema.section_entry("gui_status_bar", "review", %{
        path: review.path,
        freshness: if(review.freshness == :stale, do: 1, else: 0),
        generation: review.generation,
        item_id: review.item_id
      })

    case review.conflict_index do
      nil ->
        [base]

      index ->
        [
          base,
          {0x11, "review_conflict", record(conflict_index: u32(index))},
          {0x12, "review_conflict_keys",
           record(
             keep_mine_key: str16(review.keep_mine_key),
             use_agent_key: str16(review.use_agent_key)
           )}
        ]
    end
  end

  @agent_statuses %{
    nil => 0,
    idle: 0,
    thinking: 1,
    tool_executing: 2,
    error: 3,
    plan: 4,
    approval_waiting: 5,
    needs_you: 6,
    stopped: 7,
    needs_review: 8,
    done: 9
  }

  defp agent_section(:buffer, agent) do
    record(
      agent_status: u8(Map.fetch!(@agent_statuses, agent.agent_status)),
      background_count: u16(agent.background_count),
      background_label: str16(agent.background_label || ""),
      active_tool_name: str8(agent.active_tool_name || "")
    )
  end

  defp agent_section(:agent, agent) do
    record(
      model_name: str8(agent.model_name),
      message_count: u32(agent.message_count),
      session_status: u8(Map.fetch!(@agent_statuses, agent.session_status)),
      agent_status: u8(Map.fetch!(@agent_statuses, agent.agent_status)),
      background_count: u16(agent.background_count),
      background_label: str16(agent.background_label || ""),
      active_tool_name: str8(agent.active_tool_name || "")
    )
  end
end
