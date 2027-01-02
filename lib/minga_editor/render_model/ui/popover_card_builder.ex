defmodule MingaEditor.RenderModel.UI.PopoverCardBuilder do
  @moduledoc "Projects hover, signature help, float popup, and extension panels into `%PopoverCard{}` entries."

  alias Minga.Buffer
  alias Minga.Core.Face
  alias Minga.RenderModel.UI.ExtensionPanel.Content
  alias Minga.RenderModel.UI.ExtensionPanel.Content.KeyValue
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Progress
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Separator
  alias Minga.RenderModel.UI.ExtensionPanel.Content.StyledRun
  alias Minga.RenderModel.UI.ExtensionPanel.Content.StyledText
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Table
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Text
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Tree
  alias Minga.RenderModel.UI.ExtensionPanel.Content.TreeNode
  alias Minga.RenderModel.UI.ExtensionPanel.Panel
  alias Minga.RenderModel.UI.PopoverCard
  alias Minga.RenderModel.UI.PopoverCard.{Action, Block, Span}
  alias MingaAgent.TurnUsage
  alias MingaEditor.Agent.SessionDetails
  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.HoverPopup, as: EditorHoverPopup
  alias MingaEditor.HoverPopup.Terminal
  alias MingaEditor.Observatory.Inspection
  alias MingaEditor.RenderModel.UI.ExtensionPanelBuilder
  alias MingaEditor.Shell.Traditional.Observatory
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.SignatureHelp, as: EditorSignatureHelp

  @max_native_popup_lines 400
  @hover_flags PopoverCard.surface_flags([:selectable_text, :protect_caret, :no_shadow])
  @signature_flags PopoverCard.surface_flags([:protect_caret, :occlude_pointer])
  @float_flags PopoverCard.surface_flags([:selectable_text, :dismiss_on_outside_click])
  @mcp_status_flags PopoverCard.surface_flags([:dismiss_on_outside_click, :no_shadow])
  @compact_hide_flag PopoverCard.block_flags([:compact_hide])
  @selected_block_flag PopoverCard.block_flags([:selected])

  @doc "Builds all popover cards for the current frame (singletons plus visible extension panels)."
  @spec build(Context.t()) :: [PopoverCard.t()]
  def build(%Context{} = ctx) do
    [
      build_hover(ctx),
      build_signature_help(ctx),
      build_float_popup(ctx),
      build_mcp_status(ctx)
      | build_extension_panels(ctx)
    ]
  end

  # ── Hover (`surface_id = :hover`, `card_id = 0`) ──────────────────────────

  @spec build_hover(Context.t()) :: PopoverCard.t()
  defp build_hover(%Context{intent: %{frame: %{shell_state: %{hover_popup: popup}} = frame}}),
    do: hover_card(popup, frame)

  defp build_hover(%Context{}), do: PopoverCard.hidden(:hover)

  @spec hover_card(EditorHoverPopup.t() | nil, MingaEditor.RenderPipeline.FrameIntent.t()) ::
          PopoverCard.t()
  defp hover_card(nil, _frame), do: PopoverCard.hidden(:hover)
  defp hover_card(%EditorHoverPopup{content_lines: []}, _frame), do: PopoverCard.hidden(:hover)

  defp hover_card(%EditorHoverPopup{} = popup, frame) do
    {blocks, scroll_offset} = hover_blocks(popup, frame)

    %PopoverCard{
      surface_id: :hover,
      card_id: 0,
      offer: popup.offer_id || 1,
      placement: :anchored_above,
      size_hint: :medium,
      extent_kind: :auto,
      extent_value: 0,
      anchor_row: popup.anchor_row,
      anchor_col: popup.anchor_col,
      focused?: popup.focused,
      flags: @hover_flags,
      scroll_offset: scroll_offset,
      title: "",
      subtitle: "",
      badge: "",
      actions: hover_actions(popup),
      blocks: blocks
    }
  end

  @spec hover_actions(EditorHoverPopup.t()) :: [Action.t()]
  defp hover_actions(%EditorHoverPopup{} = popup) do
    open_label = EditorHoverPopup.open_action_label(popup.open_action)

    []
    |> maybe_add_action(is_binary(open_label), fn ->
      %Action{
        action_id: "open",
        label: open_label,
        key: EditorHoverPopup.open_action_key(popup) || "",
        accessibility_label: open_label,
        tone: :accent
      }
    end)
    |> maybe_add_action(EditorHoverPopup.can_focus_document?(popup), fn ->
      %Action{
        action_id: "focus",
        label: "Details",
        key: "K",
        accessibility_label: "Show the full hover. Shortcut: K",
        tone: :accent
      }
    end)
    |> maybe_add_action(EditorHoverPopup.can_copy_document?(popup), fn ->
      %Action{
        action_id: "copy",
        label: "Copy",
        key: "y",
        accessibility_label: "Copy the complete documentation. Shortcut: y",
        tone: :accent
      }
    end)
    |> maybe_add_action(popup.focused and popup.code_source != nil, fn ->
      %Action{
        action_id: "close",
        label: "Close",
        key: "q/Esc",
        accessibility_label: "Return to the editor. Shortcut: q or Escape",
        tone: :accent
      }
    end)
    |> maybe_add_action(popup.code_source != nil, fn ->
      actions_key = Map.get(popup.code_source, :actions_key, "")

      %Action{
        action_id: "actions",
        label: "Actions",
        key: actions_key,
        accessibility_label: "Actions",
        tone: :accent
      }
    end)
    |> Enum.reverse()
  end

  @spec maybe_add_action([Action.t()], boolean(), (-> Action.t())) :: [Action.t()]
  defp maybe_add_action(actions, true, builder), do: [builder.() | actions]
  defp maybe_add_action(actions, false, _builder), do: actions

  @spec hover_blocks(EditorHoverPopup.t(), MingaEditor.RenderPipeline.FrameIntent.t()) ::
          {[Block.t()], non_neg_integer()}
  defp hover_blocks(
         %EditorHoverPopup{terminal: %Terminal{} = terminal} = popup,
         %{capabilities: %{frontend_type: :tui}, terminal_viewport: %{rows: rows, cols: cols}}
       ) do
    page =
      case MingaEditor.HoverPopup.Presenter.terminal_box(popup, {rows, cols}) do
        {_y, _x, _width, height} ->
          Terminal.page(terminal, {popup.scroll_offset, popup.terminal_scroll_byte}, height)

        nil ->
          []
      end

    blocks =
      Enum.map(page, fn {runs, type} ->
        spans =
          Enum.map(runs, fn
            {text, {:hover_link, id}} ->
              link_span(text, id, id == popup.selected_link)

            {text, style} ->
              styled_span(text, style)
          end)

        doc_block(type, spans)
      end)

    {blocks, 0}
  end

  defp hover_blocks(%EditorHoverPopup{} = popup, _frame) do
    last_link = tuple_size(popup.links) + 1

    {blocks, _next_id} =
      Enum.map_reduce(EditorHoverPopup.display_lines(popup), 2, fn {runs, type}, id ->
        {spans, next_id} =
          Enum.map_reduce(runs, id, fn
            {text, {:hover_link, link}}, acc_id when link <= last_link ->
              {link_span(text, link, link == popup.selected_link), acc_id}

            {text, {kind, _url}}, acc_id
            when kind in [:link, :bold_link, :code_link] and acc_id <= last_link ->
              {link_span(text, acc_id, acc_id == popup.selected_link), acc_id + 1}

            {text, style}, acc_id ->
              {styled_span(text, style), acc_id}
          end)

        {doc_block(type, spans), next_id}
      end)

    {blocks, popup.scroll_offset}
  end

  @spec doc_block(term(), [Span.t()]) :: Block.t()
  defp doc_block(:empty, _spans), do: %Block{kind: :empty}
  defp doc_block(:rule, _spans), do: %Block{kind: :rule}

  defp doc_block({:code_header, language}, spans) do
    lang = normalize_language(language) || Enum.map_join(spans, "", & &1.text)
    %Block{kind: :code_header, label: lang}
  end

  defp doc_block(:code, spans), do: %Block{kind: :code, spans: spans}
  defp doc_block(:blockquote, spans), do: %Block{kind: :blockquote, spans: spans}
  defp doc_block(:list_item, spans), do: %Block{kind: :list_item, spans: spans}

  defp doc_block(:header, spans) do
    level = heading_level(spans)
    %Block{kind: :heading, level: level, spans: spans}
  end

  defp doc_block(_type, spans), do: %Block{kind: :paragraph, spans: spans}

  @spec heading_level([Span.t()]) :: 1..6
  defp heading_level([%Span{tone: :accent} | _]), do: 1
  defp heading_level(_spans), do: 2

  @spec link_span(String.t(), pos_integer(), boolean()) :: Span.t()
  defp link_span(text, link_id, selected?) do
    flags =
      if selected? do
        PopoverCard.span_flags([:underline, :selected_link, :bold])
      else
        PopoverCard.span_flags([:underline])
      end

    %Span{tone: :accent, flags: flags, link_id: link_id, text: text}
  end

  @spec styled_span(String.t(), term()) :: Span.t()
  defp styled_span(text, {:syntax, %Face{} = face}) do
    flags =
      []
      |> maybe_flag(face.bold, :bold)
      |> maybe_flag(face.italic, :italic)
      |> maybe_flag(face.underline, :underline)
      |> PopoverCard.span_flags()

    %Span{tone: syntax_face_tone(face.name), flags: flags, text: text}
  end

  defp styled_span(text, :bold), do: %Span{flags: PopoverCard.span_flags([:bold]), text: text}
  defp styled_span(text, :italic), do: %Span{flags: PopoverCard.span_flags([:italic]), text: text}

  defp styled_span(text, :bold_italic),
    do: %Span{flags: PopoverCard.span_flags([:bold, :italic]), text: text}

  defp styled_span(text, :code),
    do: %Span{tone: :accent, flags: PopoverCard.span_flags([:monospace]), text: text}

  defp styled_span(text, :bold_code),
    do: %Span{tone: :accent, flags: PopoverCard.span_flags([:bold, :monospace]), text: text}

  defp styled_span(text, :code_block),
    do: %Span{tone: :muted, flags: PopoverCard.span_flags([:monospace]), text: text}

  defp styled_span(text, {:code_content, _lang}),
    do: %Span{flags: PopoverCard.span_flags([:monospace]), text: text}

  defp styled_span(text, :header1),
    do: %Span{tone: :accent, flags: PopoverCard.span_flags([:bold]), text: text}

  defp styled_span(text, :header2),
    do: %Span{flags: PopoverCard.span_flags([:bold]), text: text}

  defp styled_span(text, :header3),
    do: %Span{flags: PopoverCard.span_flags([:bold]), text: text}

  defp styled_span(text, :blockquote),
    do: %Span{tone: :muted, flags: PopoverCard.span_flags([:italic]), text: text}

  defp styled_span(text, :list_bullet), do: %Span{tone: :muted, text: text}
  defp styled_span(text, :rule), do: %Span{tone: :muted, text: text}
  defp styled_span(text, _style), do: %Span{text: text}

  @spec maybe_flag([atom()], boolean() | nil, atom()) :: [atom()]
  defp maybe_flag(flags, true, flag), do: [flag | flags]
  defp maybe_flag(flags, _falsy, _flag), do: flags

  @doc "Maps a syntax or diagnostic face name to its semantic `popover_tone`."
  @spec syntax_face_tone(String.t() | nil) :: PopoverCard.tone()
  def syntax_face_tone(nil), do: :none
  def syntax_face_tone("diagnostic.error"), do: :error
  def syntax_face_tone("diagnostic.warning"), do: :warning
  def syntax_face_tone("diagnostic.info"), do: :info
  def syntax_face_tone("diagnostic.hint"), do: :hint
  def syntax_face_tone("muted"), do: :muted

  def syntax_face_tone(name) when is_binary(name) do
    name
    |> String.trim_leading("@lsp.type.")
    |> normalized_face_tone()
  end

  @spec normalized_face_tone(String.t()) :: PopoverCard.tone()
  defp normalized_face_tone(name) when name in ["keyword.operator", "string.escape"],
    do: :syntax_operator

  defp normalized_face_tone("string.special.key"), do: :syntax_function

  defp normalized_face_tone(name)
       when name in [
              "string.special.symbol",
              "string.special.regex",
              "string.regex",
              "string.regexp"
            ],
       do: :syntax_constant

  defp normalized_face_tone(name)
       when name in ["error", "tag.error", "diff.minus", "variable.builtin"],
       do: :error

  defp normalized_face_tone("warning"), do: :warning
  defp normalized_face_tone("diff.plus"), do: :done
  defp normalized_face_tone("markup.link"), do: :accent
  defp normalized_face_tone("markup.link." <> _rest), do: :accent
  defp normalized_face_tone("markup.quote"), do: :syntax_comment
  defp normalized_face_tone("markup.raw" <> _rest), do: :syntax_string

  defp normalized_face_tone(name) do
    name |> String.split(".") |> hd() |> syntax_root_tone()
  end

  @spec syntax_root_tone(String.t()) :: PopoverCard.tone()
  defp syntax_root_tone(root)
       when root in [
              "keyword",
              "conditional",
              "exception",
              "include",
              "import",
              "repeat",
              "storageclass",
              "tag",
              "charset",
              "keyframes",
              "media",
              "supports"
            ],
       do: :syntax_keyword

  defp syntax_root_tone(root) when root in ["function", "method", "constructor"],
    do: :syntax_function

  defp syntax_root_tone("type"), do: :syntax_type
  defp syntax_root_tone(root) when root in ["string", "character"], do: :syntax_string
  defp syntax_root_tone(root) when root in ["number", "float"], do: :syntax_number
  defp syntax_root_tone("comment"), do: :syntax_comment
  defp syntax_root_tone(root) when root in ["operator", "escape", "preproc"], do: :syntax_operator
  defp syntax_root_tone(root) when root in ["constant", "boolean"], do: :syntax_constant

  defp syntax_root_tone(root)
       when root in ["variable", "parameter", "field", "property", "embedded"],
       do: :syntax_variable

  defp syntax_root_tone(root) when root in ["punctuation", "delimiter"], do: :syntax_punctuation
  defp syntax_root_tone(root) when root in ["attribute", "label"], do: :syntax_attribute
  defp syntax_root_tone(root) when root in ["module", "namespace"], do: :syntax_module
  defp syntax_root_tone(_root), do: :none

  # ── Signature Help (`surface_id = :signature_help`, `card_id = 0`) ─────────

  @spec build_signature_help(Context.t()) :: PopoverCard.t()
  defp build_signature_help(%Context{
         intent: %{frame: %{shell_state: %TraditionalState{signature_help: sh}}}
       }),
       do: signature_help_card(sh)

  defp build_signature_help(%Context{}), do: PopoverCard.hidden(:signature_help)

  @spec signature_help_card(EditorSignatureHelp.t() | nil) :: PopoverCard.t()
  defp signature_help_card(nil), do: PopoverCard.hidden(:signature_help)

  defp signature_help_card(%EditorSignatureHelp{signatures: []}),
    do: PopoverCard.hidden(:signature_help)

  defp signature_help_card(%EditorSignatureHelp{} = sh) do
    {active_sig, active_param, signature} = EditorSignatureHelp.selection(sh)
    parameters = Map.get(signature, :parameters, [])
    parameter = Enum.at(parameters, active_param)
    total_sigs = length(sh.signatures)

    subtitle =
      if parameter do
        label = Map.get(parameter, :label, "")

        if label == "",
          do: "Argument #{active_param + 1}",
          else: "Argument #{active_param + 1} · #{label}"
      else
        ""
      end

    badge = if total_sigs > 1, do: "#{active_sig + 1}/#{total_sigs}", else: ""

    blocks =
      []
      |> maybe_doc_block(parameter && Map.get(parameter, :documentation, ""))
      |> maybe_doc_block(Map.get(signature, :documentation, ""))
      |> Enum.reverse()

    %PopoverCard{
      surface_id: :signature_help,
      card_id: 0,
      offer: Map.get(sh, :offer_id) || 1,
      placement: :anchored_above,
      size_hint: :large,
      extent_kind: :auto,
      extent_value: 0,
      anchor_row: sh.anchor_row,
      anchor_col: sh.anchor_col,
      focused?: false,
      flags: @signature_flags,
      scroll_offset: 0,
      title: Map.get(signature, :label, ""),
      subtitle: subtitle,
      badge: badge,
      actions: [],
      blocks: blocks
    }
  end

  @spec maybe_doc_block([Block.t()], String.t() | nil) :: [Block.t()]
  defp maybe_doc_block(blocks, doc) when is_binary(doc) and doc != "" do
    [%Block{kind: :paragraph, flags: @compact_hide_flag, text: doc} | blocks]
  end

  defp maybe_doc_block(blocks, _doc), do: blocks

  # ── Float Popup (`surface_id = :float_popup`, `card_id = 0`) ───────────────

  @spec build_float_popup(Context.t()) :: PopoverCard.t()
  defp build_float_popup(
         %Context{
           intent: %{frame: %{shell_state: %TraditionalState{} = shell_state}},
           workspace: %{agent_ui: %{panel: %{session_details: details}}}
         } = ctx
       ) do
    case {shell_state |> TraditionalState.observatory() |> Observatory.inspection(), details} do
      {%{visible: true} = inspection, _details} -> inspection_card(inspection)
      {_hidden, %SessionDetails{} = details} -> session_details_card(details)
      {_hidden, nil} -> window_float_card(ctx)
    end
  end

  defp build_float_popup(%Context{
         workspace: %{agent_ui: %{panel: %{session_details: %SessionDetails{} = details}}}
       }),
       do: session_details_card(details)

  defp build_float_popup(%Context{} = ctx), do: window_float_card(ctx)

  @spec session_details_card(SessionDetails.t()) :: PopoverCard.t()
  defp session_details_card(%SessionDetails{offer_id: offer_id, summary: summary}) do
    blocks =
      session_section_blocks(summary) ++
        routing_section_blocks(summary.model_routing) ++
        usage_section_blocks(summary.usage) ++
        context_section_blocks(summary.context)

    %PopoverCard{
      surface_id: :float_popup,
      card_id: 0,
      offer: offer_id,
      focused?: true,
      placement: :floating,
      size_hint: :large,
      extent_kind: :lines,
      extent_value: length(blocks) + div(length(blocks) + 1, 2) + 6,
      flags: @float_flags,
      title: "Session Details",
      subtitle: summary.title || "Active agent session",
      actions: [
        %Action{
          action_id: "close",
          label: "Close",
          key: "esc / q",
          accessibility_label: "Close session details. Shortcut: Escape or q",
          tone: :accent
        }
      ],
      blocks: blocks
    }
  end

  @spec session_section_blocks(map()) :: [Block.t()]
  defp session_section_blocks(summary) do
    [
      section_heading("Session"),
      kv_block("Session", summary.session_id),
      kv_block("Turns", Integer.to_string(summary.turn_count)),
      kv_block("Tools", "#{summary.tool_call_count} calls · #{summary.tool_error_count} errors"),
      kv_block("Elapsed", format_elapsed_ms(summary.elapsed_ms)),
      %Block{kind: :rule}
    ]
  end

  @spec routing_section_blocks(map()) :: [Block.t()]
  defp routing_section_blocks(routing) do
    [
      section_heading("Model & Routing"),
      kv_block("Model", format_model_label(routing)),
      kv_block("Route", routing.route_label),
      kv_block("Credential", routing.credential_profile),
      kv_block("Capabilities", routing.capabilities_label),
      %Block{kind: :rule}
    ]
  end

  @spec usage_section_blocks(TurnUsage.t()) :: [Block.t()]
  defp usage_section_blocks(%TurnUsage{} = usage) do
    [
      section_heading("Usage & Cost"),
      kv_block("Tokens", format_tokens_summary(usage)),
      kv_block("Cost", TurnUsage.format_cost(usage)),
      %Block{kind: :rule}
    ]
  end

  @spec context_section_blocks(map()) :: [Block.t()]
  defp context_section_blocks(context) do
    prefix_available? = Map.get(context, :prefix_available?, true)

    headroom_value =
      case {prefix_available?, context.headroom_tokens} do
        {_, tokens} when is_integer(tokens) -> "#{delimit(tokens)} tokens"
        {false, nil} -> "Unavailable (prefix not yet prepared)"
        {true, nil} -> "Unknown (context limit unknown)"
      end

    instructions_value =
      if prefix_available?,
        do: "#{delimit(context.instructions_tokens)} tokens (est.)",
        else: "Unavailable (before first send)"

    tool_schemas_value =
      if prefix_available?,
        do: "#{delimit(context.tool_schemas_tokens)} tokens (est.)",
        else: "Unavailable (before first send)"

    [section_heading("Context Budget (Pre-Send)")] ++
      context_progress_blocks(context) ++
      [
        kv_block("System instructions", instructions_value),
        kv_block("Tool declarations", tool_schemas_value),
        kv_block("Conversation history", "#{delimit(context.history_tokens)} tokens (est.)"),
        kv_block("Unsent draft", "#{delimit(context.draft_tokens)} tokens (est.)"),
        kv_block("Output reserve", "#{delimit(context.reserve_tokens)} tokens"),
        kv_block("Remaining headroom", headroom_value)
      ]
  end

  @spec format_model_label(map()) :: String.t()
  defp format_model_label(%{thinking_level: level} = routing)
       when is_binary(level) and level != "" do
    "#{routing.provider_name} / #{routing.model_name} (thinking: #{level})"
  end

  defp format_model_label(routing), do: "#{routing.provider_name} / #{routing.model_name}"

  @spec format_tokens_summary(TurnUsage.t()) :: String.t()
  defp format_tokens_summary(%TurnUsage{tokens_provenance: :unknown} = usage) do
    if usage.input > 0 or usage.output > 0 or usage.cache_read > 0 or usage.cache_write > 0 do
      input_text = partial_token_count(usage.input)
      output_text = partial_token_count(usage.output)
      cache_r = if usage.cache_read_reported?, do: delimit(usage.cache_read), else: "unavailable"

      cache_w =
        if usage.cache_write_reported?, do: delimit(usage.cache_write), else: "unavailable"

      "in #{input_text} · out #{output_text} · cache r #{cache_r} / w #{cache_w} (partial)"
    else
      "Unknown (no usage reported)"
    end
  end

  defp format_tokens_summary(%TurnUsage{tokens_provenance: prov} = usage) do
    cache_r = if usage.cache_read_reported?, do: delimit(usage.cache_read), else: "unavailable"
    cache_w = if usage.cache_write_reported?, do: delimit(usage.cache_write), else: "unavailable"
    prefix = if prov == :estimated, do: "~", else: ""

    "#{prefix}in #{delimit(usage.input)} · out #{delimit(usage.output)} · cache r #{cache_r} / w #{cache_w}"
  end

  @spec partial_token_count(non_neg_integer()) :: String.t()
  defp partial_token_count(0), do: "unavailable"
  defp partial_token_count(count), do: delimit(count)

  @spec context_progress_blocks(map()) :: [Block.t()]
  defp context_progress_blocks(%{context_window: window, pressure_percent: pct} = context)
       when is_integer(window) and window > 0 and is_integer(pct) do
    effective_tokens = max(context.tokens + context.draft_tokens, context.total_estimated_tokens)
    basis_points = min(div(effective_tokens * 10_000, window), 10_000)

    [
      %Block{
        kind: :progress,
        label: "Context window",
        value: basis_points,
        text: "#{delimit(effective_tokens)} / #{delimit(window)} (#{pct}%)"
      }
    ]
  end

  defp context_progress_blocks(_context), do: []

  @spec section_heading(String.t()) :: Block.t()
  defp section_heading(title) do
    flags = PopoverCard.span_flags([:bold])
    %Block{kind: :heading, level: 3, spans: [%Span{tone: :none, flags: flags, text: title}]}
  end

  @spec kv_block(String.t(), String.t()) :: Block.t()
  defp kv_block(label, value), do: %Block{kind: :key_value, label: label, text: value}

  @spec format_elapsed_ms(non_neg_integer()) :: String.t()
  defp format_elapsed_ms(ms) when ms < 1_000, do: "0s"

  defp format_elapsed_ms(ms) do
    total_seconds = div(ms, 1_000)
    hours = div(total_seconds, 3_600)
    minutes = div(rem(total_seconds, 3_600), 60)
    seconds = rem(total_seconds, 60)

    cond do
      hours > 0 -> "#{hours}h #{pad_two(minutes)}m"
      minutes > 0 -> "#{minutes}m #{pad_two(seconds)}s"
      true -> "#{seconds}s"
    end
  end

  @spec pad_two(non_neg_integer()) :: String.t()
  defp pad_two(n) when n < 10, do: "0" <> Integer.to_string(n)
  defp pad_two(n), do: Integer.to_string(n)

  @spec delimit(non_neg_integer()) :: String.t()
  defp delimit(n) when is_integer(n) and n >= 0 do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  @spec inspection_card(Inspection.t()) :: PopoverCard.t()
  defp inspection_card(
         %Inspection{
           visible: true,
           title: title,
           lines: lines,
           height: height
         } = inspection
       ) do
    %PopoverCard{
      surface_id: :float_popup,
      card_id: 0,
      offer: Map.get(inspection, :offer_id) || 1,
      placement: :floating,
      size_hint: :large,
      extent_kind: :lines,
      extent_value: height,
      flags: @float_flags,
      title: title,
      blocks: Enum.map(lines, &%Block{kind: :paragraph, text: &1})
    }
  end

  @spec window_float_card(Context.t()) :: PopoverCard.t()
  defp window_float_card(%Context{} = ctx) do
    case find_float_popup_window(ctx) do
      nil -> PopoverCard.hidden(:float_popup)
      window -> float_window_card(ctx, window)
    end
  end

  @spec find_float_popup_window(Context.t()) :: MingaEditor.Window.t() | nil
  defp find_float_popup_window(ctx) do
    Enum.find_value(ctx.windows.map, fn
      {_id,
       %{
         popup_meta: %MingaEditor.UI.Popup.Active{
           rule: %Minga.Popup.Rule{display: :float}
         }
       } = w} ->
        w

      _ ->
        nil
    end)
  end

  @spec float_window_card(Context.t(), MingaEditor.Window.t()) :: PopoverCard.t()
  defp float_window_card(ctx, %{content: {:buffer, buffer}} = window) do
    rule = window.popup_meta.rule
    vp = ctx.intent.frame.terminal_viewport

    height =
      MingaEditor.RenderModel.UI.FloatPopupBuilder.resolve_float_dim(rule, :height, vp.rows)

    {title, lines} =
      try do
        snapshot = Buffer.render_snapshot(buffer, 0, @max_native_popup_lines)
        {snapshot.name || "", snapshot.lines}
      catch
        :exit, _ -> {"", []}
      end

    %PopoverCard{
      surface_id: :float_popup,
      card_id: 0,
      offer: Map.get(window.popup_meta, :offer_id) || 1,
      placement: :floating,
      size_hint: :large,
      extent_kind: :lines,
      extent_value: height,
      flags: @float_flags,
      title: title,
      blocks: Enum.map(lines, &%Block{kind: :paragraph, text: &1})
    }
  end

  # ── MCP Status (`surface_id = :mcp_status`, `card_id = 0`) ────────────────

  @spec build_mcp_status(Context.t()) :: PopoverCard.t()
  defp build_mcp_status(%Context{
         intent: %{
           frame:
             %{
               shell_state: %TraditionalState{mcp_popover_offer: offer},
               status_bar_data: %{
                 common: %{
                   mcp_mode: mode,
                   mcp_control?: control?,
                   mcp_clients: clients
                 }
               }
             } = frame
         }
       })
       when is_integer(offer) and offer > 0 and mode in [:read_only, :sessions] do
    grants = Map.get(frame, :mcp_grants, [])
    subtitle = mcp_clients_subtitle(clients)
    badge = if control?, do: "Command control", else: "Connected"

    blocks =
      []
      |> maybe_add_mcp_warning(control?)
      |> Enum.concat([
        %Block{kind: :key_value, label: "Mode", text: Atom.to_string(mode)},
        %Block{kind: :key_value, label: "Clients", text: subtitle}
      ])
      |> maybe_add_mcp_grants(grants)

    %PopoverCard{
      surface_id: :mcp_status,
      card_id: 0,
      offer: offer,
      placement: :anchored_chrome,
      chrome_anchor: :modeline_mcp,
      size_hint: :compact,
      extent_kind: :auto,
      extent_value: 0,
      anchor_row: 0,
      anchor_col: 0,
      focused?: true,
      flags: @mcp_status_flags,
      scroll_offset: 0,
      title: "MCP Server",
      subtitle: subtitle,
      badge: badge,
      actions: [
        %Action{
          action_id: "mcp_setup",
          label: "MCP Setup…",
          key: "",
          accessibility_label: "Open MCP Setup",
          tone: :none
        },
        %Action{
          action_id: "mcp_stop",
          label: "Stop MCP",
          key: ":mcp-stop",
          accessibility_label: "Stop MCP server",
          tone: :warning
        },
        %Action{
          action_id: "dismiss",
          label: "Dismiss",
          key: "esc",
          accessibility_label: "Dismiss MCP popover",
          tone: :muted
        }
      ],
      blocks: blocks
    }
  end

  defp build_mcp_status(%Context{}), do: PopoverCard.hidden(:mcp_status)

  @spec maybe_add_mcp_warning([Block.t()], boolean()) :: [Block.t()]
  defp maybe_add_mcp_warning(blocks, true),
    do:
      blocks ++
        [
          %Block{
            kind: :paragraph,
            tone: :warning,
            text: "An outside tool can run commands in Minga."
          }
        ]

  defp maybe_add_mcp_warning(blocks, false), do: blocks

  @spec maybe_add_mcp_grants([Block.t()], [String.t()]) :: [Block.t()]
  defp maybe_add_mcp_grants(blocks, []), do: blocks

  defp maybe_add_mcp_grants(blocks, grants),
    do: blocks ++ [%Block{kind: :key_value, label: "Grants", text: Enum.join(grants, ", ")}]

  @spec mcp_clients_subtitle(non_neg_integer()) :: String.t()
  defp mcp_clients_subtitle(0), do: "No clients connected"
  defp mcp_clients_subtitle(1), do: "1 client connected"
  defp mcp_clients_subtitle(count), do: "#{count} clients connected"

  # ── Extension Panels (`surface_id = :extension_panel`, `card_id > 0`) ─────

  @spec build_extension_panels(Context.t()) :: [PopoverCard.t()]
  defp build_extension_panels(%Context{} = ctx) do
    ctx
    |> ExtensionPanelBuilder.cards()
    |> Enum.map(&extension_panel_card/1)
  end

  @spec extension_panel_card(PanelOffers.card()) :: PopoverCard.t()
  defp extension_panel_card(
         %{panel: panel, card_id: card_id, offer: offer, actions: actions} = card
       ) do
    {extent_kind, extent_value} = panel_extent(panel.size)

    %PopoverCard{
      surface_id: :extension_panel,
      card_id: card_id,
      offer: offer,
      focused?: Map.get(card, :focused?, false),
      placement: panel_placement(panel.position),
      size_hint: :medium,
      extent_kind: extent_kind,
      extent_value: extent_value,
      title: panel.title,
      subtitle: panel.extension,
      actions: actions,
      blocks: Enum.flat_map(panel.content, &panel_content_blocks/1)
    }
  end

  @spec panel_placement(Panel.position()) :: PopoverCard.placement()
  defp panel_placement(:bottom), do: :dock_bottom
  defp panel_placement(:right), do: :dock_right
  defp panel_placement(:float), do: :floating

  @spec panel_extent(Panel.size()) :: {PopoverCard.extent_kind(), non_neg_integer()}
  defp panel_extent({:percent, value}), do: {:percent, value}
  defp panel_extent({:lines, value}), do: {:lines, value}

  @spec panel_content_blocks(Content.t()) :: [Block.t()]
  defp panel_content_blocks(%Text{text: text}), do: [%Block{kind: :paragraph, text: text}]

  defp panel_content_blocks(%StyledText{runs: runs}) do
    spans = Enum.map(runs, &styled_run_span/1)
    [%Block{kind: :paragraph, spans: spans}]
  end

  defp panel_content_blocks(%Table{columns: columns, rows: rows, selected: selected}) do
    header = %Block{kind: :table_header, cells: columns}

    body =
      rows
      |> Enum.with_index()
      |> Enum.map(fn {row, index} ->
        flags = if selected == index, do: @selected_block_flag, else: 0
        %Block{kind: :table_row, flags: flags, cells: row}
      end)

    [header | body]
  end

  defp panel_content_blocks(%KeyValue{pairs: pairs}) do
    Enum.map(pairs, fn {key, value} ->
      %Block{kind: :key_value, label: key, text: value}
    end)
  end

  defp panel_content_blocks(%Separator{}), do: [%Block{kind: :rule}]

  defp panel_content_blocks(%Progress{label: label, percent: percent}) do
    basis_points = percent |> Kernel.*(100) |> round() |> max(0) |> min(10_000)
    [%Block{kind: :progress, label: label, value: basis_points, text: "#{round(percent)}%"}]
  end

  defp panel_content_blocks(%Tree{nodes: nodes}), do: flatten_tree_nodes(nodes, 0)

  defp panel_content_blocks(_unknown), do: [%Block{kind: :empty}]

  @spec styled_run_span(StyledRun.t()) :: Span.t()
  defp styled_run_span(%StyledRun{text: text, attrs: attrs}) do
    flags =
      []
      |> maybe_flag(Map.get(attrs, :bold?, false), :bold)
      |> maybe_flag(Map.get(attrs, :italic?, false), :italic)
      |> PopoverCard.span_flags()

    %Span{tone: :none, flags: flags, text: text}
  end

  @spec flatten_tree_nodes([TreeNode.t()], non_neg_integer()) :: [Block.t()]
  defp flatten_tree_nodes(nodes, depth) do
    Enum.flat_map(nodes, fn %TreeNode{label: label, expanded?: expanded?, children: children} ->
      expandable? = children != []

      flags =
        []
        |> maybe_flag(expandable?, :expandable)
        |> maybe_flag(expanded?, :expanded)
        |> PopoverCard.block_flags()

      row = %Block{kind: :tree_row, level: min(depth, 255), flags: flags, label: label}

      if expanded? and expandable? do
        [row | flatten_tree_nodes(children, depth + 1)]
      else
        [row]
      end
    end)
  end

  @spec normalize_language(term()) :: String.t() | nil
  defp normalize_language(language) when is_binary(language), do: language
  defp normalize_language(language) when is_atom(language), do: to_string(language)
  defp normalize_language(_language), do: nil
end
