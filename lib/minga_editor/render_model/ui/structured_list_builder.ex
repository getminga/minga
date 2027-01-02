defmodule MingaEditor.RenderModel.UI.StructuredListBuilder do
  @moduledoc "Projects drawers and sidebars into the shared `Minga.RenderModel.UI.StructuredList` semantic model."

  alias Minga.Project.Trust
  alias Minga.RenderModel.UI.{EmptyList, OutputDrawer, StructuredList}
  alias Minga.RenderModel.UI.EmptyList.Action
  alias Minga.RenderModel.UI.StructuredList.{Banner, Control, Hint, Row, Sample}
  alias Minga.SystemObserver.TreeNode
  alias Minga.UserPaths
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.SessionChanges
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Observatory.Data, as: ObservatoryData
  alias MingaEditor.Quickfix
  alias MingaEditor.RenderModel.UI.ObservatoryBuilder
  alias MingaEditor.Shell.Traditional.DiagnosticsDrawer, as: DiagnosticsOffer
  alias MingaEditor.Shell.Traditional.ExtensionsDrawer
  alias MingaEditor.Shell.Traditional.HostsDrawer
  alias MingaEditor.Shell.Traditional.McpSetupDrawer
  alias MingaEditor.Shell.Traditional.Observatory, as: ObservatoryState
  alias MingaEditor.Shell.Traditional.ProjectTrustDrawer
  alias MingaEditor.Shell.Traditional.QuickfixDrawer
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.ToolsDrawer
  alias MingaEditor.Window.Content

  # Surface flags (`docs/protocol_schema.toml`, `gui_structured_list`).
  @flag_requires_focus_for_hit_testing 0x01
  @flag_selection_only_when_focused 0x02
  @flag_show_current_arrow 0x04
  @flag_follow 0x08
  @flag_resizable 0x10
  @flag_selectable_text 0x40
  @flag_filters_changed 0x80

  # Row flags (`docs/protocol_schema.toml`, `structured_list_row`).
  @row_edge_mark 0x08

  # Control flags (`docs/protocol_schema.toml`, `structured_list_control`).
  @control_active 0x01

  @diagnostics_close %Hint{
    key: "q",
    label: "close",
    action_id: "close",
    accessibility_label: "Close Diagnostics"
  }
  @diagnostics_focused_hints [
    %Hint{key: "j/k", label: "move"},
    %Hint{key: "↩", label: "open"},
    @diagnostics_close
  ]

  @quickfix_hints [
    %Hint{key: "↩", label: "jump"},
    %Hint{key: "]q [q", label: "next / prev"},
    %Hint{key: "q", label: "close", action_id: "close", accessibility_label: "Close Quickfix"}
  ]

  @observatory_close %Hint{
    key: "q",
    label: "close",
    action_id: "close",
    accessibility_label: "Close BEAM Observatory"
  }

  @edit_timeline_browse %Control{
    kind: :toolbar,
    label: "All Changes",
    action_id: "browse_files",
    accessibility_label: "Search all Agent changed files",
    tone: :accent
  }

  @doc "Builds the Diagnostics structured list, passing resident rows through untouched until encoding."
  @spec build_diagnostics(DiagnosticsOffer.t() | nil, boolean()) :: StructuredList.t()
  def build_diagnostics(nil, _focused?), do: StructuredList.hidden(:diagnostics)

  def build_diagnostics(drawer, focused?) do
    {offer, rows} = DiagnosticsOffer.publication(drawer)

    %StructuredList{
      surface_id: :diagnostics,
      placement: :drawer,
      offer: offer,
      focused?: focused?,
      flags: @flag_requires_focus_for_hit_testing,
      selected_id: DiagnosticsOffer.selected(drawer) || 0,
      current_id: 0,
      title: "Diagnostics",
      hints: if(focused?, do: @diagnostics_focused_hints, else: [@diagnostics_close]),
      empty: diagnostics_empty(DiagnosticsOffer.recovery(drawer)),
      rows: {:diagnostics, rows}
    }
  end

  @doc "Builds the Quickfix structured list, passing resident rows through untouched until encoding."
  @spec build_quickfix(QuickfixDrawer.t() | nil, Quickfix.t(), boolean()) :: StructuredList.t()
  def build_quickfix(nil, _list, _focused?), do: StructuredList.hidden(:quickfix)
  def build_quickfix(_drawer, %Quickfix{id: 0}, _focused?), do: StructuredList.hidden(:quickfix)

  def build_quickfix(drawer, %Quickfix{} = list, focused?) do
    %StructuredList{
      surface_id: :quickfix,
      placement: :drawer,
      offer: list.id,
      focused?: focused?,
      flags: Bitwise.bor(@flag_selection_only_when_focused, @flag_show_current_arrow),
      selected_id: row_id(QuickfixDrawer.selected(drawer, list)) || 0,
      current_id: row_id(list.current) || 0,
      title: "Quickfix",
      subtitle: quickfix_subtitle(list),
      hints: @quickfix_hints,
      empty: nil,
      rows: {:quickfix, Quickfix.labels(list)}
    }
  end

  @doc "Builds the Output structured list, keeping its `:gb_trees` rows lazy until the encoder needs them."
  @spec build_output(OutputDrawer.t() | nil) :: StructuredList.t()
  def build_output(nil), do: StructuredList.hidden(:output)
  def build_output(%OutputDrawer{offer: 0}), do: StructuredList.hidden(:output)

  def build_output(%OutputDrawer{} = view) do
    flags =
      @flag_resizable
      |> Bitwise.bor(@flag_selectable_text)
      |> maybe_flag(view.follow, @flag_follow)
      |> maybe_flag(view.filters_changed, @flag_filters_changed)

    filter = OutputDrawer.filter(view.level_mask, view.subsystem_mask, view.query)

    filter_key =
      {view.offer, view.stream_instance, view.level_mask, view.subsystem_mask, view.query}

    %StructuredList{
      surface_id: :output,
      instance_id: 0,
      placement: :drawer,
      offer: view.offer,
      focused?: view.focused,
      flags: flags,
      status: :ready,
      status_label: "",
      height_percent: view.height_percent,
      selected_id: view.selected_id,
      current_id: 0,
      marked_id: 0,
      anchor_id: if(view.follow, do: 0, else: view.anchor_id),
      resume_generation: view.resume_generation,
      scroll_sequence: view.scroll_sequence,
      title: view.title,
      subtitle: "",
      footer_caption: "",
      hints: [],
      controls: output_controls(view),
      banner: nil,
      empty: nil,
      first_retained_id: view.first_retained_id,
      rows:
        {:output,
         %{
           rows: view.rows,
           filter: filter,
           filter_key: filter_key,
           first_retained_id: view.first_retained_id,
           last_id: OutputDrawer.last_id(view)
         }}
    }
  end

  @doc "Builds the Extensions structured list on `surface_id: :snapshot_drawer` without `FLAG_CONTIGUOUS_IDS`."
  @spec build_extensions(ExtensionsDrawer.t() | nil, boolean()) :: StructuredList.t()
  def build_extensions(nil, _focused?), do: StructuredList.hidden(:snapshot_drawer)

  def build_extensions(%ExtensionsDrawer{} = drawer, focused?) do
    {total, installing, failed} = ExtensionsDrawer.counts(drawer)

    {status, status_label, subtitle} = extensions_summary(installing, failed)

    rows = build_grouped_rows(drawer.rows, &extension_group_label/1)

    %StructuredList{
      surface_id: :snapshot_drawer,
      instance_id: 0,
      placement: :drawer,
      offer: drawer.offer,
      focused?: focused?,
      flags: @flag_selection_only_when_focused,
      status: status,
      status_label: status_label,
      height_percent: 0,
      selected_id: ExtensionsDrawer.selected_id(drawer),
      current_id: 0,
      marked_id: 0,
      anchor_id: 0,
      resume_generation: 0,
      scroll_sequence: 0,
      title: "Extensions",
      subtitle: subtitle,
      footer_caption: "",
      hints: [],
      controls: extensions_controls(drawer, total, installing, failed),
      banner: nil,
      empty: extensions_empty(drawer, total),
      first_retained_id: 0,
      rows: rows
    }
  end

  @spec extensions_summary(non_neg_integer(), non_neg_integer()) ::
          {StructuredList.status(), String.t(), String.t()}
  defp extensions_summary(installing, failed) do
    parts =
      [
        if(installing > 0, do: "◌ #{installing} installing"),
        if(failed > 0, do: "◆ #{failed} failed")
      ]
      |> Enum.reject(&is_nil/1)

    subtitle = Enum.join(parts, " · ")

    cond do
      failed > 0 -> {:error, "#{failed} failed", subtitle}
      installing > 0 -> {:working, "#{installing} installing", subtitle}
      true -> {:ready, "", ""}
    end
  end

  @spec build_grouped_rows([map()], (atom() -> String.t())) :: [StructuredList.Row.t()]
  defp build_grouped_rows(entries, group_label_fn) do
    {rows, _last_group} =
      Enum.reduce(entries, {[], nil}, fn entry, {acc, last_group} ->
        acc =
          if entry.group != last_group do
            header = %StructuredList.Row{
              id: entry.id - 1,
              glyph: :none,
              tone: :muted,
              flags: StructuredList.row_section_header(),
              title: group_label_fn.(entry.group),
              subtitle: "",
              meta: "",
              actions: []
            }

            [header | acc]
          else
            acc
          end

        row = drawer_row(entry, fn {label, id} -> row_action(entry, label, id, "") end)

        {[row | acc], entry.group}
      end)

    Enum.reverse(rows)
  end

  defp drawer_row(entry, control) do
    %StructuredList.Row{
      id: entry.id,
      glyph: entry.glyph,
      tone: entry.tone,
      flags:
        Bitwise.bor(
          if(entry.edge_mark?, do: @row_edge_mark, else: 0),
          StructuredList.row_actionable()
        ),
      title: entry.title,
      subtitle: entry.subtitle,
      meta: entry.meta,
      actions: Enum.map(entry.actions, control)
    }
  end

  defp row_action(entry, label, id, key) do
    %Control{
      kind: :row_action,
      label: label,
      key: key,
      action_id: id,
      accessibility_label: "#{label} #{entry.title}"
    }
  end

  @spec extension_group_label(ExtensionsDrawer.group()) :: String.t()
  defp extension_group_label(:installing), do: "Installing"
  defp extension_group_label(:failed), do: "Failed"
  defp extension_group_label(:installed), do: "Installed"

  @doc "Builds the Tools structured list on `surface_id: :snapshot_drawer` without `FLAG_CONTIGUOUS_IDS`."
  @spec build_tools(ToolsDrawer.t() | nil, boolean()) :: StructuredList.t()
  def build_tools(nil, _focused?), do: StructuredList.hidden(:snapshot_drawer)

  def build_tools(%ToolsDrawer{} = drawer, focused?) do
    {total, installing, updates, installed} = ToolsDrawer.counts(drawer)
    failed = Enum.count(drawer.all_rows, &(&1.group == :failed))
    {status, status_label, subtitle} = tools_summary(installing, updates, failed)
    rows = build_grouped_rows(drawer.rows, &tool_group_label/1)

    %StructuredList{
      surface_id: :snapshot_drawer,
      instance_id: 0,
      placement: :drawer,
      offer: drawer.offer,
      focused?: focused?,
      flags: @flag_selection_only_when_focused,
      status: status,
      status_label: status_label,
      height_percent: 0,
      selected_id: ToolsDrawer.selected_id(drawer),
      current_id: 0,
      marked_id: 0,
      anchor_id: 0,
      resume_generation: 0,
      scroll_sequence: 0,
      title: "Tools",
      subtitle: subtitle,
      footer_caption: "",
      hints: [],
      controls: tools_controls(drawer, total, installing, updates, installed),
      banner: nil,
      empty: tools_empty(drawer, total),
      first_retained_id: 0,
      rows: rows
    }
  end

  @spec tools_summary(non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {StructuredList.status(), String.t(), String.t()}
  defp tools_summary(installing, updates, failed) do
    parts =
      [
        if(installing > 0, do: "◌ #{installing} installing"),
        if(updates > 0, do: "↑ #{updates} update#{if(updates == 1, do: "", else: "s")}"),
        if(failed > 0, do: "◆ #{failed} failed")
      ]
      |> Enum.reject(&is_nil/1)

    subtitle = Enum.join(parts, " · ")

    cond do
      failed > 0 -> {:error, "#{failed} failed", subtitle}
      installing > 0 -> {:working, "#{installing} installing", subtitle}
      true -> {:ready, "", subtitle}
    end
  end

  @spec tool_group_label(ToolsDrawer.group()) :: String.t()
  defp tool_group_label(:installing), do: "Installing"
  defp tool_group_label(:update_available), do: "Update Available"
  defp tool_group_label(:failed), do: "Failed"
  defp tool_group_label(:installed), do: "Installed"
  defp tool_group_label(:available), do: "Available"

  @spec tools_controls(
          ToolsDrawer.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: [Control.t()]
  defp tools_controls(drawer, total, installing, updates, installed) do
    active = drawer.filter

    filters = [
      %Control{
        kind: :filter,
        label: "All (#{total})",
        action_id: "filter_all",
        accessibility_label: "Show all tools",
        flags: if(active == :all, do: @control_active, else: 0)
      },
      %Control{
        kind: :filter,
        label: "Installing (#{installing})",
        action_id: "filter_installing",
        accessibility_label: "Show installing tools",
        flags: if(active == :installing, do: @control_active, else: 0)
      },
      %Control{
        kind: :filter,
        label: "Updates (#{updates})",
        action_id: "filter_updates",
        accessibility_label: "Show tools with updates",
        flags: if(active == :updates, do: @control_active, else: 0)
      },
      %Control{
        kind: :filter,
        label: "Installed (#{installed})",
        action_id: "filter_installed",
        accessibility_label: "Show installed tools",
        flags: if(active == :installed, do: @control_active, else: 0)
      },
      %Control{
        kind: :filter,
        key: "/",
        label: "Filter tools...",
        value: drawer.query,
        action_id: "set_query",
        accessibility_label: "Filter tools",
        flags: if(drawer.query_active?, do: @control_active, else: 0)
      }
    ]

    toolbar = [
      %Control{
        kind: :toolbar,
        key: "u",
        label: "Check updates",
        action_id: "check_updates",
        accessibility_label: "Check for tool updates"
      },
      %Control{
        kind: :toolbar,
        key: "q",
        label: "close",
        action_id: "close",
        accessibility_label: "Close Tools"
      }
    ]

    filters ++ toolbar
  end

  @spec tools_empty(ToolsDrawer.t(), non_neg_integer()) :: EmptyList.t() | nil
  defp tools_empty(%ToolsDrawer{rows: [_ | _]}, _total), do: nil

  defp tools_empty(%ToolsDrawer{}, 0) do
    %EmptyList{
      title: "No tools registered.",
      why: "Tool recipes define language servers, formatters, linters, and debuggers.",
      actions: [],
      selected: 0
    }
  end

  defp tools_empty(%ToolsDrawer{query: query}, _total) when query != "" do
    %EmptyList{
      title: "No matching tools.",
      why: "Clear the query filter to see tools in this section.",
      actions: [%Action{id: "clear_filter", label: "Clear query filter", key: "Esc"}],
      selected: 0
    }
  end

  defp tools_empty(%ToolsDrawer{}, _total) do
    %EmptyList{
      title: "No matching tools.",
      why: "Switch the filter to see all available tools.",
      actions: [%Action{id: "filter_all", label: "Show all tools", key: "a"}],
      selected: 0
    }
  end

  @doc "Builds the MCP Setup structured list on `surface_id: :snapshot_drawer` without `FLAG_CONTIGUOUS_IDS`."
  @spec build_mcp_setup(McpSetupDrawer.t() | nil, boolean()) :: StructuredList.t()
  def build_mcp_setup(nil, _focused?), do: StructuredList.hidden(:snapshot_drawer)

  def build_mcp_setup(%McpSetupDrawer{} = drawer, focused?) do
    {total, detected, connected} = McpSetupDrawer.counts(drawer)
    connectable = McpSetupDrawer.connectable_ids(drawer)
    failed = Enum.count(drawer.all_rows, &(&1.glyph == :failed))
    {status, status_label, subtitle} = mcp_setup_summary(drawer, connected, connectable, failed)
    rows = build_grouped_rows(drawer.rows, &mcp_setup_group_label/1)

    %StructuredList{
      surface_id: :snapshot_drawer,
      instance_id: 0,
      placement: :drawer,
      offer: drawer.offer,
      focused?: focused?,
      flags: @flag_selection_only_when_focused,
      status: status,
      status_label: status_label,
      height_percent: 0,
      selected_id: McpSetupDrawer.selected_id(drawer),
      current_id: 0,
      marked_id: 0,
      anchor_id: 0,
      resume_generation: 0,
      scroll_sequence: 0,
      title: "MCP Setup",
      subtitle: subtitle,
      footer_caption: "",
      hints: [],
      controls: mcp_setup_controls(drawer, total, detected, connected, connectable),
      banner: nil,
      empty: mcp_setup_empty(drawer, total),
      first_retained_id: 0,
      rows: rows
    }
  end

  @spec mcp_setup_summary(McpSetupDrawer.t(), non_neg_integer(), [String.t()], non_neg_integer()) ::
          {StructuredList.status(), String.t(), String.t()}
  defp mcp_setup_summary(%McpSetupDrawer{loading?: true, all_rows: []}, _conn, _ready, _failed),
    do: {:working, "Inspecting", "Inspecting external harnesses..."}

  defp mcp_setup_summary(%McpSetupDrawer{} = drawer, connected, connectable, failed) do
    parts =
      [
        if(connected > 0, do: "#{connected} connected"),
        if(connectable != [], do: "#{length(connectable)} ready to connect"),
        if(failed > 0, do: "◆ #{failed} failed"),
        if(not drawer.mcp_server_enabled? and not drawer.loading?, do: ":mcp_server is :off")
      ]
      |> Enum.reject(&is_nil/1)

    subtitle = Enum.join(parts, " · ")

    cond do
      drawer.loading? -> {:working, "Refreshing", subtitle}
      drawer.error != nil -> {:error, "Error", drawer.error}
      failed > 0 -> {:error, "#{failed} failed", subtitle}
      true -> {:ready, "", subtitle}
    end
  end

  @spec mcp_setup_group_label(McpSetupDrawer.group()) :: String.t()
  defp mcp_setup_group_label(:detected), do: "Detected"
  defp mcp_setup_group_label(:other), do: "Other"

  @spec mcp_setup_controls(
          McpSetupDrawer.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [String.t()]
        ) :: [Control.t()]
  defp mcp_setup_controls(drawer, total, detected, connected, connectable) do
    active = drawer.filter

    filters = [
      %Control{
        kind: :filter,
        label: "All (#{total})",
        action_id: "filter_all",
        accessibility_label: "Show all MCP harnesses",
        flags: if(active == :all, do: @control_active, else: 0)
      },
      %Control{
        kind: :filter,
        label: "Detected (#{detected})",
        action_id: "filter_detected",
        accessibility_label: "Show detected MCP harnesses",
        flags: if(active == :detected, do: @control_active, else: 0)
      },
      %Control{
        kind: :filter,
        label: "Connected (#{connected})",
        action_id: "filter_connected",
        accessibility_label: "Show connected MCP harnesses",
        flags: if(active == :connected, do: @control_active, else: 0)
      },
      %Control{
        kind: :filter,
        key: "/",
        label: "Filter harnesses...",
        value: drawer.query,
        action_id: "set_query",
        accessibility_label: "Filter MCP harnesses",
        flags: if(drawer.query_active?, do: @control_active, else: 0)
      }
    ]

    connect_all_flags =
      if connectable == [], do: StructuredList.control_disabled(), else: 0

    toolbar = [
      %Control{
        kind: :toolbar,
        key: "A",
        label: "Connect all",
        action_id: "connect_all",
        accessibility_label: "Connect all detected MCP harnesses",
        flags: connect_all_flags
      },
      %Control{
        kind: :toolbar,
        key: "r",
        label: "Refresh",
        action_id: "refresh_mcp",
        accessibility_label: "Refresh MCP harnesses"
      },
      %Control{
        kind: :toolbar,
        key: "q",
        label: "close",
        action_id: "close",
        accessibility_label: "Close MCP Setup"
      }
    ]

    filters ++ toolbar
  end

  @spec mcp_setup_empty(McpSetupDrawer.t(), non_neg_integer()) :: EmptyList.t() | nil
  defp mcp_setup_empty(%McpSetupDrawer{rows: [_ | _]}, _total), do: nil

  defp mcp_setup_empty(%McpSetupDrawer{loading?: true}, 0), do: nil

  defp mcp_setup_empty(%McpSetupDrawer{error: error}, 0) when is_binary(error) and error != "" do
    %EmptyList{
      title: "Unable to inspect MCP harnesses.",
      why: error,
      actions: [%Action{id: "refresh_mcp", label: "Retry", key: "r"}],
      selected: 0
    }
  end

  defp mcp_setup_empty(%McpSetupDrawer{}, 0) do
    %EmptyList{
      title: "No external MCP harnesses detected.",
      why: "Run `minga mcp setup --help` in a terminal for manual configuration.",
      actions: [%Action{id: "refresh_mcp", label: "Refresh", key: "r"}],
      selected: 0
    }
  end

  defp mcp_setup_empty(%McpSetupDrawer{query: query}, _total) when query != "" do
    %EmptyList{
      title: "No matching harnesses.",
      why: "Clear the query filter to see harnesses in this section.",
      actions: [%Action{id: "clear_filter", label: "Clear query filter", key: "Esc"}],
      selected: 0
    }
  end

  defp mcp_setup_empty(%McpSetupDrawer{}, _total) do
    %EmptyList{
      title: "No matching harnesses.",
      why: "Switch the filter to see all external MCP harnesses.",
      actions: [%Action{id: "filter_all", label: "Show all harnesses", key: "a"}],
      selected: 0
    }
  end

  @doc "Builds the Project Trust structured list on `surface_id: :snapshot_drawer` without `FLAG_CONTIGUOUS_IDS`."
  @spec build_project_trust(ProjectTrustDrawer.t() | nil, boolean()) :: StructuredList.t()
  def build_project_trust(nil, _focused?), do: StructuredList.hidden(:snapshot_drawer)

  def build_project_trust(%ProjectTrustDrawer{} = drawer, focused?) do
    folder =
      case drawer.canonical_root || drawer.root do
        path when is_binary(path) and path != "" -> UserPaths.collapse_home(path)
        _none -> "(none)"
      end

    {status, subtitle} = project_trust_summary(drawer, folder)
    rows = build_grouped_rows(drawer.rows, &project_trust_group_label/1)

    %StructuredList{
      surface_id: :snapshot_drawer,
      instance_id: 0,
      placement: :drawer,
      offer: drawer.offer,
      focused?: focused?,
      flags: @flag_selection_only_when_focused,
      status: status,
      status_label: "",
      height_percent: 0,
      selected_id: ProjectTrustDrawer.selected_id(drawer),
      current_id: 0,
      marked_id: 0,
      anchor_id: 0,
      resume_generation: 0,
      scroll_sequence: 0,
      title: "Project Trust",
      subtitle: subtitle,
      footer_caption: "",
      hints: [],
      controls: project_trust_controls(drawer.status),
      banner: project_trust_banner(drawer, folder),
      empty: project_trust_empty(drawer, folder),
      first_retained_id: 0,
      rows: rows
    }
  end

  @spec project_trust_summary(ProjectTrustDrawer.t(), String.t()) ::
          {StructuredList.status(), String.t()}
  defp project_trust_summary(%ProjectTrustDrawer{status: :never_trusted, rows: rows}, folder),
    do: {:waiting, "#{folder} · Untrusted (#{length(rows)} items)"}

  defp project_trust_summary(%ProjectTrustDrawer{status: :changed, rows: rows}, folder),
    do: {:waiting, "#{folder} · Changed since trusted (#{length(rows)} items)"}

  defp project_trust_summary(%ProjectTrustDrawer{status: :trusted, rows: rows}, folder),
    do: {:ready, "#{folder} · Trusted (#{length(rows)} items)"}

  defp project_trust_summary(%ProjectTrustDrawer{status: :empty}, folder),
    do: {:empty, "#{folder} · Nothing project-local"}

  defp project_trust_summary(%ProjectTrustDrawer{status: :refused}, folder),
    do: {:error, "#{folder} · Refused"}

  @spec project_trust_group_label(ProjectTrustDrawer.group()) :: String.t()
  defp project_trust_group_label(:config), do: "Project Config"
  defp project_trust_group_label(:plugins), do: "Plugins"
  defp project_trust_group_label(:mcp), do: "MCP Servers"
  defp project_trust_group_label(:instructions), do: "Agent Instructions"
  defp project_trust_group_label(:skills), do: "Agent Skills"
  defp project_trust_group_label(:shell_rules), do: "Shell Rules"

  @spec project_trust_banner(ProjectTrustDrawer.t(), String.t()) :: Banner.t() | nil
  defp project_trust_banner(%ProjectTrustDrawer{status: :never_trusted}, _folder) do
    %Banner{
      id: 1,
      tone: :warning,
      message: "Nothing project-local runs or loads until you trust this project.",
      action_id: "trust_project",
      action_label: "Trust project"
    }
  end

  defp project_trust_banner(%ProjectTrustDrawer{status: :changed}, _folder) do
    %Banner{
      id: 1,
      tone: :warning,
      message:
        "Files in this project changed since you trusted them. Review and trust again to load.",
      action_id: "trust_project",
      action_label: "Trust updated"
    }
  end

  defp project_trust_banner(%ProjectTrustDrawer{status: :trusted, digest: digest}, _folder) do
    short = String.slice(digest || "", 0, 12)

    %Banner{
      id: 1,
      tone: :success,
      message: "Trusted for content digest #{short}. Any change will ask again.",
      action_id: "",
      action_label: ""
    }
  end

  defp project_trust_banner(%ProjectTrustDrawer{status: :refused, refusal: reason}, folder) do
    %Banner{
      id: 1,
      tone: :error,
      message: Trust.explain(reason, folder),
      action_id: "",
      action_label: ""
    }
  end

  defp project_trust_banner(%ProjectTrustDrawer{status: :empty}, _folder), do: nil

  @spec project_trust_controls(ProjectTrustDrawer.status()) :: [Control.t()]
  defp project_trust_controls(status) when status in [:never_trusted, :changed] do
    [
      %Control{
        kind: :toolbar,
        key: "t",
        label: "Trust project",
        action_id: "trust_project",
        tone: :accent,
        accessibility_label: "Trust project"
      },
      project_trust_close_control()
    ]
  end

  defp project_trust_controls(:trusted) do
    [
      %Control{
        kind: :toolbar,
        key: "r",
        label: "Revoke trust",
        action_id: "revoke_trust",
        tone: :warning,
        accessibility_label: "Revoke project trust"
      },
      project_trust_close_control()
    ]
  end

  defp project_trust_controls(_other), do: [project_trust_close_control()]

  @spec project_trust_close_control() :: Control.t()
  defp project_trust_close_control do
    %Control{
      kind: :toolbar,
      key: "q",
      label: "close",
      action_id: "close",
      accessibility_label: "Close Project Trust"
    }
  end

  @spec project_trust_empty(ProjectTrustDrawer.t(), String.t()) :: EmptyList.t() | nil
  defp project_trust_empty(%ProjectTrustDrawer{status: :empty}, _folder) do
    %EmptyList{
      title: "Nothing to trust in this project.",
      why:
        "No .minga.exs, plugins, MCP servers, agent instructions, skills, or saved shell rules were found.",
      actions: [],
      selected: 0
    }
  end

  defp project_trust_empty(%ProjectTrustDrawer{status: :refused, refusal: reason}, folder) do
    %EmptyList{
      title: "Project refused by ownership check.",
      why: Trust.explain(reason, folder),
      actions: [],
      selected: 0
    }
  end

  defp project_trust_empty(_drawer, _folder), do: nil

  @doc "Builds the Hosts projection for the shared snapshot drawer."
  @spec build_hosts(HostsDrawer.t(), boolean()) :: StructuredList.t()
  def build_hosts(%HostsDrawer{} = drawer, focused?) do
    {total, upgrade_required, connected} = HostsDrawer.counts(drawer)
    {status, status_label, subtitle} = hosts_summary(drawer, total, upgrade_required, connected)

    selected_id = if drawer.query_active?, do: 0, else: HostsDrawer.selected_id(drawer)

    shortcuts? = focused? and not drawer.query_active?
    rows = Enum.map(drawer.rows, &host_row(drawer, &1))
    controls = hosts_controls(drawer, total, upgrade_required, connected)

    %StructuredList{
      surface_id: :snapshot_drawer,
      instance_id: 0,
      placement: :drawer,
      offer: drawer.offer,
      focused?: focused?,
      flags: @flag_selection_only_when_focused,
      status: status,
      status_label: status_label,
      height_percent: 0,
      selected_id: selected_id,
      current_id: 0,
      marked_id: 0,
      anchor_id: 0,
      resume_generation: 0,
      scroll_sequence: 0,
      title:
        if(drawer.conversation,
          do: "Connect session #{drawer.conversation.session_id}",
          else: "Remote Hosts"
        ),
      subtitle: subtitle,
      footer_caption: "",
      hints: if(focused?, do: hosts_hints(drawer, rows, selected_id), else: []),
      controls: shortcut_labels(controls, shortcuts?),
      banner: nil,
      empty: hosts_empty(drawer, total) |> empty_shortcuts(shortcuts?),
      first_retained_id: 0,
      rows: rows
    }
  end

  defp shortcut_labels(controls, true), do: controls
  defp shortcut_labels(controls, false), do: Enum.map(controls, &%{&1 | key: ""})

  defp empty_shortcuts(nil, _), do: nil
  defp empty_shortcuts(empty, true), do: empty

  defp empty_shortcuts(empty, false),
    do: %{empty | actions: shortcut_labels(empty.actions, false)}

  defp host_row(drawer, entry) do
    entry = host_probe(entry, drawer.probes[entry.destination])

    drawer_row(entry, fn {label, verb} ->
      row_action(entry, label, HostsDrawer.wire_action(drawer, entry, verb), host_shortcut(verb))
    end)
  end

  defp host_shortcut("open_messages"), do: "m"
  defp host_shortcut("start_agent"), do: "s"
  defp host_shortcut(verb) when verb in ["upgrade_host", "copy_upgrade_cmd"], do: "u"

  defp host_shortcut(verb) do
    if cp = HostsDrawer.connection_key(verb), do: <<cp>>, else: ""
  end

  defp host_probe(entry, nil), do: entry
  defp host_probe(%{status: :upgrading} = entry, _), do: entry

  defp host_probe(entry, :pending),
    do: %{entry | glyph: :working, tone: :muted, meta: entry.meta <> " · Checking status…"}

  defp host_probe(entry, :unavailable) do
    message = if entry.version, do: "Last known status", else: "Status unavailable"
    %{entry | meta: entry.meta <> " · " <> message}
  end

  defp hosts_summary(%{lookup: request}, 0, _, _) when is_integer(request),
    do: {:loading, "", "Reading remote hosts"}

  defp hosts_summary(%{lookup: request}, _, _, _) when is_integer(request),
    do: {:working, "", "Refreshing · Last known hosts"}

  defp hosts_summary(%{error: error}, total, _, _) when is_binary(error) and total > 0,
    do: {:error, "", "Unavailable · Last known hosts"}

  defp hosts_summary(%{error: error}, _, _, _) when is_binary(error), do: {:error, "", ""}
  defp hosts_summary(_, 0, _, _), do: {:empty, "", "0 hosts"}
  defp hosts_summary(_, _, 0, _), do: {:ready, "", ""}

  defp hosts_summary(_, _, upgrade_required, connected) do
    label = "#{upgrade_required} upgrade required"
    subtitle = if connected > 0, do: "#{label} · #{connected} connected", else: label
    {:error, label, subtitle}
  end

  defp hosts_hints(%{query_active?: true}, _, _),
    do: [%Hint{key: "↩", label: "finish"}, %Hint{key: "esc", label: "clear"}]

  defp hosts_hints(_, [], _), do: []

  defp hosts_hints(_, rows, selected_id) do
    move = %Hint{key: "j/k", label: "move"}

    case Enum.find(rows, &(&1.id == selected_id)) do
      %{actions: [%{key: key, label: label} | _]} when key != "" ->
        [move, %Hint{key: key, label: label}]

      _ ->
        [move]
    end
  end

  @spec hosts_controls(
          HostsDrawer.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: [Control.t()]
  defp hosts_controls(drawer, total, upgrade_required, connected) do
    hosts_filters(drawer, total, upgrade_required, connected) ++
      [
        %Control{
          kind: :toolbar,
          key: "R",
          label: "Refresh",
          action_id: "refresh_hosts",
          accessibility_label: "Refresh remote hosts"
        },
        %Control{
          kind: :toolbar,
          key: "q",
          label: "close",
          action_id: "close",
          accessibility_label: "Close Remote Hosts"
        }
      ]
  end

  defp hosts_filters(_, 0, _, _), do: []

  defp hosts_filters(%{filter: :all, query: "", query_active?: false}, _, _, _) do
    [
      %Control{
        kind: :toolbar,
        key: "/",
        label: "Filter",
        action_id: "focus_query",
        accessibility_label: "Filter remote hosts"
      }
    ]
  end

  defp hosts_filters(drawer, total, upgrade_required, connected) do
    active = drawer.filter

    [
      %Control{
        kind: :filter,
        label: "All (#{total})",
        action_id: "filter_all",
        accessibility_label: "Show all remote hosts",
        flags: if(active == :all, do: @control_active, else: 0)
      },
      %Control{
        kind: :filter,
        label: "Upgrade Required (#{upgrade_required})",
        action_id: "filter_upgrade_required",
        accessibility_label: "Show remote hosts requiring upgrades",
        flags: if(active == :upgrade_required, do: @control_active, else: 0)
      },
      %Control{
        kind: :filter,
        label: "Connected (#{connected})",
        action_id: "filter_connected",
        accessibility_label: "Show connected remote hosts",
        flags: if(active == :connected, do: @control_active, else: 0)
      },
      %Control{
        kind: :filter,
        key: "/",
        label: "Filter hosts...",
        value: drawer.query,
        action_id: "set_query",
        accessibility_label: "Filter remote hosts",
        flags: if(drawer.query_active?, do: @control_active, else: 0)
      }
    ]
  end

  @spec hosts_empty(HostsDrawer.t(), non_neg_integer()) :: EmptyList.t() | nil
  defp hosts_empty(%HostsDrawer{rows: [_ | _]}, _total), do: nil

  defp hosts_empty(%HostsDrawer{lookup: request}, 0) when is_integer(request), do: nil

  defp hosts_empty(%HostsDrawer{error: error}, 0) when is_binary(error),
    do: host_empty("Cannot list remote hosts", error)

  defp hosts_empty(%HostsDrawer{conversation: %{} = remote}, 0),
    do:
      host_empty(
        "No registered destination for #{remote.server_name}",
        "Check the name with minga remote status, then refresh."
      )

  defp hosts_empty(%HostsDrawer{}, 0),
    do:
      host_empty(
        "No remote hosts configured.",
        "Run minga remote setup user@host in a terminal, then refresh."
      )

  defp hosts_empty(%HostsDrawer{query: query}, _total) when query != "" do
    %EmptyList{
      title: "No matching hosts.",
      why: "Clear the query filter to see hosts in this section.",
      actions: [%Action{id: "clear_filter", label: "Clear query filter", key: "Esc"}],
      selected: 0
    }
  end

  defp hosts_empty(%HostsDrawer{}, _total) do
    %EmptyList{
      title: "No matching hosts.",
      why: "Switch the filter to see all remote hosts.",
      actions: [%Action{id: "filter_all", label: "Show all hosts", key: "a"}],
      selected: 0
    }
  end

  defp host_empty(title, why),
    do: %EmptyList{
      title: title,
      why: why,
      actions: [%Action{id: "refresh_hosts", label: "Retry", key: "r"}],
      selected: 0
    }

  @spec extensions_controls(
          ExtensionsDrawer.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: [Control.t()]
  defp extensions_controls(%ExtensionsDrawer{filter: active} = drawer, total, installing, failed) do
    filters =
      if total > 0 do
        [
          %Control{
            kind: :filter,
            label: "All (#{total})",
            action_id: "filter_all",
            accessibility_label: "Show all extensions",
            flags: if(active == :all, do: @control_active, else: 0)
          },
          %Control{
            kind: :filter,
            label: "Installing (#{installing})",
            action_id: "filter_installing",
            accessibility_label: "Show installing extensions",
            flags: if(active == :installing, do: @control_active, else: 0)
          },
          %Control{
            kind: :filter,
            label: "Failed (#{failed})",
            action_id: "filter_failed",
            accessibility_label: "Show failed extensions",
            flags: if(active == :failed, do: @control_active, else: 0)
          }
        ]
      else
        []
      end

    {output, retry} = ExtensionsDrawer.toolbar_targets(drawer)
    output_flags = if output == nil, do: StructuredList.control_disabled(), else: 0
    retry_flags = if retry == nil, do: StructuredList.control_disabled(), else: 0

    filters ++
      [
        %Control{
          kind: :toolbar,
          key: "o",
          label: "output",
          action_id: "output",
          accessibility_label: "Show install output",
          flags: output_flags
        },
        %Control{
          kind: :toolbar,
          key: "r",
          label: "retry",
          action_id: "retry",
          accessibility_label: "Retry failed install",
          flags: retry_flags
        },
        %Control{
          kind: :toolbar,
          key: "e",
          label: "config",
          action_id: "config",
          accessibility_label: "Open config"
        },
        %Control{
          kind: :toolbar,
          key: "q",
          label: "close",
          action_id: "close",
          accessibility_label: "Close Extensions"
        }
      ]
  end

  @spec extensions_empty(ExtensionsDrawer.t(), non_neg_integer()) :: EmptyList.t() | nil
  defp extensions_empty(%ExtensionsDrawer{rows: [_ | _]}, _total), do: nil

  defp extensions_empty(%ExtensionsDrawer{empty_selected: selected}, 0) do
    %EmptyList{
      title: "No extensions installed.",
      why: "Extensions add languages, tools and commands.",
      actions: [
        %Action{
          id: "extension_browse_documented",
          label: "Browse documented extensions",
          key: "↩"
        },
        %Action{id: "open_config", label: "Open your config", key: "e"}
      ],
      selected: selected
    }
  end

  defp extensions_empty(%ExtensionsDrawer{}, _total) do
    %EmptyList{
      title: "No matching extensions.",
      why: "Switch the filter to see all configured extensions.",
      actions: [%Action{id: "filter_all", label: "Show all extensions", key: "a"}],
      selected: 0
    }
  end

  @spec output_controls(OutputDrawer.t()) :: [Control.t()]
  defp output_controls(%OutputDrawer{} = view) do
    base = [
      %Control{
        kind: :filter,
        key: "l",
        label: "Levels",
        value: view.level_label,
        action_id: "open_levels",
        accessibility_label: "Levels"
      },
      %Control{
        kind: :filter,
        key: "s",
        label: "Sources",
        value: view.subsystem_label,
        action_id: "open_subsystems",
        accessibility_label: "Sources"
      },
      %Control{
        kind: :filter,
        key: "/",
        label: "Search",
        value: view.query,
        action_id: "open_query",
        accessibility_label: "Search messages"
      }
    ]

    reset =
      if view.filters_changed do
        [
          %Control{
            kind: :toolbar,
            key: "r",
            label: "Reset filters",
            action_id: "reset_filters",
            accessibility_label: "Reset filters"
          }
        ]
      else
        []
      end

    latest =
      if view.follow do
        %Control{
          kind: :toolbar,
          key: "G",
          label: "Following",
          action_id: "follow_latest",
          accessibility_label: "Following the latest output",
          flags: 0
        }
      else
        %Control{
          kind: :toolbar,
          key: "G",
          label: "Latest",
          action_id: "follow_latest",
          accessibility_label: "Jump to latest output",
          flags: @control_active
        }
      end

    close = %Control{
      kind: :toolbar,
      key: "q",
      label: "Close",
      action_id: "close",
      accessibility_label: "Close #{view.title}"
    }

    base ++ reset ++ [latest, close]
  end

  @spec maybe_flag(byte(), boolean(), byte()) :: byte()
  defp maybe_flag(flags, true, bit), do: Bitwise.bor(flags, bit)
  defp maybe_flag(flags, false, _bit), do: flags

  @spec diagnostics_empty(DiagnosticsOffer.recovery() | nil) :: EmptyList.t() | nil
  defp diagnostics_empty(nil), do: nil

  defp diagnostics_empty({title, why, choices, selected}) do
    actions =
      Enum.map(choices, fn {command, label} ->
        key = if command == :lsp_restart, do: "r", else: ""
        %Action{id: Atom.to_string(command), label: label, key: key}
      end)

    %EmptyList{title: title, why: why, actions: actions, selected: selected}
  end

  @spec quickfix_subtitle(Quickfix.t()) :: String.t()
  defp quickfix_subtitle(%Quickfix{origin: ""} = list), do: Integer.to_string(Quickfix.size(list))

  defp quickfix_subtitle(%Quickfix{origin: origin} = list),
    do: "#{Quickfix.size(list)} · from #{origin}"

  @doc "Returns the Editor-owned offer for the current Observatory presentation."
  @spec observatory_offer(ObservatoryState.t() | nil) :: non_neg_integer()
  def observatory_offer(nil), do: 0

  def observatory_offer(%ObservatoryState{} = obs) do
    if ObservatoryState.visible?(obs), do: max(ObservatoryState.offer_id(obs), 1), else: 0
  end

  @doc "Returns a compact dependency key for the BEAM Observatory structured list, or `:hidden`."
  @spec observatory_dep_key(term(), boolean()) :: term()
  def observatory_dep_key(%TraditionalState{} = shell_state, focused?) do
    obs = TraditionalState.observatory(shell_state)

    if ObservatoryState.visible?(obs) do
      {:observatory, focused?, observatory_offer(obs), obs.data, obs.collapsed_pids,
       obs.selected_pid, obs.inspection, obs.phase}
    else
      :hidden
    end
  end

  def observatory_dep_key(_shell_state, _focused?), do: :hidden

  @doc "Builds the BEAM Observatory structured list (`surface_id = :observatory`, `placement = :sidebar`)."
  @spec build_observatory(term(), boolean()) :: StructuredList.t()
  def build_observatory(%TraditionalState{} = shell_state, focused?) do
    obs = TraditionalState.observatory(shell_state)

    if ObservatoryState.visible?(obs) do
      build_visible_observatory(obs, focused?)
    else
      StructuredList.hidden(:observatory, :sidebar)
    end
  end

  def build_observatory(_shell_state, _focused?),
    do: StructuredList.hidden(:observatory, :sidebar)

  @spec build_visible_observatory(ObservatoryState.t(), boolean()) ::
          StructuredList.t()
  defp build_visible_observatory(%ObservatoryState{data: nil} = obs, focused?) do
    offer = observatory_offer(obs)

    %StructuredList{
      surface_id: :observatory,
      instance_id: 0,
      placement: :sidebar,
      offer: offer,
      focused?: focused?,
      status: :loading,
      status_label: "Collecting processes...",
      title: "BEAM Observatory",
      hints: [@observatory_close],
      rows: []
    }
  end

  defp build_visible_observatory(
         %ObservatoryState{data: %ObservatoryData{} = data} = obs,
         focused?
       ) do
    offer = observatory_offer(obs)
    all_nodes = TreeNode.flatten(data.tree)
    total_count = length(all_nodes)
    total_memory = Enum.reduce(all_nodes, 0, &(&1.snapshot.memory + &2))
    visible_nodes = ObservatoryData.visible_nodes(data, obs.collapsed_pids)

    {rows, selected_id} = project_observatory_rows(visible_nodes, data.samples, obs)

    %StructuredList{
      surface_id: :observatory,
      instance_id: 0,
      placement: :sidebar,
      offer: offer,
      focused?: focused?,
      status: :ready,
      status_label: Integer.to_string(total_count),
      selected_id: selected_id,
      title: "BEAM Observatory",
      subtitle: format_bytes(total_memory),
      hints: [@observatory_close],
      rows: rows
    }
  end

  @spec project_observatory_rows(
          [TreeNode.t()],
          [Minga.SystemObserver.process_tree_snapshot()],
          ObservatoryState.t()
        ) :: {[Row.t()], non_neg_integer()}
  defp project_observatory_rows(nodes, samples, obs) do
    indexed = Enum.with_index(nodes, 1)
    pid_to_id = Map.new(indexed, fn {node, id} -> {node.pid, id} end)
    selected_id = Map.get(pid_to_id, obs.selected_pid, 0)

    rows =
      Enum.map(indexed, fn {node, id} ->
        snapshot = node.snapshot
        is_supervisor = snapshot.process_class == :supervisor
        expanded? = is_supervisor and not MapSet.member?(obs.collapsed_pids, node.pid)
        short_name = short_observatory_name(ObservatoryBuilder.node_name(snapshot))

        flags =
          StructuredList.row_actionable()
          |> maybe_flag(is_supervisor, StructuredList.row_expandable())
          |> maybe_flag(expanded?, StructuredList.row_expanded())

        %Row{
          id: id,
          parent_id: Map.get(pid_to_id, snapshot.parent_pid, 0),
          depth: min(node.depth, 255),
          glyph: observatory_glyph(snapshot.process_class),
          tone: observatory_tone(snapshot.message_queue_len),
          flags: flags,
          title: short_name,
          subtitle: "#{process_class_label(snapshot.process_class)} · #{inspect(node.pid)}",
          badge: format_bytes(snapshot.memory),
          samples: observatory_samples(samples, node.pid),
          actions: [
            %Control{
              kind: :row_action,
              label: "info.circle",
              action_id: "inspect",
              accessibility_label: "Inspect #{short_name}"
            }
          ]
        }
      end)

    {rows, selected_id}
  end

  @spec observatory_glyph(atom()) :: StructuredList.glyph()
  defp observatory_glyph(class)
       when class in [:supervisor, :buffer, :agent_session, :lsp, :service, :worker],
       do: class

  defp observatory_glyph(_class), do: :worker

  @spec observatory_tone(non_neg_integer()) :: StructuredList.tone()
  defp observatory_tone(0), do: :success
  defp observatory_tone(len) when len <= 10, do: :warning
  defp observatory_tone(_len), do: :error

  @spec process_class_label(atom()) :: String.t()
  defp process_class_label(:supervisor), do: "Supervisor"
  defp process_class_label(:buffer), do: "Buffer"
  defp process_class_label(:agent_session), do: "Agent"
  defp process_class_label(:lsp), do: "LSP"
  defp process_class_label(:service), do: "Service"
  defp process_class_label(:worker), do: "Worker"
  defp process_class_label(_class), do: "Process"

  @spec observatory_samples([Minga.SystemObserver.process_tree_snapshot()], pid()) :: [Sample.t()]
  defp observatory_samples(samples, pid) do
    samples
    |> Enum.take(-30)
    |> Enum.map(fn %{processes: processes} ->
      val =
        case Map.get(processes, pid) do
          %{message_queue_len: len} when len > 0 ->
            round(min(len / 10.0, 1.0) * 65_535.0)

          _ ->
            0
        end

      %Sample{value: val}
    end)
  end

  @spec short_observatory_name(String.t()) :: String.t()
  defp short_observatory_name(name), do: String.replace_prefix(name, "Elixir.", "")

  @spec format_bytes(non_neg_integer()) :: String.t()
  defp format_bytes(bytes) when bytes >= 1_048_576,
    do: "#{Float.round(bytes / 1_048_576.0, 1)} MB"

  defp format_bytes(bytes) when bytes >= 1024, do: "#{Float.round(bytes / 1024.0, 1)} KB"
  defp format_bytes(bytes), do: "#{bytes} B"

  @doc "Returns true when Edit Timeline has entries and any visible window mounts Agent Chat."
  @spec edit_timeline_visible?(map(), term()) :: boolean()
  def edit_timeline_visible?(%{map: window_map}, %EditTimeline{
        entries: entries,
        recovered_files: recovered
      })
      when (map_size(entries) > 0 or map_size(recovered) > 0) and is_map(window_map) do
    Enum.any?(Map.values(window_map), fn
      %{content: content} -> Content.agent_chat?(content)
      _ -> false
    end)
  end

  def edit_timeline_visible?(_windows, _timeline), do: false

  @doc "Returns a compact dependency key for the Edit Timeline structured list, or `:hidden`."
  @spec edit_timeline_dep_key(Context.t()) :: term()
  def edit_timeline_dep_key(%Context{windows: windows, workspace: workspace}) do
    timeline = fetch_edit_timeline(workspace)

    if edit_timeline_visible?(windows, timeline) do
      selected_path =
        case Map.get(workspace, :review_source) do
          {_id, _buffer, path, _offer, _index, _total} when is_binary(path) -> path
          _ -> nil
        end

      {:edit_timeline, timeline.generation, selected_path, timeline.entries,
       timeline.recovered_files, Map.get(workspace, :review_change_state)}
    else
      :hidden
    end
  end

  @doc "Builds the Edit Timeline structured list (`surface_id = :edit_timeline`, `placement = :strip`)."
  @spec build_edit_timeline(Context.t()) :: StructuredList.t()
  def build_edit_timeline(%Context{windows: windows, workspace: workspace} = ctx) do
    timeline = fetch_edit_timeline(workspace)

    if edit_timeline_visible?(windows, timeline) do
      build_visible_edit_timeline(ctx, timeline)
    else
      StructuredList.hidden(:edit_timeline, :strip)
    end
  end

  @spec fetch_edit_timeline(term()) :: EditTimeline.t() | nil
  defp fetch_edit_timeline(%{agent_ui: %{edit_timeline: %EditTimeline{} = timeline}}),
    do: timeline

  defp fetch_edit_timeline(_workspace), do: nil

  @spec build_visible_edit_timeline(Context.t(), EditTimeline.t()) :: StructuredList.t()
  defp build_visible_edit_timeline(ctx, timeline) do
    offer = max(timeline.generation, 1)
    review_state = Map.get(ctx.workspace, :review_change_state)
    summary = SessionChanges.build(timeline, review_state)
    root = if is_map(review_state), do: Map.get(review_state, :project_root), else: nil

    selected_path =
      case Map.get(ctx.workspace, :review_source) do
        {_id, _buffer, path, _offer, _index, _total} when is_binary(path) -> path
        _ -> nil
      end

    if summary.entries != [] do
      {rows, current_id} = project_timeline_files(summary.entries, selected_path, root)

      %StructuredList{
        surface_id: :edit_timeline,
        instance_id: 0,
        placement: :strip,
        offer: offer,
        status: :ready,
        status_label: summary.button_label,
        subtitle: summary.compact_label,
        current_id: current_id,
        title: "Changes",
        controls: [@edit_timeline_browse],
        rows: rows
      }
    else
      %StructuredList{
        surface_id: :edit_timeline,
        instance_id: 0,
        placement: :strip,
        offer: offer,
        status: :empty,
        subtitle: "No changed files",
        title: "Changes",
        controls: [@edit_timeline_browse],
        rows: []
      }
    end
  end

  @spec project_timeline_files([SessionChanges.file_entry()], String.t() | nil, String.t() | nil) ::
          {[Row.t()], non_neg_integer()}
  defp project_timeline_files(entries, selected_path, root) do
    flags = Bitwise.bor(StructuredList.row_actionable(), 0x02)
    expanded_selected = if is_binary(selected_path), do: Path.expand(selected_path, root || ".")

    {rows, current_id} =
      Enum.reduce(entries, {[], 0}, fn entry, {acc, cur} ->
        reviewing? =
          not is_nil(selected_path) and
            (entry.path == selected_path or entry.expanded_path == expanded_selected)

        next_cur = if reviewing?, do: entry.timeline_index, else: cur

        row = %Row{
          id: entry.timeline_index,
          flags: flags,
          tone: entry.tone,
          title: entry.display_path,
          subtitle: entry.status_label,
          badge: entry.expanded_path,
          meta: entry.meta
        }

        {[row | acc], next_cur}
      end)

    {Enum.reverse(rows), current_id}
  end

  @doc "Returns a compact dependency key for an extension sidebar entry."
  @spec extension_sidebar_dep_key(Sidebar.entry()) :: term()
  def extension_sidebar_dep_key(%Sidebar.Entry{} = entry) do
    {:extension_sidebar, entry.id, entry.offer, entry.revision, entry.focused?}
  end

  @doc "Projects a single active extension sidebar entry into a `StructuredList`."
  @spec build_extension_sidebar(Sidebar.entry(), [Row.t()] | nil) :: StructuredList.t()
  def build_extension_sidebar(%Sidebar.Entry{} = entry, rows \\ nil),
    do: project_extension_sidebar(entry, rows || extension_sidebar_rows(entry))

  @doc "Projects the immutable row portion of an extension sidebar."
  @spec extension_sidebar_rows(Sidebar.entry()) :: [Row.t()]
  def extension_sidebar_rows(%Sidebar.Entry{snapshot: snapshot}) do
    snapshot.rows
    |> Enum.with_index(1)
    |> Enum.map(&project_sidebar_row/1)
  end

  @doc "Builds structured list models for the active extension sidebar pinned to the frame."
  @spec build_extension_sidebars(Context.t()) :: [StructuredList.t()]
  def build_extension_sidebars(%Context{} = ctx) do
    ctx
    |> Sidebar.active_in_frame()
    |> case do
      %Sidebar.Entry{id: id} = active
      when id not in ["file_tree", "git_status", "observatory", "sessions"] ->
        [build_extension_sidebar(active)]

      _ ->
        []
    end
  end

  @spec project_extension_sidebar(Sidebar.entry(), [Row.t()]) :: StructuredList.t()
  defp project_extension_sidebar(entry, rows) do
    snapshot = entry.snapshot
    {selected_id, current_id} = entry.selection || Sidebar.Snapshot.selection(snapshot)
    empty = extension_sidebar_empty(snapshot)

    status_label =
      if entry.badge_count && entry.badge_count > 0,
        do: Integer.to_string(entry.badge_count),
        else: ""

    %StructuredList{
      surface_id: :extension_sidebar,
      instance_id: StructuredList.extension_sidebar_instance_id(entry.id),
      placement: :sidebar,
      offer: max(entry.offer, 1),
      focused?: entry.focused?,
      status: snapshot.status,
      status_label: status_label,
      selected_id: selected_id,
      current_id: current_id,
      title: entry.display_name,
      subtitle: entry.description,
      footer_caption: if(empty, do: "", else: snapshot.message || ""),
      empty: empty,
      hints: [
        %Hint{
          key: "",
          label: "close",
          action_id: "close",
          accessibility_label: "Close #{entry.display_name}"
        }
      ],
      controls: Map.get(snapshot, :controls, []),
      rows: rows
    }
  end

  @spec extension_sidebar_empty(Sidebar.Snapshot.t()) :: EmptyList.t() | nil
  defp extension_sidebar_empty(%Sidebar.Snapshot{rows: [], status: status, message: message})
       when status in [:empty, :error, :loading] do
    title =
      if status == :empty,
        do: "No items",
        else: if(status == :error, do: "Could not load items", else: "Loading")

    %EmptyList{title: title, why: message || ""}
  end

  defp extension_sidebar_empty(_snapshot), do: nil

  @spec project_sidebar_row({map(), pos_integer()}) :: Row.t()
  defp project_sidebar_row({raw, id}) do
    section_header? = Map.get(raw, :section_header?, false) == true
    {glyph, tone} = sidebar_git_glyph_and_tone(Map.get(raw, :git_status))

    %Row{
      id: id,
      depth: min(Map.get(raw, :indent, 0), 255),
      glyph: glyph,
      tone: tone,
      flags:
        if(section_header?,
          do: StructuredList.row_section_header(),
          else: StructuredList.row_actionable()
        ),
      icon: Map.get(raw, :icon) || "",
      title: Map.get(raw, :text, ""),
      subtitle: optional_string(raw, :subtitle),
      badge: sidebar_row_badge(raw),
      meta: optional_string(raw, :meta),
      actions: if(section_header?, do: [], else: Map.get(raw, :actions, []))
    }
  end

  @spec optional_string(map(), atom()) :: String.t()
  defp optional_string(raw, key) do
    case Map.get(raw, key) do
      value when is_binary(value) -> value
      _ -> ""
    end
  end

  @spec sidebar_row_badge(map()) :: String.t()
  defp sidebar_row_badge(raw) do
    case Map.get(raw, :badge) do
      badge when is_binary(badge) and badge != "" ->
        badge

      _ ->
        case Map.get(raw, :diagnostic_count, 0) do
          n when is_integer(n) and n > 0 -> Integer.to_string(n)
          _ -> ""
        end
    end
  end

  @spec sidebar_git_glyph_and_tone(atom() | String.t() | nil) ::
          {StructuredList.glyph(), StructuredList.tone()}
  defp sidebar_git_glyph_and_tone(:modified), do: {:git_modified, :warning}
  defp sidebar_git_glyph_and_tone("modified"), do: {:git_modified, :warning}
  defp sidebar_git_glyph_and_tone(:added), do: {:git_added, :success}
  defp sidebar_git_glyph_and_tone("added"), do: {:git_added, :success}
  defp sidebar_git_glyph_and_tone(:deleted), do: {:git_deleted, :error}
  defp sidebar_git_glyph_and_tone("deleted"), do: {:git_deleted, :error}
  defp sidebar_git_glyph_and_tone(:renamed), do: {:git_renamed, :info}
  defp sidebar_git_glyph_and_tone("renamed"), do: {:git_renamed, :info}
  defp sidebar_git_glyph_and_tone(:copied), do: {:git_copied, :info}
  defp sidebar_git_glyph_and_tone("copied"), do: {:git_copied, :info}
  defp sidebar_git_glyph_and_tone(:untracked), do: {:git_untracked, :muted}
  defp sidebar_git_glyph_and_tone("untracked"), do: {:git_untracked, :muted}
  defp sidebar_git_glyph_and_tone(:conflict), do: {:git_conflicted, :error}
  defp sidebar_git_glyph_and_tone("conflict"), do: {:git_conflicted, :error}
  defp sidebar_git_glyph_and_tone(:conflicted), do: {:git_conflicted, :error}
  defp sidebar_git_glyph_and_tone("conflicted"), do: {:git_conflicted, :error}
  defp sidebar_git_glyph_and_tone(_), do: {:none, :none}

  @spec row_id(non_neg_integer() | nil) :: pos_integer() | nil
  defp row_id(nil), do: nil
  defp row_id(index), do: index + 1
end
