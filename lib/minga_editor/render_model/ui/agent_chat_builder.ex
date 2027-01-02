defmodule MingaEditor.RenderModel.UI.AgentChatBuilder do
  @moduledoc false

  @tool_group MingaEditor.Agent.ToolGroup.name()

  alias Minga.Frontend.Adapter.GUI.AgentChatMessageCodec, as: AgentChatMessageCodec
  alias Minga.Frontend.Adapter.GUI.EncodingError
  alias MingaAgent.Redaction
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.ToolApproval
  alias MingaAgent.ToolApproval.Public, as: PublicApproval
  alias MingaAgent.ToolApproval.Target, as: ApprovalTarget
  alias MingaAgent.ToolCall
  alias MingaAgent.Tools.FetchUrl
  alias MingaAgent.TurnUsage
  alias MingaEditor.Agent.DraftSave
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.PendingQuestion
  alias MingaEditor.Agent.ModelChoices
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.Agent.RetainedOutputTarget
  alias MingaEditor.Agent.StartFailure
  alias MingaEditor.Agent.WorkspaceStatus
  alias MingaEditor.Agent.TranscriptSourceTarget
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Renderer.TranscriptUpdate
  alias MingaEditor.RenderModel.UI.AgentChatResident
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.Agent.View.PromptFrame
  alias MingaEditor.Layout
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.Agent, as: AgentState
  alias Minga.RenderModel.UI.AgentChat
  alias Minga.RenderModel.UI.AgentChat.ApprovalView
  alias Minga.RenderModel.UI.AgentChat.PromptCompletion
  alias MingaEditor.Agent.MentionCompletion
  alias Minga.RenderModel.UI.AgentChat.StartRemedy
  alias Minga.Keymap.Defaults, as: DefaultKeys
  alias Minga.Keymap.Scope.Agent, as: AgentScope
  alias Minga.RenderModel.UI.AgentChat.ToolArgSummary
  alias Minga.RenderModel.UI.AgentChat.ToolCallView
  alias Minga.RenderModel.UI.AgentChat.ToolStep
  alias Minga.RenderModel.UI.AgentChat.Usage
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.UI.Picker.ThinkingLevelSource

  @typep approval :: PublicApproval.t()

  # The displayed Session's pending approval and the hint its card shows while the composer holds the keys.
  @typep approval_card :: {approval(), {String.t(), String.t()} | nil}

  @composer_unavailable "The composer is unavailable. Close and reopen the conversation."

  @spec build(Context.t()) :: AgentChat.t()
  def build(ctx) do
    conversation =
      Enum.find_value(ctx.windows.map, fn {_id, window} ->
        case window.content do
          {:agent_chat, id} -> {:chat, id}
          _other -> nil
        end
      end)

    peek_open? = match?(%{pane: %{}}, ctx.workspace.subagent_peek)

    if conversation || peek_open? do
      build_visible(ctx, ctx.workspace.agent_ui.chat_lifecycle, conversation)
    else
      %AgentChat{visible?: false}
    end
  end

  # The Talk footer needs the same exact pane identity as the header, even when there is no header.
  @spec pane_identity(Context.t()) :: {AgentChat.pane_label(), AgentChat.pane_target()}
  defp pane_identity(%Context{windows: windows, layout: layout}) do
    Enum.find_value(windows.map, fn {id, window} ->
      displayed_chat_pane(window, Map.get(layout.window_layouts, id), id == windows.active)
    end) || {nil, nil}
  end

  defp displayed_chat_pane(
         %{id: id, content: {:agent_chat, _}, accessibility_generation: gen},
         win_layout,
         active?
       )
       when is_map(win_layout) do
    label = if active?, do: :focused, else: :unfocused
    label = if Layout.pane_header_visible?(win_layout), do: label
    {label, {id, gen}}
  end

  defp displayed_chat_pane(_window, _layout, _active?), do: nil

  @spec build_visible(Context.t(), UIState.chat_lifecycle(), {:chat, String.t() | nil} | nil) ::
          AgentChat.t()
  defp build_visible(
         %Context{intent: %{frame: %{disconnected_chat: %{session_id: id} = remote}}} = ctx,
         _,
         {:chat, id}
       ) do
    {pane_label, pane_target} = pane_identity(ctx)
    {headline, detail, label} = remote_notice(remote)
    {messages, truncated?, epoch, version} = resident_transcript(ctx)

    %AgentChat{
      visible?: true,
      title: remote.server_name,
      working_folder: ctx.intent.frame.conversation_working_folder,
      pane_label: pane_label,
      pane_target: pane_target,
      lifecycle: {:disconnected, detail, label},
      lifecycle_headline: headline,
      prompt_visible_rows: 0,
      prompt_presentation: remote.offer,
      resident_messages: messages,
      message_images: extract_message_images(messages),
      resident_truncated?: truncated?,
      resident_version: version,
      transcript_epoch: epoch
    }
  end

  defp build_visible(%Context{prompt: nil} = ctx, _lifecycle, _conversation) do
    {messages, truncated?, epoch, resident_version} = resident_transcript(ctx)
    {pane_label, pane_target} = pane_identity(ctx)

    %AgentChat{
      visible?: true,
      title: ctx.intent.frame.conversation_title,
      working_folder: ctx.intent.frame.conversation_working_folder,
      pane_label: pane_label,
      pane_target: pane_target,
      lifecycle: {:failed, @composer_unavailable, nil},
      lifecycle_headline: "Agent unavailable",
      prompt_visible_rows: 0,
      resident_messages: messages,
      message_images: extract_message_images(messages),
      resident_truncated?: truncated?,
      resident_version: resident_version,
      transcript_epoch: epoch
    }
  end

  defp build_visible(ctx, lifecycle, conversation) do
    agent_ui = ctx.workspace.agent_ui

    {presentation, session} =
      chat_presentation(
        lifecycle,
        remedy_focus(ctx.intent.frame, ctx.workspace.editing.mode, agent_ui)
      )

    shell_agent = TraditionalState.agent(ctx.intent.frame.shell_state)
    panel = agent_ui.panel

    projection = ctx.prompt.projection
    # Image and file-mention markers are private-use characters; the semantic text carries their
    # readable labels, so no frontend ever receives a raw marker.
    prompt_text =
      agent_ui.panel.draft_images
      |> MingaAgent.DraftImages.labelled(Enum.join(projection.lines, "\n"))
      |> then(&MingaAgent.DraftFileMentions.expand(agent_ui.panel.draft_file_mentions, &1))

    {cursor_line, cursor_col} = projection.cursor
    visible_rows = projection.visible_rows

    {resident_messages, resident_truncated?, transcript_epoch, resident_version} =
      resident_transcript(ctx)

    stop_target = bound_turn(shell_agent.stop_target, session)
    continue_target = bound_turn(shell_agent.continue_target, session)
    send_error_recovery = bound_send_error_recovery(shell_agent.send_error_recovery, session)
    status = chat_status(ctx.intent.frame.shell_state, agent_ui, presentation, conversation)

    {pane_label, pane_target} = pane_identity(ctx)

    pending_question_model =
      pending_question(
        shell_agent.pending_question,
        session,
        question_focused?(ctx, panel),
        agent_ui.queue
      )

    transcript_focus =
      build_transcript_focus(ctx, agent_ui, panel, session, pending_question_model)

    preview? = ephemeral_preview?(ctx, conversation)
    wire_lifecycle = if preview?, do: :conversation, else: presentation
    wire_headline = if preview?, do: "", else: lifecycle_headline(lifecycle)

    wire_note =
      if preview?,
        do: "",
        else: draft_note(lifecycle, visible_rows, ctx.intent.frame.editing_model)

    wire_status = if preview?, do: :idle, else: status

    wire_pill =
      if preview?,
        do: preview_pill_label(ctx, conversation),
        else: model_pill(model_name(agent_ui, status), agent_ui, panel)

    wire_hints =
      if preview?,
        do: [{"↩", "Open session"}, {"q", "Close"}],
        else: composer_hints(ctx, panel, stop_target != nil, continue_target != nil)

    wire_working_folder =
      if preview?, do: nil, else: ctx.intent.frame.conversation_working_folder

    %AgentChat{
      visible?: true,
      title: ctx.intent.frame.conversation_title,
      working_folder: wire_working_folder,
      pane_label: pane_label,
      pane_target: pane_target,
      session_started_at_unix_ms: session_start(pane_label, agent_ui.connection, session),
      reply_review_key: reply_review_key(ctx, session),
      context_usage: context_usage(panel),
      model_routing: model_routing(ctx, agent_ui, panel, preview?),
      lifecycle: wire_lifecycle,
      lifecycle_headline: wire_headline,
      draft_note: wire_note,
      status: wire_status,
      model_name: model_name(agent_ui, status),
      model_pill: wire_pill,
      thinking_level: panel.thinking_level,
      thinking_options:
        Enum.map(panel.thinking_options, &{&1, ThinkingLevelSource.display_name(&1)}),
      pending_model_change: pending_model_change(agent_ui),
      prompt: prompt_text,
      prompt_line_count: length(projection.lines),
      prompt_cursor_line: cursor_line,
      prompt_cursor_col: cursor_col,
      prompt_vim_mode: ctx.workspace.editing.mode,
      prompt_visible_rows: visible_rows,
      prompt_presentation: submission_generation(ctx.prompt),
      draft_attachment_count: attachment_count(agent_ui.draft_save),
      draft_attachment_offer: DraftSave.attachment_offer(agent_ui.draft_save),
      draft_attachment_items: draft_attachment_items(agent_ui.draft_save),
      pending_question: pending_question_model,
      stop_target: stop_target,
      stop_key_hint: if(stop_target, do: ctx.intent.frame.agent_stop_key_hint),
      stopping?: not preview? and stop_target != nil and ctx.intent.frame.agent_stopping?,
      transcript_focus: transcript_focus,
      continue_target: continue_target,
      send_error_recovery: if(preview?, do: nil, else: send_error_recovery),
      queue_target: queue_target(shell_agent.queue_target, agent_ui.draft_save, session),
      prompt_completion: build_prompt_completion(panel),
      input_focused: composer_focused?(ctx, panel),
      composer_hints: wire_hints,
      resident_messages: resident_messages,
      message_images: extract_message_images(resident_messages),
      resident_truncated?: resident_truncated?,
      resident_version: resident_version,
      transcript_epoch: transcript_epoch
    }
  end

  @spec extract_message_images([AgentChat.message()]) ::
          [{pos_integer(), [AgentChat.message_image()]}]
  defp extract_message_images(messages) do
    for message <- messages,
        {id, body} <- [unwrap_message(message)],
        is_integer(id) and id > 0,
        images = user_message_images(body),
        images != [],
        do: {id, images}
  end

  @spec unwrap_message(AgentChat.message()) :: {non_neg_integer(), AgentChat.message_body()}
  defp unwrap_message({id, body, _presentation}) when is_integer(id), do: {id, body}
  defp unwrap_message({id, body}) when is_integer(id), do: {id, body}
  defp unwrap_message(body), do: {0, body}

  @spec user_message_images(AgentChat.message_body()) :: [AgentChat.message_image()]
  defp user_message_images({:user, _text, attachments}) when is_list(attachments),
    do: to_render_images(attachments)

  defp user_message_images({:user, _text, attachments, :sent_now}) when is_list(attachments),
    do: to_render_images(attachments)

  defp user_message_images(_body), do: []

  @spec to_render_images([map()]) :: [AgentChat.message_image()]
  defp to_render_images(attachments) do
    for att <- attachments,
        is_map(att),
        is_binary(att[:label]),
        is_binary(att[:media_type]) do
      available? = Map.get(att, :available?, true) == true

      %{
        start_byte: Map.get(att, :start_byte, 0),
        end_byte: Map.get(att, :end_byte, 0),
        label: att.label,
        filename: Path.basename(Map.get(att, :filename, "image")),
        media_type: att.media_type,
        byte_size: Map.get(att, :byte_size, Map.get(att, :size_kb, 0) * 1024),
        sha256: if(available?, do: Map.get(att, :sha256, ""), else: ""),
        available?: available?
      }
    end
  end

  defp remote_notice(%{activation: {:failed, reason}} = remote),
    do:
      {"Remote conversation disconnected",
       "Could not connect to session #{remote.session_id} on #{remote.server_name}. #{reason}",
       "Connect"}

  defp remote_notice(%{activation: :idle, endpoint: nil} = remote),
    do:
      {"Remote conversation disconnected",
       "Check where to open session #{remote.session_id} on #{remote.server_name}.",
       "Choose destination"}

  defp remote_notice(%{activation: :idle} = remote),
    do:
      {"Remote conversation disconnected",
       "#{remote.server_name} · #{remote.endpoint} · Session #{remote.session_id}", "Connect"}

  defp remote_notice(remote),
    do: {"Connecting to #{remote.server_name}", "Session #{remote.session_id}", "Cancel"}

  @spec ephemeral_preview?(Context.t(), {:chat, String.t() | nil} | nil) :: boolean()
  defp ephemeral_preview?(
         %Context{
           workspace: %{agent_ui: %{chat_lifecycle: :unavailable}},
           intent: %{frame: %{shell_state: shell_state}}
         },
         {:chat, id}
       )
       when is_binary(id) do
    sidebar = TraditionalState.sessions_sidebar(shell_state)
    MapSet.member?(sidebar.ephemeral_peeks, id)
  end

  defp ephemeral_preview?(_ctx, _conversation), do: false

  @spec preview_pill_label(Context.t(), {:chat, String.t() | nil} | nil) :: String.t()
  defp preview_pill_label(
         %Context{intent: %{frame: %{shell_state: shell_state}}},
         {:chat, id}
       )
       when is_binary(id) do
    sidebar = TraditionalState.sessions_sidebar(shell_state)

    cond do
      String.starts_with?(id, "remote-peek:") ->
        "Remote · ↩ to attach"

      sidebar.peeking_session_id == id and is_binary(sidebar.peeking_project) and
          sidebar.peeking_project != "" ->
        "Read-only · #{sidebar.peeking_project}"

      true ->
        "Preview · ↩ to open"
    end
  end

  defp preview_pill_label(_ctx, _conversation), do: "Preview · ↩ to open"

  @spec session_start(AgentChat.pane_label(), term(), pid() | nil) :: non_neg_integer() | nil
  defp session_start(label, %{target: %{session: session}, created_at: %DateTime{} = at}, session)
       when label != nil and is_pid(session),
       do: DateTime.to_unix(at, :millisecond)

  defp session_start(_pane_label, _connection, _session), do: nil

  @spec reply_review_key(Context.t(), pid() | nil) :: String.t() | nil
  defp reply_review_key(_ctx, nil), do: nil

  defp reply_review_key(%Context{intent: %{frame: frame}}, _session) do
    AgentScope.reply_review_key_hint(
      Minga.Keymap.leader_trie(frame.keymap_server),
      frame.editing_model,
      Minga.Config.get(:space_leader)
    )
  end

  @spec session_details_key_hint(Context.t()) :: String.t()
  defp session_details_key_hint(%Context{intent: %{frame: frame}}) do
    AgentScope.session_details_key_hint(
      Minga.Keymap.leader_trie(frame.keymap_server),
      frame.editing_model,
      Minga.Config.get(:space_leader)
    ) || "/usage"
  end

  @spec model_routing(Context.t(), UIState.t(), Panel.t(), boolean()) ::
          AgentChat.model_routing() | nil
  defp model_routing(_ctx, _agent_ui, _panel, true), do: nil

  defp model_routing(%Context{} = ctx, %UIState{} = agent_ui, %Panel{} = panel, false) do
    pressure_percent = context_pressure_percent(panel)
    pressure_high? = is_integer(pressure_percent) and pressure_percent >= 75
    hint = session_details_key_hint(ctx)

    case agent_ui.connection do
      %ConnectionSnapshot{model_selection: %ModelSelection{} = selection} ->
        %{
          route_label: ModelSelection.route_label(selection),
          credential_profile: ModelSelection.credential_profile(selection),
          capabilities_label: ModelSelection.capabilities_label(selection),
          context_pressure_percent: pressure_percent,
          context_pressure_high?: pressure_high?,
          session_details_hint: hint
        }

      %ConnectionSnapshot{provider_phase: :running, provider_id: provider_id} = snapshot
      when is_binary(provider_id) and provider_id != "native" ->
        provider_label = snapshot.provider_display_name || provider_id

        capabilities_label =
          if snapshot.provider_images? do
            "Tools · Vision/Images"
          else
            "Tools · No images"
          end

        %{
          route_label: "Extension (#{provider_label})",
          credential_profile: "Extension-managed",
          capabilities_label: capabilities_label,
          context_pressure_percent: pressure_percent,
          context_pressure_high?: pressure_high?,
          session_details_hint: hint
        }

      _other ->
        if panel.context_estimate > 0 do
          %{
            route_label: if(panel.provider_name != "", do: panel.provider_name, else: "Default"),
            credential_profile: readiness_label(panel.credential_readiness),
            capabilities_label: "Unavailable",
            context_pressure_percent: pressure_percent,
            context_pressure_high?: pressure_high?,
            session_details_hint: hint
          }
        else
          nil
        end
    end
  end

  @spec context_pressure_percent(Panel.t()) :: non_neg_integer() | nil
  defp context_pressure_percent(%Panel{context_estimate: tokens, context_window: window})
       when is_integer(window) and window > 0 and is_integer(tokens) and tokens >= 0 do
    min(div(tokens * 100, window), 100)
  end

  defp context_pressure_percent(_panel), do: nil

  @spec readiness_label(MingaAgent.Credentials.readiness()) :: String.t()
  defp readiness_label(:configured), do: "Configured"
  defp readiness_label(:checking), do: "Checking credentials"
  defp readiness_label(:unconfigured), do: "Unconfigured"

  # How full the context is: the short label the chat shows and the detail that separates the
  # provider-reported tokens from the estimated ones. An unknown window stays unknown.
  @spec context_usage(Panel.t()) :: AgentChat.context_usage() | nil
  defp context_usage(%{context_estimate: 0}), do: nil

  defp context_usage(%{
         context_estimate: tokens,
         context_reported: reported,
         context_window: window
       }) do
    estimated = tokens - (reported || 0)
    total = if(is_nil(reported), do: "~", else: "") <> compact_tokens(tokens)

    label =
      case window do
        nil -> total <> " context · limit unknown"
        window -> "#{total} / #{compact_tokens(window)} context · #{div(tokens * 100, window)}%"
      end

    parts =
      case reported do
        nil ->
          "#{delimit(tokens)} estimated tokens"

        reported ->
          "#{delimit(reported)} reported by the provider + #{delimit(estimated)} estimated tokens"
      end

    detail =
      case window do
        nil -> parts <> "; this model's context limit is unknown"
        window -> parts <> " of a #{delimit(window)}-token window"
      end

    {label, detail}
  end

  @spec compact_tokens(non_neg_integer()) :: String.t()
  defp compact_tokens(n) when n >= 1_000_000, do: trim_decimal(n / 1_000_000) <> "M"
  defp compact_tokens(n) when n >= 1_000, do: trim_decimal(n / 1_000) <> "k"
  defp compact_tokens(n), do: Integer.to_string(n)

  @spec trim_decimal(float()) :: String.t()
  defp trim_decimal(value) when value >= 10, do: Integer.to_string(trunc(value))

  defp trim_decimal(value) do
    rounded = Float.floor(value * 10) / 10

    if rounded == trunc(rounded),
      do: Integer.to_string(trunc(rounded)),
      else: Float.to_string(rounded)
  end

  @spec delimit(non_neg_integer()) :: String.t()
  defp delimit(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  # The resident root was admitted with this attempt's intent. Enumerating its
  # selected suffix is the still-unmigrated adapter boundary; no body is
  # converted or sized here.
  @spec resident_transcript(Context.t()) ::
          {[AgentChat.message()], boolean(), non_neg_integer(), term()}
  defp resident_transcript(%Context{workspace: %{agent_transcript: %AgentChatResident{} = root}}) do
    {messages, truncated?} = AgentChatResident.resident_messages(root)
    {messages, truncated?, root.epoch, {root.identity, root.content_version}}
  end

  defp resident_transcript(%Context{}), do: {[], false, 0, nil}

  @doc """
  Admits one Editor transcript update into the renderer-local resident root.

  Runs at renderer admission, in mailbox order, before frames are coalesced. Decorations come from the same intent: the displayed Session's pending approval, the retained-output scope and the registry footer. Only changed entries and exactly affected decorated rows are derived and sized.
  """
  @spec admit(AgentChatResident.t() | nil, TranscriptUpdate.t() | nil, Intent.t()) ::
          AgentChatResident.admission()
  def admit(root, nil, %Intent{}), do: {:ok, root}

  def admit(root, update, %Intent{} = intent) do
    AgentChatResident.admit(root, update, resident_context(update_identity(update), intent))
  end

  @doc "Admits the child transcript without inheriting the parent's approvals, output offers, or footer."
  @spec admit_peek(AgentChatResident.t() | nil, TranscriptUpdate.t() | nil) ::
          {:ok, AgentChatResident.t() | nil} | {:reseed, AgentChatResident.t() | nil}
  def admit_peek(_root, nil), do: {:ok, nil}

  def admit_peek(root, update) do
    AgentChatResident.admit(root, update, %{
      scope: nil,
      approval: nil,
      footer: [],
      max_bytes: Minga.Config.get(:agent_transcript_resident_max_bytes),
      derive: fn item, _decoration -> derive_message(item, nil, nil) end,
      measure: &measure_entry/1,
      tool_id: &item_tool_id/1,
      decoratable?: &running_tool?/1
    })
  end

  @spec update_identity(TranscriptUpdate.t()) :: TranscriptUpdate.identity()
  defp update_identity(update), do: elem(update, 1)

  @spec resident_context(TranscriptUpdate.identity(), Intent.t()) :: AgentChatResident.context()
  defp resident_context(identity, %Intent{} = intent) do
    agent_ui = intent.workspace.agent_ui

    stop_key =
      case intent.frame.capabilities.platform do
        :macos -> DefaultKeys.platform_key(:agent_abort)
        :gtk4 when intent.frame.editing_model == :cua -> AgentScope.cua_stop_hint()
        _other -> nil
      end

    shell_state = intent.frame.shell_state
    session = transcript_session(agent_ui)
    approval = pending_approval(shell_pending_approval(shell_state), session)
    scope = retained_scope(agent_ui.connection, session, identity)
    source_scope = source_scope(intent.frame.transcript_source_scope, scope)

    %{
      scope: {scope, source_scope, stop_key},
      approval: approval_target(approval, approval_key_hint(intent, agent_ui.panel)),
      footer: resident_footer(identity, session, intent.frame.transcript_enrichments),
      max_bytes: Minga.Config.get(:agent_transcript_resident_max_bytes),
      derive: fn item, decoration ->
        derive_message(item, decoration, {scope, source_scope, stop_key})
      end,
      measure: &measure_entry/1,
      tool_id: &item_tool_id/1,
      decoratable?: &running_tool?/1
    }
  end

  # The codec rejects out-of-range fields instead of truncating them. Showing a
  # bounded notice under the same message ID keeps admission total, so Editor
  # and renderer bases stay aligned and no other presentation is shown.
  @spec measure_entry(AgentChat.message()) ::
          {:ok, pos_integer()} | {:fallback, AgentChat.message(), pos_integer(), atom()}
  defp measure_entry(message) do
    {:ok, AgentChatMessageCodec.resident_entry_size(message)}
  rescue
    error in [EncodingError, Minga.Protocol.EncodingError] ->
      fallback =
        {AgentChatMessageCodec.message_id(message),
         {:system, "Message too large to display", :error}}

      {:fallback, fallback, AgentChatMessageCodec.resident_entry_size(fallback), error.field}
  end

  # A missing composer or a non-conversation lifecycle presents no Session
  # controls, matching the composer-unavailable chat model.
  @spec transcript_session(UIState.t()) :: pid() | nil
  defp transcript_session(%UIState{panel: %Panel{prompt_buffer: nil}}), do: nil
  defp transcript_session(%UIState{chat_lifecycle: {:conversation, session}}), do: session
  defp transcript_session(%UIState{}), do: nil

  @spec shell_pending_approval(term()) :: PendingApproval.t() | nil
  defp shell_pending_approval(%TraditionalState{} = shell_state),
    do: TraditionalState.agent(shell_state).pending_approval

  defp shell_pending_approval(_shell_state), do: nil

  # The hint is part of the decoration, so moving focus into or out of the composer re-derives
  # exactly the card's row.
  @spec approval_target(approval() | nil, {String.t(), String.t()} | nil) ::
          {String.t(), approval_card()} | nil
  defp approval_target(
         %PublicApproval{target: %ApprovalTarget{tool_call_id: id}} = approval,
         key_hint
       ),
       do: {id, {approval, key_hint}}

  defp approval_target(nil, _key_hint), do: nil

  # The card's keys answer exactly when `MingaEditor.Input.ToolApproval` takes them: while the
  # composer is not focused. While it is, the card says how to leave it instead, counting an open
  # completion popup and an overlay that holds the keys above it, since each takes an esc first.
  @spec approval_key_hint(Intent.t(), Panel.t()) :: {String.t(), String.t()} | nil
  defp approval_key_hint(%Intent{} = intent, %Panel{input_focused: true} = panel) do
    closers =
      Enum.count(
        [panel.mention_completion != nil, overlay_over_composer?(intent.frame.focus_owner)],
        & &1
      )

    AgentScope.approval_key_hint(
      composer_focus(intent.frame.editing_model, intent.workspace.editing.mode),
      closers
    )
  end

  defp approval_key_hint(%Intent{}, %Panel{}), do: nil

  # An overlay that holds the keys above the composer and closes on one esc of its own, keeping the
  # composer focused and its mode: a picker (`:picker_cancel`) or Insert completion, which stays in
  # Insert. Overlays that come with their own editing mode, such as `:` command completion or `/`
  # search, are already counted by `composer_focus/2`, and the others are not counted unproven.
  @overlay_surfaces [:picker, :completion]

  @spec overlay_over_composer?(term()) :: boolean()
  defp overlay_over_composer?(%{surface: surface}), do: surface in @overlay_surfaces
  defp overlay_over_composer?(_focus_owner), do: false

  # Without a presentation or a Session there is no transcript, so no footer.
  @spec resident_footer(TranscriptUpdate.identity(), pid() | nil, [AgentChat.message()]) ::
          [AgentChat.message()]
  defp resident_footer(nil, nil, _enrichments), do: []
  defp resident_footer(_identity, _session, enrichments), do: enrichments

  @spec item_tool_id(TranscriptProjection.Index.display_item()) :: String.t() | nil
  defp item_tool_id({:annotated, item, _details}), do: item_tool_id(item)
  defp item_tool_id({_id, {:tool_call, %ToolCall{id: id}}, _style}), do: id
  defp item_tool_id(_item), do: nil

  @spec running_tool?(TranscriptProjection.Index.display_item()) :: boolean()
  defp running_tool?({:annotated, item, _details}), do: running_tool?(item)
  defp running_tool?({_id, {:tool_call, %ToolCall{status: :running}}, _style}), do: true
  defp running_tool?(_item), do: false

  @spec chat_presentation(UIState.chat_lifecycle(), AgentScope.start_remedy_focus()) ::
          {AgentChat.lifecycle(), pid() | nil}
  defp chat_presentation({:conversation, session}, _focus), do: {:conversation, session}

  defp chat_presentation({:failed, %StartFailure{message: message, remedy: remedy}}, focus),
    do: {{:failed, message, start_remedy(remedy, focus)}, nil}

  defp chat_presentation(lifecycle, _focus) when lifecycle in [:starting, :unavailable],
    do: {lifecycle, nil}

  # A failed lifecycle uses its StartFailure's headline.
  @spec lifecycle_headline(UIState.chat_lifecycle()) :: String.t()
  defp lifecycle_headline({:conversation, _session}), do: ""
  defp lifecycle_headline(:starting), do: "Starting Agent"
  defp lifecycle_headline({:failed, %StartFailure{headline: headline}}), do: headline
  defp lifecycle_headline(:unavailable), do: "No active Agent session"

  # The draft survives a failed or missing session; say so only where a
  # composer is shown, and name the new-session key only when one is bound for
  # this editing model.
  @spec draft_note(UIState.chat_lifecycle(), non_neg_integer(), atom()) :: String.t()
  defp draft_note({:failed, _failure}, visible_rows, editing_model) when visible_rows > 0,
    do: saved_draft_note(editing_model)

  defp draft_note(:unavailable, visible_rows, editing_model) when visible_rows > 0,
    do: saved_draft_note(editing_model)

  defp draft_note(_lifecycle, _visible_rows, _editing_model), do: ""

  @spec saved_draft_note(atom()) :: String.t()
  defp saved_draft_note(editing_model) do
    case new_session_key_hint(editing_model) do
      nil -> "Your draft is saved."
      key -> "Your draft is saved. #{key} starts a new session."
    end
  end

  @spec new_session_key_hint(atom()) :: String.t() | nil
  defp new_session_key_hint(editing_model) do
    AgentScope.new_session_key_hint(
      Minga.Keymap.leader_trie(),
      editing_model,
      Minga.Config.get(:space_leader)
    )
  end

  # Key dispatch resolves CUA keys through one trie, a focused Vim composer's
  # keys through the prompt (Enter runs the remedy, from Insert too while Enter
  # sends), and other Vim keys through chat navigation (`r` runs it), so the hint
  # follows the same facts.
  @spec remedy_focus(MingaEditor.RenderPipeline.FrameIntent.t(), atom(), UIState.t()) ::
          AgentScope.start_remedy_focus()
  defp remedy_focus(%{editing_model: :cua}, _mode, _ui), do: :cua

  defp remedy_focus(
         %{chat_enter_sends: false},
         :insert,
         %UIState{panel: %Panel{input_focused: true}}
       ),
       do: :composer_insert

  defp remedy_focus(_frame, _mode, %UIState{panel: %Panel{input_focused: true}}), do: :composer
  defp remedy_focus(_frame, _mode, %UIState{}), do: :chat

  # The label and key hint come from the BEAM so no frontend authors remedy copy;
  # the hint is the key the Agent scope binds at the current focus.
  @spec start_remedy(StartFailure.remedy() | nil, AgentScope.start_remedy_focus()) ::
          StartRemedy.t() | nil
  defp start_remedy(nil, _focus), do: nil

  defp start_remedy({:new_session, _request}, focus),
    do: start_remedy(:retry, "Start new session", focus)

  defp start_remedy({:retry, _target}, focus), do: start_remedy(:retry, "Retry", focus)

  defp start_remedy(:set_up_provider, focus),
    do: start_remedy(:set_up_provider, "Set up provider", focus)

  @spec start_remedy(StartRemedy.kind(), String.t(), AgentScope.start_remedy_focus()) ::
          StartRemedy.t()
  defp start_remedy(kind, label, focus),
    do: %StartRemedy{kind: kind, label: label, key_hint: AgentScope.start_remedy_key_hint(focus)}

  @spec chat_status(term(), UIState.t(), AgentChat.lifecycle(), {:chat, String.t() | nil} | nil) ::
          atom()
  defp chat_status(shell, ui, :conversation, {:chat, id}) when is_binary(id),
    do: WorkspaceStatus.live_status(TraditionalState.agent(shell), ui)

  defp chat_status(_shell, _ui, {:failed, _reason, _remedy}, _conversation), do: :needs_you
  defp chat_status(_shell, _ui, _unavailable, _conversation), do: :idle

  # A running or stopped turn may not have reported a model identity. Preserve
  # known names and explicit resolver problems without claiming discovery.
  @spec model_name(UIState.t(), atom()) :: String.t()
  defp model_name(ui, status) when status in [:thinking, :tool_executing, :stopped] do
    if UIState.model_resolving?(ui), do: "Model unknown", else: UIState.model_label(ui)
  end

  defp model_name(ui, _status), do: UIState.model_label(ui)

  # The pill reads the model in use and the level it runs at; a model with no thinking levels shows its name alone.
  # Without a resolved model it shows the label the chat has ("Starting…", an extension's model).
  @spec model_pill(String.t(), UIState.t(), Panel.t()) :: String.t()
  defp model_pill(label, ui, panel) do
    level = if panel.thinking_options == [], do: nil, else: panel.thinking_level

    name =
      case UIState.model_selection(ui) do
        %MingaAgent.ModelSelection{route: route} -> route.display_name
        nil -> label |> String.split(":", parts: 2) |> List.last()
      end

    ModelChoices.pill_label(name, level)
  end

  # A model or thinking change made during a turn waits for the next model request, so the header
  # keeps showing what is in use and says what comes next.
  @spec pending_model_change(UIState.t()) :: String.t() | nil
  defp pending_model_change(ui) do
    case UIState.queued_model_selection(ui) do
      nil -> queued_provider_thinking(ui)
      queued -> "Next request: " <> next_request_label(UIState.model_selection(ui), queued)
    end
  end

  # An extension model's level picked during a turn, which its provider is told at the next request.
  @spec queued_provider_thinking(UIState.t()) :: String.t() | nil
  defp queued_provider_thinking(%{connection: %{provider_queued_thinking_level: level}})
       when is_binary(level),
       do: "Next request: thinking " <> level

  defp queued_provider_thinking(_ui), do: nil

  @spec next_request_label(MingaAgent.ModelSelection.t() | nil, MingaAgent.ModelSelection.t()) ::
          String.t()
  defp next_request_label(current, queued) do
    thinking = "thinking " <> queued.policy.reasoning.effort

    if current && current.route == queued.route,
      do: thinking,
      else: queued.route.display_name <> " · " <> thinking
  end

  # The composer has the keys only while it is focused and nothing (a picker, an
  # overlay) holds them above it.
  @spec composer_focused?(Context.t(), Panel.t()) :: boolean()
  defp composer_focused?(ctx, panel) do
    ctx.workspace.keymap_scope != :subagent_peek and panel.input_focused and
      ctx.intent.frame.focus_owner.responder == :editor_view and
      ctx.intent.frame.focus_owner.surface == :agent
  end

  @spec question_focused?(Context.t(), Panel.t()) :: boolean()
  defp question_focused?(ctx, panel) do
    ctx.workspace.keymap_scope == :agent and not panel.input_focused and
      ctx.intent.frame.focus_owner.responder == :editor_view and
      ctx.intent.frame.focus_owner.surface == :agent
  end

  # Keeps focus blue exclusive: suppresses the focus target while another surface or card owns keys.
  # Still allows transcript focus during an active conversation search (`/` prompt) so incremental
  # matches highlight and scroll in view as the user types. Still carries rail_toggle_* and scroll_*
  # when their generations are nonzero.
  @spec build_transcript_focus(
          Context.t(),
          UIState.t(),
          Panel.t(),
          pid() | nil,
          Minga.RenderModel.UI.QuestionCard.t() | nil
        ) :: AgentChat.transcript_focus() | nil
  defp build_transcript_focus(ctx, agent_ui, panel, session, pending_question_model) do
    focus_allowed? =
      transcript_focus_allowed?(ctx, agent_ui, panel, session, pending_question_model)

    {entry_id, block_index} =
      case {focus_allowed?, panel.focused_transcript_item} do
        {true, {id, idx}} when is_integer(id) and id > 0 and is_integer(idx) -> {id, idx}
        _suppressed -> {0, -1}
      end

    if entry_id > 0 or panel.rail_toggle_gen > 0 or panel.scroll_gen > 0 do
      %{
        focused_entry_id: entry_id,
        focused_block_index: block_index,
        rail_toggle_entry_id: panel.rail_toggle_entry_id,
        rail_toggle_gen: panel.rail_toggle_gen,
        scroll_cmd: panel.scroll_cmd,
        scroll_gen: panel.scroll_gen
      }
    end
  end

  @spec transcript_focus_allowed?(
          Context.t(),
          UIState.t(),
          Panel.t(),
          pid() | nil,
          Minga.RenderModel.UI.QuestionCard.t() | nil
        ) :: boolean()
  defp transcript_focus_allowed?(ctx, agent_ui, panel, session, pending_question_model) do
    approval_waiting? =
      pending_approval(shell_pending_approval(ctx.intent.frame.shell_state), session) != nil

    (question_focused?(ctx, panel) or search_focus_allowed?(ctx, agent_ui, panel)) and
      pending_question_model == nil and
      not QueueSurface.focused?(agent_ui.queue) and
      not approval_waiting?
  end

  @spec search_focus_allowed?(Context.t(), UIState.t(), Panel.t()) :: boolean()
  defp search_focus_allowed?(ctx, agent_ui, panel) do
    ctx.workspace.keymap_scope == :agent and not panel.input_focused and
      ctx.intent.frame.focus_owner.responder == :editor_view and
      ctx.intent.frame.focus_owner.surface == :search and
      UIState.searching?(agent_ui)
  end

  # The focused composer's key hints come from the Agent scope, which binds the
  # keys they name; a composer without the keys shows none. While the completion
  # popup is open they are the popup's keys, from `MentionCompletion.key_hints/1`.
  @spec composer_hints(Context.t(), Panel.t(), boolean(), boolean()) :: [
          AgentChat.composer_hint()
        ]
  defp composer_hints(ctx, panel, stoppable?, continuable?) do
    cond do
      not composer_focused?(ctx, panel) ->
        []

      # An open completion popup takes ↑↓, Tab, ↩ and esc, so the border names its keys instead.
      panel.mention_completion != nil ->
        MentionCompletion.key_hints(panel.mention_completion)

      true ->
        focused_composer_hints(ctx, stoppable?, continuable?) ++
          unresolved_mention_hints(ctx, panel)
    end
  end

  @spec unresolved_mention_hints(Context.t(), Panel.t()) :: [AgentChat.composer_hint()]
  defp unresolved_mention_hints(ctx, %Panel{mention_statuses: statuses}) do
    full_text = Enum.join(ctx.prompt.projection.lines, "\n")

    if :binary.match(full_text, "@") == :nomatch do
      []
    else
      unresolved =
        full_text
        |> MingaAgent.FileMention.extract_mentions(include_unclosed: true)
        |> Enum.filter(fn %{path: path} ->
          norm = trim_leading_dot_slash(path)
          Map.get(statuses, norm) == :invalid
        end)

      case unresolved do
        [] -> []
        [%{path: path}] -> [{"@#{path}", "not in catalog, checked on send"}]
        many -> [{"#{length(many)} unindexed", "checked on send"}]
      end
    end
  end

  @spec trim_leading_dot_slash(String.t()) :: String.t()
  defp trim_leading_dot_slash("./" <> rest), do: trim_leading_dot_slash(rest)
  defp trim_leading_dot_slash(path), do: path

  # Stop is hinted exactly when this conversation has a turn to stop: the stop
  # target is what the stop command acts on, so the hint cannot name a key that
  # does nothing. It covers a turn that waits for an approval, a turn in plan
  # mode and a turn that reported an error and is still running, none of which
  # the runtime status reports as working.
  @spec focused_composer_hints(Context.t(), boolean(), boolean()) :: [
          AgentChat.composer_hint()
        ]
  defp focused_composer_hints(ctx, stoppable?, continuable?) do
    AgentScope.composer_key_hints(
      composer_focus(ctx.intent.frame.editing_model, ctx.workspace.editing.mode),
      native_gui: ctx.intent.frame.capabilities.platform == :macos,
      busy: busy?(ctx.intent.frame.shell_state),
      sends_queued: sends_queued?(ctx),
      enter_sends: ctx.intent.frame.chat_enter_sends,
      ctrl_enter: ctx.intent.frame.ctrl_enter,
      working: stoppable?,
      stopped: continuable?,
      remedy: UIState.start_remedy(ctx.workspace.agent_ui) != nil
    )
  end

  # ↩ queues exactly while the send command would queue (`MingaEditor.Commands.Agent.scope_send_or_queue/1`).
  @spec busy?(term()) :: boolean()
  defp busy?(shell_state),
    do: AgentState.composer_working?(TraditionalState.agent(shell_state))

  # A second ↩ on an empty draft sends the first queued message now (QueueWorkflow.send_first_now/1).
  @spec sends_queued?(Context.t()) :: boolean()
  defp sends_queued?(ctx) do
    ctx.prompt.projection.lines |> Enum.join() |> String.trim() == "" and
      QueueSurface.first_waiting(ctx.workspace.agent_ui.queue) != nil
  end

  @spec composer_focus(atom(), atom()) :: AgentScope.composer_focus()
  defp composer_focus(:cua, _mode), do: :cua
  defp composer_focus(_vim, :insert), do: :insert
  defp composer_focus(_vim, :normal), do: :normal
  defp composer_focus(_vim, _mode), do: :other_mode

  @spec submission_generation(PromptFrame.t()) :: pos_integer() | nil
  defp submission_generation(%PromptFrame{
         presentation: %{
           identity: {:prompt, {_, _, _}, _, _, _},
           presentation_id: generation
         }
       }),
       do: generation

  defp submission_generation(%PromptFrame{}), do: nil

  @spec attachment_count(DraftSave.t() | nil) :: non_neg_integer()
  defp attachment_count(%DraftSave{attachments: attachments}), do: length(attachments)
  defp attachment_count(nil), do: 0

  @spec draft_attachment_items(DraftSave.t() | nil) :: [AgentChat.draft_attachment_item()]
  defp draft_attachment_items(%DraftSave{attachments: attachments}) do
    attachments
    |> Enum.take(255)
    |> Enum.with_index(1)
    |> Enum.flat_map(fn
      {{kind, _source, label, _revision,
        {:snapshot, %MingaAgent.Tool.Output.Reference{bytes: bytes}}}, row_id}
      when kind in [:selection, :buffer, :file, :diagnostics] ->
        [%{row_id: row_id, kind: kind, label: label, byte_size: bytes}]

      _other ->
        []
    end)
  end

  defp draft_attachment_items(nil), do: []

  @spec pending_approval(PendingApproval.t() | nil, pid() | nil) :: PublicApproval.t() | nil
  defp pending_approval(%PendingApproval{session_pid: session, approval: approval}, session),
    do: approval

  defp pending_approval(_approval, _session), do: nil

  @spec pending_question(
          PendingQuestion.t() | nil,
          pid() | nil,
          boolean(),
          MingaEditor.Agent.QueueSurface.t()
        ) ::
          Minga.RenderModel.UI.QuestionCard.t() | nil
  defp pending_question(%PendingQuestion{session: session} = pending, session, focused, queue) do
    card = PendingQuestion.card(pending, focused)
    target = pending.target

    case queue.contents do
      %{queued_during_question: ^target} ->
        %{card | queue_note: "Queued until you answer Minga's question"}

      _ ->
        card
    end
  end

  defp pending_question(_question, _session, _focused, _queue), do: nil

  @spec bound_turn({pid(), {String.t(), String.t()}} | nil, pid() | nil) ::
          {String.t(), String.t()} | nil
  defp bound_turn({session, target}, session), do: target
  defp bound_turn(_target, _session), do: nil

  @spec bound_send_error_recovery(
          {pid(), AgentChat.SendErrorRecovery.t()} | nil,
          pid() | nil
        ) :: AgentChat.SendErrorRecovery.t() | nil
  defp bound_send_error_recovery({session, recovery}, session) when is_pid(session), do: recovery
  defp bound_send_error_recovery(_other, _session), do: nil

  @spec queue_target(
          {pid(), MingaAgent.Session.queue_target()} | nil,
          DraftSave.t() | nil,
          pid() | nil
        ) :: MingaAgent.Session.queue_target() | nil
  defp queue_target(
         {session, {record, _, _} = target},
         %DraftSave{target: {session, record}},
         session
       ),
       do: target

  defp queue_target(_target, _save, _session), do: nil

  @spec retained_scope(term(), pid() | nil, reference() | nil) ::
          RetainedOutputTarget.scope() | nil
  defp retained_scope(
         %{target: %{session: session, session_id: id, epoch: epoch}},
         session,
         generation
       )
       when is_pid(session) and is_reference(generation),
       do: {id, epoch, generation}

  defp retained_scope(_connection, _session, _generation), do: nil

  @spec source_scope(TranscriptSourceTarget.scope() | nil, RetainedOutputTarget.scope() | nil) ::
          TranscriptSourceTarget.scope() | nil
  defp source_scope({scope, _project} = source, scope), do: source
  defp source_scope(_source, _scope), do: nil

  @spec build_prompt_completion(MingaEditor.Agent.UIState.Panel.t()) :: PromptCompletion.t() | nil
  defp build_prompt_completion(%{mention_completion: %{candidates: candidates} = comp})
       when is_list(candidates) and candidates != [] do
    {type, rows} = completion_rows(comp)

    # The BEAM keeps every candidate; the frontends get a moving window of at
    # most `PromptCompletion.max_rows/0` rows that keeps the selection in view.
    limit = PromptCompletion.max_rows()
    start = max(comp.selected - (limit - 1), 0)
    shown = Enum.slice(rows, start, limit)

    %PromptCompletion{
      type: type,
      candidates: shown,
      selected: comp.selected - start,
      anchor_line: comp.anchor_line,
      anchor_col: comp.anchor_col,
      note: more_note(Map.get(comp, :total, 0) - Enum.count(shown))
    }
  end

  # A bare `@` with no open, conversation or uncommitted files says how to go on.
  defp build_prompt_completion(%{mention_completion: %{index: _, prefix: ""} = comp}) do
    %PromptCompletion{
      type: :mention,
      anchor_line: comp.anchor_line,
      anchor_col: comp.anchor_col,
      note: "Type to search files"
    }
  end

  defp build_prompt_completion(_panel), do: nil

  @spec more_note(integer()) :: String.t()
  defp more_note(more) when more > 0, do: "+#{more} more"
  defp more_note(_none), do: ""

  # Slash rows insert `candidates` and show `slash_candidates` and `slash_presentation`, index for index.
  # A file row leads with the file name and follows with its directory.
  @spec completion_rows(map()) :: {:mention | :slash, [PromptCompletion.Candidate.t()]}
  defp completion_rows(%{slash_candidates: [_ | _] = labels, candidates: inserts} = comp) do
    shown = Map.get(comp, :slash_presentation, [])
    blank = %{tag: "", group: "", matches: []}

    rows =
      [inserts, labels, shown ++ List.duplicate(blank, length(inserts) - length(shown))]
      |> Enum.zip_with(fn [insert, {label, description}, extra] ->
        %PromptCompletion.Candidate{
          id: insert,
          name: label,
          detail: description,
          tag: extra.tag,
          group: extra.group,
          matches: shown_matches(extra.matches)
        }
      end)

    {:slash, rows}
  end

  defp completion_rows(%{candidates: paths} = comp),
    do:
      {:mention, Enum.map(paths, &mention_row(&1, MentionCompletion.tag(comp, &1), comp.prefix))}

  @spec mention_row(String.t(), MingaEditor.Agent.MentionRanking.tag(), String.t()) ::
          PromptCompletion.Candidate.t()
  defp mention_row(id, tag, query) do
    path = String.trim_trailing(id, "/")
    name = if path == id, do: Path.basename(path), else: Path.basename(path) <> "/"
    directory = Path.dirname(path)

    %PromptCompletion.Candidate{
      id: id,
      name: name,
      detail: if(directory == ".", do: "", else: directory),
      tag: tag_word(tag),
      matches: name |> MingaEditor.Agent.MentionRanking.name_matches(query) |> shown_matches()
    }
  end

  # The wire counts a row's matches in one byte; a query that long highlights only its start.
  @spec shown_matches([non_neg_integer()]) :: [non_neg_integer()]
  defp shown_matches(matches), do: Enum.take(matches, 255)

  @spec tag_word(MingaEditor.Agent.MentionRanking.tag()) :: String.t()
  defp tag_word(:open), do: "open"
  defp tag_word(:edited), do: "edited"
  defp tag_word(:changed), do: "M"
  defp tag_word(nil), do: ""

  @spec maybe_style_message(TranscriptProjection.Index.item(), approval_card() | nil) ::
          {pos_integer(), term()}
  defp maybe_style_message(
         {id, {:assistant, _text}, {:markdown_blocks, blocks}},
         _pending_approval
       ) do
    {id, {:assistant_markdown, blocks}}
  end

  defp maybe_style_message(
         {id, {:assistant, _text}, {:styled_lines, styled_lines}},
         _pending_approval
       ) do
    {id, {:styled_assistant, styled_lines}}
  end

  defp maybe_style_message({id, {:tool_call, tc} = msg, cache_entry}, pending_approval) do
    case maybe_inline_approval({id, msg}, pending_approval) do
      {^id, {:approval_tool_call, _tc, _approval}} = approval_message ->
        approval_message

      {^id, {:tool_call, _tc}} ->
        maybe_styled_tool_call(id, tc, cache_entry, msg)

      unchanged ->
        unchanged
    end
  end

  defp maybe_style_message({id, msg, _cache_entry}, _pending_approval), do: {id, msg}

  @spec maybe_styled_tool_call(pos_integer(), ToolCall.t(), term(), term()) ::
          {pos_integer(), term()}
  defp maybe_styled_tool_call(id, tc, {:styled_lines, styled_lines}, _fallback) do
    {id, {:styled_tool_call, tc, styled_lines}}
  end

  defp maybe_styled_tool_call(id, _tc, _cache_entry, fallback), do: {id, fallback}

  @spec maybe_inline_approval({pos_integer(), term()}, approval_card() | nil) ::
          {pos_integer(), term()}
  defp maybe_inline_approval(
         {id, {:tool_call, %ToolCall{status: :running} = tc}},
         {%PublicApproval{target: %ApprovalTarget{tool_call_id: tool_call_id}}, _key_hint} = card
       )
       when tc.id == tool_call_id do
    {id, {:approval_tool_call, tc, card}}
  end

  defp maybe_inline_approval({id, msg}, _pending_approval), do: {id, msg}

  # ── Agent-struct → core-view conversion ──
  #
  # Layer 1 reads MingaAgent and resolves every agent struct into the core
  # views the encoder serializes. After this pass the GUI encoder never sees a
  # MingaAgent struct.

  @typep action_context ::
           {RetainedOutputTarget.scope() | nil, TranscriptSourceTarget.scope() | nil,
            String.t() | nil}
           | nil
  @spec derive_message(
          TranscriptProjection.Index.display_item(),
          approval_card() | nil,
          action_context()
        ) :: AgentChat.message()
  defp derive_message({:annotated, item, details}, decoration, context) do
    item
    |> maybe_style_message(decoration)
    |> to_core_message(context)
    |> present_turn(details.occurred_at, details.reply_summary, details.turn_number)
  end

  defp derive_message(item, decoration, context) do
    item
    |> maybe_style_message(decoration)
    |> to_core_message(context)
    |> present_turn(nil, nil, nil)
  end

  @spec present_turn(
          {pos_integer(), AgentChat.message_body()},
          DateTime.t() | nil,
          map() | nil,
          pos_integer() | nil
        ) :: AgentChat.message()
  defp present_turn({id, body} = message, at, summary, turn_number) do
    timestamp = if at, do: Minga.Log.LocalTime.format(at, "%-I:%M %p")
    occurred_at_unix_ms = if at, do: DateTime.to_unix(at, :millisecond)
    footer = reply_footer(body, summary)

    if timestamp || occurred_at_unix_ms || footer || turn_number,
      do:
        {id, body,
         %{
           timestamp: timestamp,
           occurred_at_unix_ms: occurred_at_unix_ms,
           footer: footer,
           turn_number: turn_number
         }},
      else: message
  end

  @spec reply_footer(AgentChat.message_body(), map() | nil) :: AgentChat.reply_footer() | nil
  defp reply_footer(_body, %{files_changed: count, duration_ms: elapsed}) do
    label = if count == 1, do: "1 file changed", else: "#{count} files changed"
    seconds = max(div(elapsed + 500, 1_000), 1)

    duration =
      case {div(seconds, 60), rem(seconds, 60)} do
        {0, seconds} -> "#{seconds} s"
        {minutes, 0} -> "#{minutes} min"
        {minutes, seconds} -> "#{minutes} min #{seconds} s"
      end

    {:changed, label, duration}
  end

  defp reply_footer(_body, nil), do: nil

  @spec to_core_message({pos_integer(), term()}, action_context()) :: {pos_integer(), term()}
  defp to_core_message({id, {:tool_call, %ToolCall{} = tc}}, scope),
    do: {id, {:tool_call, tool_call_view(tc, scope, id)}}

  defp to_core_message(
         {id, {:styled_tool_call, %ToolCall{terminal_reason: :no_working_folder} = tc, _lines}},
         context
       ),
       do: to_core_message({id, {:tool_call, tc}}, context)

  defp to_core_message({id, {:styled_tool_call, %ToolCall{} = tc, styled_lines}}, scope),
    do: {id, {:styled_tool_call, tool_call_view(tc, scope, id), styled_lines}}

  defp to_core_message({id, body}, _scope), do: {id, to_core_body(body)}

  @spec to_core_body(term()) :: term()
  defp to_core_body({:assistant_markdown, blocks}), do: {:assistant_markdown, blocks}

  defp to_core_body({:approval_tool_call, %ToolCall{} = tc, card}),
    do: {:approval_tool_call, approval_view(tc, card)}

  defp to_core_body({:usage, %TurnUsage{} = usage}), do: {:usage, usage_view(usage)}

  defp to_core_body(body), do: body

  @spec tool_call_view(ToolCall.t(), action_context(), pos_integer()) :: ToolCallView.t()
  defp tool_call_view(%ToolCall{} = tc, context, id) do
    {scope, source_scope, stop_key} = context || {nil, nil, nil}
    preview = tool_call_preview(tc)
    status = tool_call_status(tc)
    partial_grep? = partial_grep_with_matches?(tc)
    source_link = TranscriptSourceTarget.offer(source_scope, id, tc)

    %ToolCallView{
      name: tc.name,
      summary: tool_call_summary(tc),
      step:
        if(source_link, do: ToolStep.completed_action(tc.name), else: tool_call_step(tc, status)),
      state: if(partial_grep?, do: :stopped, else: ToolStep.state(status)),
      result: if(partial_grep?, do: partial_grep_result(tc.result), else: tc.result),
      status: status,
      is_error: if(partial_grep?, do: false, else: tc.is_error),
      collapsed: if(partial_grep?, do: false, else: tc.collapsed),
      duration_ms: tc.duration_ms,
      started_at_unix_ms: if(status == :running, do: tc.started_at_unix_ms),
      stop_key: if(status == :running, do: stop_key),
      diff_counts: if(status == :complete, do: tc.diff_counts),
      auto_approved_scope: tc.auto_approved_scope,
      preview_kind: if(preview, do: preview.kind, else: :target),
      preview_lines: if(preview, do: preview.lines, else: []),
      source_link: source_link,
      retained_output_offer: RetainedOutputTarget.offer(scope, id, tc)
    }
  end

  @spec tool_call_preview(ToolCall.t()) :: MingaAgent.ToolApproval.Preview.t() | nil
  defp tool_call_preview(%ToolCall{
         name: "fetch_url",
         args: args,
         preview: %MingaAgent.ToolApproval.Preview{kind: :args}
       }),
       do: ToolApproval.build_transcript_preview("fetch_url", args)

  defp tool_call_preview(%ToolCall{preview: %MingaAgent.ToolApproval.Preview{} = preview}),
    do: preview

  # A committed call may have no sample yet, or its sample may have been omitted before restore.
  # Its requested edit is not a substitute for the committed file receipt.
  defp tool_call_preview(%ToolCall{status: :complete, invocation_key: {_, _, _}, name: name})
       when name in ["edit_file", "write_file"],
       do: nil

  defp tool_call_preview(%ToolCall{name: name, args: args}),
    do: ToolApproval.build_transcript_preview(name, args)

  @spec tool_call_step(ToolCall.t(), ToolCallView.status()) :: String.t()
  defp tool_call_step(
         %ToolCall{terminal_reason: :no_working_folder, name: name, result: result},
         :denied
       ) do
    headline =
      if name == "list_directory", do: "File listing stopped.", else: "File work stopped."

    "#{headline} #{result}"
  end

  # A run of reads and searches shown as one row carries its own sentence (MingaEditor.Agent.ToolGroup).
  defp tool_call_step(%ToolCall{name: @tool_group, args: %{"sentence" => sentence}}, _status),
    do: sentence

  defp tool_call_step(
         %ToolCall{name: "background_job", args: %{"summary" => summary}},
         _status
       )
       when is_binary(summary),
       do: summary

  defp tool_call_step(
         %ToolCall{terminal_reason: :before_execution, name: "fetch_url", args: args},
         :cancelled
       ),
       do:
         "fetch_url"
         |> ToolStep.sentence(sanitize_fetch_args(args), :cancelled_before_execution)
         |> Redaction.redact_string()

  defp tool_call_step(
         %ToolCall{terminal_reason: :before_execution, name: name, args: args},
         :cancelled
       ),
       do: ToolStep.sentence(name, args, :cancelled_before_execution)

  defp tool_call_step(
         %ToolCall{
           name: "fetch_url",
           args: args,
           output: %Output{capture: :complete, selection: %Range{kind: :requested}}
         },
         :complete
       ),
       do:
         "fetch_url"
         |> ToolStep.sentence(
           sanitize_fetch_args(args),
           :complete,
           FetchUrl.truncation_summary(args)
         )
         |> Redaction.redact_string()

  defp tool_call_step(
         %ToolCall{name: "fetch_url", args: args, failure_summary: nil, result: result},
         :error
       ),
       do:
         "fetch_url"
         |> ToolStep.sentence(sanitize_fetch_args(args), :error, FetchUrl.failure_summary(result))
         |> Redaction.redact_string()

  defp tool_call_step(%ToolCall{name: "fetch_url", args: args, failure_summary: summary}, status),
    do:
      "fetch_url"
      |> ToolStep.sentence(sanitize_fetch_args(args), status, summary)
      |> Redaction.redact_string()

  defp tool_call_step(%ToolCall{name: "grep", args: args} = tc, _status) do
    if partial_grep_with_matches?(tc) do
      ToolStep.sentence("grep", args, :error, "Partial results · output limit reached")
    else
      ToolStep.sentence("grep", args, tool_call_status(tc), tc.failure_summary)
    end
  end

  defp tool_call_step(%ToolCall{name: name, args: args, failure_summary: summary}, status),
    do: ToolStep.sentence(name, args, status, summary)

  @partial_grep_prefix "Search capture incomplete (capture_byte_limit). Retained prefix:\n"
  @partial_grep_notice "Partial results · output limit reached. Narrow the pattern, path, or glob to see all matches."

  @doc "Returns `{step, summary, result}` exactly as projected onto the visible tool row."
  @spec visible_tool_parts(ToolCall.t()) :: {String.t(), String.t(), String.t()}
  def visible_tool_parts(%ToolCall{} = tc) do
    status = tool_call_status(tc)
    {tool_call_step(tc, status), tool_call_summary(tc), display_tool_result(tc)}
  end

  @doc "Formats a tool call's result text for display, rewriting partial grep output limits with narrowing guidance."
  @spec display_tool_result(ToolCall.t()) :: String.t()
  def display_tool_result(%ToolCall{result: result} = tc) do
    if partial_grep_with_matches?(tc) and is_binary(result) do
      partial_grep_result(result)
    else
      result
    end
  end

  @spec partial_grep_with_matches?(ToolCall.t()) :: boolean()
  defp partial_grep_with_matches?(%ToolCall{
         name: "grep",
         output: %Output{capture: {:incomplete, :capture_byte_limit}},
         result: result
       })
       when is_binary(result) do
    matches = strip_partial_grep_prefix(result) |> String.trim()
    matches != "" and matches != "No matches found."
  end

  defp partial_grep_with_matches?(%ToolCall{
         name: "grep",
         result: @partial_grep_prefix <> matches
       }) do
    String.trim(matches) != ""
  end

  defp partial_grep_with_matches?(_tc), do: false

  @spec strip_partial_grep_prefix(String.t()) :: String.t()
  defp strip_partial_grep_prefix(@partial_grep_prefix <> matches), do: matches
  defp strip_partial_grep_prefix(result), do: result

  @spec partial_grep_result(String.t()) :: String.t()
  defp partial_grep_result(@partial_grep_prefix <> matches),
    do: @partial_grep_notice <> "\n" <> matches

  defp partial_grep_result(result) when is_binary(result) do
    if String.starts_with?(result, @partial_grep_notice) do
      result
    else
      @partial_grep_notice <> "\n\n" <> result
    end
  end

  @spec tool_call_status(ToolCall.t()) :: ToolCallView.status()
  defp tool_call_status(%ToolCall{status: :error, terminal_reason: :approval_timeout}),
    do: :approval_expired

  defp tool_call_status(%ToolCall{status: :running, started_at: nil}), do: :waiting

  defp tool_call_status(%ToolCall{status: status})
       when status in [:running, :complete, :error, :denied, :cancelled],
       do: status

  @spec approval_view(ToolCall.t(), approval_card()) :: ApprovalView.t()
  defp approval_view(
         %ToolCall{} = tc,
         {%PublicApproval{
            target: %ApprovalTarget{
              session_id: session_id,
              request_id: request_id,
              tool_call_id: tool_call_id
            }
          } = approval, key_hint}
       ) do
    preview = approval.preview

    %ApprovalView{
      name: tc.name,
      tool_call_id: tool_call_id,
      session_id: session_id,
      request_id: request_id,
      # The card's headline: the question in the decision's words, from the admitted call.
      summary: approval_headline(approval.name, approval.args),
      filename: if(preview.kind == :diff, do: Path.basename(preview.summary)),
      diff_counts: if(preview.kind == :diff, do: {preview.added, preview.removed}),
      preview_kind: preview.kind,
      preview_lines: preview.lines,
      access_lines: approval.offer.access_lines,
      rule_text: approval.offer.rule_text,
      actions: approval.offer.actions,
      key_hint: key_hint
    }
  end

  @spec usage_view(TurnUsage.t()) :: Usage.t()
  defp usage_view(%TurnUsage{} = usage) do
    %Usage{
      input: usage.input,
      output: usage.output,
      cache_read: usage.cache_read,
      cache_write: usage.cache_write,
      cost: usage.cost,
      tokens_provenance: usage.tokens_provenance,
      cost_provenance: usage.cost_provenance
    }
  end

  @spec tool_call_summary(ToolCall.t()) :: String.t()
  defp tool_call_summary(%ToolCall{name: "task", args: %{"tasks" => [%{"agent" => "scout"}]}}),
    do: "Scout"

  defp tool_call_summary(%ToolCall{name: "task", args: %{"tasks" => [%{"agent" => "reviewer"}]}}),
    do: "Reviewer"

  defp tool_call_summary(%ToolCall{name: "task", args: %{"tasks" => [_, _ | _]}}), do: ""
  defp tool_call_summary(%ToolCall{name: "task"}), do: "Subagent"

  defp tool_call_summary(%ToolCall{name: "fetch_url", args: args}),
    do: "fetch_url" |> ToolArgSummary.summarize(sanitize_fetch_args(args))

  defp tool_call_summary(%ToolCall{name: "background_job"}), do: ""

  defp tool_call_summary(%ToolCall{name: name, args: args})
       when name in ["shell", "bash", "run_command"],
       do: ToolArgSummary.raw_command(name, args)

  defp tool_call_summary(%ToolCall{name: name, args: args}),
    do: ToolArgSummary.summarize(name, args)

  @spec approval_headline(String.t(), map()) :: String.t()
  defp approval_headline("fetch_url", args) do
    "fetch_url"
    |> ToolStep.question(sanitize_fetch_args(args))
    |> Redaction.redact_string()
  end

  defp approval_headline(name, args), do: ToolStep.question(name, args)

  @spec sanitize_fetch_args(map()) :: map()
  defp sanitize_fetch_args(%{"url" => url} = args) when is_binary(url),
    do: %{args | "url" => FetchUrl.redacted_url(url)}

  defp sanitize_fetch_args(%{url: url} = args) when is_binary(url),
    do: %{args | url: FetchUrl.redacted_url(url)}

  defp sanitize_fetch_args(args), do: args
end
