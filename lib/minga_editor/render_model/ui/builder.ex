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
  alias MingaEditor.RenderModel.UI.SplitSeparatorsBuilder
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.RenderModel.UI.StatusBarBuilder
  alias MingaEditor.RenderModel.UI.SubagentPeekBuilder
  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.RenderModel.UI.ThemeBuilder
  alias MingaEditor.RenderModel.UI.WhichKeyBuilder
  alias MingaEditor.Renderer.SurfaceCache
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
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
  def build_ui_cached(%Context{} = ctx, status_bar_data, minibuffer_data) do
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
      tasks_drawer: tasks_drawer,
      structured_lists: structured_lists,
      task_review: ctx.workspace.task_review,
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
    {base, cache} = build_cached_install_output_drawer(ctx, base, cache)
    sessions_instance_id = SessionsSidebarBuilder.instance_id()
    {sessions_list, cache} = build_cached_sessions_sidebar(ctx, cache)
    active_left = MingaEditor.Extension.Sidebar.active_in_frame(ctx)

    {observatory, cache} = build_cached_observatory(ctx, cache, active_left)
    {edit_timeline, cache} = build_cached_edit_timeline(ctx, cache)

    {extension_sidebars, cache} =
      build_cached_extension_sidebars(cache, active_left, sessions_instance_id)

    lists = base ++ sessions_list ++ [observatory, edit_timeline | extension_sidebars]
    {lists, cache}
  end

  @spec build_cached_install_output_drawer(
          Context.t(),
          [Minga.RenderModel.UI.StructuredList.t()],
          SurfaceCache.t()
        ) :: {[Minga.RenderModel.UI.StructuredList.t()], SurfaceCache.t()}
  defp build_cached_install_output_drawer(ctx, base, cache) do
    shell = ctx.intent.frame.shell_state
    focused? = ctx.intent.frame.focus_owner.surface == :install_output

    case install_output_drawer_spec(shell, focused?) do
      :none ->
        {base, SurfaceCache.evict(cache, :install_output_drawer)}

      {kind, drawer, dep_key} ->
        {model, cache} =
          case SurfaceCache.fetch(cache, :install_output_drawer, dep_key) do
            {:ok, cached} ->
              {cached, cache}

            :miss ->
              built =
                kind
                |> build_drawer_for_install_slot(drawer, focused?)
                |> Map.put(:dep_key, dep_key)

              {built, SurfaceCache.put(cache, :install_output_drawer, dep_key, built)}
          end

        {replace_hidden_install_output(base, model), cache}
    end
  end

  @spec install_output_drawer_spec(term(), boolean()) :: :none | {atom(), term(), term()}
  defp install_output_drawer_spec(
         %TraditionalState{} = shell,
         focused?
       ) do
    cond do
      TraditionalState.install_output_drawer(shell) != nil ->
        :none

      extensions = TraditionalState.extensions_drawer(shell) ->
        {:extensions, extensions, {:extensions_drawer, focused?, extensions}}

      tools = TraditionalState.tools_drawer(shell) ->
        {:tools, tools, {:tools_drawer, focused?, tools}}

      mcp_setup = TraditionalState.mcp_setup_drawer(shell) ->
        {:mcp_setup, mcp_setup, {:mcp_setup_drawer, focused?, mcp_setup}}

      hosts = TraditionalState.hosts_drawer(shell) ->
        {:hosts, hosts, {:hosts_drawer, focused?, hosts}}

      true ->
        :none
    end
  end

  defp install_output_drawer_spec(_shell, _focused?), do: :none

  @spec build_drawer_for_install_slot(atom(), term(), boolean()) ::
          Minga.RenderModel.UI.StructuredList.t()
  defp build_drawer_for_install_slot(:extensions, drawer, focused?),
    do: StructuredListBuilder.build_extensions(drawer, focused?)

  defp build_drawer_for_install_slot(:tools, drawer, focused?),
    do: StructuredListBuilder.build_tools(drawer, focused?)

  defp build_drawer_for_install_slot(:mcp_setup, drawer, focused?),
    do: StructuredListBuilder.build_mcp_setup(drawer, focused?)

  defp build_drawer_for_install_slot(:hosts, drawer, focused?),
    do: StructuredListBuilder.build_hosts(drawer, focused?)

  @spec replace_hidden_install_output(
          [Minga.RenderModel.UI.StructuredList.t()],
          Minga.RenderModel.UI.StructuredList.t()
        ) :: [Minga.RenderModel.UI.StructuredList.t()]
  defp replace_hidden_install_output(base, model) do
    Enum.map(base, fn
      %Minga.RenderModel.UI.StructuredList{surface_id: :install_output, offer: 0} -> model
      other -> other
    end)
  end

  @spec build_cached_observatory(
          Context.t(),
          SurfaceCache.t(),
          MingaEditor.Extension.Sidebar.entry() | nil
        ) :: {Minga.RenderModel.UI.StructuredList.t(), SurfaceCache.t()}
  defp build_cached_observatory(ctx, cache, active_left) do
    if match?(%{id: "observatory"}, active_left) do
      focused? = match?(%MingaEditor.Extension.Sidebar.Entry{focused?: true}, active_left)
      shell_state = ctx.intent.frame.shell_state
      dep_key = StructuredListBuilder.observatory_dep_key(shell_state, focused?)

      with key when key != :hidden <- dep_key,
           {:ok, model} <- SurfaceCache.fetch(cache, :observatory, key) do
        {model, cache}
      else
        :hidden ->
          {Minga.RenderModel.UI.StructuredList.hidden(:observatory, :sidebar),
           SurfaceCache.evict(cache, :observatory)}

        :miss ->
          model =
            StructuredListBuilder.build_observatory(shell_state, focused?)
            |> Map.put(:dep_key, dep_key)

          {model, SurfaceCache.put(cache, :observatory, dep_key, model)}
      end
    else
      {Minga.RenderModel.UI.StructuredList.hidden(:observatory, :sidebar),
       SurfaceCache.evict(cache, :observatory)}
    end
  end

  @spec build_cached_edit_timeline(Context.t(), SurfaceCache.t()) ::
          {Minga.RenderModel.UI.StructuredList.t(), SurfaceCache.t()}
  defp build_cached_edit_timeline(ctx, cache) do
    dep_key = StructuredListBuilder.edit_timeline_dep_key(ctx)

    with key when key != :hidden <- dep_key,
         {:ok, model} <- SurfaceCache.fetch(cache, :edit_timeline, key) do
      {model, cache}
    else
      :hidden ->
        {Minga.RenderModel.UI.StructuredList.hidden(:edit_timeline, :strip),
         SurfaceCache.evict(cache, :edit_timeline)}

      :miss ->
        model = ctx |> StructuredListBuilder.build_edit_timeline() |> Map.put(:dep_key, dep_key)
        {model, SurfaceCache.put(cache, :edit_timeline, dep_key, model)}
    end
  end

  @spec build_cached_extension_sidebars(
          SurfaceCache.t(),
          MingaEditor.Extension.Sidebar.entry() | nil,
          non_neg_integer()
        ) :: {[Minga.RenderModel.UI.StructuredList.t()], SurfaceCache.t()}
  defp build_cached_extension_sidebars(cache, active_left, sessions_instance_id) do
    case active_left do
      %MingaEditor.Extension.Sidebar.Entry{id: id} = active
      when id not in ["file_tree", "git_status", "observatory", "sessions"] ->
        instance_id = Minga.RenderModel.UI.StructuredList.extension_sidebar_instance_id(id)
        cache_key = {:extension_sidebar, instance_id}
        dep_key = StructuredListBuilder.extension_sidebar_dep_key(active)
        cache = evict_inactive_extension_sidebars(cache, [sessions_instance_id, instance_id])

        case SurfaceCache.fetch(cache, cache_key, dep_key) do
          {:ok, model} ->
            {[model], cache}

          :miss ->
            {rows, cache} = extension_sidebar_rows(cache, active)

            model =
              active
              |> StructuredListBuilder.build_extension_sidebar(rows)
              |> Map.put(:dep_key, dep_key)

            {[model], SurfaceCache.put(cache, cache_key, dep_key, model)}
        end

      _other ->
        cache = SurfaceCache.evict(cache, :extension_sidebar_rows)
        {[], evict_inactive_extension_sidebars(cache, [sessions_instance_id])}
    end
  end

  @spec extension_sidebar_rows(SurfaceCache.t(), MingaEditor.Extension.Sidebar.entry()) ::
          {[Minga.RenderModel.UI.StructuredList.Row.t()], SurfaceCache.t()}
  defp extension_sidebar_rows(cache, entry) do
    key = {entry.id, entry.row_revision}

    case SurfaceCache.fetch(cache, :extension_sidebar_rows, key) do
      {:ok, rows} ->
        {rows, cache}

      :miss ->
        rows = StructuredListBuilder.extension_sidebar_rows(entry)
        {rows, SurfaceCache.put(cache, :extension_sidebar_rows, key, rows)}
    end
  end

  @spec evict_inactive_extension_sidebars(SurfaceCache.t(), [non_neg_integer()]) ::
          SurfaceCache.t()
  defp evict_inactive_extension_sidebars(cache, keep_instance_ids) do
    SurfaceCache.evict_absent_tagged(cache, :extension_sidebar, MapSet.new(keep_instance_ids))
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
