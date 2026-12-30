defmodule MingaEditor.Agent.SemanticUI.Entry do
  @moduledoc """
  Source-owned semantic agent UI contribution.

  The payload is an existing `Minga.RenderModel.UI.*` value, or a list of existing extension-panel content values. This keeps agent UI contribution data on the same semantic render-model path used by built-in GUI/TUI surfaces.
  """

  alias Minga.Extension.ContributionCleanup
  alias Minga.Extension.PublicationValidation
  alias Minga.RenderModel.UI.Action
  alias Minga.RenderModel.UI.AgentChat
  alias Minga.RenderModel.UI.AgentChat.{ApprovalView, ToolCallView, Usage}
  alias Minga.RenderModel.UI.ExtensionPanel
  alias Minga.RenderModel.UI.ExtensionPanel.Content

  @u8 0xFF
  @u16 0xFFFF
  @u32 0xFFFF_FFFF
  @u64 0xFFFF_FFFF_FFFF_FFFF
  @preview_kinds [:diff, :command, :target, :args]
  @approval_shape struct(ApprovalView)

  @typedoc "Source that owns the contribution."
  @type source :: ContributionCleanup.contribution_source()

  @typedoc "Semantic surface where the contribution is consumed."
  @type surface :: :transcript_enrichment | :dashboard_section | :panel

  @typedoc "Existing render-model value stored by the registry."
  @type payload :: AgentChat.message_body() | [Content.t()] | ExtensionPanel.Panel.t()

  @type t :: %__MODULE__{
          source: source(),
          id: String.t(),
          surface: surface(),
          target: term(),
          priority: integer(),
          payload: payload(),
          actions: [Action.t()],
          action_handler: tuple() | nil
        }

  @enforce_keys [:source, :id, :surface, :payload]
  defstruct source: nil,
            id: nil,
            surface: nil,
            target: :default,
            priority: 100,
            payload: nil,
            actions: [],
            action_handler: nil

  @doc "Builds an entry owned by `source`."
  @spec new(source(), t() | map() | keyword()) :: {:ok, t()} | {:error, term()}
  def new(source, %{__struct__: __MODULE__, source: _source} = entry),
    do: validate(%{entry | source: source})

  def new(_source, %{__struct__: __MODULE__} = entry), do: {:error, {:invalid, :entry, entry}}

  def new(source, attrs) when is_map(attrs) do
    with {:ok, id} <- required_string(attrs, :id),
         {:ok, surface} <- surface(Map.get(attrs, :surface)),
         {:ok, target} <- target(surface, Map.get(attrs, :target, :default)),
         {:ok, payload} <- payload(surface, Map.get(attrs, :payload)),
         {:ok, actions} <- PublicationValidation.actions(Map.get(attrs, :actions, [])),
         {:ok, priority} <- priority(Map.get(attrs, :priority, 100)),
         handler = Map.get(attrs, :action_handler),
         :ok <- PublicationValidation.recipients(actions, handler, action_surface(surface)) do
      {:ok,
       %__MODULE__{
         source: source,
         id: id,
         surface: surface,
         target: target,
         priority: priority,
         payload: payload,
         actions: actions,
         action_handler: handler
       }}
    end
  end

  def new(source, attrs) when is_list(attrs) do
    if Keyword.keyword?(attrs) do
      source
      |> new(Map.new(attrs))
    else
      {:error, {:invalid, :entry, attrs}}
    end
  end

  def new(_source, attrs), do: {:error, {:invalid, :entry, attrs}}

  @doc "Updates the cached render-model payload and optional render-model action metadata."
  @spec publish(t(), payload(), [Action.t() | map() | keyword()] | nil) ::
          {:ok, t()} | {:error, term()}
  def publish(%__MODULE__{} = entry, new_payload, actions \\ nil) do
    with {:ok, payload} <- payload(entry.surface, new_payload),
         {:ok, new_actions} <- publish_actions(actions, entry.actions),
         updated = %{entry | payload: payload, actions: new_actions},
         :ok <- PublicationValidation.data(updated),
         :ok <-
           PublicationValidation.recipients(
             new_actions,
             entry.action_handler,
             action_surface(entry.surface)
           ) do
      {:ok, updated}
    end
  end

  @spec validate(t()) :: {:ok, t()} | {:error, term()}
  defp validate(
         %__MODULE__{
           id: id,
           surface: surface,
           target: target,
           payload: payload,
           actions: actions,
           priority: priority,
           action_handler: handler
         } = entry
       ) do
    with {:ok, _id} <- required_binary_value(id, :id),
         {:ok, surface} <- surface(surface),
         {:ok, _target} <- target(surface, target),
         {:ok, _payload} <- payload(surface, payload),
         {:ok, normalized} <- PublicationValidation.actions(actions),
         {:ok, _priority} <- priority(priority),
         :ok <-
           PublicationValidation.recipients(
             normalized,
             handler,
             action_surface(surface)
           ) do
      {:ok, %{entry | actions: normalized}}
    end
  end

  defp validate(entry), do: {:error, {:invalid, :entry, entry}}

  @spec publish_actions([Action.t()] | nil, [Action.t()]) ::
          {:ok, [Action.t()]} | {:error, term()}
  defp publish_actions(nil, existing), do: {:ok, existing}
  defp publish_actions(actions, _existing), do: PublicationValidation.actions(actions)

  @spec required_string(map(), atom()) :: {:ok, String.t()} | {:error, term()}
  # This boundary validates its own entry type and error vocabulary.
  # ex_dna:disable-for-next-line
  defp required_string(attrs, key), do: required_binary_value(Map.get(attrs, key), key)

  @spec required_binary_value(term(), atom()) :: {:ok, String.t()} | {:error, term()}
  defp required_binary_value(value, key) do
    if PublicationValidation.id?(value), do: {:ok, value}, else: {:error, {:invalid, key}}
  end

  @spec surface(term()) :: {:ok, surface()} | {:error, term()}
  defp surface(surface)
       when surface in [:transcript_enrichment, :dashboard_section, :panel],
       do: {:ok, surface}

  defp surface(other), do: {:error, {:invalid, :surface, other}}

  @spec target(surface(), term()) :: {:ok, term()} | {:error, {:invalid, :target}}
  defp target(:panel, target), do: {:ok, target}
  defp target(_surface, :default), do: {:ok, :default}
  defp target(:transcript_enrichment, :agent_chat), do: {:ok, :agent_chat}
  defp target(_surface, _target), do: {:error, {:invalid, :target}}

  @spec priority(term()) :: {:ok, integer()} | {:error, term()}
  defp priority(value) when is_integer(value), do: {:ok, value}
  defp priority(_value), do: {:error, {:invalid, :priority}}

  @spec action_surface(surface()) :: :panel | :transcript_enrichment
  defp action_surface(:transcript_enrichment), do: :transcript_enrichment
  defp action_surface(_), do: :panel

  @spec payload(surface(), term()) :: {:ok, payload()} | {:error, term()}
  defp payload(:panel, %ExtensionPanel.Panel{} = panel) do
    case PublicationValidation.panel(panel) do
      :ok -> {:ok, panel}
      {:error, _} -> {:error, {:invalid_payload, :panel}}
    end
  end

  defp payload(:dashboard_section, blocks) do
    case PublicationValidation.content(blocks) do
      :ok -> {:ok, blocks}
      {:error, _} -> {:error, {:invalid_payload, :dashboard_section}}
    end
  end

  defp payload(:transcript_enrichment, body), do: transcript_body(body)
  defp payload(surface, _payload), do: {:error, {:invalid_payload, surface}}

  @spec transcript_body(term()) :: {:ok, AgentChat.message_body()} | {:error, term()}
  defp transcript_body(body) do
    if valid_transcript_body?(body),
      do: {:ok, body},
      else: {:error, {:invalid_payload, :transcript_enrichment}}
  end

  @spec valid_transcript_body?(term()) :: boolean()
  defp valid_transcript_body?({kind, text}) when kind in [:user, :assistant],
    do: PublicationValidation.text?(text, @u32)

  defp valid_transcript_body?({:user, text, attachments}) do
    PublicationValidation.text?(text, @u32) and
      bounded_all?(attachments, @u8, &attachment?(&1, text))
  end

  defp valid_transcript_body?({:user, text, attachments, :sent_now}),
    do: valid_transcript_body?({:user, text, attachments})

  defp valid_transcript_body?({:styled_assistant, lines}), do: styled_lines?(lines)

  defp valid_transcript_body?({:thinking, text, collapsed?, duration}),
    do: PublicationValidation.text?(text, @u32) and is_boolean(collapsed?) and duration?(duration)

  defp valid_transcript_body?({:tool_call, %ToolCallView{} = tool}), do: tool?(tool)

  defp valid_transcript_body?({:styled_tool_call, %ToolCallView{} = tool, lines}),
    do: tool?(tool) and styled_lines?(lines)

  defp valid_transcript_body?({:approval_tool_call, %ApprovalView{} = approval}),
    do: approval?(approval)

  defp valid_transcript_body?({:system, text, level}),
    do: PublicationValidation.text?(text, @u32) and level in [:info, :error]

  defp valid_transcript_body?(
         {:usage,
          %Usage{input: input, output: output, cache_read: read, cache_write: written, cost: cost}}
       ) do
    Enum.all?([input, output, read, written], &uint?(&1, @u32)) and
      (is_nil(cost) or (is_number(cost) and cost >= 0 and cost < (@u32 + 0.5) / 1_000_000))
  end

  defp valid_transcript_body?(_body), do: false

  @spec attachment?(term(), String.t()) :: boolean()
  defp attachment?(%{label: label, media_type: media_type} = attachment, text) do
    start = Map.get(attachment, :start_byte, 0)
    finish = Map.get(attachment, :end_byte, 0)
    size_kb = Map.get(attachment, :size_kb, 0)

    text_boundary?(text, start) and text_boundary?(text, finish) and start <= finish and
      uint?(size_kb, @u32) and uint?(Map.get(attachment, :byte_size, size_kb * 1024), @u32) and
      Enum.all?(
        [
          label,
          media_type,
          Map.get(attachment, :filename, "image"),
          Map.get(attachment, :sha256, "")
        ],
        &PublicationValidation.text?/1
      ) and is_boolean(Map.get(attachment, :available?, true))
  end

  defp attachment?(_attachment, _text), do: false

  @spec text_boundary?(String.t(), term()) :: boolean()
  defp text_boundary?(text, offset) do
    size = byte_size(text)
    uint?(offset, size) and (offset == size or :binary.at(text, offset) not in 128..191)
  end

  @spec tool?(ToolCallView.t()) :: boolean()
  defp tool?(tool) do
    PublicationValidation.complete?(tool, %ToolCallView{}) and
      tool_status?(tool) and diff_counts?(tool.diff_counts) and
      Enum.all?(
        [tool.name, tool.step, tool.summary, tool.stop_key || ""],
        &PublicationValidation.text?/1
      ) and
      PublicationValidation.text?(tool.result, @u32) and
      preview?(tool.preview_kind, tool.preview_lines) and tool_links?(tool)
  end

  @spec tool_status?(ToolCallView.t()) :: boolean()
  defp tool_status?(tool) do
    tool.status in [:waiting, :running, :complete, :error, :denied, :cancelled, :approval_expired] and
      tool.state in [:waiting, :working, :done, :failed, :stopped] and
      tool.auto_approved_scope in [nil, :session, :turn] and is_boolean(tool.is_error) and
      is_boolean(tool.collapsed) and duration?(tool.duration_ms) and
      (is_nil(tool.started_at_unix_ms) or uint?(tool.started_at_unix_ms, @u64))
  end

  @spec tool_links?(ToolCallView.t()) :: boolean()
  defp tool_links?(tool) do
    case {tool.retained_output_offer, tool.source_link, tool.folder_recovery} do
      {retained, nil, nil} ->
        is_nil(retained) or offer?(retained)

      {retained, {offer, label}, nil} ->
        offer?(offer) and PublicationValidation.id?(label) and
          (is_nil(retained) or offer?(retained))

      {nil, nil, {offer, label, hint}} ->
        offer?(offer) and PublicationValidation.text?(label) and PublicationValidation.text?(hint)

      _ ->
        false
    end
  end

  @spec approval?(ApprovalView.t()) :: boolean()
  defp approval?(approval) do
    PublicationValidation.complete?(approval, @approval_shape) and
      Enum.all?(
        [
          approval.name,
          approval.summary || "",
          approval.tool_call_id,
          approval.session_id,
          approval.request_id,
          approval.rule_text,
          approval.filename || ""
        ],
        &PublicationValidation.text?/1
      ) and diff_counts?(approval.diff_counts) and
      preview?(approval.preview_kind, approval.preview_lines) and
      text_lines?(approval.access_lines) and
      bounded_all?(approval.actions, @u8, &approval_action?/1) and
      key_hint?(approval.key_hint)
  end

  @spec approval_action?(term()) :: boolean()
  defp approval_action?(%{key: key, label: label, decision: decision}) do
    decision in [
      :approve,
      :approve_session,
      :approve_turn,
      :approve_rule_session,
      :approve_rule_project,
      :reject
    ] and
      PublicationValidation.text?(key, @u8) and PublicationValidation.text?(label)
  end

  defp approval_action?(_action), do: false

  @spec key_hint?(term()) :: boolean()
  defp key_hint?(nil), do: true

  defp key_hint?({keys, action}),
    do: PublicationValidation.text?(keys) and PublicationValidation.text?(action)

  defp key_hint?(_hint), do: false

  @spec diff_counts?(term()) :: boolean()
  defp diff_counts?(nil), do: true
  defp diff_counts?({added, removed}), do: uint?(added, @u32) and uint?(removed, @u32)
  defp diff_counts?(_counts), do: false

  @spec offer?(term()) :: boolean()
  defp offer?(<<_::128>> = offer), do: offer != <<0::128>>
  defp offer?(_offer), do: false

  @spec preview?(term(), term()) :: boolean()
  defp preview?(kind, lines), do: kind in @preview_kinds and text_lines?(lines)

  @spec text_lines?(term()) :: boolean()
  defp text_lines?(lines), do: bounded_all?(lines, @u16, &PublicationValidation.text?/1)

  @spec styled_lines?(term()) :: boolean()
  defp styled_lines?(lines), do: bounded_all?(lines, @u16, &styled_line?/1)

  @spec styled_line?(term()) :: boolean()
  defp styled_line?(line), do: bounded_all?(line, @u16, &styled_run?/1)

  @spec styled_run?(term()) :: boolean()
  defp styled_run?({text, fg, bg, flags}) do
    PublicationValidation.text?(text) and uint?(fg, 0xFF_FFFF) and uint?(bg, 0xFF_FFFF) and
      uint?(flags, @u8)
  end

  defp styled_run?({text, fg, bg, flags, url}),
    do: styled_run?({text, fg, bg, flags}) and PublicationValidation.text?(url)

  defp styled_run?(_run), do: false

  @spec bounded_all?(term(), non_neg_integer(), (term() -> boolean())) :: boolean()
  defp bounded_all?([], _remaining, _valid?), do: true

  defp bounded_all?([item | rest], remaining, valid?) when remaining > 0,
    do: valid?.(item) and bounded_all?(rest, remaining - 1, valid?)

  defp bounded_all?(_term, _remaining, _valid?), do: false

  @spec duration?(term()) :: boolean()
  defp duration?(value), do: is_nil(value) or uint?(value, @u32)

  @spec uint?(term(), non_neg_integer()) :: boolean()
  defp uint?(value, limit), do: is_integer(value) and value >= 0 and value <= limit
end
