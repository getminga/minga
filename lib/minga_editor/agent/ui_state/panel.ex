defmodule MingaEditor.Agent.UIState.Panel do
  @moduledoc """
  Prompt editing and chat display state.

  Owns the conversation's transcript and composer presentation: focus, pending keys, help, context estimate and prompt editing. It stays with the conversation when its window closes. Legacy auxiliary layout and Preview are separate in `UIState.View`.

  Most callers interact through `UIState` functions rather than accessing
  this struct directly.
  """

  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Credentials
  alias Minga.Editing.Scroll
  alias MingaEditor.Agent.PromptViewport
  alias MingaEditor.Agent.TranscriptNav
  alias MingaEditor.Agent.UIState.TranscriptProjection

  @typedoc "A collapsed paste block. Stores the original text and whether the block is currently expanded for editing."
  @type paste_block :: %{text: String.t(), expanded: boolean()}
  @typedoc "A search match: message index, byte start, byte end."
  @type search_match ::
          {msg_index :: non_neg_integer(), col_start :: non_neg_integer(),
           col_end :: non_neg_integer()}

  @typedoc "A confirmed conversation search preserved across subsequent cancelled prompts."
  @type confirmed_search :: %{
          query: String.t(),
          matches: [search_match()],
          current: non_neg_integer(),
          saved_scroll: non_neg_integer(),
          saved_pinned: boolean(),
          saved_focus: {pos_integer(), integer()} | nil,
          saved_anchor: {pos_integer(), integer()} | nil,
          input_active: boolean()
        }

  @typedoc "Search state for the chat panel."
  @type search_state :: %{
          query: String.t(),
          matches: [search_match()],
          current: non_neg_integer(),
          saved_scroll: non_neg_integer(),
          saved_pinned: boolean(),
          saved_focus: {pos_integer(), integer()} | nil,
          saved_anchor: {pos_integer(), integer()} | nil,
          previous_search: confirmed_search() | nil,
          input_active: boolean()
        }

  @typedoc "A one-shot transcript scroll command emitted via section 0x1B."
  @type scroll_cmd :: :none | :page_down | :page_up | :bottom | :top

  @type t :: %__MODULE__{
          visible: boolean(),
          scroll: Scroll.t(),
          prompt_buffer: pid() | nil,
          prompt_viewport: PromptViewport.t(),
          prompt_history: [String.t()],
          history_index: integer(),
          history_preview: pid() | nil,
          history_selection: reference() | nil,
          spinner_frame: non_neg_integer(),
          provider_name: String.t(),
          provider_label: String.t() | nil,
          model_name: String.t(),
          model_problem: String.t() | nil,
          thinking_level: String.t() | nil,
          thinking_options: [String.t()],
          input_focused: boolean(),
          focused_transcript_item: {pos_integer(), integer()} | nil,
          rail_toggle_entry_id: non_neg_integer(),
          rail_toggle_gen: non_neg_integer(),
          scroll_cmd: scroll_cmd(),
          scroll_gen: non_neg_integer(),
          viewport_anchor: {pos_integer(), integer()} | nil,
          pending_prefix: Minga.Keymap.Bindings.Node.t() | nil,
          help_visible: boolean(),
          session_details: MingaEditor.Agent.SessionDetails.t() | nil,
          next_session_details_offer: pos_integer(),
          context_estimate: non_neg_integer(),
          context_reported: non_neg_integer() | nil,
          context_window: pos_integer() | nil,
          search: search_state() | nil,
          transcript: TranscriptProjection.t(),
          mention_completion: MingaEditor.Agent.MentionCompletion.t() | nil,
          mention_statuses: %{optional(String.t()) => :valid | :invalid},
          pasted_blocks: [paste_block()],
          draft_images: MingaAgent.DraftImages.t(),
          draft_file_mentions: MingaAgent.DraftFileMentions.t(),
          image_attaches: %{reference() => MingaEditor.Agent.ImageAttach.pending()},
          # Newest first; `UIState.take_held_image_attaches/1` answers them oldest first.
          held_image_attaches: [MingaEditor.Agent.ImageAttach.held()],
          text_attaches: %{reference() => MingaEditor.Agent.ImageAttach.pending_texts()},
          # Newest first; `UIState.take_held_text_attaches/1` answers them oldest first.
          held_text_attaches: [MingaEditor.Agent.ImageAttach.held_texts()],
          credentials_configured: boolean(),
          credential_readiness: Credentials.readiness()
        }

  @derive {Inspect,
           except: [
             :image_attaches,
             :held_image_attaches,
             :text_attaches,
             :held_text_attaches,
             :pasted_blocks
           ]}
  defstruct visible: false,
            scroll: %Scroll{},
            prompt_buffer: nil,
            prompt_viewport: %PromptViewport{},
            prompt_history: [],
            history_index: -1,
            history_preview: nil,
            history_selection: nil,
            spinner_frame: 0,
            provider_name: "",
            provider_label: nil,
            model_name: "unknown",
            model_problem: nil,
            thinking_level: nil,
            thinking_options: [],
            input_focused: false,
            focused_transcript_item: nil,
            rail_toggle_entry_id: 0,
            rail_toggle_gen: 0,
            scroll_cmd: :none,
            scroll_gen: 0,
            viewport_anchor: nil,
            pending_prefix: nil,
            help_visible: false,
            session_details: nil,
            next_session_details_offer: 1,
            context_estimate: 0,
            context_reported: nil,
            context_window: nil,
            search: nil,
            transcript: TranscriptProjection.new(),
            mention_completion: nil,
            mention_statuses: %{},
            pasted_blocks: [],
            draft_images: %MingaAgent.DraftImages{},
            draft_file_mentions: %MingaAgent.DraftFileMentions{},
            image_attaches: %{},
            held_image_attaches: [],
            text_attaches: %{},
            held_text_attaches: [],
            credentials_configured: false,
            credential_readiness: :unconfigured

  # ── Search ──────────────────────────────────────────────────────────────────

  @doc "Starts a search, saving the current scroll position and focus state."
  @spec start_search(
          t(),
          non_neg_integer(),
          boolean(),
          {pos_integer(), integer()} | nil,
          {pos_integer(), integer()} | nil
        ) :: t()
  def start_search(
        %__MODULE__{search: existing} = view,
        current_scroll,
        saved_pinned \\ false,
        saved_focus \\ nil,
        saved_anchor \\ nil
      ) do
    %{
      view
      | search: %{
          query: "",
          matches: [],
          current: 0,
          saved_scroll: current_scroll,
          saved_pinned: saved_pinned,
          saved_focus: saved_focus,
          saved_anchor: saved_anchor,
          previous_search: preserve_confirmed_search(existing),
          input_active: true
        }
    }
  end

  @spec preserve_confirmed_search(search_state() | nil) :: confirmed_search() | nil
  defp preserve_confirmed_search(%{input_active: false, query: query} = search)
       when is_binary(query) and query != "" do
    Map.take(search, [
      :query,
      :matches,
      :current,
      :saved_scroll,
      :saved_pinned,
      :saved_focus,
      :saved_anchor,
      :input_active
    ])
  end

  defp preserve_confirmed_search(%{previous_search: prev}) when is_map(prev), do: prev
  defp preserve_confirmed_search(_other), do: nil

  @doc "Returns true if search is active (either inputting or confirmed with matches)."
  @spec searching?(t()) :: boolean()
  def searching?(%__MODULE__{search: nil}), do: false
  def searching?(%__MODULE__{search: %{}}), do: true

  @doc "Returns true if search input is being typed (vs confirmed)."
  @spec search_input_active?(t()) :: boolean()
  def search_input_active?(%__MODULE__{search: nil}), do: false
  def search_input_active?(%__MODULE__{search: %{input_active: active}}), do: active

  @doc "Updates the search query string."
  @spec update_search_query(t(), String.t()) :: t()
  def update_search_query(%__MODULE__{search: nil} = view, _query), do: view

  def update_search_query(%__MODULE__{search: search} = view, query) do
    %{view | search: %{search | query: query}}
  end

  @doc "Sets search matches and resets current to 0."
  @spec set_search_matches(t(), [search_match()]) :: t()
  def set_search_matches(%__MODULE__{search: nil} = view, _matches), do: view

  def set_search_matches(%__MODULE__{search: search} = view, matches) do
    %{view | search: %{search | matches: matches, current: 0}}
  end

  @doc "Moves to the next search match."
  @spec next_search_match(t()) :: t()
  def next_search_match(%__MODULE__{} = view) do
    {updated, _wrapped?} = step_search_match(view, :next)
    updated
  end

  @doc "Moves to the previous search match."
  @spec prev_search_match(t()) :: t()
  def prev_search_match(%__MODULE__{} = view) do
    {updated, _wrapped?} = step_search_match(view, :prev)
    updated
  end

  @doc "Steps to the next or previous search match, returning `{panel, wrapped?}`."
  @spec step_search_match(t(), :next | :prev) :: {t(), boolean()}
  def step_search_match(%__MODULE__{search: nil} = view, _dir), do: {view, false}
  def step_search_match(%__MODULE__{search: %{matches: []}} = view, _dir), do: {view, false}

  def step_search_match(%__MODULE__{search: search} = view, :next) do
    count = length(search.matches)
    raw_next = search.current + 1
    wrapped? = raw_next >= count
    next = rem(raw_next, count)
    {%{view | search: %{search | current: next}}, wrapped?}
  end

  def step_search_match(%__MODULE__{search: search} = view, :prev) do
    count = length(search.matches)
    wrapped? = search.current == 0
    prev = rem(search.current - 1 + count, count)
    {%{view | search: %{search | current: prev}}, wrapped?}
  end

  @doc "Cancels search and restores any prior confirmed search."
  @spec cancel_search(t()) :: t()
  def cancel_search(%__MODULE__{search: %{previous_search: prev}} = view) when is_map(prev) do
    restored =
      prev
      |> Map.put(:previous_search, nil)
      |> Map.put(:input_active, false)

    %{view | search: restored}
  end

  def cancel_search(%__MODULE__{} = view) do
    %{view | search: nil}
  end

  @doc "Clears the active query while keeping the prompt open and preserving its origin."
  @spec clear_active_search_input(t()) :: t()
  def clear_active_search_input(%__MODULE__{search: nil} = view), do: view

  def clear_active_search_input(%__MODULE__{search: search} = view) do
    %{view | search: %{search | query: "", matches: [], current: 0, input_active: true}}
  end

  @doc "Restores pre-search scroll, pin, anchor, and focus state without clearing search."
  @spec restore_search_origin(t()) :: {t(), boolean()}
  def restore_search_origin(%__MODULE__{search: nil} = view), do: {view, false}

  def restore_search_origin(%__MODULE__{search: search} = view) do
    was_unpinned? = not view.scroll.pinned
    saved_pinned? = Map.get(search, :saved_pinned, false)
    saved_focus = Map.get(search, :saved_focus)
    saved_anchor = Map.get(search, :saved_anchor)

    scroll =
      if saved_pinned? do
        Scroll.pin_to_bottom(view.scroll)
      else
        Scroll.set_offset(view.scroll, search.saved_scroll)
      end

    restored = %{
      view
      | scroll: scroll,
        focused_transcript_item: saved_focus,
        viewport_anchor: saved_anchor
    }

    {restored, saved_pinned? and was_unpinned?}
  end

  @doc "Confirms search (keeps matches for n/N navigation, disables input)."
  @spec confirm_search(t()) :: t()
  def confirm_search(%__MODULE__{search: nil} = view), do: view

  def confirm_search(%__MODULE__{search: %{matches: []}} = view) do
    cancel_search(view)
  end

  def confirm_search(%__MODULE__{search: search} = view) do
    %{view | search: %{search | input_active: false}}
  end

  @doc "Returns the saved scroll position from before search started."
  @spec search_saved_scroll(t()) :: non_neg_integer() | nil
  def search_saved_scroll(%__MODULE__{search: nil}), do: nil
  def search_saved_scroll(%__MODULE__{search: search}), do: search.saved_scroll

  @doc "Returns the search query, or nil if not searching."
  @spec search_query(t()) :: String.t() | nil
  def search_query(%__MODULE__{search: nil}), do: nil
  def search_query(%__MODULE__{search: search}), do: search.query

  @doc "Records physical fit without changing the prompt draft or its reading anchor."
  @spec fit_prompt(
          t(),
          pos_integer(),
          pos_integer(),
          Minga.Core.WidthOracle.Proportional.t() | nil
        ) :: t()
  def fit_prompt(
        %__MODULE__{prompt_viewport: viewport} = panel,
        columns,
        rows,
        wrap_metrics \\ nil
      ),
      do: %{panel | prompt_viewport: PromptViewport.fit(viewport, columns, rows, wrap_metrics)}

  @spec scroll_prompt(t(), PromptViewport.marker(), PromptViewport.anchor()) :: t()
  def scroll_prompt(%__MODULE__{prompt_viewport: viewport} = panel, marker, anchor),
    do: %{panel | prompt_viewport: PromptViewport.read_at(viewport, marker, anchor)}

  @spec follow_prompt_cursor(t()) :: t()
  def follow_prompt_cursor(%__MODULE__{prompt_viewport: viewport} = panel),
    do: %{panel | prompt_viewport: PromptViewport.follow(viewport)}

  @doc "Creates a new panel state with truthful model defaults."
  @spec new(Minga.Config.Options.server()) :: t()
  def new(options_server \\ Minga.Config.Options) do
    model = AgentConfig.configured_model(options_server) || AgentConfig.unconfigured_model()

    %__MODULE__{
      provider_name: AgentConfig.extract_provider_prefix(model),
      model_name: model,
      credentials_configured: false,
      credential_readiness: :checking
    }
  end

  @doc """
  Refreshes a stale unqualified model name from the user's configured model.

  The panel never discovers a model itself. With no configured model it stays unresolved until the session reports its selection.
  """
  @spec ensure_configured_model(t()) :: t()
  def ensure_configured_model(%__MODULE__{} = panel),
    do: refresh_configured_model(panel, AgentConfig.configured_model())

  @doc "Refreshes a stale unqualified model name from a specific options server's configured model."
  @spec ensure_configured_model(t(), Minga.Config.Options.server()) :: t()
  def ensure_configured_model(%__MODULE__{} = panel, options_server),
    do: refresh_configured_model(panel, AgentConfig.configured_model(options_server))

  @spec refresh_configured_model(t(), String.t() | nil) :: t()
  defp refresh_configured_model(panel, nil), do: panel

  defp refresh_configured_model(panel, configured) do
    if resolved_model?(panel.model_name), do: panel, else: refresh_model(panel, configured)
  end

  @spec resolved_model?(String.t()) :: boolean()
  defp resolved_model?(model) do
    AgentConfig.extract_provider_prefix(model) != "" or String.starts_with?(model, "ms2_")
  end

  @spec refresh_model(t(), String.t()) :: t()
  defp refresh_model(panel, default_model) do
    if stale_unqualified_model?(panel.model_name, default_model) do
      %{
        panel
        | provider_name: AgentConfig.extract_provider_prefix(default_model),
          provider_label: nil,
          model_name: default_model
      }
    else
      panel
    end
  end

  @doc "Sets whether any provider credential is configured (drives the model indicator)."
  @spec set_credentials_configured(t(), boolean()) :: t()
  def set_credentials_configured(%__MODULE__{} = panel, configured?) do
    readiness = if configured?, do: :configured, else: :unconfigured
    %{panel | credentials_configured: configured?, credential_readiness: readiness}
  end

  @doc "Sets explicit credential readiness while retaining the compatibility boolean."
  @spec set_credential_readiness(t(), Credentials.readiness()) :: t()
  def set_credential_readiness(%__MODULE__{} = panel, readiness)
      when readiness in [:checking, :configured, :unconfigured] do
    %{
      panel
      | credentials_configured: readiness == :configured,
        credential_readiness: readiness
    }
  end

  @doc """
  Projects model status without treating deferred resolution as missing credentials.

  An unresolved model reads "Resolving model…" until the session reports its selection, or the session's explanation when it could not resolve one.
  """
  @spec model_label(t()) :: String.t()
  def model_label(%__MODULE__{model_name: model}) when model not in ["", "unknown"], do: model
  def model_label(%__MODULE__{credential_readiness: :unconfigured}), do: "No model configured"
  def model_label(%__MODULE__{model_problem: problem}) when is_binary(problem), do: problem
  def model_label(%__MODULE__{}), do: "Resolving model…"

  @doc "Whether the panel names a model, from configuration or from the session's selection."
  @spec configured_model?(t()) :: boolean()
  def configured_model?(%__MODULE__{model_name: model}), do: model not in ["", "unknown"]

  @doc "Whether the model identity is unresolved without an explicit resolution problem."
  @spec model_resolving?(t()) :: boolean()
  def model_resolving?(%__MODULE__{} = panel) do
    not configured_model?(panel) and panel.credential_readiness != :unconfigured and
      is_nil(panel.model_problem)
  end

  @doc "Records the session's explanation for an unresolved model, or clears it."
  @spec project_model_problem(t(), String.t() | nil) :: t()
  def project_model_problem(%__MODULE__{} = panel, problem)
      when is_binary(problem) or is_nil(problem),
      do: %{panel | model_problem: problem}

  @doc """
  Projects the agent chat model identity as `provider:model` when the selected route names its provider, otherwise as `model_label/1`.

  Frontends split this value at its first `:`, so a provider label that contains `:` is omitted rather than split in the wrong place. Status text shown in place of a model, such as a resolver error that quotes a `provider:model` spec, gets an empty provider (`:text`) when it contains `:`, so no part of it reads as a provider. A configured model spec such as `openai:gpt` keeps its own split.
  """
  @spec chat_model_label(t()) :: String.t()
  def chat_model_label(%__MODULE__{provider_label: label} = panel) when is_binary(label) do
    if String.contains?(label, ":"),
      do: model_label(panel),
      else: label <> ":" <> model_label(panel)
  end

  def chat_model_label(%__MODULE__{} = panel) do
    label = model_label(panel)

    if configured_model?(panel) or not String.contains?(label, ":"),
      do: label,
      else: ":" <> label
  end

  @doc "Projects authoritative model or external-provider display facts from a connection snapshot."
  @spec project_connection_model(t(), ConnectionSnapshot.t()) :: t()
  def project_connection_model(%__MODULE__{} = panel, %ConnectionSnapshot{
        model_selection: %ModelSelection{} = selection
      }) do
    project_model_selection(panel, selection)
  end

  def project_connection_model(
        %__MODULE__{} = panel,
        %ConnectionSnapshot{
          model_selection: nil,
          provider_phase: :running,
          provider_id: provider_id,
          provider_display_name: display_name,
          provider_model_name: provider_model_name,
          provider_model_label: provider_model_label
        } = snapshot
      )
      when is_binary(provider_id) and provider_id != "native" and is_binary(display_name) and
             display_name != "" do
    %{
      panel
      | model_name: provider_model_label || provider_model_name || display_name,
        provider_name: provider_id,
        provider_label: nil,
        thinking_level: snapshot.provider_thinking_level,
        thinking_options: ConnectionSnapshot.provider_thinking_options(snapshot)
    }
  end

  def project_connection_model(%__MODULE__{} = panel, %ConnectionSnapshot{}) do
    project_model_selection(panel, nil)
  end

  @doc "Projects authoritative model display facts without discovering models or changing readiness."
  @spec project_model_selection(t(), ModelSelection.t() | nil) :: t()
  def project_model_selection(%__MODULE__{} = panel, nil),
    do: %{
      panel
      | model_name: "unknown",
        provider_name: "",
        provider_label: nil,
        thinking_level: nil,
        thinking_options: []
    }

  def project_model_selection(%__MODULE__{} = panel, %ModelSelection{} = selection) do
    %{
      panel
      | model_name: selection.route.display_name,
        provider_name: selection.route.model_provider,
        provider_label: selection.route.provider_label,
        thinking_level: selection.policy.reasoning.effort,
        thinking_options: selection.policy.reasoning.options
    }
  end

  @doc """
  Makes the next session started from this panel run on `selection`'s exact route, for a task started beside a conversation.

  The model name is the selection's stable route id, so the session resolves the same route rather than a display name.
  """
  @spec start_on_model(t(), ModelSelection.t()) :: t()
  def start_on_model(%__MODULE__{} = panel, %ModelSelection{} = selection) do
    %{
      panel
      | model_name: ModelSelection.id(selection),
        provider_name: selection.route.model_provider,
        provider_label: nil,
        thinking_level: selection.policy.reasoning.effort,
        thinking_options: selection.policy.reasoning.options
    }
  end

  @doc "Sets the displayed provider name."
  @spec set_provider_name(t(), String.t()) :: t()
  def set_provider_name(%__MODULE__{} = panel, provider) when is_binary(provider) do
    %{panel | provider_name: provider}
  end

  @doc "Sets the active model name."
  @spec set_model_name(t(), String.t()) :: t()
  def set_model_name(%__MODULE__{} = panel, model) when is_binary(model) do
    %{panel | model_name: model, provider_label: nil}
  end

  @doc "Returns the buffer currently displayed and edited by the composer."
  @spec input_buffer(t()) :: pid() | nil
  def input_buffer(%__MODULE__{history_preview: preview, prompt_buffer: draft}),
    do: preview || draft

  @doc "Returns a renderer-boundary copy without retained transcript or hidden draft paste contents."
  @spec render_snapshot(t()) :: t()
  def render_snapshot(%__MODULE__{history_preview: preview} = panel) when is_pid(preview) do
    render_snapshot(%{panel | prompt_buffer: preview, history_preview: nil, pasted_blocks: []})
  end

  def render_snapshot(%__MODULE__{transcript: projection} = panel) do
    case TranscriptProjection.render_snapshot(projection) do
      ^projection -> panel
      snapshot -> %{panel | transcript: snapshot}
    end
  end

  @doc "Installs the new source and its remapped reading position together."
  @spec install_transcript(t(), TranscriptProjection.t(), :keep | :follow | non_neg_integer()) ::
          t()
  def install_transcript(%__MODULE__{} = panel, projection, reading) do
    scroll =
      case reading do
        :keep -> panel.scroll
        :follow -> Scroll.pin_to_bottom(panel.scroll)
        offset -> Scroll.set_offset(panel.scroll, offset)
      end

    epoch_changed? =
      TranscriptProjection.presentation_epoch(panel.transcript) !=
        TranscriptProjection.presentation_epoch(projection)

    {viewport_anchor, focused_transcript_item} =
      cond do
        epoch_changed? ->
          {nil, nil}

        scroll.pinned and panel.focused_transcript_item != nil ->
          {panel.viewport_anchor, TranscriptNav.last(TranscriptNav.items(projection))}

        true ->
          {panel.viewport_anchor, panel.focused_transcript_item}
      end

    %{
      panel
      | transcript: projection,
        scroll: scroll,
        viewport_anchor: viewport_anchor,
        focused_transcript_item: focused_transcript_item
    }
  end

  @spec clear_transcript_cache(t()) :: t()
  def clear_transcript_cache(%__MODULE__{transcript: projection} = panel) do
    %{panel | transcript: TranscriptProjection.clear(projection)}
  end

  @doc "Stores semantic scroll state for the agent transcript panel."
  @spec set_scroll(t(), Scroll.t()) :: t()
  def set_scroll(%__MODULE__{} = panel, %Scroll{} = scroll), do: %{panel | scroll: scroll}

  @spec set_display_start(t(), non_neg_integer()) :: t()
  def set_display_start(%__MODULE__{transcript: projection} = panel, display_start) do
    %{panel | transcript: TranscriptProjection.set_display_start(projection, display_start)}
  end

  @spec stale_unqualified_model?(String.t(), String.t()) :: boolean()
  defp stale_unqualified_model?(model, default_model)
       when model in ["", "unknown"] and default_model not in ["", "unknown"] do
    true
  end

  defp stale_unqualified_model?(model, default_model) do
    AgentConfig.extract_provider_prefix(model) == "" and
      AgentConfig.extract_provider_prefix(default_model) != "" and
      model != default_model
  end

  @doc "Clears the active file mention completion."
  @spec clear_mention_completion(t()) :: t()
  def clear_mention_completion(%__MODULE__{} = panel) do
    %{panel | mention_completion: nil}
  end

  @doc "Records a transcript content revision (streamed text, collapse toggles, new messages). It does not change the presentation epoch."
  @spec bump_message_version(t()) :: t()
  def bump_message_version(%__MODULE__{transcript: projection} = panel) do
    %{panel | transcript: TranscriptProjection.bump_version(projection)}
  end

  @doc "Arms a pending provenance jump (Enter from a code-provenance popup)."
  @spec set_provenance_jump(t(), MingaEditor.Agent.ProvenanceJump.t() | nil) :: t()
  def set_provenance_jump(%__MODULE__{transcript: projection} = panel, jump) do
    %{panel | transcript: TranscriptProjection.set_provenance_jump(projection, jump)}
  end

  @doc "Clears any pending provenance jump (e.g. when the user sends a new prompt)."
  @spec clear_provenance_jump(t()) :: t()
  def clear_provenance_jump(%__MODULE__{transcript: projection} = panel) do
    %{panel | transcript: TranscriptProjection.clear_provenance_jump(projection)}
  end
end
