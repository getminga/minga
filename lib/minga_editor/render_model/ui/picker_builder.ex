defmodule MingaEditor.RenderModel.UI.PickerBuilder do
  @moduledoc false

  alias Minga.Buffer
  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.Picker, as: PickerModel
  alias MingaEditor.Extension.Picker.Source, as: PublicSource
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.State.Picker.Extension, as: ExtensionPicker
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.{AgentConnectionSource, AgentModelSource}
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.GroupNotice
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.SwitcherSource

  @preview_max_lines 50
  @max_count 65_535

  @doc "Returns a compact dependency key for `SurfaceCache` and `PickerEncoder`."
  @spec dep_key(Context.t()) :: term()
  def dep_key(ctx) do
    case get_in_modal(ctx) do
      {:picker, %{picker_ui: %PickerState{picker: %Picker{} = picker} = ps}} ->
        offered_items = ActivationOffer.offered_items(ps.activation_offer)
        {_selected_index, selected_item_id} = offered_selection(offered_items, picker.selected)

        default_fg = ctx.intent.frame.theme.editor.fg

        preview_key =
          case {ps.extension, ps.file_preview} do
            {%ExtensionPicker{preview: ext_prev}, _} ->
              {:ext, ext_prev}

            {nil, {:resolved, id, lines}} ->
              {:file, id, lines, default_fg, candidate_buffer_versions(ctx, picker, id)}

            {nil, {:pending, ref, id}} ->
              {:pending, ref, id, candidate_buffer_versions(ctx, picker, id)}

            {nil, nil} ->
              buffer_preview_key(ctx, selected_raw_id(picker), default_fg)
          end

        empty_key =
          case picker.empty do
            %Empty{glyph: glyph, title: title, why: why, typing?: typing?} ->
              {glyph, title, why, typing?}

            nil ->
              nil
          end

        structural = {
          ps.source,
          ps.callback_source,
          picker.title,
          picker.query,
          ps.query_generation,
          ps.acknowledged_query_edit_seq,
          ps.load_status,
          ps.activation_offer.generation,
          ps.activation_offer.list_revision,
          ps.activation_offer.content_revision,
          length(picker.filtered),
          length(picker.items),
          empty_key,
          picker.group_notices,
          PickerState.mode_prefix(ps),
          ctx.intent.frame.theme.name,
          ctx.intent.frame.keymap_server
        }

        {:open, structural, selected_item_id, preview_key}

      _other ->
        :closed
    end
  end

  @spec selected_raw_id(Picker.t()) :: term()
  defp selected_raw_id(picker) do
    case Picker.selected_item(picker) do
      %Picker.Item{id: raw_id} -> raw_id
      nil -> nil
    end
  end

  @spec candidate_buffer_versions(Context.t(), Picker.t(), term()) :: term()
  defp candidate_buffer_versions(ctx, picker, %ProjectFileCandidate{}) do
    case Picker.selected_item(picker) do
      %Picker.Item{meta: meta} ->
        if Map.has_key?(meta, :conversation_origin) do
          nil
        else
          {ctx.intent.buffer_versions, ctx.intent.frame.highlighting.revisions}
        end

      _other ->
        {ctx.intent.buffer_versions, ctx.intent.frame.highlighting.revisions}
    end
  end

  defp candidate_buffer_versions(_ctx, _picker, _id), do: nil

  @spec buffer_preview_key(Context.t(), term(), non_neg_integer()) :: term()
  defp buffer_preview_key(ctx, item_id, default_fg) when is_integer(item_id) do
    buf_pid = Enum.at(ctx.workspace.buffers.list, item_id)
    buf_ver = buf_pid && Map.get(ctx.intent.buffer_versions, buf_pid)
    hl_rev = buf_pid && Map.get(ctx.intent.frame.highlighting.revisions, buf_pid)
    {:buf, item_id, buf_pid, buf_ver, hl_rev, default_fg}
  end

  defp buffer_preview_key(ctx, item_id, default_fg) when is_binary(item_id) do
    {:buf_path, item_id, ctx.intent.buffer_versions, ctx.intent.frame.highlighting.revisions,
     default_fg}
  end

  defp buffer_preview_key(_ctx, item_id, default_fg), do: {:buf, item_id, default_fg}

  @spec build(Context.t()) :: PickerModel.t()
  def build(ctx) do
    case get_in_modal(ctx) do
      {:picker, %{picker_ui: %PickerState{picker: picker} = picker_state}}
      when picker != nil ->
        build_open(ctx, picker_state)

      _ ->
        %PickerModel{}
    end
  end

  @spec get_in_modal(Context.t()) :: term()
  defp get_in_modal(%Context{intent: %{frame: %{shell_state: %{modal: modal}}}}), do: modal
  defp get_in_modal(_ctx), do: nil

  @spec build_open(Context.t(), PickerState.t()) :: PickerModel.t()
  defp build_open(
         %Context{intent: %{frame: %{keymap_server: keymap_server}}} = ctx,
         %PickerState{
           picker: %Picker{} = picker,
           source: source,
           callback_source: callback_source,
           load_status: load_status,
           query_generation: query_generation,
           acknowledged_query_edit_seq: acknowledged_query_edit_seq,
           activation_offer: activation_offer
         } = picker_state
       ) do
    presentation = if source == SwitcherSource, do: :switcher, else: :popup

    {has_preview, preview_lines} =
      if presentation == :switcher or Picker.offering_next_steps?(picker),
        do: {false, nil},
        else: picker_preview(ctx, picker_state)

    display_source = if picker_state.extension, do: nil, else: source

    offered_items = ActivationOffer.offered_items(activation_offer)
    {selected_index, selected_item_id} = offered_selection(offered_items, picker.selected)
    bindings = PickerState.single_key_bindings(picker_state, keymap_server)

    enriched_items =
      offered_items
      |> Enum.map(&elem(&1, 2))
      |> enrich_for_display(display_source, callback_source, picker.query)

    items =
      offered_items
      |> Enum.zip(enriched_items)
      |> Enum.map(fn {{activation_id, _index, _offered_item}, item} ->
        item_model(item, activation_id)
      end)

    item_columns = build_item_columns(enriched_items)
    group_notices = build_group_notices(picker.group_notices, enriched_items)

    {title, total_count} = list_heading(source, picker)

    %PickerModel{
      visible?: true,
      presentation: presentation,
      title: title,
      query: picker.query,
      query_generation: query_generation,
      acknowledged_query_edit_seq: acknowledged_query_edit_seq,
      selected_index: selected_index,
      # Next-step rows are not matches, so a picker offering them counts none.
      filtered_count:
        if(Picker.offering_next_steps?(picker), do: 0, else: length(picker.filtered)),
      total_count: total_count,
      activation_generation: activation_offer.generation,
      list_revision: activation_offer.list_revision,
      selected_item_id: selected_item_id,
      has_preview?: has_preview,
      items: items,
      mode_prefix: PickerState.mode_prefix(picker_state),
      load_status: load_status,
      keys: picker_keys(bindings),
      enter_selects?: List.keyfind(bindings, {13, 0}, 0) == {{13, 0}, :picker_select},
      preview_lines: preview_lines,
      empty: empty_model(picker.empty),
      list_keys?: Picker.list_keys?(picker),
      hints: hints(picker, presentation, display_source, callback_source, bindings),
      row_layout: source_row_layout(display_source, callback_source),
      label_style: source_label_style(display_source, callback_source),
      placeholder: source_placeholder(display_source, callback_source),
      item_columns: item_columns,
      group_notices: group_notices
    }
  end

  @spec list_heading(module() | nil, Picker.t()) :: {String.t(), non_neg_integer()}
  defp list_heading(_source, %Picker{source_notice: notice, items: items}) when is_binary(notice),
    do: {notice, length(items)}

  defp list_heading(_source, %Picker{query_notice: notice, empty: nil, items: items})
       when is_binary(notice),
       do: {notice, length(items)}

  defp list_heading(source, picker) do
    total = length(picker.items)

    if source in [AgentModelSource, AgentConnectionSource] and total > @max_count do
      # A zero total hides the popup counter. Keep the exact count in the heading
      # rather than dropping candidates from fuzzy search to fit the u16 header.
      {"#{picker.title} (#{total} entries)", 0}
    else
      {picker.title, total}
    end
  end

  @spec empty_model(Empty.t() | nil) :: EmptyList.t() | nil
  defp empty_model(nil), do: nil

  # A picker's next steps are its rows, so its empty list carries no actions.
  defp empty_model(%Empty{} = empty),
    do: EmptyStateBuilder.empty_list(empty.title, empty.why, [], glyph: empty.glyph)

  @spec picker_keys([{Minga.Keymap.Bindings.key(), atom()}]) :: [PickerModel.key()]
  defp picker_keys(bindings) do
    for {{codepoint, modifiers}, command} <- bindings do
      %{codepoint: codepoint, modifiers: modifiers, preview: key_preview(command)}
    end
  end

  @spec key_preview(atom()) :: :none | :next | :previous | :completion
  defp key_preview(:picker_next), do: :next
  defp key_preview(:picker_prev), do: :previous
  defp key_preview(:picker_complete), do: :completion
  defp key_preview(_command), do: :none

  @spec source_row_layout(module() | nil, MingaEditor.State.Picker.callback_source()) ::
          PickerModel.row_layout()
  defp source_row_layout(nil, _callback_source), do: :inline

  defp source_row_layout(source, callback_source),
    do: Picker.Source.row_layout(source, callback_source)

  @spec source_label_style(module() | nil, MingaEditor.State.Picker.callback_source()) ::
          PickerModel.label_style()
  defp source_label_style(nil, _callback_source), do: :proportional

  defp source_label_style(source, callback_source),
    do: Picker.Source.label_style(source, callback_source)

  @spec source_placeholder(module() | nil, MingaEditor.State.Picker.callback_source()) ::
          String.t()
  defp source_placeholder(nil, _callback_source), do: "Filter…"

  defp source_placeholder(source, callback_source),
    do: Picker.Source.placeholder(source, callback_source)

  @spec hints(
          Picker.t(),
          :popup | :switcher,
          module() | nil,
          PickerState.callback_source(),
          [{Minga.Keymap.Bindings.key(), atom()}]
        ) :: [{String.t(), String.t()}]
  defp hints(%Picker{empty: nil} = picker, :popup, source, callback_source, bindings) do
    confirm_word = Picker.Source.confirm_word(source, callback_source)

    Minga.Keymap.PromptKeys.popup_hints(
      picker.filtered != [],
      confirm_word,
      fn command -> for {key, ^command} <- bindings, do: key end
    )
  end

  defp hints(%Picker{empty: nil} = picker, :switcher, _source, _callback_source, bindings) do
    Minga.Keymap.PromptKeys.switcher_hints(
      picker.filtered != [],
      fn command -> for {key, ^command} <- bindings, do: key end
    )
  end

  defp hints(%Picker{} = picker, _presentation, _source, _callback_source, bindings) do
    Minga.Keymap.PromptKeys.picker_hints(
      picker.filtered != [],
      Picker.list_keys?(picker),
      fn command -> for {key, ^command} <- bindings, do: key end
    )
  end

  @spec picker_preview(Context.t(), PickerState.t()) ::
          {boolean(), [[PickerModel.preview_segment()]] | nil}
  defp picker_preview(ctx, %PickerState{extension: %ExtensionPicker{} = extension}) do
    {extension.preview?, accepted_preview_lines(ctx, extension.preview)}
  end

  defp picker_preview(ctx, %PickerState{source: source, callback_source: owner}) do
    has_preview = source != nil and Picker.Source.gui_preview?(source, owner)
    {has_preview, if(has_preview, do: build_picker_preview(ctx))}
  end

  @spec accepted_preview_lines(Context.t(), ExtensionPicker.preview()) ::
          [[PickerModel.preview_segment()]] | nil
  defp accepted_preview_lines(ctx, {:resolved, _id, {:lines, lines}}),
    do: resolve_preview_colors(ctx, lines)

  defp accepted_preview_lines(ctx, {:resolved, _id, {:file, _path, lines}}),
    do: resolve_preview_colors(ctx, lines)

  defp accepted_preview_lines(ctx, {:resolved, _id, {:error, message}}),
    do: resolve_preview_colors(ctx, [[{message, :default, true}]])

  defp accepted_preview_lines(_ctx, _no_content), do: nil

  @spec resolve_preview_colors(Context.t(), PublicSource.styled_lines()) ::
          [[PickerModel.preview_segment()]]
  defp resolve_preview_colors(ctx, lines) do
    default_fg = ctx.intent.frame.theme.editor.fg

    Enum.map(lines, fn line ->
      Enum.map(line, fn
        {text, :default, bold?} -> {text, default_fg, bold?}
        segment -> segment
      end)
    end)
  end

  @spec offered_selection([ActivationOffer.item_entry()], non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp offered_selection([{_id, start_index, _item} | _] = offered_items, selected) do
    offset = selected - start_index

    case Enum.at(offered_items, offset) do
      {activation_id, ^selected, _item} -> {offset, activation_id}
      nil -> {selected, 0}
    end
  end

  defp offered_selection([], _selected), do: {0, 0}

  # Builds the deferred display fields (icon, color, two-line description, status
  # annotation) for just the visible window, then recomputes match positions
  # against the enriched label. Sources that already return fully-built items
  # (no `enrich/1`) pass through unchanged. This keeps display derivation in the
  # render model (ruling 4) while filtering stays bounded and lean.
  @spec enrich_for_display(
          [Picker.Item.t()],
          module() | nil,
          MingaEditor.State.Picker.callback_source(),
          String.t()
        ) :: [Picker.Item.t()]
  defp enrich_for_display(items, source, callback_source, query) do
    if source != nil and Picker.Source.enriches?(source) do
      source
      |> Picker.Source.enrich(items, callback_source)
      |> Enum.map(&%{&1 | match_positions: Picker.match_positions(&1.label, query)})
    else
      items
    end
  end

  # Normalize one picker source item into the wire-shaped map the generated `encode_picker_item/1`
  # consumes. All derivation lives here (ruling 4): the `flags` byte, the `icon_color || 0` /
  # `annotation || ""` / `group || ""` / `subgroup || ""` nil-vs-empty defaulting, and
  # flattening the status chip into text and tone.
  # (The source `description` is already typed non-nil with a "" default, so it needs no
  # defaulting.) Wire limits are enforced by the adapter, which rejects oversized values without
  # changing this semantic model.
  @spec item_model(Picker.Item.t(), non_neg_integer()) :: PickerModel.item()
  defp item_model(item, activation_id) do
    {status, status_tone} = status_fields(item.status)

    %{
      icon_color: item.icon_color || 0,
      flags: if(item.active, do: 0x08, else: 0),
      label: item.label,
      description: item.description,
      annotation: item.annotation || "",
      match_positions: item.match_positions,
      activation_id: activation_id,
      status: status,
      status_tone: status_tone,
      group: item.group || "",
      subgroup: item.subgroup || ""
    }
  end

  @spec status_fields(Picker.Item.Status.t() | nil) :: {String.t(), PickerModel.status_tone()}
  defp status_fields(nil), do: {"", :none}
  defp status_fields(%Picker.Item.Status{tone: tone, text: text}), do: {text, tone}

  @spec build_item_columns([Picker.Item.t()]) :: [PickerModel.item_columns()]
  defp build_item_columns(items) do
    items
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%Picker.Item{columns: {primary, secondary, tertiary}}, index}
      when is_binary(primary) and is_binary(secondary) and is_binary(tertiary) ->
        if primary == "" and secondary == "" and tertiary == "" do
          []
        else
          [%{item_index: index, primary: primary, secondary: secondary, tertiary: tertiary}]
        end

      _other ->
        []
    end)
  end

  @spec build_group_notices([GroupNotice.t()], [Picker.Item.t()]) :: [PickerModel.group_notice()]
  defp build_group_notices([], _items), do: []

  defp build_group_notices(notices, items) do
    visible_groups =
      for %Picker.Item{group: group} <- items,
          is_binary(group) and group != "",
          into: MapSet.new(),
          do: group

    for %GroupNotice{} = notice <- notices,
        MapSet.member?(visible_groups, notice.group) do
      %{
        group: notice.group,
        status: notice.status,
        status_tone: notice.status_tone,
        message: notice.message
      }
    end
  end

  # Build preview content for the currently selected picker item.
  @spec build_picker_preview(Context.t()) :: [[PickerModel.preview_segment()]] | nil
  defp build_picker_preview(ctx) do
    case get_in_modal(ctx) do
      {:picker,
       %{
         picker_ui: %{
           picker: picker,
           source: source,
           callback_source: callback_source
         }
       }} ->
        selected_preview(ctx, picker, source, callback_source)

      _other ->
        nil
    end
  end

  @spec selected_preview(
          Context.t(),
          Picker.t(),
          module() | nil,
          MingaEditor.State.Picker.callback_source()
        ) ::
          [[PickerModel.preview_segment()]] | nil
  defp selected_preview(ctx, picker, source, callback_source) do
    case Picker.selected_item(picker) do
      nil ->
        nil

      %Picker.Item{} = item ->
        case Picker.Source.preview(source, item, ctx, callback_source) do
          nil -> build_preview_for_item(ctx, source, item)
          lines -> lines
        end
    end
  end

  # Build preview lines for a file path item.
  @spec build_preview_for_item(Context.t(), module() | nil, Picker.Item.t()) ::
          [[PickerModel.preview_segment()]] | nil
  defp build_preview_for_item(
         ctx,
         _source,
         %Picker.Item{id: %ProjectFileCandidate{} = candidate, meta: meta}
       ) do
    if Map.has_key?(meta, :conversation_origin) do
      resolved_file_preview(ctx, candidate)
    else
      abs_path = Path.expand(candidate.path, candidate.root.path)

      case find_buffer_for_path(ctx, abs_path) do
        {buf_pid, highlight} ->
          build_highlighted_preview(buf_pid, highlight, ctx)

        nil ->
          resolved_file_preview(ctx, candidate)
      end
    end
  end

  defp build_preview_for_item(_ctx, FileSource, %Picker.Item{}), do: nil

  defp build_preview_for_item(ctx, _source, %Picker.Item{id: id}) when is_binary(id) do
    case find_buffer_for_path(ctx, id) do
      {buf_pid, highlight} when highlight != nil ->
        build_highlighted_preview(buf_pid, highlight, ctx)

      _ ->
        resolved_file_preview(ctx, id)
    end
  end

  defp build_preview_for_item(ctx, _source, %Picker.Item{id: idx}) when is_integer(idx) do
    case Enum.at(ctx.workspace.buffers.list, idx) do
      nil -> nil
      buf_pid -> preview_from_buffer(ctx, buf_pid)
    end
  end

  defp build_preview_for_item(_ctx, _source, _item), do: nil

  @spec resolved_file_preview(Context.t(), term()) :: [[PickerModel.preview_segment()]] | nil
  defp resolved_file_preview(ctx, item_id) do
    case get_in_modal(ctx) do
      {:picker, %{picker_ui: %PickerState{file_preview: {:resolved, ^item_id, lines}}}}
      when is_list(lines) ->
        resolve_preview_colors(ctx, lines)

      _other ->
        nil
    end
  end

  @spec preview_from_buffer(Context.t(), pid()) :: [[PickerModel.preview_segment()]] | nil
  defp preview_from_buffer(ctx, buf_pid) do
    case Map.get(ctx.intent.frame.highlighting.highlights, buf_pid) do
      nil ->
        path = Map.get(picker_buffer_paths(ctx), buf_pid)
        if path, do: resolved_file_preview(ctx, path), else: nil

      highlight ->
        build_highlighted_preview(buf_pid, highlight, ctx)
    end
  end

  @spec find_buffer_for_path(Context.t(), String.t()) ::
          {pid(), MingaEditor.UI.Highlight.t() | nil} | nil
  defp find_buffer_for_path(ctx, abs_path) do
    paths = picker_buffer_paths(ctx)

    Enum.find_value(ctx.workspace.buffers.list, fn buf_pid ->
      if Map.get(paths, buf_pid) == abs_path do
        highlight = Map.get(ctx.intent.frame.highlighting.highlights, buf_pid)
        {buf_pid, highlight}
      end
    end)
  end

  @spec picker_buffer_paths(Context.t()) :: %{optional(pid()) => String.t()}
  defp picker_buffer_paths(%Context{intent: %{frame: %{picker_buffer_paths: paths}}})
       when is_map(paths),
       do: paths

  defp picker_buffer_paths(_ctx), do: %{}

  @spec build_highlighted_preview(pid(), MingaEditor.UI.Highlight.t() | nil, Context.t()) ::
          [[PickerModel.preview_segment()]] | nil
  defp build_highlighted_preview(buf_pid, nil, ctx) do
    default_fg = ctx.intent.frame.theme.editor.fg

    buf_pid
    |> Buffer.lines(0, @preview_max_lines)
    |> Enum.map(fn line -> [{line, default_fg, false}] end)
  catch
    :exit, _ -> nil
  end

  defp build_highlighted_preview(buf_pid, highlight, ctx) do
    lines = Buffer.lines(buf_pid, 0, @preview_max_lines)
    default_fg = ctx.intent.frame.theme.editor.fg

    styled_lines = MingaEditor.UI.Highlight.styles_for_visible_lines(highlight, 0, lines, nil)

    Enum.map(styled_lines, fn segments ->
      Enum.map(segments, fn {text, face} ->
        fg = face_to_rgb(face, default_fg)
        bold = face.bold || false
        {text, fg, bold}
      end)
    end)
  catch
    :exit, _ -> nil
  end

  @spec face_to_rgb(Minga.Core.Face.t(), non_neg_integer()) :: non_neg_integer()
  defp face_to_rgb(%{fg: nil}, default), do: default
  defp face_to_rgb(%{fg: fg}, _default) when is_integer(fg), do: fg
  defp face_to_rgb(_, default), do: default
end
