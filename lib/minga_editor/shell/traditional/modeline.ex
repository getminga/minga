defmodule MingaEditor.Shell.Traditional.Modeline do
  @moduledoc """
  The modeline: the one place Minga's state is always visible, said once, in words.

  `gui_segments/3` turns the status bar facts into ordered `Minga.RenderModel.UI.StatusBar.Segment`s for the semantic status bar. The default order follows `docs/design/surfaces.md`: mode, needs-you, file, change position, git, Minga, diagnostics and persistent problems on the left; MCP, filetype and position on the right. Segment selection comes from `Minga.Config.Options` (`:modeline_left_segments`, `:modeline_right_segments`), and custom segments come from `Minga.Config.ModelineSegments`.

  Each segment carries a drop rank. When a frontend's window is too narrow it applies the ranks in order, lowest first: optional and custom segments, then filetype, position, git, then Minga's words shrink to the state mark and its step count, then warnings. Mode, needs-you, the file name, change position, errors and persistent problems never drop.

  Clicks do what the segment's key does: a designed segment names its leader key, and both the click target and the key hint resolve through the active keymap, so a rebinding moves them together. The lookups read the keymap's leader index, not the whole trie, because they run on every frame.
  """

  alias Minga.Config.ModelineSegment
  alias Minga.Config.ModelineSegments
  alias Minga.Design.Tokens
  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Defaults, as: KeymapDefaults
  alias Minga.Mode
  alias Minga.RenderModel.UI.StatusBar.Segment
  alias MingaEditor.StatusBar.PlanLimit
  alias MingaEditor.UI.Theme

  import Minga.Keymap.Sigil

  @typedoc "A clickable region: column range mapping to a command."
  @type click_region ::
          {col_start :: non_neg_integer(), col_end :: non_neg_integer(), command :: atom()}

  @typedoc "LSP connection status for the modeline indicator."
  @type lsp_status :: :ready | :initializing | :starting | :error | :none

  @typedoc "Parser availability status for the modeline indicator."
  @type parser_status :: :available | :unavailable | :restarting

  @typedoc "Git diff summary: {added, modified, deleted} line counts."
  @type git_diff_summary :: {non_neg_integer(), non_neg_integer(), non_neg_integer()} | nil

  @typedoc "Data for rendering the modeline."
  @type modeline_data :: %{
          :mode => Mode.mode(),
          :mode_state => Mode.state() | nil,
          optional(:safe_mode) => boolean(),
          :file_name => String.t(),
          optional(:file_basename) => String.t() | nil,
          optional(:file_folder) => String.t() | nil,
          optional(:compact_file_name) => String.t() | nil,
          optional(:result_list_hint) => MingaEditor.ResultListWorkflow.discovery() | nil,
          :filetype => atom(),
          optional(:queue_focused?) => boolean(),
          :dirty_marker => String.t(),
          :cursor_line => non_neg_integer(),
          :cursor_col => non_neg_integer(),
          :line_count => non_neg_integer(),
          :buf_index => pos_integer(),
          :buf_count => non_neg_integer(),
          :macro_recording => {true, String.t()} | false,
          optional(:merge_conflict_count) => non_neg_integer(),
          optional(:agent_status) => MingaEditor.State.Agent.status() | :needs_you,
          optional(:active_tool_name) => String.t() | nil,
          optional(:agent_status_command) => String.t() | nil,
          optional(:agent_theme_colors) => MingaEditor.UI.Theme.Agent.t() | nil,
          optional(:mode_override) => String.t() | nil,
          optional(:lsp_status) => lsp_status(),
          optional(:parser_status) => parser_status(),
          optional(:git_branch) => String.t() | nil,
          optional(:git_diff_summary) => git_diff_summary(),
          optional(:git_degraded) => boolean(),
          optional(:diagnostic_counts) =>
            {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()} | nil,
          optional(:indent_type) => :spaces | :tabs,
          optional(:indent_size) => pos_integer(),
          optional(:selection_info) =>
            {:chars, non_neg_integer()} | {:lines, pos_integer()} | nil,
          optional(:background_subagent_count) => non_neg_integer(),
          optional(:active_background_subagent_label) => String.t() | nil,
          optional(:plan_limit) => MingaEditor.StatusBar.PlanLimit.t() | nil,
          optional(:needs_you_count) => non_neg_integer(),
          optional(:unreviewed_count) => non_neg_integer(),
          optional(:minga_queued_count) => non_neg_integer(),
          optional(:review) =>
            {Tokens.state_id() | nil, non_neg_integer(), :review | :source} | nil,
          optional(:minga_id) => String.t() | nil,
          optional(:minga_state) => Tokens.state_id() | nil,
          optional(:minga_title) => String.t() | nil,
          optional(:minga_detail) => String.t() | nil,
          optional(:conversation_focus?) => boolean(),
          optional(:source_caret?) => boolean(),
          optional(:prompt_focus?) => boolean(),
          optional(:onboarding_step_label) => String.t() | nil,
          optional(:minga_progress) => {non_neg_integer(), pos_integer()} | nil,
          optional(:minga_file) => String.t() | nil,
          optional(:minga_here?) => boolean(),
          optional(:session_agents) => MingaEditor.Agent.WorkspaceStatus.session_summary() | nil,
          optional(:change_position) => {pos_integer(), pos_integer()} | nil,
          optional(:change_target) => Segment.review_target() | nil,
          optional(:change_key) => String.t(),
          optional(:failed_language_servers) => [String.t()],
          optional(:config_problem) => String.t() | nil,
          optional(:remote_upgrade_required) => [String.t()],
          optional(:keymap_server) => Minga.Keymap.server(),
          optional(:key_hints?) => boolean(),
          optional(:commands_key?) => boolean(),
          optional(:mcp_mode) => :read_only | :sessions | nil,
          optional(:mcp_control?) => boolean(),
          optional(:mcp_clients) => non_neg_integer(),
          optional(:extensions_installing) => [atom()]
        }

  @type render_segment :: ModelineSegment.render_segment()
  @type gui_segments :: %{left: [Segment.t()], right: [Segment.t()], inspection_key: String.t()}
  @type context :: %{
          data: modeline_data(),
          theme: Theme.t(),
          bar_bg: non_neg_integer(),
          bar_fg: non_neg_integer(),
          info_bg: non_neg_integer(),
          info_fg: non_neg_integer(),
          mode_bg: non_neg_integer(),
          mode_fg: non_neg_integer(),
          keymap_server: Minga.Keymap.server(),
          key_hints?: boolean()
        }

  @boolean_segment_attrs [:bold, :italic, :underline, :strikethrough, :reverse]
  @underline_styles [:line, :curl, :dashed, :dotted, :double]
  @font_weights [:thin, :light, :regular, :medium, :semibold, :bold, :heavy, :black]
  @font_slants [:roman, :italic, :oblique]

  # Drop ranks, applied lowest first when the window narrows (docs/design/surfaces.md).
  # 0 never drops: mode, needs-you, the file name, change position, errors and problems.
  @never 0
  @drop_optional 1
  @drop_filetype 2
  @drop_position 3
  @drop_git 4
  @drop_minga 5
  @drop_warnings 6

  # System/background notices that fold into one compact clickable `N notices` segment when 2+ are active.
  @foldable_notice_names [:config, :lsp, :parser, :remote_hosts, :installing, :plan_limit]

  # The designed key of each clickable segment; the click runs whatever that key runs.
  @needs_you_keys ~k(a l)
  @file_keys ~k(,)
  @minga_keys ~k(a v)
  @review_keys ~k(a r)
  @diagnostics_keys ~k(c x)
  @git_keys ~k(g g)

  @doc "Returns the built-in modeline segment names."
  @spec built_in_segments() :: [atom()]
  def built_in_segments, do: ModelineSegments.reserved_names()

  @doc "Returns the configured modeline segments, in order, for the semantic status bar."
  @spec gui_segments(modeline_data(), Theme.t()) :: gui_segments()
  @spec gui_segments(modeline_data(), Theme.t(), ModelineSegments.table()) :: gui_segments()
  def gui_segments(
        data,
        theme \\ MingaEditor.UI.Theme.get!(MingaEditor.UI.Theme.default()),
        modeline_segments_table \\ ModelineSegments
      ) do
    build_gui_segments(data, theme, modeline_segments_table, true)
  end

  @doc "Returns the configured modeline segments with individual system notices unfolded for Inspect Modeline."
  @spec ungrouped_gui_segments(modeline_data(), Theme.t()) :: gui_segments()
  @spec ungrouped_gui_segments(modeline_data(), Theme.t(), ModelineSegments.table()) ::
          gui_segments()
  def ungrouped_gui_segments(
        data,
        theme \\ MingaEditor.UI.Theme.get!(MingaEditor.UI.Theme.default()),
        modeline_segments_table \\ ModelineSegments
      ) do
    build_gui_segments(data, theme, modeline_segments_table, false)
  end

  @spec build_gui_segments(modeline_data(), Theme.t(), ModelineSegments.table(), boolean()) ::
          gui_segments()
  defp build_gui_segments(%{onboarding_step_label: label} = data, theme, _table, _group_notices?)
       when is_binary(label) do
    ctx = context(data, theme)

    left =
      (mode_segment(ctx) ++
         needs_you_segment(ctx) ++
         conversation_title_segment(ctx) ++
         config_segment(ctx) ++
         onboarding_lsp_problem(ctx) ++
         onboarding_parser_problem(ctx) ++
         remote_hosts_segment(ctx))
      |> ensure_mcp_control(ctx)

    right = [
      %Segment{
        id: :position,
        text: label,
        fg: ctx.info_fg,
        bg: ctx.bar_bg,
        drop: @never,
        label: "Step #{label}"
      }
    ]

    %{left: left, right: right, inspection_key: ""}
  end

  defp build_gui_segments(data, theme, modeline_segments_table, group_notices?) do
    ctx = context(data, theme)

    {left_names, right_names} =
      modeline_segments_table
      |> configured_segment_names()
      |> place_queue_name(data)
      |> place_mcp_control(data)
      |> place_installing()

    left_tagged = render_side_tagged(left_names, ctx, modeline_segments_table)
    right_tagged = render_side_tagged(right_names, ctx, modeline_segments_table)

    {left, right} =
      if group_notices? do
        group_system_notices(left_tagged, right_tagged, ctx)
      else
        {Enum.map(left_tagged, &elem(&1, 1)), Enum.map(right_tagged, &elem(&1, 1))}
      end

    left = ensure_mcp_control(left, ctx)

    inspection_key =
      case Minga.Keymap.leader_keys_for(ctx.keymap_server, :inspect_modeline) do
        keys when is_list(keys) -> key_hint(ctx, keys)
        nil -> ""
      end

    %{left: left, right: right, inspection_key: inspection_key}
  end

  @doc """
  Returns the cursor shape for the given mode.

  Accepts either a bare mode atom or the full vim state map. When the vim state is passed, `pending: :replace` in normal mode produces an underline cursor (matching Vim's `r` feedback).
  """
  @spec cursor_shape(Mode.mode() | MingaEditor.VimState.t()) ::
          MingaEditor.Frontend.Protocol.cursor_shape()
  def cursor_shape(%{mode: :normal, mode_state: %{pending: :replace}}), do: :underline
  def cursor_shape(%{mode: mode}), do: cursor_shape(mode)
  def cursor_shape(:insert), do: :beam
  def cursor_shape(:search), do: :beam
  def cursor_shape(:command), do: :beam
  def cursor_shape(:eval), do: :beam
  def cursor_shape(:search_prompt), do: :beam
  def cursor_shape(:replace), do: :underline
  def cursor_shape(_mode), do: :block

  @spec onboarding_lsp_problem(context()) :: [Segment.t()]
  defp onboarding_lsp_problem(%{data: %{lsp_status: :error}} = ctx), do: lsp_segment(ctx)
  defp onboarding_lsp_problem(_ctx), do: []

  @spec onboarding_parser_problem(context()) :: [Segment.t()]
  defp onboarding_parser_problem(%{data: %{parser_status: :unavailable}} = ctx),
    do: parser_segment(ctx)

  defp onboarding_parser_problem(_ctx), do: []

  @spec context(modeline_data(), Theme.t()) :: context()
  defp context(data, theme) do
    ml = theme.modeline

    {mode_fg, mode_bg} =
      case Map.fetch(ml.mode_colors, data.mode) do
        {:ok, colors} -> colors
        :error -> {0x000000, elem(ml.mode_colors.normal, 1)}
      end

    %{
      data: data,
      theme: theme,
      bar_bg: ml.bar_bg,
      bar_fg: ml.bar_fg,
      info_bg: ml.info_bg,
      info_fg: ml.info_fg,
      mode_bg: mode_bg,
      mode_fg: mode_fg,
      keymap_server: Map.get(data, :keymap_server, Minga.Keymap.default_server()),
      key_hints?: Map.get(data, :key_hints?, true)
    }
  end

  @spec configured_segment_names(ModelineSegments.table()) :: {[atom()], [atom()]}
  defp configured_segment_names(modeline_segments_table) do
    left = Minga.Config.get(:modeline_left_segments)
    # A name on both sides draws once, on the left: an older config can still list :mcp there.
    right = Enum.reject(Minga.Config.get(:modeline_right_segments), &(&1 in left))
    configured = MapSet.new(left ++ right)

    left_defaults =
      modeline_segments_table
      |> ModelineSegments.names_for_side(:left)
      |> Enum.reject(&MapSet.member?(configured, &1))

    right_defaults =
      modeline_segments_table
      |> ModelineSegments.names_for_side(:right)
      |> Enum.reject(&MapSet.member?(configured, &1))

    {left ++ left_defaults, right ++ right_defaults}
  end

  @spec place_queue_name({[atom()], [atom()]}, modeline_data()) :: {[atom()], [atom()]}
  defp place_queue_name({left, right}, %{queue_focused?: true}) do
    names =
      if :needs_you in left or :needs_you in right, do: [:needs_you, :filename], else: [:filename]

    left =
      case Enum.reject(left, &(&1 in names)) do
        [:mode | rest] -> [:mode | names ++ rest]
        rest -> names ++ rest
      end

    {left, Enum.reject(right, &(&1 in names))}
  end

  defp place_queue_name(names, _data), do: names

  # Installing leads the right cluster unless the config placed it; an older config still shows it.
  @spec place_installing({[atom()], [atom()]}) :: {[atom()], [atom()]}
  defp place_installing({left, right}) do
    if :installing in left or :installing in right,
      do: {left, right},
      else: {left, [:installing | right]}
  end

  @spec render_side_tagged([atom()], context(), ModelineSegments.table()) ::
          [{atom(), Segment.t()}]
  defp render_side_tagged(names, ctx, modeline_segments_table) do
    names
    |> Enum.reduce([], fn name, acc ->
      rendered = render_segment(name, ctx, modeline_segments_table)

      modeline_segments_table
      |> collect_segments(name, rendered, [])
      |> Enum.reverse()
      |> Enum.reduce(acc, fn segment, inner -> [{name, segment} | inner] end)
    end)
    |> Enum.reverse()
  end

  @spec group_system_notices([{atom(), Segment.t()}], [{atom(), Segment.t()}], context()) ::
          {[Segment.t()], [Segment.t()]}
  defp group_system_notices(left_tagged, right_tagged, ctx) do
    folded =
      (left_tagged ++ right_tagged)
      |> Enum.filter(fn {name, _seg} -> name in @foldable_notice_names end)

    if length(folded) < 2 do
      {Enum.map(left_tagged, &elem(&1, 1)), Enum.map(right_tagged, &elem(&1, 1))}
    else
      summary = build_grouped_notice_segment(folded, ctx)

      left_has_notice? =
        Enum.any?(left_tagged, fn {name, _} -> name in @foldable_notice_names end)

      if left_has_notice? do
        {replace_first_notice(left_tagged, summary), drop_notices(right_tagged)}
      else
        {drop_notices(left_tagged), replace_first_notice(right_tagged, summary)}
      end
    end
  end

  @spec replace_first_notice([{atom(), Segment.t()}], Segment.t()) :: [Segment.t()]
  defp replace_first_notice(tagged, summary) do
    {segments, _replaced?} =
      Enum.reduce(tagged, {[], false}, fn {name, seg}, {acc, replaced?} ->
        cond do
          name in @foldable_notice_names and not replaced? -> {[summary | acc], true}
          name in @foldable_notice_names -> {acc, true}
          true -> {[seg | acc], replaced?}
        end
      end)

    Enum.reverse(segments)
  end

  @spec drop_notices([{atom(), Segment.t()}]) :: [Segment.t()]
  defp drop_notices(tagged) do
    for {name, seg} <- tagged, name not in @foldable_notice_names, do: seg
  end

  @spec build_grouped_notice_segment([{atom(), Segment.t()}], context()) :: Segment.t()
  defp build_grouped_notice_segment(folded, ctx) do
    count = length(folded)
    failure? = Enum.any?(folded, fn {name, seg} -> notice_failure?(name, seg, ctx) end)

    drop =
      if failure? do
        @never
      else
        folded
        |> Enum.map(fn {_name, seg} -> seg.drop end)
        |> Enum.filter(&(&1 > 0))
        |> Enum.max(fn -> @drop_optional end)
      end

    role = if failure?, do: :failure, else: :warning
    details = Enum.map_join(folded, ", ", fn {_name, seg} -> seg.text end)

    segment = %Segment{
      id: :notices,
      text: "#{count} notices",
      compact: if(failure?, do: Integer.to_string(count), else: nil),
      icon: :notices,
      fg: Theme.role_color(ctx.theme, role),
      bg: ctx.bar_bg,
      drop: drop,
      label: "#{count} system notices: #{details}"
    }

    with_command_key(segment, ctx, :inspect_modeline)
  end

  @spec notice_failure?(atom(), Segment.t(), context()) :: boolean()
  defp notice_failure?(:plan_limit, _segment, %{
         data: %{plan_limit: %PlanLimit{level: :rejected}}
       }),
       do: true

  defp notice_failure?(_name, %Segment{id: :problem}, _ctx), do: true
  defp notice_failure?(_name, %Segment{state: :failed}, _ctx), do: true
  defp notice_failure?(_name, _segment, _ctx), do: false

  @spec render_custom(ModelineSegment.t(), context()) :: term()
  defp render_custom(%ModelineSegment{render: render}, ctx) do
    case render.(ctx) do
      {:extension_callback, _source, _module, _function, {:ok, returned}} -> returned
      {:extension_callback, _source, _module, _function, {:error, _failure}} -> []
      returned -> returned
    end
  end

  @spec collect_segments(ModelineSegments.table(), atom(), term(), [Segment.t()]) :: [Segment.t()]
  defp collect_segments(_table, _name, nil, acc), do: acc
  defp collect_segments(_table, _name, [], acc), do: acc
  defp collect_segments(_table, _name, %Segment{} = segment, acc), do: [segment | acc]

  defp collect_segments(table, name, segments, acc) when is_list(segments) do
    collect_segment_list(segments, table, name, acc)
  end

  defp collect_segments(table, name, {text, fg, bg, opts, target}, acc)
       when is_binary(text) and is_integer(fg) and is_integer(bg) and is_list(opts) and
              (is_atom(target) or is_nil(target)) do
    with :ok <- validate_segment_text(table, name, text),
         :ok <- validate_segment_colors(table, name, fg, bg),
         :ok <- validate_segment_opts(table, name, opts) do
      # A custom segment is not part of the design's order, so it is among the first to give way.
      [
        %Segment{
          id: name,
          text: text,
          fg: fg,
          bg: bg,
          style: opts,
          target: target,
          drop: @drop_optional
        }
        | acc
      ]
    else
      :error -> acc
    end
  end

  defp collect_segments(table, name, invalid, acc) do
    invalid_segment_output(table, name, invalid)
    acc
  end

  @spec collect_segment_list([term()], ModelineSegments.table(), atom(), [Segment.t()]) ::
          [Segment.t()]
  defp collect_segment_list([], _table, _name, acc), do: acc

  defp collect_segment_list([segment | rest], table, name, acc) do
    collect_segment_list(rest, table, name, collect_segments(table, name, segment, acc))
  end

  @spec validate_segment_text(ModelineSegments.table(), atom(), binary()) :: :ok | :error
  defp validate_segment_text(table, name, text) do
    if String.valid?(text) do
      :ok
    else
      invalid_segment_text(table, name, text)
      :error
    end
  end

  @spec validate_segment_colors(ModelineSegments.table(), atom(), integer(), integer()) ::
          :ok | :error
  defp validate_segment_colors(table, name, fg, bg) do
    if valid_color?(fg) and valid_color?(bg) do
      :ok
    else
      invalid_segment_colors(table, name, fg, bg)
      :error
    end
  end

  @spec validate_segment_opts(ModelineSegments.table(), atom(), term()) :: :ok | :error
  defp validate_segment_opts(table, name, opts) do
    if Keyword.keyword?(opts) do
      validate_keyword_opts(table, name, opts)
    else
      invalid_segment_opts(table, name, opts)
    end
  end

  @spec validate_keyword_opts(ModelineSegments.table(), atom(), keyword()) :: :ok | :error
  defp validate_keyword_opts(_table, _name, []), do: :ok

  defp validate_keyword_opts(table, name, [{key, value} | rest]) do
    if valid_segment_opt?(key, value) do
      validate_keyword_opts(table, name, rest)
    else
      invalid_segment_opt(table, name, key, value)
    end
  end

  @spec valid_segment_opt?(atom(), term()) :: boolean()
  defp valid_segment_opt?(key, value) when key in @boolean_segment_attrs, do: is_boolean(value)
  defp valid_segment_opt?(:underline_style, value), do: value in @underline_styles
  defp valid_segment_opt?(:underline_color, value), do: is_integer(value) and valid_color?(value)
  defp valid_segment_opt?(:blend, value), do: is_integer(value) and value in 0..100
  defp valid_segment_opt?(:font_family, value), do: is_binary(value)
  defp valid_segment_opt?(:font_weight, value), do: value in @font_weights
  defp valid_segment_opt?(:font_slant, value), do: value in @font_slants

  defp valid_segment_opt?(:font_features, value) when is_map(value) do
    Enum.all?(value, fn {feature, enabled} -> is_binary(feature) and is_boolean(enabled) end)
  end

  defp valid_segment_opt?(_key, _value), do: false

  @spec valid_color?(integer()) :: boolean()
  defp valid_color?(value), do: value >= 0 and value <= 0xFF_FFFF

  @spec invalid_segment_text(ModelineSegments.table(), atom(), binary()) :: :ok
  defp invalid_segment_text(table, name, text) do
    ModelineSegments.warn_once(
      table,
      {:invalid_segment_text, name},
      "Invalid modeline segment #{inspect(name)} text ignored because it is not valid UTF-8: #{inspect(text, binaries: :as_binaries)}"
    )
  end

  @spec invalid_segment_colors(ModelineSegments.table(), atom(), term(), term()) :: :ok
  defp invalid_segment_colors(table, name, fg, bg) do
    ModelineSegments.warn_once(
      table,
      {:invalid_segment_colors, name},
      "Invalid modeline segment #{inspect(name)} colors ignored: fg=#{inspect(fg)} bg=#{inspect(bg)}"
    )
  end

  @spec invalid_segment_opts(ModelineSegments.table(), atom(), term()) :: :error
  defp invalid_segment_opts(table, name, opts) do
    ModelineSegments.warn_once(
      table,
      {:invalid_segment_opts, name},
      "Invalid modeline segment #{inspect(name)} options ignored: expected a keyword list, got #{inspect(opts, limit: 20)}"
    )

    :error
  end

  @spec invalid_segment_opt(ModelineSegments.table(), atom(), atom(), term()) :: :error
  defp invalid_segment_opt(table, name, key, value) do
    ModelineSegments.warn_once(
      table,
      {:invalid_segment_opt, name, key},
      "Invalid modeline segment #{inspect(name)} option ignored: #{inspect(key)}=#{inspect(value)}"
    )

    :error
  end

  @spec invalid_segment_output(ModelineSegments.table(), atom(), term()) :: :ok
  defp invalid_segment_output(table, name, invalid) do
    inspected = inspect(invalid, printable_limit: 200, limit: 20)

    ModelineSegments.warn_once(
      table,
      {:invalid_segment_output, name},
      "Invalid modeline segment #{inspect(name)} output ignored: #{inspected}"
    )
  end

  @spec render_segment(atom(), context(), ModelineSegments.table()) :: term()
  defp render_segment(:mode, ctx, _table), do: mode_segment(ctx)
  defp render_segment(:needs_you, ctx, _table), do: needs_you_segment(ctx)
  defp render_segment(:filename, ctx, _table), do: file_segment(ctx)
  defp render_segment(:change, ctx, _table), do: change_segment(ctx)
  defp render_segment(:git, ctx, _table), do: git_segment(ctx)
  defp render_segment(:minga, ctx, _table), do: minga_segment(ctx)
  # `:agent` is the segment's name before it spoke as Minga; configs that list it keep working.
  defp render_segment(:agent, ctx, _table), do: minga_segment(ctx)
  defp render_segment(:diagnostics, ctx, _table), do: diagnostic_segments(ctx)
  defp render_segment(:config, ctx, _table), do: config_segment(ctx)
  defp render_segment(:lsp, ctx, _table), do: lsp_segment(ctx)
  defp render_segment(:parser, ctx, _table), do: parser_segment(ctx)
  defp render_segment(:filetype, ctx, _table), do: filetype_segment(ctx)
  defp render_segment(:position, ctx, _table), do: position_segment(ctx)
  defp render_segment(:background_agent, ctx, _table), do: background_agent_segment(ctx)
  defp render_segment(:plan_limit, ctx, _table), do: plan_limit_segment(ctx)
  defp render_segment(:percent, ctx, _table), do: percent_segment(ctx)
  defp render_segment(:indent, ctx, _table), do: indent_segment(ctx)

  defp render_segment(:merge_conflict, ctx, _table) do
    count_segment(
      ctx,
      :merge_conflict,
      :merge_conflict_count,
      :next_merge_conflict,
      "merge conflict"
    )
  end

  defp render_segment(:selection, _ctx, _table), do: []
  defp render_segment(:mcp, ctx, _table), do: mcp_segment(ctx)
  defp render_segment(:installing, ctx, _table), do: installing_segment(ctx)
  defp render_segment(:remote_hosts, ctx, _table), do: remote_hosts_segment(ctx)

  defp render_segment(name, ctx, table) do
    case ModelineSegments.lookup(table, name) do
      %ModelineSegment{} = segment ->
        render_custom(segment, ctx)

      nil ->
        ModelineSegments.warn_once(
          table,
          {:unknown_segment, name},
          "Unknown modeline segment #{inspect(name)} ignored"
        )

        nil
    end
  end

  # ── Designed segments ──────────────────────────────────────────────────────

  @spec mode_segment(context()) :: [Segment.t()]
  defp mode_segment(ctx) do
    badge = ctx.data[:mode_override] || mode_badge(ctx.data.mode, ctx.data.mode_state)
    badge = safe_mode_badge(badge, Map.get(ctx.data, :safe_mode, false))

    [
      %Segment{
        id: :mode,
        text: badge,
        fg: ctx.mode_fg,
        bg: ctx.mode_bg,
        style: [bold: true],
        drop: @never,
        # The mode pill is the mouse's front door: a click opens which-key, as SPC and a pause do.
        target: :which_key_open,
        key:
          if(ctx.data.mode == :normal and Map.get(ctx.data, :commands_key?, true),
            do: key_hint(ctx, []),
            else: ""
          ),
        label: "#{String.capitalize(badge)} mode · Commands"
      }
    ]
  end

  @spec safe_mode_badge(String.t(), boolean()) :: String.t()
  defp safe_mode_badge(badge, true), do: "[SAFE] #{badge}"
  defp safe_mode_badge(badge, false), do: badge

  @spec needs_you_segment(context()) :: [Segment.t()]
  defp needs_you_segment(ctx) do
    case session_needs_you_count(ctx.data) do
      0 ->
        []

      count ->
        segment = %Segment{
          id: :needs_you,
          text: "#{count} needs you",
          fg: Theme.state_color(ctx.theme, :needs_you),
          bg: ctx.bar_bg,
          style: [bold: true],
          drop: @never,
          compact: Integer.to_string(count),
          state: :needs_you,
          label: needs_you_label(count)
        }

        [with_leader_key(segment, ctx, @needs_you_keys)]
    end
  end

  @spec session_needs_you_count(modeline_data()) :: non_neg_integer()
  defp session_needs_you_count(%{session_agents: %{needs_you_count: count}})
       when is_integer(count) and count >= 0,
       do: count

  defp session_needs_you_count(data), do: Map.get(data, :needs_you_count, 0)

  @spec needs_you_label(pos_integer()) :: String.t()
  defp needs_you_label(1), do: "1 agent needs you"
  defp needs_you_label(count), do: "#{count} agents need you"

  # The file's name first, then its folder in the detail colour: "server.ex lib/minga/mcp".
  # In a focused conversation window, this surface anchor shows the conversation's goal title.
  @spec file_segment(context()) :: [Segment.t()]
  defp file_segment(ctx) do
    if Map.get(ctx.data, :conversation_focus?, false) and
         not Map.get(ctx.data, :queue_focused?, false) do
      conversation_title_segment(ctx)
    else
      buffer_file_segment(ctx)
    end
  end

  @spec conversation_title_segment(context()) :: [Segment.t()]
  defp conversation_title_segment(ctx) do
    name = String.trim(ctx.data.file_name)

    if name == "" do
      []
    else
      [
        %Segment{
          id: :filename,
          text: truncate_title(name, 36),
          fg: ctx.info_fg,
          bg: ctx.bar_bg,
          drop: @never,
          compact: truncate_title(name, 20),
          label: name
        }
      ]
    end
  end

  @spec truncate_title(String.t(), pos_integer()) :: String.t()
  defp truncate_title(text, max_graphemes) do
    if String.length(text) > max_graphemes do
      String.slice(text, 0, max_graphemes - 1) <> "…"
    else
      text
    end
  end

  @spec buffer_file_segment(context()) :: [Segment.t()]
  defp buffer_file_segment(ctx) do
    name = Map.get(ctx.data, :file_basename) || ctx.data.file_name
    folder = file_folder(Map.get(ctx.data, :file_folder))
    unsaved? = String.trim(ctx.data.dirty_marker) != ""
    compact = Map.get(ctx.data, :compact_file_name)
    dirty = if unsaved?, do: " ●", else: ""
    path = if folder, do: Path.join(folder, name), else: name

    # The zero-buffers launchpad (#2689) has no file, so the segment is absent rather than blank.
    if String.trim(name) == "" do
      []
    else
      segment = %Segment{
        id: :filename,
        text: name <> dirty,
        detail: folder,
        icon: :file,
        fg: ctx.info_fg,
        bg: ctx.bar_bg,
        drop: @never,
        compact: file_compact(compact || (folder && name), dirty),
        label: if(unsaved?, do: "#{path}, unsaved", else: path)
      }

      [with_leader_key(segment, ctx, @file_keys) | result_list_hint(ctx)]
    end
  end

  # The compact form drops the folder, so a narrow window keeps the name before it gives up other items.
  @spec file_compact(String.t() | nil, String.t()) :: String.t() | nil
  defp file_compact(nil, _dirty), do: nil
  defp file_compact(name, dirty), do: name <> dirty

  @spec file_folder(String.t() | nil) :: String.t() | nil
  defp file_folder(folder) when folder in [nil, ""], do: nil
  defp file_folder(folder), do: folder

  @spec result_list_hint(context()) :: [Segment.t()]
  defp result_list_hint(%{data: %{result_list_hint: {hint, compact}}} = ctx) do
    [
      %Segment{
        id: :result_list_hint,
        text: hint,
        icon: :results,
        fg: ctx.info_fg,
        bg: ctx.bar_bg,
        drop: @never,
        compact: compact,
        label: hint
      }
    ]
  end

  defp result_list_hint(_ctx), do: []

  # The position among Minga's changes in this file, while the cursor is inside one.
  # A displayed observation authorizes the same motion as ]h, from that cursor.
  @spec change_segment(context()) :: [Segment.t()]
  defp change_segment(ctx) do
    case Map.get(ctx.data, :change_position) do
      {index, total} ->
        target = Map.get(ctx.data, :change_target)

        [
          %Segment{
            id: :change,
            text: "Minga's edit #{index} of #{total}",
            compact: "edit #{index} of #{total}",
            icon: :minga_edit,
            fg: Theme.role_color(ctx.theme, :minga),
            bg: ctx.bar_bg,
            drop: @never,
            target: target,
            key: Map.get(ctx.data, :change_key, ""),
            label: change_label(ctx, target, index, total)
          }
        ]

      nil ->
        []
    end
  end

  @spec change_label(context(), Segment.review_target() | nil, pos_integer(), pos_integer()) ::
          String.t()
  defp change_label(_ctx, {:task_review_selection, :task_review_next, _}, index, total),
    do: "Next edit (Minga's edit #{index} of #{total})"

  defp change_label(ctx, {:next_minga_change, _, _, _, _, _, _}, index, total) do
    label = "Minga's edit #{index} of #{total} · Inspect modeline for actions"

    case Minga.Keymap.leader_keys_for(ctx.keymap_server, :inspect_modeline) do
      keys when is_list(keys) -> String.trim(label <> " " <> key_hint(ctx, keys))
      nil -> label
    end
  end

  defp change_label(_ctx, _target, index, total), do: "Minga's edit #{index} of #{total}"

  @spec git_segment(context()) :: [Segment.t()]
  defp git_segment(ctx) do
    case Map.get(ctx.data, :git_branch) do
      branch when branch in [nil, ""] ->
        []

      branch ->
        # The branch alone; the changed-line count is in the tooltip, where it can say what it counts.
        changed = changed_lines(Map.get(ctx.data, :git_diff_summary))
        degraded? = Map.get(ctx.data, :git_degraded, false)
        partial = if degraded?, do: " · status incomplete", else: ""

        segment = %Segment{
          id: :git,
          text: branch <> partial,
          icon: :branch,
          fg: ctx.info_fg,
          bg: ctx.bar_bg,
          drop: @drop_git,
          label: git_label(branch, changed, degraded?)
        }

        [with_leader_key(segment, ctx, @git_keys)]
    end
  end

  @spec changed_lines(git_diff_summary()) :: non_neg_integer()
  defp changed_lines({added, modified, deleted}), do: added + modified + deleted
  defp changed_lines(nil), do: 0

  @spec git_label(String.t(), non_neg_integer(), boolean()) :: String.t()
  defp git_label(branch, changed, degraded?) do
    lines = if changed > 0, do: ", #{changed} #{plural(changed, "changed line", "changed lines")}"
    partial = if degraded?, do: ", status incomplete"
    "Branch #{branch}#{lines}#{partial}"
  end

  # Session-wide Agents cluster (excluding needs-you, which is its own never-drop segment):
  # uniform 12 pt counts in fixed urgency order (working, failed, waiting, or to-review when idle).
  @spec minga_segment(context()) :: [Segment.t()]
  defp minga_segment(ctx) do
    summary = resolve_session_agents(ctx.data)
    custom = custom_status_text(Map.get(ctx.data, :agent_status_command))

    segments =
      working_segments(ctx, summary) ++
        failed_segments(ctx, summary) ++
        waiting_segments(ctx, summary)

    case segments do
      [first | rest] ->
        [append_custom_status(first, custom) | rest]

      [] ->
        idle_agent_segments(ctx, summary, custom)
    end
  end

  @spec resolve_session_agents(modeline_data()) ::
          MingaEditor.Agent.WorkspaceStatus.session_summary()
  defp resolve_session_agents(%{session_agents: %{} = summary}), do: summary

  defp resolve_session_agents(data) do
    needs_you = Map.get(data, :needs_you_count, 0)

    state =
      case data do
        %{minga_state: s} -> s
        %{review: {s, _, _}} when s != nil -> s
        _other -> Tokens.agent_status_state(Map.get(data, :agent_status))
      end

    working_agents =
      if state == :working do
        [
          %{
            id: Map.get(data, :minga_id),
            title: Map.get(data, :minga_title) || "Agent",
            file: legacy_file_name(Map.get(data, :minga_file)),
            focused?: Map.get(data, :conversation_focus?, false)
          }
        ]
      else
        []
      end

    %{
      needs_you_count: needs_you,
      working_count: length(working_agents),
      working_agents: working_agents,
      failed_count: if(state == :failed, do: 1, else: 0),
      waiting_count: if(state == :waiting, do: 1, else: 0),
      focused_id: if(Map.get(data, :conversation_focus?, false), do: Map.get(data, :minga_id)),
      focused_title: nil
    }
  end

  @spec legacy_file_name(String.t() | nil) :: String.t() | nil
  defp legacy_file_name(path) when is_binary(path), do: Path.basename(path)
  defp legacy_file_name(_path), do: nil

  @spec working_segments(context(), MingaEditor.Agent.WorkspaceStatus.session_summary()) :: [
          Segment.t()
        ]
  defp working_segments(_ctx, %{working_count: 0}), do: []

  defp working_segments(ctx, %{working_count: count} = summary) do
    segment = %Segment{
      id: :minga,
      text: "#{count} working",
      fg: Theme.state_color(ctx.theme, :working),
      bg: ctx.bar_bg,
      drop: @drop_minga,
      compact: Integer.to_string(count),
      state: :working,
      label: working_agents_label(summary, ctx.data)
    }

    [attach_working_target(segment, ctx, summary)]
  end

  @spec attach_working_target(
          Segment.t(),
          context(),
          MingaEditor.Agent.WorkspaceStatus.session_summary()
        ) :: Segment.t()
  defp attach_working_target(segment, ctx, %{working_count: 1, working_agents: [%{id: id}]})
       when is_binary(id) do
    if Map.get(ctx.data, :conversation_focus?, false) do
      with_leader_key(segment, ctx, @needs_you_keys)
    else
      attach_direct_open_target(segment, ctx, id)
    end
  end

  defp attach_working_target(segment, ctx, _summary),
    do: with_leader_key(segment, ctx, @needs_you_keys)

  @spec attach_direct_open_target(Segment.t(), context(), String.t()) :: Segment.t()
  defp attach_direct_open_target(segment, ctx, id) do
    segment = with_leader_key(segment, ctx, @minga_keys)

    case segment.target do
      :toggle_agent_split ->
        key = if Map.get(ctx.data, :minga_id) in [nil, id], do: segment.key, else: ""
        %{segment | target: {:open_agent_conversation, id}, key: key}

      _other ->
        segment
    end
  end

  @spec failed_segments(context(), MingaEditor.Agent.WorkspaceStatus.session_summary()) ::
          [Segment.t()]
  defp failed_segments(_ctx, %{failed_count: 0}), do: []

  defp failed_segments(ctx, %{failed_count: count, working_count: working_count}) do
    segment = %Segment{
      id: if(working_count == 0, do: :minga, else: :minga_failed),
      text: "#{count} failed",
      fg: Theme.state_color(ctx.theme, :failed),
      bg: ctx.bar_bg,
      drop: @drop_minga,
      compact: Integer.to_string(count),
      state: :failed,
      label: "#{count} #{plural(count, "agent", "agents")} failed"
    }

    [with_leader_key(segment, ctx, @needs_you_keys)]
  end

  @spec waiting_segments(context(), MingaEditor.Agent.WorkspaceStatus.session_summary()) ::
          [Segment.t()]
  defp waiting_segments(_ctx, %{working_count: working}) when working > 0, do: []
  defp waiting_segments(_ctx, %{waiting_count: 0}), do: []

  defp waiting_segments(ctx, %{waiting_count: count, failed_count: failed_count}) do
    segment = %Segment{
      id: if(failed_count == 0, do: :minga, else: :minga_waiting),
      text: "#{count} waiting",
      fg: Theme.state_color(ctx.theme, :waiting),
      bg: ctx.bar_bg,
      drop: @drop_minga,
      compact: Integer.to_string(count),
      state: :waiting,
      label: "#{count} #{plural(count, "agent", "agents")} waiting"
    }

    [with_leader_key(segment, ctx, @needs_you_keys)]
  end

  @spec idle_agent_segments(
          context(),
          MingaEditor.Agent.WorkspaceStatus.session_summary(),
          String.t() | nil
        ) :: [Segment.t()]
  defp idle_agent_segments(ctx, %{needs_you_count: 0}, custom) do
    case to_review_count(ctx.data) do
      count when count > 0 ->
        segment =
          %Segment{
            id: :minga,
            text: "#{count} to review",
            fg: Theme.state_color(ctx.theme, :done),
            bg: ctx.bar_bg,
            drop: @drop_minga,
            compact: Integer.to_string(count),
            state: :done,
            label: to_review_label(count, Map.get(ctx.data, :review))
          }
          |> append_custom_status(custom)

        [with_leader_key(segment, ctx, @review_keys)]

      0 ->
        custom_only_segment(ctx, custom)
    end
  end

  defp idle_agent_segments(ctx, _summary, custom), do: custom_only_segment(ctx, custom)

  @spec append_custom_status(Segment.t(), String.t() | nil) :: Segment.t()
  defp append_custom_status(segment, nil), do: segment

  defp append_custom_status(%Segment{text: text} = segment, custom),
    do: %{segment | text: "#{text} #{custom}"}

  @spec custom_only_segment(context(), String.t() | nil) :: [Segment.t()]
  defp custom_only_segment(_ctx, nil), do: []

  defp custom_only_segment(ctx, custom) do
    [
      %Segment{
        id: :minga,
        text: custom,
        icon: :minga,
        fg: ctx.info_fg,
        bg: ctx.bar_bg,
        drop: @drop_minga,
        label: custom
      }
    ]
  end

  @spec to_review_count(modeline_data()) :: non_neg_integer()
  defp to_review_count(%{review: {_state, count, _focus}}) when is_integer(count) and count >= 0,
    do: count

  defp to_review_count(data), do: Map.get(data, :unreviewed_count, 0)

  @spec to_review_label(pos_integer(), term()) :: String.t()
  defp to_review_label(count, {_state, count, _focus}),
    do: "#{count} #{plural(count, "change", "changes")} to review"

  defp to_review_label(count, _review),
    do: "#{count} #{plural(count, "file", "files")} to review in this project"

  @spec working_agents_label(
          MingaEditor.Agent.WorkspaceStatus.session_summary(),
          modeline_data()
        ) :: String.t()
  defp working_agents_label(%{working_count: count, working_agents: agents}, data) do
    header = "#{count} #{plural(count, "agent", "agents")} working"
    shown = agents |> Enum.take(3) |> Enum.map(&format_working_agent_detail/1)
    overflow = max(count - length(shown), 0)

    names =
      case {shown, overflow} do
        {[], _} -> nil
        {list, 0} -> Enum.join(list, ", ")
        {list, extra} -> Enum.join(list, ", ") <> ", and #{extra} more"
      end

    base = if names, do: "#{header}: #{names}", else: header
    unreviewed = Map.get(data, :unreviewed_count, 0)

    if unreviewed > 0 do
      "#{base} · #{unreviewed} #{plural(unreviewed, "file", "files")} to review"
    else
      base
    end
  end

  @spec format_working_agent_detail(MingaEditor.Agent.WorkspaceStatus.working_agent()) ::
          String.t()
  defp format_working_agent_detail(%{title: title, focused?: true}),
    do: "#{title} (this conversation)"

  defp format_working_agent_detail(%{title: title, file: file}) when is_binary(file),
    do: "#{title} (editing #{file})"

  defp format_working_agent_detail(%{title: title}), do: title

  @spec custom_status_text(String.t() | nil) :: String.t() | nil
  defp custom_status_text(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp custom_status_text(_text), do: nil

  # Errors never drop; warnings give way after Minga's words.
  # The count is the text; each frontend draws the severity's icon before it (SF Symbols on macOS, E and W in the TUI).
  @spec diagnostic_segments(context()) :: [Segment.t()]
  defp diagnostic_segments(%{data: %{lsp_status: :error}}), do: []

  defp diagnostic_segments(%{data: %{diagnostic_counts: {errors, warnings, _info, _hints}}} = ctx) do
    [
      diagnostic_segment(ctx, :errors, errors, :failure, @never, "error"),
      diagnostic_segment(ctx, :warnings, warnings, :warning, @drop_warnings, "warning")
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp diagnostic_segments(_ctx), do: []

  @spec diagnostic_segment(
          context(),
          :errors | :warnings,
          non_neg_integer(),
          Tokens.color_role(),
          non_neg_integer(),
          String.t()
        ) :: Segment.t() | nil
  defp diagnostic_segment(_ctx, _id, 0, _role, _drop, _noun), do: nil

  defp diagnostic_segment(ctx, id, count, role, drop, noun) do
    segment = %Segment{
      id: id,
      text: Integer.to_string(count),
      icon: if(id == :errors, do: :error, else: :warning),
      fg: Theme.role_color(ctx.theme, role),
      bg: ctx.bar_bg,
      drop: drop,
      label: "#{count} #{plural(count, noun, noun <> "s")}"
    }

    case Map.get(ctx.data, :change_target) do
      {:task_review_selection, :task_review_next, selection} ->
        segment = with_command_key(segment, ctx, :diagnostics_list)
        %{segment | target: {:task_review_selection, :diagnostics_list, selection}}

      _other ->
        with_leader_key(segment, ctx, @diagnostics_keys)
    end
  end

  # A failed language server is a persistent problem: it takes the diagnostics slot and never drops.
  # So a clean count is never shown while nothing is checking.
  @spec lsp_segment(context()) :: [Segment.t()]
  defp lsp_segment(%{data: %{lsp_status: :error}} = ctx) do
    text =
      case Map.get(ctx.data, :failed_language_servers, []) do
        [] -> "Language server failed"
        names -> "#{Enum.join(names, ", ")} failed"
      end

    [%{problem_segment(ctx, text, :lsp_info) | compact: "LSP failed"}]
  end

  defp lsp_segment(%{data: %{lsp_status: :ready}} = ctx) do
    [optional_segment(ctx, :lsp, "LSP running", :lsp_info, "Language server running")]
  end

  defp lsp_segment(%{data: %{lsp_status: status}} = ctx)
       when status in [:starting, :initializing] do
    [optional_segment(ctx, :lsp, "LSP starting", :lsp_info, "Language server starting")]
  end

  defp lsp_segment(_ctx), do: []

  # A config that did not load leaves the editor on its defaults until a load succeeds: a persistent problem.
  @spec config_segment(context()) :: [Segment.t()]
  defp config_segment(ctx) do
    case Map.get(ctx.data, :config_problem) do
      error when is_binary(error) ->
        segment = problem_segment(ctx, "config: defaults", :open_config)
        [%{segment | label: "Config did not load, using defaults: #{error}"}]

      nil ->
        []
    end
  end

  @spec parser_segment(context()) :: [Segment.t()]
  defp parser_segment(%{data: %{parser_status: :unavailable}} = ctx),
    do: [problem_segment(ctx, "Parser failed", :parser_restart)]

  defp parser_segment(%{data: %{parser_status: :restarting}} = ctx) do
    segment = %Segment{
      id: :parser,
      text: "Parser restarting",
      icon: :problem,
      fg: Theme.role_color(ctx.theme, :warning),
      bg: ctx.bar_bg,
      drop: @drop_optional,
      label: "Parser restarting"
    }

    [with_command_key(segment, ctx, :parser_restart)]
  end

  defp parser_segment(_ctx), do: []

  @spec problem_segment(context(), String.t(), atom()) :: Segment.t()
  defp problem_segment(ctx, text, command) do
    segment = %Segment{
      id: :problem,
      text: text,
      icon: :problem,
      fg: Theme.role_color(ctx.theme, :failure),
      bg: ctx.bar_bg,
      style: [bold: true],
      drop: @never,
      label: text
    }

    with_command_key(segment, ctx, command)
  end

  @spec filetype_segment(context()) :: [Segment.t()]
  defp filetype_segment(%{data: %{conversation_focus?: true}}), do: []
  defp filetype_segment(%{data: %{source_caret?: false}}), do: []
  # A focused prompt has no filetype; the covered source's menu must not act for it.
  defp filetype_segment(%{data: %{prompt_focus?: true}}), do: []

  defp filetype_segment(%{data: %{review: {_, _, :review}, file_name: name}})
       when name in ["", "*minga-review*"],
       do: []

  defp filetype_segment(ctx) do
    label = filetype_label(ctx.data.filetype)

    # Plain modeline text: the theme's filetype colour is its success green, and green means done (docs/design/themes.md).
    segment = %Segment{
      id: :filetype,
      text: label,
      icon: :filetype,
      fg: ctx.info_fg,
      bg: ctx.bar_bg,
      drop: @drop_filetype,
      label: label
    }

    [with_command_key(segment, ctx, :filetype_menu)]
  end

  # Always "Ln 240, Col 31", in Visual mode too (docs/design/surfaces.md). With the mode badge, the one item without an icon.
  @spec position_segment(context()) :: [Segment.t()]
  defp position_segment(%{data: %{conversation_focus?: true}}), do: []
  defp position_segment(%{data: %{source_caret?: false}}), do: []

  defp position_segment(ctx) do
    line = ctx.data.cursor_line + 1
    col = ctx.data.cursor_col + 1

    [
      %Segment{
        id: :position,
        text: "Ln #{line}, Col #{col}",
        fg: ctx.info_fg,
        bg: ctx.bar_bg,
        drop: @drop_position,
        label: "Line #{line}, column #{col}"
      }
    ]
  end

  # ── Optional built-in segments ─────────────────────────────────────────────
  # Not in the design's order: shown only when configured or when they have something to say, and the first to give way.

  @spec background_agent_segment(context()) :: [Segment.t()]
  defp background_agent_segment(ctx) do
    count = Map.get(ctx.data, :background_subagent_count, 0)
    label = Map.get(ctx.data, :active_background_subagent_label)

    if count > 0 do
      agents = "#{count} background #{plural(count, "agent", "agents")}"
      text = if label, do: "#{agents} · #{label}", else: agents
      meaning = "#{count} background #{plural(count, "subagent", "subagents")} running"

      segment = optional_segment(ctx, :background_agent, text, :agent_session_switcher, meaning)
      [%{segment | icon: :background_agents}]
    else
      []
    end
  end

  # A click opens the model picker: the limit notification's "Choose another model" action.
  @spec plan_limit_segment(context()) :: [Segment.t()]
  defp plan_limit_segment(ctx) do
    case Map.get(ctx.data, :plan_limit) do
      %PlanLimit{level: level, text: text} ->
        {role, style} = if level == :rejected, do: {:failure, [bold: true]}, else: {:warning, []}

        segment = %{
          optional_segment(ctx, :plan_limit, text, :agent_pick_model, text)
          | fg: Theme.role_color(ctx.theme, role),
            style: style,
            icon: :plan_limit
        }

        [segment]

      nil ->
        []
    end
  end

  @spec percent_segment(context()) :: [Segment.t()]
  defp percent_segment(ctx) do
    percent = percent_label(ctx.data.cursor_line, ctx.data.line_count)
    segment = optional_segment(ctx, :percent, percent, nil, "#{percent} through the file")
    [%{segment | icon: :scroll}]
  end

  @spec percent_label(non_neg_integer(), non_neg_integer()) :: String.t()
  defp percent_label(_cursor_line, line_count) when line_count <= 1, do: "Top"

  defp percent_label(cursor_line, line_count),
    do: "#{div(cursor_line * 100, max(line_count - 1, 1))}%"

  @spec indent_segment(context()) :: [Segment.t()]
  defp indent_segment(%{data: %{indent_type: type, indent_size: size}} = ctx) do
    label = if type == :tabs, do: "Tabs", else: "Spaces"

    segment =
      optional_segment(
        ctx,
        :indent,
        "#{label}: #{size}",
        :indent_picker,
        "#{label}, #{size} wide"
      )

    [%{segment | icon: :indent}]
  end

  defp indent_segment(_ctx), do: []

  # Outside control is a safety fact, not a preference: it shows even when a config leaves `:mcp` out of the
  # modeline, and it never drops when the window narrows (docs/design/surfaces.md, Modeline).
  # It ends the left side wherever the config puts `:mcp`, so it is taken out of both configured sides first.
  @spec place_mcp_control({[atom()], [atom()]}, modeline_data()) :: {[atom()], [atom()]}
  defp place_mcp_control({left, right}, %{mcp_control?: true}),
    do: {List.delete(left, :mcp), List.delete(right, :mcp)}

  defp place_mcp_control(names, _data), do: names

  @spec ensure_mcp_control([Segment.t()], context()) :: [Segment.t()]
  defp ensure_mcp_control(left, %{data: %{mcp_control?: true}} = ctx),
    do: left ++ mcp_segment(ctx)

  defp ensure_mcp_control(left, _ctx), do: left

  # "MCP on · 1 client" while Minga's MCP server runs; absent when it is off. A narrow window keeps "MCP on".
  @spec mcp_segment(context()) :: [Segment.t()]
  defp mcp_segment(%{data: %{mcp_control?: true}} = ctx) do
    [
      %Segment{
        id: :mcp,
        text: "MCP control",
        fg: Theme.role_color(ctx.theme, :warning),
        bg: ctx.bar_bg,
        target: :mcp_popover_toggle,
        drop: @never,
        label: "An outside tool can run commands in Minga · :mcp-stop to stop",
        icon: :mcp
      }
    ]
  end

  defp mcp_segment(ctx) do
    case Map.get(ctx.data, :mcp_mode) do
      nil ->
        []

      mode when mode in [:read_only, :sessions] ->
        clients = mcp_clients_words(Map.get(ctx.data, :mcp_clients, 0))

        label =
          if mode == :read_only,
            do: "MCP server on · #{clients} · click for details",
            else: "MCP server on (can run agent sessions) · #{clients} · click for details"

        segment = %{
          optional_segment(
            ctx,
            :mcp,
            "MCP on · #{clients}",
            :mcp_popover_toggle,
            label
          )
          | icon: :mcp,
            compact: "MCP on"
        }

        [segment]
    end
  end

  # "Installing 3 extensions" (narrow: "Installing 3") while extensions install; a click opens SPC h e l.
  @spec installing_segment(context()) :: [Segment.t()]
  defp installing_segment(ctx) do
    case Map.get(ctx.data, :extensions_installing, []) do
      [] ->
        []

      names ->
        count = length(names)
        text = "Installing #{count} #{plural(count, "extension", "extensions")}"
        label = Enum.map_join(names, ", ", &Atom.to_string/1)

        [
          %{
            optional_segment(ctx, :installing, text, :extension_list, label)
            | icon: :package,
              compact: "Installing #{count}"
          }
        ]
    end
  end

  @spec mcp_clients_words(non_neg_integer()) :: String.t()
  defp mcp_clients_words(0), do: "no clients"
  defp mcp_clients_words(count), do: "#{count} #{plural(count, "client", "clients")}"

  @spec remote_hosts_segment(context()) :: [Segment.t()]
  defp remote_hosts_segment(ctx) do
    case Map.get(ctx.data, :remote_upgrade_required, []) do
      [] ->
        []

      hosts ->
        Enum.map(hosts, fn host ->
          %{
            problem_segment(ctx, "#{host}: upgrade required", :remote_hosts)
            | state: :failed
          }
        end)
    end
  end

  @spec count_segment(context(), atom(), atom(), atom(), String.t()) :: [Segment.t()]
  defp count_segment(ctx, id, key, target, noun) do
    case Map.get(ctx.data, key, 0) do
      0 ->
        []

      count ->
        meaning = "#{count} #{plural(count, noun, noun <> "s")}"
        segment = optional_segment(ctx, id, meaning, target, meaning)
        [%{segment | style: [bold: true], icon: :merge_conflict}]
    end
  end

  @spec optional_segment(context(), atom(), String.t(), atom() | nil, String.t()) :: Segment.t()
  defp optional_segment(ctx, id, text, target, label) do
    segment = %Segment{
      id: id,
      text: text,
      fg: ctx.info_fg,
      bg: ctx.bar_bg,
      drop: @drop_optional,
      label: label
    }

    if target, do: with_command_key(segment, ctx, target), else: segment
  end

  @spec plural(non_neg_integer(), String.t(), String.t()) :: String.t()
  defp plural(1, one, _many), do: one
  defp plural(_count, _one, many), do: many

  # ── Keys ───────────────────────────────────────────────────────────────────

  # A designed segment does what its leader key does: the click runs the command bound there, and the hint names it.
  # Nothing bound there means no click and no hint.
  @spec with_leader_key(Segment.t(), context(), [Bindings.key()]) :: Segment.t()
  defp with_leader_key(%Segment{} = segment, ctx, keys) do
    case Minga.Keymap.leader_command_at(ctx.keymap_server, keys) do
      command when is_atom(command) and command != nil ->
        %{segment | target: command, key: key_hint(ctx, keys)}

      _unbound ->
        segment
    end
  end

  # A segment that names its command shows the shortest leader key bound to it, if any.
  @spec with_command_key(Segment.t(), context(), atom()) :: Segment.t()
  defp with_command_key(%Segment{} = segment, ctx, command) do
    case Minga.Keymap.leader_keys_for(ctx.keymap_server, command) do
      keys when is_list(keys) -> %{segment | target: command, key: key_hint(ctx, keys)}
      nil -> %{segment | target: command}
    end
  end

  @spec key_hint(context(), [Bindings.key()]) :: String.t()
  defp key_hint(%{key_hints?: false}, _keys), do: ""

  defp key_hint(_ctx, keys),
    do: Bindings.format_sequence([KeymapDefaults.leader_key() | keys])

  @spec mode_badge(Mode.mode(), Mode.state()) :: String.t()
  defp mode_badge(:visual, %Minga.Mode.VisualState{visual_type: :line}), do: "V-LINE"
  defp mode_badge(:normal, _state), do: "NORMAL"
  defp mode_badge(:insert, _state), do: "INSERT"
  defp mode_badge(:visual, _state), do: "VISUAL"
  defp mode_badge(:operator_pending, _state), do: "NORMAL"
  defp mode_badge(:command, _state), do: "COMMAND"
  defp mode_badge(:replace, _state), do: "REPLACE"
  defp mode_badge(:search, _state), do: "SEARCH"
  defp mode_badge(:search_prompt, _state), do: "SEARCH"
  defp mode_badge(:eval, _state), do: "EVAL"
  defp mode_badge(:substitute_confirm, _state), do: "SUBSTITUTE"
  defp mode_badge(:extension_confirm, _state), do: "UPDATE"
  defp mode_badge(:tool_confirm, _state), do: "INSTALL"
  defp mode_badge(:delete_confirm, _state), do: "DELETE"

  @spec filetype_label(atom()) :: String.t()
  defp filetype_label(filetype) do
    case Minga.Language.Registry.get(filetype) do
      %{label: label} when is_binary(label) -> label
      _other -> filetype |> Atom.to_string() |> String.capitalize()
    end
  end
end
