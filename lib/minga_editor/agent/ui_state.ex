defmodule MingaEditor.Agent.UIState do
  @moduledoc """
  Presentation retained by one conversation, including its transcript, composer, queue, and edit timeline.

  `connection` caches the Session's authoritative connection projection; nil means it has not been attached or hydrated, not that credentials are absent.

  `chat_lifecycle` records whether the Agent pane can display a live conversation. Turn execution and provider credential status are separate.

  Most callers use the functions on this module. Input handlers and
  renderers read the focused UI value from the editor workspace.
  """
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Agent.TranscriptNav
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.Agent.ConnectionPrompt
  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.StartFailure

  @typedoc "Vim mode for the input field when focused."
  @type input_mode :: :insert | :normal | :visual | :visual_line | :operator_pending

  @typedoc "Thinking level for models that support extended reasoning."
  @type thinking_level :: String.t()

  @typedoc "Availability of the Agent chat and the exact attached Session, if any."
  @type chat_lifecycle ::
          :starting | {:conversation, pid()} | {:failed, StartFailure.t()} | :unavailable

  @typedoc "A notification toast."
  @type toast :: %{message: String.t(), icon: String.t(), level: :info | :warning | :error}

  @typedoc "Presentation and draft state for one conversation."
  @type t :: %__MODULE__{
          panel: Panel.t(),
          edit_timeline: EditTimeline.t(),
          activity: Activity.t(),
          toast: toast() | nil,
          toast_queue: :queue.queue(toast()) | nil,
          draft_save: MingaEditor.Agent.DraftSave.t() | nil,
          draft_adoption: reference() | nil,
          queue: QueueSurface.t(),
          connection: ConnectionSnapshot.t() | nil,
          connection_prompt: ConnectionPrompt.t() | nil,
          pending_volatile_recall: {pid(), reference(), reference()} | nil,
          unacked_volatile_recalls: {pid(), reference(), [reference()]} | nil,
          chat_lifecycle: chat_lifecycle()
        }

  defstruct panel: %Panel{},
            edit_timeline: EditTimeline.new(),
            activity: Activity.new(),
            toast: nil,
            toast_queue: nil,
            draft_save: nil,
            draft_adoption: nil,
            queue: %QueueSurface{},
            connection: nil,
            connection_prompt: nil,
            pending_volatile_recall: nil,
            unacked_volatile_recalls: nil,
            chat_lifecycle: :starting

  # Placeholder prefix used in input lines to represent a collapsed paste block.
  @paste_placeholder_prefix "\0PASTE:"
  @max_unacked_volatile_recalls 64
  @prompt_history_limit 100

  @doc "Creates a new UIState with credential-aware panel defaults."
  @spec new(Minga.Config.Options.server()) :: t()
  def new(options_server \\ Minga.Config.Options),
    do: %__MODULE__{panel: Panel.new(options_server)}

  @doc "Installs the next projection returned by the queue surface owner."
  @spec install_queue(t(), QueueSurface.t()) :: t()
  def install_queue(%__MODULE__{} = state, %QueueSurface{} = queue), do: %{state | queue: queue}

  @doc "Returns queue focus to the current surface without restoring the old focus."
  @spec blur_queue(t()) :: t()
  def blur_queue(%__MODULE__{} = state) do
    case QueueSurface.close(state.queue) do
      {:closed, _return, queue} -> clear_prefix(%{state | queue: queue})
      :not_focused -> state
    end
  end

  @doc """
  Installs the observed chat lifecycle without changing the live draft or conversation.

  A failed start enters only through `fail_start/2`, which requires a classified `StartFailure`.
  """
  @spec transition_chat(t(), :starting | {:conversation, pid()} | :unavailable) :: t()
  def transition_chat(%__MODULE__{} = state, lifecycle)
      when lifecycle in [:starting, :unavailable],
      do: retire_chat_queue(state, lifecycle)

  def transition_chat(%__MODULE__{} = state, {:conversation, session} = lifecycle)
      when is_pid(session),
      do: %{state | chat_lifecycle: lifecycle}

  @doc "Shows a failed start with its cause and remedy, keeping the draft."
  @spec fail_start(t(), StartFailure.t()) :: t()
  def fail_start(%__MODULE__{} = state, %StartFailure{} = failure),
    do: retire_chat_queue(state, {:failed, failure})

  @doc """
  Restores a lifecycle observed earlier on this value, such as one saved across an event dispatch.

  Use `transition_chat/2` or `fail_start/2` to install a new lifecycle.
  """
  @spec restore_chat(t(), chat_lifecycle()) :: t()
  def restore_chat(%__MODULE__{} = state, {:failed, %StartFailure{} = failure}),
    do: fail_start(state, failure)

  def restore_chat(%__MODULE__{} = state, lifecycle), do: transition_chat(state, lifecycle)

  @spec retire_chat_queue(t(), chat_lifecycle()) :: t()
  defp retire_chat_queue(state, lifecycle) do
    state = blur_queue(state)
    %{state | chat_lifecycle: lifecycle, queue: QueueSurface.bind(state.queue, nil)}
  end

  @doc """
  The model label the chat header shows for this lifecycle.

  A starting tab shows its configured model, else "Starting…". A failed start never claims to be resolving a model: it reads "No model configured" without credentials and "Not started" otherwise. A tab with no session reads "No session"; a live conversation shows the panel's model.
  """
  @spec model_label(t()) :: String.t()
  def model_label(%__MODULE__{chat_lifecycle: :starting, panel: panel}) do
    if Panel.configured_model?(panel), do: Panel.chat_model_label(panel), else: "Starting…"
  end

  def model_label(%__MODULE__{
        chat_lifecycle: {:failed, _failure},
        panel: %Panel{credential_readiness: :unconfigured}
      }),
      do: "No model configured"

  def model_label(%__MODULE__{chat_lifecycle: {:failed, _failure}}), do: "Not started"
  def model_label(%__MODULE__{chat_lifecycle: :unavailable}), do: "No session"

  def model_label(%__MODULE__{chat_lifecycle: {:conversation, _session}, panel: panel}),
    do: Panel.chat_model_label(panel)

  @doc "Whether a live conversation is still resolving its model identity, so its label is a placeholder rather than a model."
  @spec model_resolving?(t()) :: boolean()
  def model_resolving?(%__MODULE__{chat_lifecycle: {:conversation, _session}, panel: panel}),
    do: Panel.model_resolving?(panel)

  def model_resolving?(%__MODULE__{}), do: false

  @doc "The failure the tab shows when its start failed, otherwise nil."
  @spec start_failure(t()) :: StartFailure.t() | nil
  def start_failure(%__MODULE__{chat_lifecycle: {:failed, %StartFailure{} = failure}}),
    do: failure

  def start_failure(%__MODULE__{}), do: nil

  @doc "The kind of remedy a failed start offers, for keymap context and rendering, otherwise nil."
  @spec start_remedy(t()) :: :retry | :set_up_provider | nil
  def start_remedy(%__MODULE__{chat_lifecycle: {:failed, %StartFailure{remedy: {kind, _}}}})
      when kind in [:retry, :new_session],
      do: :retry

  def start_remedy(%__MODULE__{
        chat_lifecycle: {:failed, %StartFailure{remedy: :set_up_provider}}
      }),
      do: :set_up_provider

  def start_remedy(%__MODULE__{}), do: nil

  @doc """
  The id of the connected Session's task, or nil before a connection is known.

  It is the task id the Session's tool edits carry into buffers as their author, `Minga.Buffer.Author.minga/1` (#4047).
  """
  @spec task_id(t()) :: String.t() | nil
  def task_id(%__MODULE__{connection: %{target: %{session_id: session_id}}})
      when is_binary(session_id),
      do: session_id

  def task_id(%__MODULE__{}), do: nil

  @doc "Caches canonical connection facts without changing draft, focus, history or scroll."
  @spec project_connection(t(), ConnectionSnapshot.t()) :: t()
  def project_connection(%__MODULE__{panel: panel} = state, %ConnectionSnapshot{} = connection) do
    panel =
      panel
      |> Panel.set_credential_readiness(connection.credential_readiness)
      |> Panel.project_connection_model(connection)
      |> Panel.project_model_problem(ConnectionSnapshot.resolution_message(connection))

    state = retire_previous_changes(state, connection)

    prompt = current_connection_prompt(state.connection_prompt, connection)
    queue = queue_for_connection(state.queue, connection)

    state = %{
      state
      | connection: connection,
        panel: panel,
        connection_prompt: prompt,
        queue: queue,
        pending_volatile_recall:
          pending_volatile_recall_for_connection(state.pending_volatile_recall, connection),
        unacked_volatile_recalls:
          unacked_volatile_recalls_for_connection(state.unacked_volatile_recalls, connection)
    }

    restore_chat(state, connection_lifecycle(connection, state.chat_lifecycle))
  end

  @spec pending_volatile_recall_for_connection(
          {pid(), reference(), reference()} | nil,
          ConnectionSnapshot.t()
        ) :: {pid(), reference(), reference()} | nil
  defp pending_volatile_recall_for_connection(
         {session, conversation, _recall_ref} = pending,
         %ConnectionSnapshot{target: %{session: session}, conversation: conversation}
       ),
       do: pending

  defp pending_volatile_recall_for_connection(_pending, _connection), do: nil

  @spec unacked_volatile_recalls_for_connection(
          {pid(), reference(), [reference()]} | nil,
          ConnectionSnapshot.t()
        ) :: {pid(), reference(), [reference()]} | nil
  defp unacked_volatile_recalls_for_connection(
         {session, conversation, _refs} = unacked,
         %ConnectionSnapshot{target: %{session: session}, conversation: conversation}
       ),
       do: unacked

  defp unacked_volatile_recalls_for_connection(_unacked, _connection), do: nil

  @doc "Returns installed-but-unacknowledged volatile recall receipts for the exact connection."
  @spec unacked_volatile_recall_refs(t(), pid(), reference()) :: [reference()]
  def unacked_volatile_recall_refs(
        %__MODULE__{unacked_volatile_recalls: {session, conversation, refs}},
        session,
        conversation
      )
      when is_pid(session) and is_reference(conversation),
      do: Enum.reverse(refs)

  def unacked_volatile_recall_refs(%__MODULE__{}, _session, _conversation), do: []

  @doc "Marks a pending recall receipt as installed in the composer while waiting for Session ack."
  @spec mark_volatile_recall_installed(t(), pid(), reference(), reference()) :: t()
  def mark_volatile_recall_installed(%__MODULE__{} = state, session, conversation, recall_ref)
      when is_pid(session) and is_reference(conversation) and is_reference(recall_ref) do
    existing =
      case state.unacked_volatile_recalls do
        {^session, ^conversation, refs} -> refs
        _other -> []
      end

    refs =
      if recall_ref in existing do
        existing
      else
        Enum.take([recall_ref | existing], @max_unacked_volatile_recalls)
      end

    state
    |> clear_volatile_recall(session, conversation, recall_ref)
    |> Map.put(:unacked_volatile_recalls, {session, conversation, refs})
  end

  @doc "Removes an installed volatile recall receipt once Session confirms settlement."
  @spec ack_volatile_recall(t(), pid(), reference(), reference()) :: t()
  def ack_volatile_recall(
        %__MODULE__{unacked_volatile_recalls: {session, conversation, refs}} = state,
        session,
        conversation,
        recall_ref
      )
      when is_pid(session) and is_reference(conversation) and is_reference(recall_ref) do
    remaining = List.delete(refs, recall_ref)

    unacked =
      if remaining == [],
        do: nil,
        else: {session, conversation, remaining}

    %{state | unacked_volatile_recalls: unacked}
  end

  def ack_volatile_recall(%__MODULE__{} = state, _session, _conversation, _recall_ref), do: state

  @doc "Starts or reuses a pending remote volatile recall receipt for the exact connection."
  @spec begin_volatile_recall(t(), pid(), reference()) :: {reference(), t()}
  def begin_volatile_recall(
        %__MODULE__{
          connection: %{target: %{session: session}, conversation: conversation},
          pending_volatile_recall: {session, conversation, existing_ref}
        } = state,
        session,
        conversation
      )
      when is_pid(session) and is_reference(conversation) and is_reference(existing_ref),
      do: {existing_ref, state}

  def begin_volatile_recall(
        %__MODULE__{connection: %{target: %{session: session}, conversation: conversation}} =
          state,
        session,
        conversation
      )
      when is_pid(session) and is_reference(conversation) do
    recall_ref = make_ref()
    {recall_ref, %{state | pending_volatile_recall: {session, conversation, recall_ref}}}
  end

  @doc "Clears the pending remote volatile recall receipt when the exact attempt finishes."
  @spec clear_volatile_recall(t(), pid(), reference(), reference() | nil) :: t()
  def clear_volatile_recall(
        %__MODULE__{pending_volatile_recall: {session, conversation, recall_ref}} = state,
        session,
        conversation,
        recall_ref
      ),
      do: %{state | pending_volatile_recall: nil}

  def clear_volatile_recall(%__MODULE__{} = state, _session, _conversation, _recall_ref),
    do: state

  @spec queue_for_connection(QueueSurface.t(), ConnectionSnapshot.t()) :: QueueSurface.t()
  defp queue_for_connection(
         %QueueSurface{origin: {_, session, record}} = queue,
         %ConnectionSnapshot{
           persistent_drafts?: true,
           target: %{session: session, session_id: record}
         }
       ),
       do: queue

  defp queue_for_connection(queue, _connection), do: QueueSurface.bind(queue, nil)

  @spec connection_lifecycle(ConnectionSnapshot.t(), chat_lifecycle()) :: chat_lifecycle()
  defp connection_lifecycle(
         %ConnectionSnapshot{problem: {:provider, :startup_failed}},
         {:failed, _failure} = previous
       ),
       do: previous

  defp connection_lifecycle(%ConnectionSnapshot{problem: {:provider, :startup_failed}} = c, _),
    do: {:failed, StartFailure.provider_startup_failed(c)}

  defp connection_lifecycle(%ConnectionSnapshot{provider_phase: :starting}, _), do: :starting

  defp connection_lifecycle(%ConnectionSnapshot{target: %{session: session}}, _),
    do: {:conversation, session}

  @spec retire_previous_changes(t(), ConnectionSnapshot.t()) :: t()
  defp retire_previous_changes(
         %{connection: %ConnectionSnapshot{target: %{session: pid}, conversation: previous}} =
           state,
         %ConnectionSnapshot{target: %{session: pid}, conversation: current}
       )
       when is_reference(current) and previous != current,
       do: reset_edit_timeline(state)

  defp retire_previous_changes(
         %{
           connection: %ConnectionSnapshot{
             target: %{session: old_session, session_id: old_id}
           }
         } = state,
         %ConnectionSnapshot{target: %{session: new_session, session_id: new_id}}
       )
       when old_session != new_session or old_id != new_id,
       do: reset_edit_timeline(state)

  defp retire_previous_changes(state, _connection), do: state

  @doc "Installs acknowledgement metadata without changing the live prompt buffer."
  @spec project_draft_save(t(), MingaEditor.Agent.DraftSave.t() | nil) :: t()
  def project_draft_save(%__MODULE__{} = state, save), do: %{state | draft_save: save}

  @doc "Remembers the exact outstanding input operation without retaining the input."
  @spec offer_connection_prompt(t(), ConnectionPrompt.t()) :: t()
  def offer_connection_prompt(%__MODULE__{} = state, %ConnectionPrompt{} = prompt) do
    if ConnectionPrompt.current?(prompt, state.connection),
      do: %{state | connection_prompt: prompt},
      else: state
  end

  @doc "Removes only the specified outstanding input request."
  @spec retire_connection_prompt(t(), ConnectionPrompt.t()) :: t()
  def retire_connection_prompt(%__MODULE__{connection_prompt: prompt} = state, prompt),
    do: %{state | connection_prompt: nil}

  def retire_connection_prompt(%__MODULE__{} = state, _prompt), do: state

  @spec current_connection_prompt(ConnectionPrompt.t() | nil, ConnectionSnapshot.t()) ::
          ConnectionPrompt.t() | nil
  defp current_connection_prompt(nil, _connection), do: nil

  defp current_connection_prompt(prompt, connection) do
    if ConnectionPrompt.current?(prompt, connection), do: prompt, else: nil
  end

  @doc "Projects credential facts only until an authoritative connection snapshot is attached."
  @spec project_credential_readiness(t(), MingaAgent.Credentials.readiness()) :: t()
  def project_credential_readiness(
        %__MODULE__{connection: %ConnectionSnapshot{}} = state,
        _readiness
      ),
      do: state

  def project_credential_readiness(%__MODULE__{connection: nil, panel: panel} = state, readiness),
    do: %{state | panel: Panel.set_credential_readiness(panel, readiness)}

  @doc "Drops a retired Session's cached connection without discarding its draft."
  @spec clear_connection(t()) :: t()
  def clear_connection(%__MODULE__{} = state),
    do: %{
      state
      | connection: nil,
        connection_prompt: nil,
        queue: QueueSurface.bind(state.queue, nil)
    }

  @doc "Attaches the process-backed prompt buffer to this UI value."
  @spec attach_prompt_buffer(t(), pid()) :: t()
  def attach_prompt_buffer(%__MODULE__{panel: panel} = state, pid) when is_pid(pid) do
    %{
      state
      | panel: %{
          panel
          | prompt_buffer: pid,
            prompt_viewport: %MingaEditor.Agent.PromptViewport{}
        }
    }
  end

  @doc "Forgets a dead prompt buffer while preserving prompt metadata."
  @spec detach_prompt_buffer(t()) :: t()
  def detach_prompt_buffer(%__MODULE__{panel: panel} = state) do
    %{
      state
      | panel: %{panel | prompt_buffer: nil, prompt_viewport: %MingaEditor.Agent.PromptViewport{}}
    }
  end

  @doc "Records metadata shared by ordinary prompt edits."
  @spec record_prompt_edit(t()) :: t()
  def record_prompt_edit(%__MODULE__{panel: panel} = state) do
    index = if is_nil(panel.history_preview), do: -1, else: panel.history_index
    select_prompt_history(state, index, panel.history_preview)
  end

  @doc "Records that a recalled prompt replaced the draft an earlier send may have taken."
  @spec adopt_prompt(t()) :: t()
  def adopt_prompt(%__MODULE__{} = state) do
    %{state | draft_adoption: make_ref()}
    |> project_draft_save(MingaEditor.Agent.DraftSave.supersede_input(state.draft_save))
    |> record_prompt_edit()
  end

  @doc "Resets prompt history selection, collapsed-paste metadata, draft images, and locked file mentions, as a send or clear does."
  @spec reset_prompt_metadata(t()) :: t()
  def reset_prompt_metadata(%__MODULE__{panel: panel} = state) do
    %{
      state
      | panel: %{
          panel
          | history_index: -1,
            history_preview: nil,
            history_selection: nil,
            pasted_blocks: [],
            draft_images: MingaAgent.DraftImages.reset(panel.draft_images),
            draft_file_mentions: MingaAgent.DraftFileMentions.reset(panel.draft_file_mentions),
            mention_statuses: %{}
        }
    }
  end

  @doc "Registers a locked file mention path and returns its fresh wire object id and updated UI state."
  @spec add_draft_file_mention(t(), String.t()) ::
          {:ok, MingaAgent.DraftFileMentions.object_id(), t()} | :exhausted
  def add_draft_file_mention(%__MODULE__{panel: panel} = state, path) when is_binary(path) do
    case MingaAgent.DraftFileMentions.add(panel.draft_file_mentions, path) do
      {:ok, object_id, mentions} ->
        {:ok, object_id, %{state | panel: %{panel | draft_file_mentions: mentions}}}

      :exhausted ->
        :exhausted
    end
  end

  @doc "Takes fresh object ids for images about to be attached. They are used up even if the attach fails."
  @spec reserve_draft_images(t(), pos_integer()) ::
          {[MingaAgent.DraftImages.object_id()], t()} | :exhausted
  def reserve_draft_images(%__MODULE__{panel: panel} = state, count) do
    case MingaAgent.DraftImages.reserve(panel.draft_images, count) do
      {ids, images} -> {ids, %{state | panel: %{panel | draft_images: images}}}
      :exhausted -> :exhausted
    end
  end

  @doc "Adds images the session stored for this draft."
  @spec put_draft_images(t(), [
          {MingaAgent.DraftImages.object_id(), MingaAgent.DraftImages.Image.t()}
        ]) ::
          t()
  def put_draft_images(%__MODULE__{panel: panel} = state, added) do
    images =
      Enum.reduce(added, panel.draft_images, fn {object_id, image}, images ->
        MingaAgent.DraftImages.put(images, object_id, image)
      end)

    %{state | panel: %{panel | draft_images: images}}
  end

  @doc "Remembers an image attach waiting for the session to store its copies."
  @spec track_image_attach(t(), reference(), MingaEditor.Agent.ImageAttach.pending()) :: t()
  def track_image_attach(%__MODULE__{panel: panel} = state, ref, pending) when is_reference(ref),
    do: %{state | panel: %{panel | image_attaches: Map.put(panel.image_attaches, ref, pending)}}

  @doc "Holds an image attach that arrived while the draft was being written."
  @spec hold_image_attach(t(), MingaEditor.Agent.ImageAttach.held()) :: t()
  def hold_image_attach(%__MODULE__{panel: panel} = state, held),
    do: %{state | panel: %{panel | held_image_attaches: [held | panel.held_image_attaches]}}

  @doc "Takes every held image attach, oldest first."
  @spec take_held_image_attaches(t()) :: {[MingaEditor.Agent.ImageAttach.held()], t()}
  def take_held_image_attaches(%__MODULE__{panel: panel} = state),
    do:
      {Enum.reverse(panel.held_image_attaches),
       %{state | panel: %{panel | held_image_attaches: []}}}

  @doc "Rebinds held image attaches targeting `old_buffer` to `new_buffer` after a saved draft replaces the prompt buffer."
  @spec rebind_held_image_attaches(t(), pid(), pid()) ::
          {[MingaEditor.Agent.ImageAttach.attempt()], t()}
  def rebind_held_image_attaches(%__MODULE__{panel: panel} = state, old_buffer, new_buffer)
      when is_pid(old_buffer) and is_pid(new_buffer) do
    {rebound_attaches, rebound_attempts} =
      Enum.map_reduce(panel.held_image_attaches, [], fn
        {%{buffer: ^old_buffer} = attempt, results}, acc ->
          updated = %{attempt | buffer: new_buffer}
          {{updated, results}, [updated | acc]}

        other, acc ->
          {other, acc}
      end)

    {Enum.reverse(rebound_attempts),
     %{state | panel: %{panel | held_image_attaches: rebound_attaches}}}
  end

  @doc "Takes the image attach a session answer belongs to, if any."
  @spec take_image_attach(t(), reference()) ::
          {MingaEditor.Agent.ImageAttach.pending() | nil, t()}
  def take_image_attach(%__MODULE__{panel: panel} = state, ref) do
    {pending, attaches} = Map.pop(panel.image_attaches, ref)
    {pending, %{state | panel: %{panel | image_attaches: attaches}}}
  end

  @doc "Remembers a text snapshot batch waiting for the session to store its copies."
  @spec track_text_attach(t(), reference(), MingaEditor.Agent.ImageAttach.pending_texts()) :: t()
  def track_text_attach(%__MODULE__{panel: panel} = state, ref, pending) when is_reference(ref),
    do: %{state | panel: %{panel | text_attaches: Map.put(panel.text_attaches, ref, pending)}}

  @doc "Takes the text snapshot batch a session answer belongs to, if any."
  @spec take_text_attach(t(), reference()) ::
          {MingaEditor.Agent.ImageAttach.pending_texts() | nil, t()}
  def take_text_attach(%__MODULE__{panel: panel} = state, ref) do
    {pending, attaches} = Map.pop(panel.text_attaches, ref)
    {pending, %{state | panel: %{panel | text_attaches: attaches}}}
  end

  @doc "Holds a text snapshot batch that arrived while the draft was being written."
  @spec hold_text_attach(t(), MingaEditor.Agent.ImageAttach.held_texts()) :: t()
  def hold_text_attach(%__MODULE__{panel: panel} = state, held),
    do: %{state | panel: %{panel | held_text_attaches: [held | panel.held_text_attaches]}}

  @doc "Takes every held text snapshot batch, oldest first."
  @spec take_held_text_attaches(t()) :: {[MingaEditor.Agent.ImageAttach.held_texts()], t()}
  def take_held_text_attaches(%__MODULE__{panel: panel} = state),
    do:
      {Enum.reverse(panel.held_text_attaches),
       %{state | panel: %{panel | held_text_attaches: []}}}

  @doc "Installs the images of a restored draft, keeping this composer's object ids counting forward."
  @spec restore_draft_images(t(), MingaAgent.DraftImages.t()) :: t()
  def restore_draft_images(%__MODULE__{panel: panel} = state, %MingaAgent.DraftImages{} = saved) do
    %{
      state
      | panel: %{panel | draft_images: MingaAgent.DraftImages.merge(panel.draft_images, saved)}
    }
  end

  @doc "Clears collapsed-paste metadata after complete prompt replacement."
  @spec reset_paste_metadata(t()) :: t()
  def reset_paste_metadata(%__MODULE__{panel: panel} = state) do
    record_prompt_edit(%{state | panel: %{panel | pasted_blocks: []}})
  end

  @doc "Installs paste metadata for the restored prompt's placeholder positions."
  @spec restore_prompt_pastes(t(), [MingaAgent.DraftSnapshot.paste_block()]) :: t()
  def restore_prompt_pastes(%__MODULE__{panel: panel} = state, saved) do
    blocks = Enum.map(saved, fn {text, expanded?} -> %{text: text, expanded: expanded?} end)

    record_prompt_edit(%{state | panel: %{panel | pasted_blocks: blocks}})
  end

  @doc "Records a submitted prompt in newest-first history order."
  @spec remember_prompt(t(), String.t()) :: t()
  def remember_prompt(%__MODULE__{panel: panel} = state, text) when is_binary(text) do
    panel =
      if is_pid(panel.history_preview),
        do: %{panel | history_index: panel.history_index + 1},
        else: panel

    replace_prompt_history(%{state | panel: panel}, [text | panel.prompt_history])
  end

  @doc "Keeps the newest entries of this conversation's prompt history."
  @spec replace_prompt_history(t(), Enumerable.t()) :: t()
  def replace_prompt_history(%__MODULE__{panel: panel} = state, newest_first) do
    %{state | panel: %{panel | prompt_history: Enum.take(newest_first, @prompt_history_limit)}}
  end

  @doc "Selects a history preview or returns the composer to its draft."
  @spec select_prompt_history(t(), integer(), pid() | nil) :: t()
  def select_prompt_history(%__MODULE__{panel: panel} = state, index, preview)
      when is_integer(index) do
    selection =
      cond do
        is_nil(preview) ->
          nil

        panel.history_preview == preview and panel.history_index == index ->
          panel.history_selection

        true ->
          make_ref()
      end

    panel = %{
      panel
      | history_index: index,
        history_preview: preview,
        history_selection: selection
    }

    %{state | panel: Panel.follow_prompt_cursor(panel)}
  end

  @doc "Appends one collapsed paste block and marks the prompt as freshly edited."
  @spec append_paste_block(t(), String.t()) :: t()
  def append_paste_block(%__MODULE__{panel: panel} = state, text) when is_binary(text) do
    block = %{text: text, expanded: false}
    blocks = Enum.concat(panel.pasted_blocks, [block])
    record_prompt_edit(%{state | panel: %{panel | pasted_blocks: blocks}})
  end

  @doc "Records whether a paste block is expanded in the process-backed prompt."
  @spec mark_paste_expanded(t(), non_neg_integer(), boolean()) :: t()
  def mark_paste_expanded(%__MODULE__{panel: panel} = state, index, expanded?)
      when is_integer(index) and index >= 0 and is_boolean(expanded?) do
    blocks = List.update_at(panel.pasted_blocks, index, &%{&1 | expanded: expanded?})
    record_prompt_edit(%{state | panel: %{panel | pasted_blocks: blocks}})
  end

  @doc "Installs a complete panel projection produced by a named Panel transition."
  @spec replace_panel(t(), Panel.t()) :: t()
  def replace_panel(%__MODULE__{} = state, %Panel{} = panel), do: %{state | panel: panel}

  @doc "Toggles panel visibility."
  @spec toggle(t()) :: t()
  def toggle(%__MODULE__{panel: panel} = state) do
    %{state | panel: %{panel | visible: !panel.visible}}
  end

  @doc "Clears the active file mention completion."
  @spec clear_mention_completion(t()) :: t()
  def clear_mention_completion(%__MODULE__{panel: panel} = state) do
    %{state | panel: Panel.clear_mention_completion(panel)}
  end

  @doc "Installs the activity produced by an Activity transition."
  @spec replace_activity(t(), Activity.t()) :: t()
  def replace_activity(%__MODULE__{} = state, %Activity{} = activity) do
    %{state | activity: activity}
  end

  @doc "Installs the timeline produced by an EditTimeline transition."
  @spec replace_edit_timeline(t(), EditTimeline.t()) :: t()
  def replace_edit_timeline(%__MODULE__{} = state, %EditTimeline{} = timeline) do
    %{state | edit_timeline: timeline}
  end

  @doc "Advances the spinner animation frame."
  @spec tick_spinner(t()) :: t()
  def tick_spinner(%__MODULE__{panel: panel} = state) do
    %{state | panel: %{panel | spinner_frame: panel.spinner_frame + 1}}
  end

  @doc "Returns true if the given line is a paste placeholder token."
  @spec paste_placeholder?(String.t()) :: boolean()
  def paste_placeholder?(line) do
    String.starts_with?(line, @paste_placeholder_prefix)
  end

  @doc "Returns the paste block index for a placeholder line, or nil if not a placeholder."
  @spec paste_block_index(String.t()) :: non_neg_integer() | nil
  def paste_block_index(<<@paste_placeholder_prefix, rest::binary>>) when byte_size(rest) > 0 do
    case Integer.parse(rest) do
      {index, ""} when index >= 0 -> index
      _other -> nil
    end
  end

  def paste_block_index(_line), do: nil

  @doc "Returns the line count for a paste block at the given index."
  @spec paste_block_line_count(t() | [Panel.paste_block()], non_neg_integer()) ::
          non_neg_integer()
  def paste_block_line_count(%__MODULE__{panel: panel}, index) do
    paste_block_line_count(panel.pasted_blocks, index)
  end

  def paste_block_line_count(blocks, index) when is_list(blocks) do
    case Enum.at(blocks, index) do
      %{text: text} -> text |> String.split("\n") |> Enum.count()
      nil -> 0
    end
  end

  # ── Scrolling (delegates to Minga.Editing.Scroll) ────────────────────────────────

  @doc "Returns a renderer-boundary copy whose transcript travels separately as presentation changes."
  @spec render_snapshot(t()) :: t()
  def render_snapshot(%__MODULE__{panel: panel, chat_lifecycle: lifecycle} = state) do
    lifecycle =
      case lifecycle do
        {:failed, failure} -> {:failed, StartFailure.render_snapshot(failure)}
        other -> other
      end

    %{state | panel: Panel.render_snapshot(panel), chat_lifecycle: lifecycle}
  end

  @doc "Records transcript scroll metrics observed during rendering."
  @spec record_scroll_metrics(t(), non_neg_integer(), pos_integer()) :: t()
  def record_scroll_metrics(%__MODULE__{panel: panel} = state, total_lines, visible_height) do
    scroll = Minga.Editing.Scroll.update_metrics(panel.scroll, total_lines, visible_height)
    %{state | panel: Panel.set_scroll(panel, scroll)}
  end

  @doc "Scrolls the content up. Delegates to `Minga.Editing.scroll_up/2`."
  @spec scroll_up(t(), non_neg_integer()) :: t()
  def scroll_up(%__MODULE__{panel: panel} = state, amount) do
    %{state | panel: %{panel | scroll: Minga.Editing.scroll_up(panel.scroll, amount)}}
  end

  @doc "Scrolls the content down. Delegates to `Minga.Editing.scroll_down/2`."
  @spec scroll_down(t(), non_neg_integer()) :: t()
  def scroll_down(%__MODULE__{panel: panel} = state, amount) do
    %{state | panel: %{panel | scroll: Minga.Editing.scroll_down(panel.scroll, amount)}}
  end

  @doc "Pins chat to bottom. Delegates to `Minga.Editing.pin_to_bottom/1` and clears the viewport anchor."
  @spec scroll_to_bottom(t()) :: t()
  def scroll_to_bottom(%__MODULE__{panel: panel} = state) do
    %{
      state
      | panel: %{
          panel
          | scroll: Minga.Editing.pin_to_bottom(panel.scroll),
            viewport_anchor: nil
        }
    }
  end

  @doc """
  Sets the chat pin flag without moving the scroll offset.

  Drives the BEAM-authoritative pin state from a frontend that owns its
  transcript scroll locally (#2654 pin intents). `pinned: true` re-follows the
  bottom and clears the viewport anchor, `pinned: false` pauses
  auto-follow, both without disturbing the concrete offset a round-trip
  frontend still relies on.
  """
  @spec set_pinned(t(), boolean()) :: t()
  def set_pinned(%__MODULE__{panel: panel} = state, true) do
    %{
      state
      | panel: %{
          panel
          | scroll: Minga.Editing.set_pinned(panel.scroll, true),
            viewport_anchor: nil
        }
    }
  end

  def set_pinned(%__MODULE__{panel: panel} = state, false) do
    %{state | panel: %{panel | scroll: Minga.Editing.set_pinned(panel.scroll, false)}}
  end

  @doc "Emits a one-shot transcript scroll command, incrementing `scroll_gen` and clearing `viewport_anchor` on `:bottom` or `:top`."
  @spec trigger_scroll_command(t(), :page_down | :page_up | :bottom | :top) :: t()
  def trigger_scroll_command(%__MODULE__{panel: panel} = state, cmd)
      when cmd in [:page_down, :page_up, :bottom, :top] do
    viewport_anchor = if cmd in [:bottom, :top], do: nil, else: panel.viewport_anchor

    %{
      state
      | panel: %{
          panel
          | scroll_cmd: cmd,
            scroll_gen: panel.scroll_gen + 1,
            viewport_anchor: viewport_anchor
        }
    }
  end

  @doc "Records the stable transcript entry and code block currently in view for the active epoch; `entry_id == 0` clears the anchor and mismatched epochs are ignored."
  @spec set_viewport_anchor(t(), non_neg_integer(), non_neg_integer(), integer()) :: t()
  def set_viewport_anchor(%__MODULE__{panel: panel} = state, epoch, entry_id, block_index)
      when is_integer(epoch) and epoch >= 0 and is_integer(entry_id) and entry_id >= 0 and
             is_integer(block_index) and block_index >= -1 do
    current_epoch = TranscriptProjection.presentation_epoch(panel.transcript)

    cond do
      epoch != current_epoch ->
        state

      entry_id == 0 ->
        %{state | panel: %{panel | viewport_anchor: nil}}

      true ->
        scroll =
          case TranscriptProjection.start_line(panel.transcript, entry_id) do
            line when is_integer(line) -> Minga.Editing.Scroll.set_offset(panel.scroll, line)
            nil -> Minga.Editing.Scroll.set_pinned(panel.scroll, false)
          end

        %{state | panel: %{panel | viewport_anchor: {entry_id, block_index}, scroll: scroll}}
    end
  end

  @doc "Scrolls to top. Delegates to `Minga.Editing.scroll_to_top/1`."
  @spec scroll_to_top(t()) :: t()
  def scroll_to_top(%__MODULE__{panel: panel} = state) do
    %{state | panel: %{panel | scroll: Minga.Editing.scroll_to_top(panel.scroll)}}
  end

  @doc "Focuses the draft in chat, or releases input without changing the selected body."
  @spec set_input_focused(t(), boolean()) :: t()
  def set_input_focused(%__MODULE__{} = state, true) do
    state = state |> blur_queue() |> clear_prefix()
    %{state | panel: %{state.panel | input_focused: true, focused_transcript_item: nil}}
  end

  def set_input_focused(%__MODULE__{panel: panel} = state, false) do
    clear_prefix(%{
      state
      | panel: Panel.clear_mention_completion(%{panel | input_focused: false})
    })
  end

  @doc """
  Clears the chat display without affecting conversation history.

  Sets `transcript.display_start` to the given message count so the renderer skips all messages before this point. Scrolls to bottom.
  """
  @spec clear_display(t(), non_neg_integer()) :: t()
  def clear_display(%__MODULE__{panel: panel} = state, message_count) do
    panel =
      panel
      |> Panel.set_display_start(message_count)
      |> Panel.set_scroll(Minga.Editing.new_scroll())

    %{state | panel: %{panel | viewport_anchor: nil}}
  end

  # ── Model/provider config ──────────────────────────────────────────────────

  @doc "The model the attached session runs on, or nil before a session's connection is attached."
  @spec model_selection(t()) :: MingaAgent.ModelSelection.t() | nil
  def model_selection(%__MODULE__{connection: %ConnectionSnapshot{model_selection: selection}}),
    do: selection

  def model_selection(%__MODULE__{}), do: nil

  @doc "The model selection waiting for the attached session's next model request, or nil when none waits."
  @spec queued_model_selection(t()) :: MingaAgent.ModelSelection.t() | nil
  def queued_model_selection(%__MODULE__{
        connection: %ConnectionSnapshot{queued_model_selection: selection}
      }),
      do: selection

  def queued_model_selection(%__MODULE__{}), do: nil

  @doc "Makes the next session started in this workspace run on `selection`'s exact route."
  @spec start_on_model(t(), MingaAgent.ModelSelection.t()) :: t()
  def start_on_model(%__MODULE__{panel: panel} = state, %MingaAgent.ModelSelection{} = selection),
    do: %{state | panel: Panel.start_on_model(panel, selection)}

  @doc "Projects model facts only until an authoritative connection snapshot is attached."
  @spec project_model_selection(t(), MingaAgent.ModelSelection.t() | nil) :: t()
  def project_model_selection(%__MODULE__{connection: %ConnectionSnapshot{}} = state, _selection),
    do: state

  def project_model_selection(%__MODULE__{} = state, nil), do: state

  def project_model_selection(
        %__MODULE__{panel: panel} = state,
        %MingaAgent.ModelSelection{} = selection
      ) do
    %{state | panel: Panel.project_model_selection(panel, selection)}
  end

  @doc """
  Returns the contributed route id the attached session's model runs through, or nil for a built-in provider or before a connection is attached.
  """
  @spec contributed_route_id(t()) :: String.t() | nil
  def contributed_route_id(%__MODULE__{
        connection: %ConnectionSnapshot{
          model_selection: %MingaAgent.ModelSelection{
            route: %MingaAgent.ModelSelection.Route{origin: {:contributed, route_id, _model}}
          }
        }
      }),
      do: route_id

  def contributed_route_id(%__MODULE__{}), do: nil

  @doc "Sets the thinking level."
  @spec set_thinking_level(t(), String.t() | nil) :: t()
  def set_thinking_level(%__MODULE__{panel: panel} = state, level) do
    %{state | panel: %{panel | thinking_level: level}}
  end

  @doc "Sets the model name."
  @spec set_model_name(t(), String.t()) :: t()
  def set_model_name(%__MODULE__{panel: panel} = state, model) do
    %{state | panel: Panel.set_model_name(panel, model)}
  end

  @doc "Sets the provider name."
  @spec set_provider_name(t(), String.t()) :: t()
  def set_provider_name(%__MODULE__{panel: panel} = state, provider) do
    %{state | panel: Panel.set_provider_name(panel, provider)}
  end

  @doc "Sets the scroll offset to an absolute value. Unpins from bottom."
  @spec set_scroll(t(), non_neg_integer()) :: t()
  def set_scroll(%__MODULE__{panel: panel} = state, offset)
      when is_integer(offset) and offset >= 0 do
    %{state | panel: %{panel | scroll: Minga.Editing.set_scroll_offset(panel.scroll, offset)}}
  end

  @doc "Returns the transcript's pending key sequence."
  @spec pending_prefix(t()) :: Minga.Keymap.Bindings.Node.t() | nil
  def pending_prefix(%__MODULE__{panel: panel}), do: panel.pending_prefix

  @doc "Sets a pending transcript key sequence."
  @spec set_prefix(t(), Minga.Keymap.Bindings.Node.t()) :: t()
  def set_prefix(%__MODULE__{panel: panel} = state, %Minga.Keymap.Bindings.Node{} = prefix),
    do: %{state | panel: %{panel | pending_prefix: prefix}}

  @doc "Clears the transcript's pending key sequence."
  @spec clear_prefix(t()) :: t()
  def clear_prefix(%__MODULE__{panel: %{pending_prefix: nil}} = state), do: state

  def clear_prefix(%__MODULE__{panel: panel} = state),
    do: %{state | panel: %{panel | pending_prefix: nil}}

  @doc "Discards transient transcript controls without changing the draft or connection."
  @spec blur_transcript(t()) :: t()
  def blur_transcript(
        %__MODULE__{
          panel: %{
            pending_prefix: nil,
            help_visible: false,
            session_details: nil,
            focused_transcript_item: nil
          }
        } = state
      ),
      do: state

  def blur_transcript(%__MODULE__{panel: panel} = state),
    do: %{
      state
      | panel: %{
          panel
          | pending_prefix: nil,
            help_visible: false,
            session_details: nil,
            focused_transcript_item: nil
        }
    }

  # ── Transcript keyboard focus ────────────────────────────────────────────────

  @doc "Focuses an explicit navigable transcript item target, or clears focus when nil."
  @spec focus_transcript_item(t(), TranscriptNav.target() | nil) :: t()
  def focus_transcript_item(%__MODULE__{panel: panel} = state, target) do
    %{state | panel: %{panel | focused_transcript_item: target}}
  end

  @doc "Focuses the last navigable transcript item, or clears focus if none exist."
  @spec focus_latest_transcript_item(t(), [TranscriptNav.item()]) :: t()
  def focus_latest_transcript_item(%__MODULE__{panel: panel} = state, items)
      when is_list(items) do
    %{state | panel: %{panel | focused_transcript_item: TranscriptNav.last(items)}}
  end

  @doc "Focuses the first navigable transcript item, or clears focus if none exist."
  @spec focus_first_transcript_item(t(), [TranscriptNav.item()]) :: t()
  def focus_first_transcript_item(%__MODULE__{panel: panel} = state, items)
      when is_list(items) do
    %{state | panel: %{panel | focused_transcript_item: TranscriptNav.first(items)}}
  end

  @doc "Steps transcript keyboard focus forward or backward across navigable items."
  @spec step_transcript_focus(t(), :next | :prev, [TranscriptNav.item()]) :: t()
  def step_transcript_focus(%__MODULE__{panel: panel} = state, direction, items)
      when direction in [:next, :prev] and is_list(items) do
    next = TranscriptNav.step(items, panel.focused_transcript_item, direction)
    %{state | panel: %{panel | focused_transcript_item: next}}
  end

  @doc "Clears transcript keyboard focus without changing the composer or rail toggle counter."
  @spec clear_transcript_focus(t()) :: t()
  def clear_transcript_focus(%__MODULE__{panel: %{focused_transcript_item: nil}} = state),
    do: state

  def clear_transcript_focus(%__MODULE__{panel: panel} = state),
    do: %{state | panel: %{panel | focused_transcript_item: nil}}

  @doc "Emits a one-shot expand/collapse signal for the activity rail anchored at `entry_id`."
  @spec trigger_rail_toggle(t(), pos_integer()) :: t()
  def trigger_rail_toggle(%__MODULE__{panel: panel} = state, entry_id)
      when is_integer(entry_id) and entry_id > 0 do
    %{
      state
      | panel: %{
          panel
          | rail_toggle_entry_id: entry_id,
            rail_toggle_gen: panel.rail_toggle_gen + 1
        }
    }
  end

  @doc "Emits a one-shot rail toggle signal when the focused transcript item is an activity rail; no-op otherwise."
  @spec toggle_focused_rail(t(), [TranscriptNav.item()]) :: t()
  def toggle_focused_rail(%__MODULE__{panel: panel} = state, items) when is_list(items) do
    case panel.focused_transcript_item do
      {entry_id, -1} = target ->
        if TranscriptNav.kind_for(items, target) == :rail do
          trigger_rail_toggle(state, entry_id)
        else
          state
        end

      _other ->
        state
    end
  end

  @doc "Toggles the conversation help overlay."
  @spec toggle_help(t()) :: t()
  def toggle_help(%__MODULE__{panel: panel} = state),
    do: %{state | panel: %{panel | help_visible: not panel.help_visible}}

  @doc "Dismisses the conversation help overlay."
  @spec dismiss_help(t()) :: t()
  def dismiss_help(%__MODULE__{panel: panel} = state),
    do: %{state | panel: %{panel | help_visible: false}}

  @doc "Opens or updates the on-demand Session Details surface with the given usage summary."
  @spec open_session_details(t(), MingaAgent.Session.usage_summary()) :: t()
  def open_session_details(%__MODULE__{panel: panel} = state, %{session_id: _} = summary) do
    offer_id = panel.next_session_details_offer
    details = MingaEditor.Agent.SessionDetails.new(offer_id, summary)

    %{
      state
      | panel: %{
          panel
          | session_details: details,
            next_session_details_offer: offer_id + 1
        }
    }
  end

  @doc "Dismisses the on-demand Session Details surface."
  @spec dismiss_session_details(t()) :: t()
  def dismiss_session_details(%__MODULE__{panel: %{session_details: nil}} = state), do: state

  def dismiss_session_details(%__MODULE__{panel: panel} = state),
    do: %{state | panel: %{panel | session_details: nil}}

  @doc """
  Records the attached conversation's latest context usage: the total, the part the provider
  reported (nil when all of it is estimated), and the model's window (nil when unknown).
  """
  @spec record_context_estimate(
          t(),
          non_neg_integer(),
          non_neg_integer() | nil,
          pos_integer() | nil
        ) :: t()
  def record_context_estimate(
        %__MODULE__{panel: panel} = state,
        tokens,
        reported \\ nil,
        window \\ nil
      ),
      do: %{
        state
        | panel: %{
            panel
            | context_estimate: tokens,
              context_reported: reported,
              context_window: window
          }
      }

  @doc "Starts a transcript search, saving the current scroll position."
  @spec start_search(t(), non_neg_integer()) :: t()
  def start_search(%__MODULE__{panel: panel} = ui, scroll),
    do: %{ui | panel: Panel.start_search(panel, scroll)}

  @doc "Starts a transcript search, saving current scroll, pin, focus, and viewport anchor."
  @spec start_transcript_search(t()) :: t()
  def start_transcript_search(%__MODULE__{panel: panel} = ui) do
    %{
      ui
      | panel:
          Panel.start_search(
            panel,
            panel.scroll.offset,
            panel.scroll.pinned,
            panel.focused_transcript_item,
            panel.viewport_anchor
          )
    }
  end

  @spec searching?(t()) :: boolean()
  def searching?(%__MODULE__{panel: panel}), do: Panel.searching?(panel)

  @spec search_input_active?(t()) :: boolean()
  def search_input_active?(%__MODULE__{panel: panel}), do: Panel.search_input_active?(panel)

  @spec update_search_query(t(), String.t()) :: t()
  def update_search_query(%__MODULE__{panel: panel} = ui, query),
    do: %{ui | panel: Panel.update_search_query(panel, query)}

  @spec set_search_matches(t(), [Panel.search_match()]) :: t()
  def set_search_matches(%__MODULE__{panel: panel} = ui, matches),
    do: %{ui | panel: Panel.set_search_matches(panel, matches)}

  @spec next_search_match(t()) :: t()
  def next_search_match(%__MODULE__{panel: panel} = ui),
    do: %{ui | panel: Panel.next_search_match(panel)}

  @spec prev_search_match(t()) :: t()
  def prev_search_match(%__MODULE__{panel: panel} = ui),
    do: %{ui | panel: Panel.prev_search_match(panel)}

  @spec step_search_match(t(), :next | :prev) :: {t(), boolean()}
  def step_search_match(%__MODULE__{panel: panel} = ui, direction) do
    {updated_panel, wrapped?} = Panel.step_search_match(panel, direction)
    {%{ui | panel: updated_panel}, wrapped?}
  end

  @spec cancel_search(t()) :: t()
  def cancel_search(%__MODULE__{panel: panel} = ui),
    do: %{ui | panel: Panel.cancel_search(panel)}

  @doc "Restores pre-search scroll, pin, and focus state and clears the search."
  @spec restore_search_origin(t()) :: t()
  def restore_search_origin(%__MODULE__{panel: panel} = ui) do
    {restored_panel, re_pin_bottom?} = Panel.restore_search_origin(panel)
    updated = %{ui | panel: Panel.cancel_search(restored_panel)}
    if re_pin_bottom?, do: trigger_scroll_command(updated, :bottom), else: updated
  end

  @doc "Restores pre-search scroll, pin, and focus state while keeping the search prompt open."
  @spec clear_active_search_input(t()) :: t()
  def clear_active_search_input(%__MODULE__{panel: panel} = ui) do
    {restored_panel, re_pin_bottom?} = Panel.restore_search_origin(panel)
    updated = %{ui | panel: Panel.clear_active_search_input(restored_panel)}
    if re_pin_bottom?, do: trigger_scroll_command(updated, :bottom), else: updated
  end

  @spec confirm_search(t()) :: t()
  def confirm_search(%__MODULE__{panel: panel} = ui),
    do: %{ui | panel: Panel.confirm_search(panel)}

  @spec search_saved_scroll(t()) :: non_neg_integer() | nil
  def search_saved_scroll(%__MODULE__{panel: panel}), do: Panel.search_saved_scroll(panel)

  @spec search_query(t()) :: String.t() | nil
  def search_query(%__MODULE__{panel: panel}), do: Panel.search_query(panel)

  # ── Toasts ──────────────────────────────────────────────────────────────────

  @doc "Pushes a toast. If no toast is showing, it becomes the current toast."
  @spec push_toast(t(), String.t(), :info | :warning | :error) :: t()
  def push_toast(%__MODULE__{toast: nil} = view, message, level) do
    toast = make_toast(message, level)
    %{view | toast: toast}
  end

  def push_toast(%__MODULE__{} = view, message, level) do
    toast = make_toast(message, level)
    %{view | toast_queue: :queue.in(toast, view.toast_queue || :queue.new())}
  end

  @doc "Dismisses the current toast. Shows the next one in the queue if any."
  @spec dismiss_toast(t()) :: t()
  def dismiss_toast(%__MODULE__{toast: nil} = view), do: view
  def dismiss_toast(%__MODULE__{toast_queue: nil} = view), do: %{view | toast: nil}

  def dismiss_toast(%__MODULE__{} = view) do
    case :queue.out(view.toast_queue) do
      {{:value, next}, rest} ->
        %{view | toast: next, toast_queue: rest}

      {:empty, _} ->
        %{view | toast: nil, toast_queue: nil}
    end
  end

  @doc "Returns true if a toast is currently visible."
  @spec toast_visible?(t()) :: boolean()
  def toast_visible?(%__MODULE__{toast: nil}), do: false
  def toast_visible?(%__MODULE__{}), do: true

  @doc "Clears all toasts."
  @spec clear_toasts(t()) :: t()
  def clear_toasts(%__MODULE__{} = view) do
    %{view | toast: nil, toast_queue: nil}
  end

  @spec make_toast(String.t(), :info | :warning | :error) :: toast()
  defp make_toast(message, :info), do: %{message: message, icon: "✓", level: :info}
  defp make_toast(message, :warning), do: %{message: message, icon: "⚠", level: :warning}
  defp make_toast(message, :error), do: %{message: message, icon: "✗", level: :error}

  @doc "Resets the edit timeline and cleans up file-backed entry snapshots."
  @spec reset_edit_timeline(t()) :: t()
  def reset_edit_timeline(%__MODULE__{} = state) do
    %{state | edit_timeline: EditTimeline.reset(state.edit_timeline)}
  end
end
