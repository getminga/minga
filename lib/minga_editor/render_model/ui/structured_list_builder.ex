defmodule MingaEditor.RenderModel.UI.StructuredListBuilder do
  @moduledoc "Projects Diagnostics, Quickfix, Output, and Install Output drawers into the shared `Minga.RenderModel.UI.StructuredList` semantic model."

  alias Minga.Extension.InstallJob
  alias Minga.RenderModel.UI.{EmptyList, OutputDrawer, StructuredList}
  alias Minga.RenderModel.UI.EmptyList.Action
  alias Minga.RenderModel.UI.StructuredList.{Control, Hint}
  alias MingaEditor.Quickfix
  alias MingaEditor.Shell.Traditional.DiagnosticsDrawer, as: DiagnosticsOffer
  alias MingaEditor.Shell.Traditional.ExtensionsDrawer
  alias MingaEditor.Shell.Traditional.InstallOutputDrawer
  alias MingaEditor.Shell.Traditional.QuickfixDrawer

  # Surface flags (`docs/protocol_schema.toml`, `gui_structured_list`).
  @flag_requires_focus_for_hit_testing 0x01
  @flag_selection_only_when_focused 0x02
  @flag_show_current_arrow 0x04
  @flag_follow 0x08
  @flag_resizable 0x10
  @flag_contiguous_ids 0x20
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

  @install_output_caption "install output"
  @install_output_retry %Control{
    kind: :footer,
    key: "r",
    label: "retry",
    action_id: "retry",
    accessibility_label: "Retry the install"
  }
  @install_output_close %Control{
    kind: :footer,
    key: "q",
    label: "close",
    action_id: "close",
    accessibility_label: "Close install output"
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
      title: quickfix_title(list),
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

  @doc "Builds the Extensions structured list on `surface_id: :install_output` without `FLAG_CONTIGUOUS_IDS`."
  @spec build_extensions(ExtensionsDrawer.t() | nil, boolean()) :: StructuredList.t()
  def build_extensions(nil, _focused?), do: StructuredList.hidden(:install_output)

  def build_extensions(%ExtensionsDrawer{} = drawer, focused?) do
    {total, installing, failed} = ExtensionsDrawer.counts(drawer)

    {status, status_label, subtitle} = extensions_summary(installing, failed)

    rows =
      Enum.map(drawer.rows, fn entry ->
        %StructuredList.Row{
          id: entry.id,
          glyph: entry.glyph,
          tone: entry.tone,
          flags: if(entry.edge_mark?, do: @row_edge_mark, else: 0),
          title: entry.title,
          subtitle: entry.subtitle,
          meta: entry.meta,
          actions:
            Enum.map(entry.actions, fn {label, action_id} ->
              %Control{
                kind: :row_action,
                label: label,
                action_id: action_id,
                accessibility_label: "#{label} #{entry.title}"
              }
            end)
        }
      end)

    %StructuredList{
      surface_id: :install_output,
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
      controls: extensions_controls(drawer.filter, total, installing, failed),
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

  @spec extensions_controls(
          ExtensionsDrawer.filter(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: [Control.t()]
  defp extensions_controls(active, total, installing, failed) do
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
      },
      %Control{
        kind: :toolbar,
        key: "o",
        label: "output",
        action_id: "output",
        accessibility_label: "Show install output"
      },
      %Control{
        kind: :toolbar,
        key: "r",
        label: "retry",
        action_id: "retry",
        accessibility_label: "Retry failed install"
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

  @doc "Builds the Install Output structured list, keeping its `:queue` lines lazy until the encoder needs them."
  @spec build_install_output(InstallOutputDrawer.t() | nil, InstallJob.t() | nil, boolean()) ::
          StructuredList.t()
  def build_install_output(nil, _job, _focused?), do: StructuredList.hidden(:install_output)

  def build_install_output(%InstallOutputDrawer{} = drawer, job, focused?) do
    stage = install_stage(job, drawer)

    flags =
      @flag_selection_only_when_focused
      |> Bitwise.bor(@flag_contiguous_ids)
      |> maybe_flag(drawer.follow?, @flag_follow)

    %StructuredList{
      surface_id: :install_output,
      instance_id: 0,
      placement: :drawer,
      offer: drawer.offer,
      focused?: focused?,
      flags: flags,
      status: install_status(stage),
      status_label: install_status_label(stage),
      height_percent: 0,
      selected_id: drawer.selected || 0,
      current_id: 0,
      # The protocol marks a line only while the run shows as failed.
      marked_id: if(stage == :failed, do: drawer.marked || 0, else: 0),
      anchor_id: 0,
      resume_generation: 0,
      scroll_sequence: 0,
      title: Atom.to_string(drawer.name),
      subtitle: "",
      footer_caption: @install_output_caption,
      hints: [],
      controls: install_output_controls(stage),
      banner: nil,
      empty: nil,
      first_retained_id: drawer.first_id,
      rows:
        {:install_output, %{first_id: drawer.first_id, count: drawer.count, lines: drawer.lines}}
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

  @spec install_stage(InstallJob.t() | nil, InstallOutputDrawer.t()) ::
          :waiting | :resolving | :downloading | :compiling | :ready | :failed
  defp install_stage(_job, %InstallOutputDrawer{failed?: true}), do: :failed
  defp install_stage(%InstallJob{stage: :failed}, _drawer), do: :waiting
  defp install_stage(%InstallJob{stage: stage}, _drawer), do: stage
  defp install_stage(nil, _drawer), do: :waiting

  @spec install_status(:waiting | :resolving | :downloading | :compiling | :ready | :failed) ::
          StructuredList.status()
  defp install_status(:waiting), do: :waiting
  defp install_status(:resolving), do: :working
  defp install_status(:downloading), do: :working
  defp install_status(:compiling), do: :working
  defp install_status(:ready), do: :ready
  defp install_status(:failed), do: :error

  @spec install_status_label(:waiting | :resolving | :downloading | :compiling | :ready | :failed) ::
          String.t()
  defp install_status_label(:waiting), do: "Waiting"
  defp install_status_label(:resolving), do: "Resolving"
  defp install_status_label(:downloading), do: "Downloading"
  defp install_status_label(:compiling), do: "Compiling"
  defp install_status_label(:ready), do: "Ready"
  defp install_status_label(:failed), do: "Failed"

  @spec install_output_controls(
          :waiting
          | :resolving
          | :downloading
          | :compiling
          | :ready
          | :failed
        ) ::
          [Control.t()]
  defp install_output_controls(:failed), do: [@install_output_retry, @install_output_close]
  defp install_output_controls(_stage), do: [@install_output_close]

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

  @spec quickfix_title(Quickfix.t()) :: String.t()
  defp quickfix_title(%Quickfix{origin: ""} = list), do: "Quickfix #{Quickfix.size(list)}"

  defp quickfix_title(%Quickfix{origin: origin} = list),
    do: "Quickfix #{Quickfix.size(list)} · from #{origin}"

  @spec row_id(non_neg_integer() | nil) :: pos_integer() | nil
  defp row_id(nil), do: nil
  defp row_id(index), do: index + 1
end
