defmodule MingaEditor.RenderModel.UI.Builder do
  @moduledoc false

  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderModel.UI.AgentChatBuilder
  alias MingaEditor.RenderModel.UI.QueueBuilder
  alias MingaEditor.RenderModel.UI.AgentHelpBuilder

  alias MingaEditor.RenderModel.UI.CompletionBuilder
  alias MingaEditor.RenderModel.UI.CursorAnimationBuilder
  alias MingaEditor.RenderModel.UI.LineSpacingBuilder
  alias MingaEditor.RenderModel.UI.EditTimelineBuilder
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.RenderModel.UI.NewProjectModalBuilder
  alias MingaEditor.RenderModel.UI.OnboardingBuilder
  alias MingaEditor.RenderModel.UI.ExtensionOverlayBuilder
  alias MingaEditor.RenderModel.UI.FileTreeBuilder
  alias MingaEditor.RenderModel.UI.GitStatusBuilder
  alias MingaEditor.RenderModel.UI.GutterSeparatorBuilder
  alias MingaEditor.RenderModel.UI.MinibufferBuilder
  alias MingaEditor.RenderModel.UI.NotificationsBuilder
  alias MingaEditor.RenderModel.UI.ObservatoryBuilder
  alias MingaEditor.RenderModel.UI.PickerBuilder
  alias MingaEditor.RenderModel.UI.PopoverCardBuilder
  alias MingaEditor.RenderModel.UI.SearchStateBuilder
  alias MingaEditor.RenderModel.UI.SidebarsBuilder
  alias MingaEditor.RenderModel.UI.SplitSeparatorsBuilder
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.RenderModel.UI.StatusBarBuilder
  alias MingaEditor.RenderModel.UI.SubagentPeekBuilder
  alias MingaEditor.RenderModel.UI.ThemeBuilder
  alias MingaEditor.RenderModel.UI.WhichKeyBuilder
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.UI.WhichKey.Counts, as: WhichKeyCounts
  alias Minga.RenderModel

  @spec build_ui(Context.t(), StatusBarData.t() | nil, term()) :: RenderModel.UI.t()
  def build_ui(%Context{} = ctx, status_bar_data \\ nil, minibuffer_data \\ nil) do
    sb_data = status_bar_data || ctx.intent.frame.status_bar_data

    agent_chat = AgentChatBuilder.build(ctx)

    %RenderModel.UI{
      theme: ThemeBuilder.build(ctx.intent.frame.theme),
      which_key: build_which_key(ctx, sb_data),
      focus_owner: build_focus_owner(ctx),
      notifications: NotificationsBuilder.build(ctx.intent.frame.notifications),
      search_state: SearchStateBuilder.build(ctx.workspace.search),
      git_status: build_git_status(ctx),
      status_bar: build_status_bar(sb_data, ctx),
      observatory: ObservatoryBuilder.build(ctx.intent.frame.shell_state),
      sidebars: SidebarsBuilder.build(ctx),
      file_tree: FileTreeBuilder.build(ctx),
      picker: PickerBuilder.build(ctx),
      minibuffer: MinibufferBuilder.build(minibuffer_data),
      act_menu: ctx.intent.frame.act_menu,
      completion: CompletionBuilder.build(ctx),
      agent_chat: agent_chat,
      agent_queue: QueueBuilder.build(ctx, agent_chat.visible?),
      subagent_peek: SubagentPeekBuilder.build(ctx),
      agent_help: AgentHelpBuilder.build(ctx),
      empty_state: EmptyStateBuilder.build(ctx),
      new_project_modal: NewProjectModalBuilder.build(ctx),
      onboarding: OnboardingBuilder.build(ctx),
      edit_timeline: EditTimelineBuilder.build(ctx),
      tasks_drawer: ctx.intent.frame.tasks_drawer || Minga.RenderModel.UI.TasksDrawer.hidden(),
      structured_lists: build_structured_lists(ctx),
      install_output_drawer:
        ctx.intent.frame.install_output_drawer || RenderModel.UI.InstallOutputDrawer.hidden(),
      task_review: ctx.workspace.task_review,
      output_drawer: ctx.intent.frame.output_drawer || RenderModel.UI.OutputDrawer.hidden(),
      extension_overlay: ExtensionOverlayBuilder.build(ctx),
      popover_cards: PopoverCardBuilder.build(ctx),
      gutter_separator: GutterSeparatorBuilder.build(ctx),
      split_separators: SplitSeparatorsBuilder.build(ctx),
      # GUI config settings carried in-frame (#2119). All three are GUI-only and
      # return nil for non-GUI frontends so they are omitted from the frame.
      line_spacing:
        LineSpacingBuilder.build(gui_only(ctx, ctx.intent.frame.line_spacing), ctx.gui?),
      cursor_animation:
        CursorAnimationBuilder.build(gui_only(ctx, ctx.intent.frame.cursor_animate), ctx.gui?),
      config_state: gui_only(ctx, ctx.intent.frame.gui_config_state)
    }
  end

  @spec build_git_status(Context.t()) :: Minga.RenderModel.UI.GitStatus.t()
  defp build_git_status(%Context{} = ctx) do
    shell_state = ctx.intent.frame.shell_state

    case shell_state do
      %TraditionalState{} ->
        GitStatusBuilder.build(
          TraditionalState.git_status_panel(shell_state),
          ctx.intent.frame.git_syncing,
          ctx.git_toast,
          TraditionalState.git_status_tui_state(shell_state),
          ctx.intent.frame.git_clean_tree
        )

      _ ->
        GitStatusBuilder.build(nil, ctx.intent.frame.git_syncing, ctx.git_toast)
    end
  end

  @spec build_which_key(Context.t(), StatusBarData.t() | nil) ::
          Minga.RenderModel.UI.WhichKey.t() | nil
  defp build_which_key(%Context{intent: %{frame: %{shell_state: %{whichkey: wk}}}} = ctx, sb_data)
       when wk != nil do
    WhichKeyBuilder.build(wk,
      counts: which_key_counts(ctx, sb_data),
      platform_keys?: ctx.intent.frame.capabilities.platform == :macos
    )
  end

  defp build_which_key(_ctx, _sb_data), do: nil

  # Live counts read the modeline's facts, so which-key and the modeline never disagree.
  # They are only built while which-key shows.
  @spec which_key_counts(Context.t(), StatusBarData.t() | nil) :: WhichKeyCounts.t()
  defp which_key_counts(
         %Context{intent: %{frame: %{shell_state: %{whichkey: %{show: true}}}}},
         sb_data
       ) do
    facts = if sb_data, do: StatusBarData.to_modeline_data(sb_data), else: %{}

    WhichKeyCounts.from_facts(facts)
  end

  defp which_key_counts(_ctx, _sb_data), do: %{}

  @spec build_focus_owner(Context.t()) :: Minga.RenderModel.UI.FocusOwner.t()
  defp build_focus_owner(%Context{intent: %{frame: %{focus_owner: owner}}}), do: owner

  @spec build_status_bar(StatusBarData.t() | nil, Context.t()) ::
          Minga.RenderModel.UI.StatusBar.t() | nil
  defp build_status_bar(nil, _ctx), do: nil

  defp build_status_bar(status_bar_data, ctx) do
    StatusBarBuilder.build(status_bar_data, ctx.intent.frame.theme)
  end

  @spec build_structured_lists(Context.t()) :: [Minga.RenderModel.UI.StructuredList.t()]
  defp build_structured_lists(%Context{} = ctx) do
    base = ctx.intent.frame.structured_lists || []
    sidebar_table = MingaEditor.Extension.Sidebar.table_for(ctx)
    active_left = MingaEditor.Extension.Sidebar.active_left(sidebar_table)

    observatory =
      case active_left do
        %MingaEditor.Extension.Sidebar.Entry{id: "observatory", focused?: focused?} ->
          StructuredListBuilder.build_observatory(ctx.intent.frame.shell_state, focused?)

        nil ->
          StructuredListBuilder.build_observatory(ctx.intent.frame.shell_state, false)

        %MingaEditor.Extension.Sidebar.Entry{} ->
          Minga.RenderModel.UI.StructuredList.hidden(:observatory, :sidebar)
      end

    edit_timeline = StructuredListBuilder.build_edit_timeline(ctx)
    extension_sidebars = StructuredListBuilder.build_extension_sidebars(ctx)

    base ++ [observatory, edit_timeline | extension_sidebars]
  end

  defp gui_only(%Context{gui?: true}, value), do: value
  defp gui_only(%Context{}, _value), do: nil
end
