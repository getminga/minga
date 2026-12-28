defmodule MingaEditor.RenderModel.UI.Builder do
  @moduledoc false

  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderModel.UI.AgentChatBuilder
  alias MingaEditor.RenderModel.UI.QueueBuilder
  alias MingaEditor.RenderModel.UI.AgentHelpBuilder

  alias MingaEditor.RenderModel.UI.CompletionBuilder
  alias MingaEditor.RenderModel.UI.CursorAnimationBuilder
  alias MingaEditor.RenderModel.UI.LineSpacingBuilder
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.RenderModel.UI.NewProjectModalBuilder
  alias MingaEditor.RenderModel.UI.OnboardingBuilder
  alias MingaEditor.RenderModel.UI.ExtensionOverlayBuilder
  alias MingaEditor.RenderModel.UI.FileTreeBuilder
  alias MingaEditor.RenderModel.UI.GutterSeparatorBuilder
  alias MingaEditor.RenderModel.UI.MinibufferBuilder
  alias MingaEditor.RenderModel.UI.NotificationsBuilder
  alias MingaEditor.RenderModel.UI.PickerBuilder
  alias MingaEditor.RenderModel.UI.PopoverCardBuilder
  alias MingaEditor.RenderModel.UI.SearchStateBuilder
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder
  alias MingaEditor.RenderModel.UI.SidebarsBuilder
  alias MingaEditor.RenderModel.UI.SplitSeparatorsBuilder
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.RenderModel.UI.StatusBarBuilder
  alias MingaEditor.RenderModel.UI.SubagentPeekBuilder
  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.RenderModel.UI.ThemeBuilder
  alias MingaEditor.RenderModel.UI.WhichKeyBuilder
  alias MingaEditor.Renderer.SurfaceCache
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.UI.WhichKey.Counts, as: WhichKeyCounts
  alias Minga.RenderModel

  @spec build_ui(Context.t(), StatusBarData.t() | nil, term()) :: RenderModel.UI.t()
  def build_ui(%Context{} = ctx, status_bar_data \\ nil, minibuffer_data \\ nil) do
    {ui, _cache} = build_ui_cached(ctx, status_bar_data, minibuffer_data)
    ui
  end

  @doc "Builds the UI render model using `ctx.surface_cache` to skip unchanged Category 2 builds and returns `{ui, updated_cache}`."
  @spec build_ui_cached(Context.t(), StatusBarData.t() | nil, term()) ::
          {RenderModel.UI.t(), SurfaceCache.t()}
  def build_ui_cached(%Context{} = ctx, status_bar_data \\ nil, minibuffer_data \\ nil) do
    sb_data = status_bar_data || ctx.intent.frame.status_bar_data
    cache = ctx.surface_cache

    agent_chat = AgentChatBuilder.build(ctx)

    {file_tree, cache} = build_cached_file_tree(ctx, cache)
    {picker, cache} = build_cached_picker(ctx, cache)
    {empty_state, cache} = build_cached_empty_state(ctx, cache)
    {tasks_drawer, cache} = build_cached_tasks_drawer(ctx, cache)
    {structured_lists, cache} = build_structured_lists_cached(ctx, cache)

    ui = %RenderModel.UI{
      theme: ThemeBuilder.build(ctx.intent.frame.theme),
      which_key: build_which_key(ctx, sb_data),
      focus_owner: build_focus_owner(ctx),
      notifications: NotificationsBuilder.build(ctx.intent.frame.notifications),
      search_state: SearchStateBuilder.build(ctx.workspace.search),
      status_bar: build_status_bar(sb_data, ctx),
      observatory: nil,
      sidebars: SidebarsBuilder.build(ctx),
      file_tree: file_tree,
      picker: picker,
      minibuffer: MinibufferBuilder.build(minibuffer_data),
      act_menu: ctx.intent.frame.act_menu,
      completion: CompletionBuilder.build(ctx),
      agent_chat: agent_chat,
      agent_queue: QueueBuilder.build(ctx, agent_chat.visible?),
      subagent_peek: SubagentPeekBuilder.build(ctx),
      agent_help: AgentHelpBuilder.build(ctx),
      empty_state: empty_state,
      new_project_modal: NewProjectModalBuilder.build(ctx),
      onboarding: OnboardingBuilder.build(ctx),
      edit_timeline: nil,
      tasks_drawer: tasks_drawer,
      structured_lists: structured_lists,
      install_output_drawer: nil,
      task_review: ctx.workspace.task_review,
      output_drawer: nil,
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

    {ui, cache}
  end

  @spec build_cached_file_tree(Context.t(), SurfaceCache.t()) ::
          {RenderModel.UI.FileTree.t(), SurfaceCache.t()}
  defp build_cached_file_tree(ctx, cache) do
    dep_key = FileTreeBuilder.dep_key(ctx)

    case SurfaceCache.fetch(cache, :file_tree, dep_key) do
      {:ok, model} ->
        {model, cache}

      :miss ->
        model = %{FileTreeBuilder.build(ctx) | dep_key: dep_key}
        {model, SurfaceCache.put(cache, :file_tree, dep_key, model)}
    end
  end

  @spec build_cached_picker(Context.t(), SurfaceCache.t()) ::
          {RenderModel.UI.Picker.t(), SurfaceCache.t()}
  defp build_cached_picker(ctx, cache) do
    case PickerBuilder.dep_key(ctx) do
      :closed ->
        {%RenderModel.UI.Picker{visible?: false, dep_key: :closed},
         SurfaceCache.evict(cache, :picker)}

      dep_key ->
        case SurfaceCache.fetch(cache, :picker, dep_key) do
          {:ok, model} ->
            {model, cache}

          :miss ->
            model = %{PickerBuilder.build(ctx) | dep_key: dep_key}
            {model, SurfaceCache.put(cache, :picker, dep_key, model)}
        end
    end
  end

  @spec build_cached_empty_state(Context.t(), SurfaceCache.t()) ::
          {RenderModel.UI.EmptyState.t(), SurfaceCache.t()}
  defp build_cached_empty_state(ctx, cache) do
    case EmptyStateBuilder.dep_key(ctx) do
      :hidden ->
        {%RenderModel.UI.EmptyState{visible?: false, dep_key: :hidden},
         SurfaceCache.evict(cache, :empty_state)}

      dep_key ->
        case SurfaceCache.fetch(cache, :empty_state, dep_key) do
          {:ok, model} ->
            {model, cache}

          :miss ->
            model = %{EmptyStateBuilder.build(ctx) | dep_key: dep_key}
            {model, SurfaceCache.put(cache, :empty_state, dep_key, model)}
        end
    end
  end

  @spec build_cached_tasks_drawer(Context.t(), SurfaceCache.t()) ::
          {RenderModel.UI.TasksDrawer.t(), SurfaceCache.t()}
  defp build_cached_tasks_drawer(
         %Context{intent: %{frame: %{tasks_drawer: %RenderModel.UI.TasksDrawer{} = explicit}}},
         cache
       ) do
    {explicit, cache}
  end

  defp build_cached_tasks_drawer(%Context{intent: %{frame: frame}}, cache) do
    slice = Map.get(frame, :tasks_drawer_slice)
    second_bucket = Map.get(frame, :second_bucket)
    dep_key = TasksDrawerBuilder.slice_dep_key(slice, second_bucket)

    with key when key != :hidden <- dep_key,
         {:ok, model} <- SurfaceCache.fetch(cache, :tasks_drawer, key) do
      {model, cache}
    else
      :hidden ->
        {RenderModel.UI.TasksDrawer.hidden(), SurfaceCache.evict(cache, :tasks_drawer)}

      :miss ->
        model = %{TasksDrawerBuilder.build_from_slice(slice, second_bucket) | dep_key: dep_key}
        {model, SurfaceCache.put(cache, :tasks_drawer, dep_key, model)}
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

  @spec build_structured_lists_cached(Context.t(), SurfaceCache.t()) ::
          {[Minga.RenderModel.UI.StructuredList.t()], SurfaceCache.t()}
  defp build_structured_lists_cached(%Context{} = ctx, cache) do
    base = ctx.intent.frame.structured_lists || []
    {sessions_list, cache} = build_cached_sessions_sidebar(ctx, cache)
    sidebar_table = MingaEditor.Extension.Sidebar.table_for(ctx)
    active_left = MingaEditor.Extension.Sidebar.active_left(sidebar_table)

    observatory =
      if StructuredListBuilder.observatory_displayed?(sidebar_table) do
        focused? = match?(%MingaEditor.Extension.Sidebar.Entry{focused?: true}, active_left)

        StructuredListBuilder.build_observatory(
          ctx.intent.frame.shell_state,
          focused?,
          sidebar_table
        )
      else
        Minga.RenderModel.UI.StructuredList.hidden(:observatory, :sidebar)
      end

    edit_timeline = StructuredListBuilder.build_edit_timeline(ctx)
    extension_sidebars = StructuredListBuilder.build_extension_sidebars(ctx)

    lists = base ++ sessions_list ++ [observatory, edit_timeline | extension_sidebars]
    {lists, cache}
  end

  @spec build_cached_sessions_sidebar(Context.t(), SurfaceCache.t()) ::
          {[Minga.RenderModel.UI.StructuredList.t()], SurfaceCache.t()}
  defp build_cached_sessions_sidebar(%Context{intent: %{frame: frame}}, cache) do
    cache_key = {:extension_sidebar, SessionsSidebarBuilder.instance_id()}

    case Map.get(frame, :sessions_sidebar_slice) do
      %{visible?: true} = slice ->
        dep_key = SessionsSidebarBuilder.slice_dep_key(slice)

        case SurfaceCache.fetch(cache, cache_key, dep_key) do
          {:ok, model} ->
            {[model], cache}

          :miss ->
            model =
              slice |> Map.put(:dep_key, dep_key) |> SessionsSidebarBuilder.build_from_slice([])

            {[model], SurfaceCache.put(cache, cache_key, dep_key, model)}
        end

      _hidden ->
        {[], SurfaceCache.evict(cache, cache_key)}
    end
  end

  defp gui_only(%Context{gui?: true}, value), do: value
  defp gui_only(%Context{}, _value), do: nil
end
