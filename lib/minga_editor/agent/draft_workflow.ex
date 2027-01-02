defmodule MingaEditor.Agent.DraftWorkflow do
  @moduledoc "Saves and restores draft presentation against its original conversation."

  alias Minga.Buffer
  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.TurnExecution

  alias MingaEditor.Agent.{
    DraftSave,
    ImageAttach,
    PromptBuffer,
    PromptInput,
    QueueSurface,
    QueueWorkflow,
    UIState
  }

  alias MingaEditor.EffectScheduler
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, Workflow}
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations}

  @typep result ::
           :ok
           | {:ok, DraftSave.revision(), DraftSnapshot.t() | nil}
           | {:ok, DraftSave.revision(), DraftSnapshot.attachment()}
           | {:ok, DraftSave.revision()}
           | {:ok, TurnExecution.queue_receipt()}
           | {:accepted, DraftSave.revision(), term()}
           | {:admitted, DraftSave.revision()}
           | {:not_admitted, DraftSave.revision()}
           | {:error, term()}

  @doc "Requests the initial saved revision for an attached composer."
  @spec bind(State.t()) :: State.t()
  def bind(%State{} = state), do: bind(state, front_owner(state))

  @doc "Requests the initial saved revision for the specified conversation's attached composer."
  @spec bind(State.t(), Conversation.id() | nil) :: State.t()
  def bind(%State{} = state, nil), do: state

  def bind(%State{} = state, owner) when is_binary(owner) do
    case owner_ui_and_session(state, owner) do
      {:ok,
       %UIState{
         draft_save: nil,
         connection:
           %{
             persistent_drafts?: true,
             target: %{session: session, session_id: id}
           } = connection,
         panel: %{prompt_buffer: buffer}
       } = ui, session}
      when is_pid(session) and is_pid(buffer) ->
        maybe_send_bind_read(state, owner, ui, connection, session, id, buffer)

      _not_bindable ->
        state
    end
  catch
    :exit, _reason -> state
  end

  @spec maybe_send_bind_read(
          State.t(),
          Conversation.id(),
          UIState.t(),
          map(),
          pid(),
          String.t(),
          pid()
        ) :: State.t()
  defp maybe_send_bind_read(state, owner, ui, connection, session, id, buffer) do
    if not MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner) and
         (node(session) == node() or Map.get(connection, :remote_composer_drafts?, false)) do
      send_bind_read(state, owner, ui, {session, id}, buffer)
    else
      state
    end
  end

  @spec send_bind_read(State.t(), Conversation.id(), UIState.t(), DraftSave.target(), pid()) ::
          State.t()
  defp send_bind_read(state, owner, ui, target, buffer) do
    ref = make_ref()

    case request(state, target, {owner, ref}, :read) do
      :ok ->
        save = DraftSave.loading(target, buffer, ref, PromptBuffer.draft_marker(ui))
        install_ui_for_owner(state, owner, UIState.project_draft_save(ui, save))

      {:error, :not_driver} ->
        state

      {:error, _reason} ->
        report_for_owner(state, owner, :failed)
    end
  end

  @doc "Resumes draft work when the original remote Session renews its driver receipt."
  @spec driver_reattached(State.t(), pid()) :: State.t()
  def driver_reattached(%State{} = state, session) when node(session) != node() do
    case Conversations.id_for_session(state, session) do
      id when is_binary(id) ->
        state
        |> update_origin(id, &resume_remote_draft(&1, state, id, session))
        |> maybe_flush_unloaded_image_attaches(id)

      nil ->
        state
    end
  end

  def driver_reattached(%State{} = state, _session), do: bind(state)

  @spec maybe_flush_unloaded_image_attaches(State.t(), Conversation.id()) :: State.t()
  defp maybe_flush_unloaded_image_attaches(state, id) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{ui: %UIState{draft_save: save}}} ->
        flush_if_unloaded(state, id, save)

      :error ->
        state
    end
  end

  @spec flush_if_unloaded(State.t(), Conversation.id(), DraftSave.t() | nil) :: State.t()
  defp flush_if_unloaded(state, id, nil), do: flush_unloaded_remote(state, id)

  defp flush_if_unloaded(state, id, %DraftSave{request: {phase, _}})
       when phase in [:awaiting_authority, :load_failed],
       do: flush_unloaded_remote(state, id)

  defp flush_if_unloaded(state, _id, _save), do: state

  @spec flush_unloaded_remote(State.t(), Conversation.id()) :: State.t()
  defp flush_unloaded_remote(state, id) do
    reason = if disconnected_remote?(state, id), do: :disconnected, else: :not_ready
    flush_held_image_attaches(state, id, reason)
  end

  @spec resume_remote_draft(UIState.t(), State.t(), Conversation.id(), pid()) ::
          {term(), UIState.t()}
  defp resume_remote_draft(
         %UIState{
           draft_save: %DraftSave{
             target: {previous, record} = origin,
             buffer: buffer,
             request: pending
           },
           connection: %{target: %{session: session, session_id: record}},
           panel: %{prompt_buffer: buffer}
         } = ui,
         state,
         owner,
         session
       )
       when node(previous) == node(session) do
    ui = retry_retirement(ui, state, owner)

    case pending do
      {:queueing, _, _, _, _, _} ->
        request_queue_receipt(ui, state, owner, origin, session)

      {:ready, _, _} ->
        {:unchanged, arm_remote_writer(ui, owner, session)}
        |> release_held_images()
        |> release_held_texts()

      {:saving, _, _, _, _} when previous == session ->
        {:unchanged, UIState.project_draft_save(ui, DraftSave.renew_saving_driver(ui.draft_save))}

      {:saving, _, _, _, _} ->
        # The replacement writer never answers the old save, so a press held behind
        # it is released here rather than in `handle_result/6`.
        {:unchanged, arm_remote_writer(ui, owner, session)}
        |> release_held_press(state, owner, {session, record})
        |> release_held_recall(owner)
        |> release_held_images()
        |> release_held_texts()

      _other ->
        case initial_read_marker(pending) do
          {:ok, marker} ->
            load_remote_draft(ui, state, owner, {session, record}, buffer, marker)

          :not_initial ->
            {:unchanged, ui}
        end
    end
  end

  defp resume_remote_draft(
         %UIState{
           draft_save: nil,
           connection: %{
             persistent_drafts?: true,
             remote_composer_drafts?: true,
             target: %{session: session, session_id: record}
           },
           panel: %{prompt_buffer: buffer}
         } = ui,
         state,
         owner,
         session
       )
       when is_pid(buffer) do
    load_remote_draft(
      ui,
      state,
      owner,
      {session, record},
      buffer,
      PromptBuffer.draft_marker(ui)
    )
  catch
    :exit, _reason -> {:unchanged, ui}
  end

  defp resume_remote_draft(
         %UIState{
           draft_save: nil,
           connection: %{target: %{session: session}, conversation: conversation}
         } = ui,
         state,
         owner,
         session
       )
       when is_reference(conversation) do
    unacked = UIState.unacked_volatile_recall_refs(ui, session, conversation)

    case ui.pending_volatile_recall do
      {^session, ^conversation, recall_ref} when is_reference(recall_ref) ->
        _ignored =
          dispatch_remote_volatile_recall(
            state,
            session,
            conversation,
            owner,
            recall_ref,
            unacked,
            []
          )

        {:unchanged, ui}

      _no_pending when unacked != [] ->
        _ignored = ack_remote_volatile_recalls(state, session, conversation, owner, unacked)
        {:unchanged, ui}

      _other ->
        {:unchanged, ui}
    end
  end

  defp resume_remote_draft(ui, _state, _owner, _session), do: {:unchanged, ui}

  @spec arm_remote_writer(UIState.t(), Conversation.id(), pid()) :: UIState.t()
  defp arm_remote_writer(%UIState{draft_save: %DraftSave{} = save} = ui, owner, replacement) do
    ui |> UIState.project_draft_save(DraftSave.rebind_writer(save, replacement)) |> arm(owner)
  end

  @spec load_remote_draft(
          UIState.t(),
          State.t(),
          Conversation.id(),
          DraftSave.target(),
          pid(),
          DraftSave.marker()
        ) :: {term(), UIState.t()}
  defp load_remote_draft(ui, state, owner, target, buffer, marker) do
    ref = make_ref()

    case request(state, target, {owner, ref}, :read) do
      :ok ->
        save =
          target |> DraftSave.loading(buffer, ref, marker) |> DraftSave.keep_held(ui.draft_save)

        {:unchanged, UIState.project_draft_save(ui, save)}

      {:error, _reason} ->
        {:failed, ui}
    end
  end

  @spec initial_read_marker(DraftSave.request()) :: {:ok, DraftSave.marker()} | :not_initial
  defp initial_read_marker({:loading, _ref, marker}), do: {:ok, marker}
  defp initial_read_marker({:awaiting_authority, marker}), do: {:ok, marker}
  defp initial_read_marker({:load_failed, marker}), do: {:ok, marker}
  defp initial_read_marker(_other), do: :not_initial

  @spec request(
          State.t(),
          DraftSave.target(),
          {Conversation.id(), reference()},
          Session.remote_composer_operation()
        ) ::
          :ok | {:error, term()}
  defp request(_state, {session, id}, correlation, operation) when node(session) == node(),
    do: Session.request_composer_draft(session, id, correlation, operation)

  defp request(%State{effect_scheduler: nil}, _target, _correlation, _operation),
    do: {:error, :scheduler_unavailable}

  defp request(
         %State{} = state,
         {session, id},
         correlation,
         operation
       ) do
    with %SessionClient.Attachment{} = driver <- SessionClient.driver(state, session),
         failure = remote_result(operation, {:error, :unavailable}),
         {:ok, _ref} <-
           Minga.Distribution.Work.start(
             SessionClient.target(driver, session),
             {:draft, session, id, correlation, failure},
             fn ->
               remote_result(operation, SessionClient.drive(driver, {:composer, operation}))
             end,
             timeout: remote_request_timeout(operation)
           ) do
      :ok
    else
      nil -> {:error, :not_driver}
      {:error, _reason} = error -> error
    end
  catch
    :exit, _reason -> {:error, :scheduler_unavailable}
  end

  @spec remote_request_timeout(Session.remote_composer_operation()) :: pos_integer()
  defp remote_request_timeout({:attach_images, _, _, _}), do: 45_000
  defp remote_request_timeout({:submit, _, _, _, _}), do: 30_000
  defp remote_request_timeout({:queue, _, _, _, _}), do: 30_000
  defp remote_request_timeout(_operation), do: 17_000

  @spec remote_result(Session.remote_composer_operation(), Session.composer_result()) :: result()
  defp remote_result({:reconcile_queue, _, _, _}, {:error, reason})
       when reason != :queue_receipt_missing,
       do: {:error, {:remote_unavailable, reason}}

  defp remote_result(_operation, result), do: result

  @type close_scope :: :active | :all | {:except, Conversation.id()} | Conversation.id()
  @type quit_flush_result ::
          {:saved, State.t()}
          | {:pending, State.t(), [Conversation.id()]}
          | {:failed, State.t(), Conversation.id(), String.t()}

  @doc "Returns conversation IDs with unconfirmed composer drafts, ordered by opened_order."
  @spec unconfirmed_owners(State.t(), close_scope()) :: [Conversation.id()]
  def unconfirmed_owners(%State{} = state, scope) do
    state
    |> scoped_owner_ids(scope)
    |> Enum.filter(&owner_unconfirmed?(state, &1))
  end

  @doc "Starts background autosaves for unconfirmed drafts without cancelling a pane close."
  @spec flush_background(State.t(), close_scope()) :: State.t()
  def flush_background(%State{} = state, scope) do
    state
    |> unconfirmed_owners(scope)
    |> Enum.reduce(state, fn owner, acc ->
      {next, _pending?} = flush_for_close(owner, {acc, false})
      next
    end)
  end

  @doc "Flushes unconfirmed drafts for quit/restart save, reporting pending saves or the first failure."
  @spec flush_for_quit(State.t(), close_scope()) :: quit_flush_result()
  def flush_for_quit(%State{} = state, scope) do
    state
    |> unconfirmed_owners(scope)
    |> flush_owners_for_quit(state, [])
  end

  @spec scoped_owner_ids(State.t(), close_scope()) :: [Conversation.id()]
  defp scoped_owner_ids(state, :all) do
    state.conversations
    |> Map.values()
    |> Enum.sort_by(& &1.opened_order)
    |> Enum.map(& &1.id)
  end

  defp scoped_owner_ids(state, {:except, excluded}) do
    state
    |> scoped_owner_ids(:all)
    |> Enum.reject(&(&1 == excluded))
  end

  defp scoped_owner_ids(state, :active), do: List.wrap(front_owner(state))
  defp scoped_owner_ids(_state, owner), do: [owner]

  @spec owner_unconfirmed?(State.t(), Conversation.id()) :: boolean()
  defp owner_unconfirmed?(state, owner) do
    case Conversations.fetch(state, owner) do
      {:ok, %Conversation{ui: %UIState{draft_save: %DraftSave{} = save} = ui}} ->
        unconfirmed?(ui, save)

      _other ->
        false
    end
  end

  @spec flush_owners_for_quit([Conversation.id()], State.t(), [Conversation.id()]) ::
          quit_flush_result()
  defp flush_owners_for_quit([], state, []), do: {:saved, state}
  defp flush_owners_for_quit([], state, pending), do: {:pending, state, Enum.reverse(pending)}

  defp flush_owners_for_quit([owner | rest], state, pending) do
    case flush_owner_for_quit(state, owner) do
      :confirmed ->
        flush_owners_for_quit(rest, state, pending)

      {:pending, next_state} ->
        flush_owners_for_quit(rest, next_state, [owner | pending])

      {:failed, next_state, detail} ->
        {:failed, next_state, owner, detail}
    end
  end

  @spec flush_owner_for_quit(State.t(), Conversation.id()) ::
          :confirmed | {:pending, State.t()} | {:failed, State.t(), String.t()}
  defp flush_owner_for_quit(state, owner) do
    with {:ok, %Conversation{ui: %UIState{draft_save: %DraftSave{} = save} = ui}} <-
           Conversations.fetch(state, owner),
         true <- unconfirmed?(ui, save) do
      flush_unconfirmed_owner_for_quit(state, ui, save, owner)
    else
      _confirmed -> :confirmed
    end
  end

  @spec flush_unconfirmed_owner_for_quit(State.t(), UIState.t(), DraftSave.t(), Conversation.id()) ::
          :confirmed | {:pending, State.t()} | {:failed, State.t(), String.t()}
  defp flush_unconfirmed_owner_for_quit(state, ui, %DraftSave{} = save, owner) do
    cond do
      local_session_dead?(save.target) ->
        {:failed, state, "agent session is unavailable"}

      DraftSave.busy?(save) or save.retirement != nil ->
        {:pending, state}

      match?({:ready, _, _}, save.request) ->
        start_quit_draft_save(state, ui, save, owner)

      true ->
        {:failed, state, stuck_draft_failure_detail(save.request)}
    end
  end

  @spec local_session_dead?(DraftSave.target()) :: boolean()
  defp local_session_dead?({session, _id}) when is_pid(session) and node(session) == node(),
    do: not Process.alive?(session)

  defp local_session_dead?(_target), do: false

  @spec start_quit_draft_save(State.t(), UIState.t(), DraftSave.t(), Conversation.id()) ::
          :confirmed | {:pending, State.t()} | {:failed, State.t(), String.t()}
  defp start_quit_draft_save(state, ui, %DraftSave{target: target} = save, owner) do
    if MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner) do
      {:failed, state, "new task is still starting"}
    else
      do_start_quit_draft_save(state, ui, save, owner, target)
    end
  end

  @spec do_start_quit_draft_save(
          State.t(),
          UIState.t(),
          DraftSave.t(),
          Conversation.id(),
          DraftSave.target()
        ) :: :confirmed | {:pending, State.t()} | {:failed, State.t(), String.t()}
  defp do_start_quit_draft_save(state, ui, save, owner, target) do
    ref = make_ref()
    marker = PromptBuffer.draft_marker(ui)

    case DraftSave.begin_save(save, ref, marker) do
      :unchanged ->
        :confirmed

      :pending ->
        {:pending, state}

      {:ok, revision, pending_save} ->
        send_quit_draft_save(state, ui, owner, target, ref, revision, pending_save)
    end
  catch
    :exit, reason -> {:failed, state, quit_draft_failure_detail(reason)}
  end

  @spec send_quit_draft_save(
          State.t(),
          UIState.t(),
          Conversation.id(),
          DraftSave.target(),
          reference(),
          DraftSave.revision(),
          DraftSave.t()
        ) :: {:pending, State.t()} | {:failed, State.t(), String.t()}
  defp send_quit_draft_save(state, ui, owner, target, ref, revision, pending_save) do
    with {:ok, snapshot} <- PromptBuffer.draft_snapshot(ui, pending_save.attachments),
         :ok <- request(state, target, {owner, ref}, {:save, revision, snapshot}) do
      next_state =
        update_origin(state, owner, fn _ ->
          {:unchanged, UIState.project_draft_save(ui, pending_save)}
        end)

      {:pending, next_state}
    else
      {:error, :private_input} ->
        {:failed, state, "credential input is not saved to disk"}

      {:error, reason} ->
        {:failed, state, quit_draft_failure_detail(reason)}
    end
  end

  @spec stuck_draft_failure_detail(DraftSave.request()) :: String.t()
  defp stuck_draft_failure_detail(:blocked), do: "draft conflicts with a newer saved revision"

  defp stuck_draft_failure_detail({:awaiting_authority, _}),
    do: "saved draft is waiting for remote authority"

  defp stuck_draft_failure_detail({:load_failed, _}), do: "saved draft could not be loaded"

  defp stuck_draft_failure_detail(:recall_conflicted),
    do: "recalled input conflicts with live draft"

  defp stuck_draft_failure_detail(:attachment_review_required),
    do: "saved attachments changed and need review"

  defp stuck_draft_failure_detail({:submission_unconfirmed, _, _, _}),
    do: "previous submission could not be confirmed"

  defp stuck_draft_failure_detail(_request), do: "draft could not be saved"

  @doc "Formats a failure reason for quit-time draft save cancellation."
  @spec quit_draft_failure_detail(term()) :: String.t()
  def quit_draft_failure_detail(reason) when reason in [:noproc, :normal, :shutdown],
    do: "agent session is unavailable"

  def quit_draft_failure_detail(:not_driver), do: "agent session is not attached"
  def quit_draft_failure_detail(:scheduler_unavailable), do: "save scheduler is unavailable"
  def quit_draft_failure_detail(reason), do: "could not save draft (#{inspect(reason)})"

  @doc "Checks exact composer buffers before an ordinary close discards their live state."
  @spec before_close(State.t(), :active | :all | String.t()) ::
          {:ok, State.t()} | {:error, State.t()}
  def before_close(state, scope) do
    ids =
      case scope do
        :all -> Map.keys(state.conversations)
        :active -> List.wrap(front_owner(state))
        owner -> [owner]
      end

    {state, pending?} = Enum.reduce(ids, {state, false}, &flush_for_close/2)

    if pending? do
      message = "Draft unsaved. Close cancelled."
      {:error, state |> NoticeWorkflow.publish(message) |> MingaEditor.schedule_render(16)}
    else
      {:ok, state}
    end
  end

  @spec flush_for_close(String.t(), {State.t(), boolean()}) :: {State.t(), boolean()}
  defp flush_for_close(owner, {state, _pending?} = acc) do
    case Conversations.fetch(state, owner) do
      {:ok, %Conversation{ui: %UIState{draft_save: %DraftSave{} = save} = ui}} ->
        if unconfirmed?(ui, save) do
          {update_origin(state, owner, &persist(state, &1, save, owner)), true}
        else
          acc
        end

      _confirmed ->
        acc
    end
  end

  @spec unconfirmed?(UIState.t(), DraftSave.t()) :: boolean()
  defp unconfirmed?(_ui, %DraftSave{retirement: {_, _}}), do: true
  defp unconfirmed?(_ui, %DraftSave{sending: {_, _}, attachments: [_ | _]}), do: true
  defp unconfirmed?(_ui, %DraftSave{request: {:queueing, _, _, _, _, _}}), do: true

  defp unconfirmed?(ui, %DraftSave{request: {:ready, _, {_, _} = marker}}) do
    PromptBuffer.draft_marker(ui) != marker
  catch
    :exit, _reason -> false
  end

  defp unconfirmed?(_ui, %DraftSave{request: {phase, _, _, _, _}})
       when phase in [:saving, :reconciling_save, :reconciling_recall, :attaching],
       do: true

  defp unconfirmed?(_ui, %DraftSave{request: {:submitting, _, _, _, _, _}}), do: true

  defp unconfirmed?(_ui, %DraftSave{request: {:removing, _, _, _, _, _}}), do: true

  defp unconfirmed?(ui, _save) do
    not PromptBuffer.draft_empty?(ui)
  catch
    :exit, _reason -> false
  end

  @doc "Attaches a fresh prompt after a different durable record has been successfully opened."
  @spec after_reopen(State.t(), pid(), String.t()) :: State.t()
  def after_reopen(%State{} = state, session, incoming)
      when is_pid(session) and is_binary(incoming) do
    owner =
      Conversations.id_for_session(state, session) ||
        existing_conversation_id(state, incoming) ||
        front_owner(state)

    after_reopen(state, owner, session, incoming)
  end

  @doc "Attaches a fresh prompt for `owner` (front or background) after opening a durable record."
  @spec after_reopen(State.t(), Conversation.id() | nil, pid(), String.t()) :: State.t()
  def after_reopen(%State{} = state, nil, _session, _incoming), do: state

  def after_reopen(%State{} = state, owner, session, incoming)
      when is_binary(owner) and is_pid(session) and is_binary(incoming) do
    case owner_ui_and_session(state, owner) do
      {:ok, ui, conv_session} ->
        apply_after_reopen(state, owner, ui, conv_session, session, incoming)

      :error ->
        state
    end
  catch
    :exit, _reason -> report_for_owner(state, owner, :failed)
  end

  @spec apply_after_reopen(
          State.t(),
          Conversation.id(),
          UIState.t(),
          pid() | nil,
          pid(),
          String.t()
        ) :: State.t()
  defp apply_after_reopen(
         state,
         owner,
         %UIState{
           draft_save:
             %DraftSave{target: {session, incoming}, request: :attachment_review_required} = save
         } = ui,
         _conv_session,
         session,
         incoming
       ) do
    ref = make_ref()

    case request(state, {session, incoming}, {owner, ref}, :read) do
      :ok ->
        install_ui_for_owner(
          state,
          owner,
          UIState.project_draft_save(ui, DraftSave.review_attachments(save, ref))
        )

      {:error, _reason} ->
        report_for_owner(state, owner, :failed)
    end
  end

  defp apply_after_reopen(
         state,
         owner,
         %UIState{
           connection: %{target: %{session: session, session_id: incoming}},
           draft_save:
             %DraftSave{
               target: {previous, incoming},
               request: {:submission_unconfirmed, revision, id, _}
             } = save
         } = ui,
         session,
         session,
         incoming
       )
       when node(previous) == node(session) do
    target = {session, incoming}
    ref = make_ref()

    case request(state, target, {owner, ref}, {:reconcile_submission, revision, id}) do
      :ok ->
        save = DraftSave.check_submission(save, target, ref)
        install_ui_for_owner(state, owner, UIState.project_draft_save(ui, save))

      _unavailable ->
        report_for_owner(state, owner, :submission_uncertain)
    end
  end

  defp apply_after_reopen(
         state,
         owner,
         %UIState{
           draft_save: %DraftSave{
             target: {_previous, incoming},
             request: {:submission_unconfirmed, _, _, _}
           }
         },
         _conv_session,
         _session,
         incoming
       ),
       do: report_for_owner(state, owner, :submission_uncertain)

  defp apply_after_reopen(
         state,
         owner,
         %UIState{draft_save: %DraftSave{target: {session, incoming}}},
         _conv_session,
         session,
         incoming
       ),
       do: recover_recall_conflict(state, owner, session, incoming)

  defp apply_after_reopen(
         state,
         owner,
         %UIState{draft_save: nil} = ui,
         _conv_session,
         session,
         incoming
       ) do
    case ui.connection do
      %{target: %{session: ^session, session_id: ^incoming}} ->
        state

      _other ->
        project_ui_for_owner(state, owner, UIState.reset_edit_timeline(ui))
    end
  end

  defp apply_after_reopen(
         state,
         owner,
         %UIState{draft_save: %DraftSave{target: {old_session, old_record}} = save} = ui,
         _conv_session,
         session,
         incoming
       ) do
    next_ui =
      if old_record == incoming and old_session != session and
           preserve_same_record_draft?(ui, save) do
        reconcile_same_record_ui(state, owner, ui, {old_session, incoming}, session, [])
      else
        maybe_flush_replaced_record(state, owner, ui, save, old_record, incoming)
        replace_after_reopen_buffer(ui)
      end

    install_reopened_ui(state, owner, session, next_ui)
  end

  @spec install_reopened_ui(State.t(), Conversation.id(), pid(), UIState.t()) :: State.t()
  defp install_reopened_ui(state, owner, session, ui) do
    if state.last_conversation == owner do
      state
      |> Workflow.install_agent_ui(ui)
      |> MingaEditor.AgentLifecycle.rebuild_agent_from_session(session)
    else
      state
      |> Conversations.put_ui(owner, ui)
      |> MingaEditor.AgentLifecycle.rebuild_background_conversation(owner, session)
    end
  end

  @spec replace_after_reopen_buffer(UIState.t()) :: UIState.t()
  defp replace_after_reopen_buffer(ui) do
    old_buffer = ui.panel.prompt_buffer

    fresh =
      ui
      |> UIState.clear_connection()
      |> PromptBuffer.return_to_draft()
      |> UIState.detach_prompt_buffer()
      |> UIState.reset_prompt_metadata()
      |> UIState.replace_prompt_history([])
      |> UIState.reset_edit_timeline()
      |> UIState.project_draft_save(nil)
      |> PromptBuffer.ensure()

    stop_prompt_buffer(old_buffer, fresh.panel.prompt_buffer)
    fresh
  end

  @doc "Resets stale composer, draft-save, and edit-timeline state before attaching a replacement session to an existing conversation."
  @spec reset_reopened_ui(State.t(), Conversation.id(), pid(), [String.t()]) :: State.t()
  def reset_reopened_ui(%State{} = state, owner, session, prompt_history)
      when is_binary(owner) and is_pid(session) and is_list(prompt_history) do
    case owner_ui_and_session(state, owner) do
      {:ok, ui, _conv_session} ->
        cleared_panel = MingaEditor.Agent.UIState.Panel.clear_transcript_cache(ui.panel)
        ui = UIState.replace_panel(ui, cleared_panel)
        fresh = rebuild_reopened_ui(state, owner, ui, session, prompt_history)
        project_ui_for_owner(state, owner, fresh)

      :error ->
        state
    end
  end

  @spec rebuild_reopened_ui(State.t(), Conversation.id(), UIState.t(), pid(), [String.t()]) ::
          UIState.t()
  defp rebuild_reopened_ui(
         state,
         owner,
         %UIState{draft_save: %DraftSave{target: {old_session, old_record}} = save} = ui,
         session,
         prompt_history
       )
       when old_session != session or old_record != owner do
    if old_record == owner and preserve_same_record_draft?(ui, save) do
      reconcile_same_record_ui(state, owner, ui, {old_session, owner}, session, prompt_history)
    else
      maybe_flush_replaced_record(state, owner, ui, save, old_record, owner)
      replace_reopened_buffer(ui, prompt_history)
    end
  end

  defp rebuild_reopened_ui(_state, _owner, ui, _session, prompt_history),
    do: keep_reopened_buffer(ui, prompt_history)

  @spec replace_reopened_buffer(UIState.t(), [String.t()]) :: UIState.t()
  defp replace_reopened_buffer(ui, prompt_history) do
    old_buffer = ui.panel.prompt_buffer

    rebuilt =
      ui
      |> UIState.clear_connection()
      |> PromptBuffer.return_to_draft()
      |> UIState.detach_prompt_buffer()
      |> UIState.reset_prompt_metadata()
      |> UIState.replace_prompt_history(prompt_history)
      |> UIState.reset_edit_timeline()
      |> UIState.project_draft_save(nil)
      |> UIState.transition_chat(:starting)
      |> PromptBuffer.ensure()

    stop_prompt_buffer(old_buffer, rebuilt.panel.prompt_buffer)
    rebuilt
  end

  @spec keep_reopened_buffer(UIState.t(), [String.t()]) :: UIState.t()
  defp keep_reopened_buffer(ui, prompt_history) do
    ui
    |> UIState.clear_connection()
    |> PromptBuffer.return_to_draft()
    |> UIState.replace_prompt_history(prompt_history)
    |> UIState.reset_edit_timeline()
    |> UIState.transition_chat(:starting)
    |> PromptBuffer.ensure()
  end

  @spec reconcile_same_record_ui(
          State.t(),
          Conversation.id(),
          UIState.t(),
          DraftSave.target(),
          pid(),
          [String.t()]
        ) :: UIState.t()
  defp reconcile_same_record_ui(state, owner, ui, origin, session, prompt_history) do
    rebuilt = keep_reopened_buffer(ui, prompt_history)
    {_outcome, reconciled} = reconcile_restarted_draft(rebuilt, state, owner, origin, session)
    reconciled
  end

  @spec preserve_same_record_draft?(UIState.t(), DraftSave.t()) :: boolean()
  defp preserve_same_record_draft?(ui, %DraftSave{buffer: buffer} = save) when is_pid(buffer) do
    Process.alive?(buffer) and ui.panel.prompt_buffer == buffer and
      (unconfirmed?(ui, save) or
         save.request in [:blocked, :recall_conflicted, :attachment_review_required])
  end

  defp preserve_same_record_draft?(_ui, _save), do: false

  @spec maybe_flush_replaced_record(
          State.t(),
          Conversation.id(),
          UIState.t(),
          DraftSave.t(),
          String.t(),
          String.t()
        ) :: :ok
  defp maybe_flush_replaced_record(state, owner, ui, save, old_record, incoming) do
    if old_record != incoming and unconfirmed?(ui, save) and not local_session_dead?(save.target) do
      _flushed = persist(state, ui, save, owner)
    end

    :ok
  end

  @doc "Ensures a background conversation has an attached prompt buffer without touching the front workspace."
  @spec ensure_background_composer(State.t(), Conversation.id()) :: State.t()
  def ensure_background_composer(%State{} = state, owner) when is_binary(owner) do
    case Conversations.fetch(state, owner) do
      {:ok, %Conversation{ui: ui}} ->
        ensured = PromptBuffer.ensure(ui)
        if ensured === ui, do: state, else: project_ui_for_owner(state, owner, ensured)

      :error ->
        state
    end
  end

  @doc "Reloads a recalled draft only in the selected original session."
  @spec recover_recall_conflict(State.t(), pid() | nil, Conversation.id()) :: State.t()
  def recover_recall_conflict(state, session, id) when is_pid(session) and is_binary(id) do
    owner =
      Conversations.id_for_session(state, session) ||
        existing_conversation_id(state, id) ||
        front_owner(state)

    recover_recall_conflict(state, owner, session, id)
  end

  def recover_recall_conflict(state, _session, _id), do: state

  @doc "Reloads a recalled draft for `owner` only in the selected original session."
  @spec recover_recall_conflict(
          State.t(),
          Conversation.id() | nil,
          pid() | nil,
          Conversation.id()
        ) ::
          State.t()
  def recover_recall_conflict(state, nil, _session, _id), do: state

  def recover_recall_conflict(state, owner, session, id)
      when is_binary(owner) and is_pid(session) and is_binary(id) do
    case owner_ui_and_session(state, owner) do
      {:ok,
       %UIState{
         draft_save:
           %DraftSave{target: {^session, ^id}, request: :recall_conflicted, buffer: buffer} = save
       } = ui, ^session} ->
        if PromptBuffer.input_empty?(ui) do
          ref = make_ref()
          pending = DraftSave.reload_recall(save, ref, Buffer.inspection_marker(buffer))
          :ok = Session.request_composer_draft(session, id, {owner, ref}, :read)
          install_ui_for_owner(state, owner, UIState.project_draft_save(ui, pending))
        else
          report_for_owner(state, owner, :recall_conflict)
        end

      {:ok,
       %UIState{
         draft_save: %DraftSave{target: {^session, ^id}, request: :recall_conflicted}
       }, _other_session} ->
        report_for_owner(state, owner, :recall_conflict)

      _other ->
        state
    end
  catch
    :exit, _reason -> report_for_owner(state, owner, :failed)
  end

  def recover_recall_conflict(state, _owner, _session, _id), do: state

  @spec existing_conversation_id(State.t(), Conversation.id()) :: Conversation.id() | nil
  defp existing_conversation_id(state, id) do
    case Conversations.fetch(state, id) do
      {:ok, _conv} -> id
      :error -> nil
    end
  end

  @spec owner_ui_and_session(State.t(), Conversation.id()) ::
          {:ok, UIState.t(), pid() | nil} | :error
  defp owner_ui_and_session(%State{last_conversation: owner} = state, owner) do
    case Conversations.fetch(state, owner) do
      {:ok, %Conversation{session: session}} ->
        {:ok, state.workspace.agent_ui, session}

      :error ->
        {:ok, state.workspace.agent_ui, Conversations.session(state)}
    end
  end

  defp owner_ui_and_session(state, owner) do
    case Conversations.fetch(state, owner) do
      {:ok, %Conversation{ui: ui, session: session}} -> {:ok, ui, session}
      :error -> :error
    end
  end

  @spec install_ui_for_owner(State.t(), Conversation.id(), UIState.t()) :: State.t()
  defp install_ui_for_owner(%State{last_conversation: owner} = state, owner, ui),
    do: Workflow.install_agent_ui(state, ui)

  defp install_ui_for_owner(state, owner, ui),
    do: Conversations.put_ui(state, owner, ui)

  @spec project_ui_for_owner(State.t(), Conversation.id(), UIState.t()) :: State.t()
  defp project_ui_for_owner(%State{last_conversation: owner} = state, owner, ui),
    do: Workflow.project_agent_ui(state, ui)

  defp project_ui_for_owner(state, owner, ui),
    do: Conversations.put_ui(state, owner, ui)

  @spec report_for_owner(State.t(), Conversation.id(), term()) :: State.t()
  defp report_for_owner(%State{last_conversation: owner} = state, owner, outcome),
    do: report(state, outcome)

  defp report_for_owner(state, owner, outcome),
    do: report_inactive(state, outcome, owner)

  @spec stop_prompt_buffer(pid() | nil, pid() | nil) :: :ok
  defp stop_prompt_buffer(pid, new_pid) when is_pid(pid) and pid != new_pid do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defp stop_prompt_buffer(_pid, _new_pid), do: :ok

  @doc "Coalesces a prompt-buffer edit without reading its text on every event."
  @spec edited(State.t(), pid()) :: State.t()
  def edited(
        %State{workspace: %{agent_ui: %UIState{draft_save: %DraftSave{buffer: buffer}} = ui}} =
          state,
        buffer
      ) do
    case front_owner(state) do
      owner when is_binary(owner) ->
        Workflow.install_agent_ui(state, arm(ui, owner))

      nil ->
        state
    end
  end

  def edited(%State{conversations: conversations} = state, buffer) do
    case Enum.find_value(conversations, fn
           {id, %Conversation{ui: %UIState{draft_save: %DraftSave{buffer: ^buffer}}}} -> id
           _other -> nil
         end) do
      nil -> state
      id -> update_origin(state, id, &{:unchanged, arm(&1, id)})
    end
  end

  @doc "Commits a captured snapshot only to the explicitly chosen, still-bound composer."
  @spec attach_text(
          State.t(),
          Conversation.id(),
          DraftSave.target(),
          DraftAttachment.text_snapshot()
        ) ::
          State.t()
  def attach_text(state, owner, target, snapshot) do
    if MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner),
      do: NoticeWorkflow.publish(state, "Wait for the first task to finish sending."),
      else: update_origin(state, owner, &capture_text(state, &1, owner, target, snapshot))
  end

  @doc """
  Commits an ordered batch of text snapshots from a file drop or native chooser to `owner`.

  Uses `{:attach_text, ...}` for a single snapshot (preserving remote compatibility) and `{:attach_texts, ...}` for multi-file batches so all snapshots commit in one draft revision. Holds the batch if another write on `owner`'s draft is currently in flight.
  """
  @spec attach_texts(
          State.t(),
          Conversation.id(),
          [DraftAttachment.text_snapshot(), ...],
          ImageAttach.attempt()
        ) :: State.t()
  def attach_texts(state, owner, [_ | _] = snapshots, attempt) do
    if Conversations.fetch(state, owner) == :error or
         MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner) do
      report(state, {:texts_not_attached, snapshots, :not_ready, attempt.drop})
    else
      update_origin(state, owner, &capture_texts(state, &1, owner, snapshots, attempt))
    end
  end

  @doc "Removes the draft snapshot identified by the displayed `offer` and 1-based `row_id`."
  @spec remove_snapshot_by_offer(State.t(), pos_integer(), pos_integer()) :: State.t()
  def remove_snapshot_by_offer(
        %State{
          workspace: %{
            agent_ui: %UIState{
              draft_save: %DraftSave{offer: offer, target: target, attachments: attachments}
            }
          }
        } = state,
        offer,
        row_id
      )
      when is_integer(offer) and offer > 0 and is_integer(row_id) and row_id > 0 do
    with owner when is_binary(owner) <- front_owner(state),
         attachment when attachment != nil <- Enum.at(attachments, row_id - 1),
         identity when identity != nil <- DraftAttachment.identity(attachment) do
      remove_attachment(state, owner, target, identity)
    else
      _stale_or_missing -> state
    end
  end

  def remove_snapshot_by_offer(%State{} = state, _offer, _row_id), do: state

  @doc """
  Sends images read for the composer to its session, which stores copies with the saved draft.

  The markers are inserted when the session answers (`MingaEditor.Agent.ImageAttach.settle/4`), so an image that fails to store uses up no number.
  """
  @spec attach_images(
          State.t(),
          Conversation.id(),
          [MingaAgent.ImageInput.image(), ...],
          ImageAttach.attempt()
        ) ::
          State.t()
  def attach_images(state, owner, images, attempt) do
    # A conversation closed while its files were read still answers the drop and records each file,
    # and must never forward follow-up text snapshots to a different active composer.
    if Conversations.fetch(state, owner) == :error or
         MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner),
       do: refuse_images_and_follow_up_texts(state, files(images), :not_ready, attempt.drop),
       else: update_origin(state, owner, &capture_images(state, &1, owner, images, attempt))
  end

  @doc "Refuses any composer image or text snapshot attaches held while waiting for a conversation to bind or save."
  @spec flush_held_image_attaches(
          State.t(),
          Conversation.id(),
          ImageAttach.not_attached_reason()
        ) :: State.t()
  def flush_held_image_attaches(%State{} = state, owner, reason \\ :disconnected)
      when is_binary(owner) do
    case Conversations.fetch(state, owner) do
      {:ok, %Conversation{ui: conv_ui}} ->
        {held_images, ui1} = take_held_image_attaches_for(state, owner, conv_ui)
        {held_texts, cleared_ui} = take_held_text_attaches_for(state, owner, ui1)

        if held_images == [] and held_texts == [] do
          state
        else
          next_state = clear_held_image_attaches_ui(state, owner, cleared_ui)

          next_state =
            Enum.reduce(held_images, next_state, &refuse_held_image_attach(&2, &1, reason))

          Enum.reduce(held_texts, next_state, &refuse_held_text_attach(&2, &1, reason))
        end

      :error ->
        state
    end
  end

  @spec take_held_text_attaches_for(State.t(), Conversation.id(), UIState.t()) ::
          {[ImageAttach.held_texts()], UIState.t()}
  defp take_held_text_attaches_for(state, owner, conv_ui) do
    case UIState.take_held_text_attaches(conv_ui) do
      {[_ | _] = held, cleared} ->
        {held, cleared}

      {[], cleared} when state.last_conversation == owner ->
        case UIState.take_held_text_attaches(state.workspace.agent_ui) do
          {[_ | _] = active_held, cleared_active} -> {active_held, cleared_active}
          {[], _cleared_active} -> {[], cleared}
        end

      {[], cleared} ->
        {[], cleared}
    end
  end

  @spec refuse_held_text_attach(
          State.t(),
          ImageAttach.held_texts(),
          ImageAttach.not_attached_reason()
        ) :: State.t()
  defp refuse_held_text_attach(state, {attempt, snapshots}, reason) do
    report(state, {:texts_not_attached, snapshots, reason, attempt.drop})
  end

  @spec clear_held_image_attaches_ui(State.t(), Conversation.id(), UIState.t()) :: State.t()
  defp clear_held_image_attaches_ui(state, owner, cleared_ui) do
    if state.last_conversation == owner do
      Workflow.project_agent_ui(state, cleared_ui)
    else
      Conversations.put_ui(state, owner, cleared_ui)
    end
  end

  @spec take_held_image_attaches_for(State.t(), Conversation.id(), UIState.t()) ::
          {[ImageAttach.held()], UIState.t()}
  defp take_held_image_attaches_for(state, owner, conv_ui) do
    case UIState.take_held_image_attaches(conv_ui) do
      {[_ | _] = held, cleared} ->
        {held, cleared}

      {[], cleared} when state.last_conversation == owner ->
        case UIState.take_held_image_attaches(state.workspace.agent_ui) do
          {[_ | _] = active_held, cleared_active} -> {active_held, cleared_active}
          {[], _cleared_active} -> {[], cleared}
        end

      {[], cleared} ->
        {[], cleared}
    end
  end

  @spec refuse_held_image_attach(
          State.t(),
          ImageAttach.held(),
          ImageAttach.not_attached_reason()
        ) :: State.t()
  defp refuse_held_image_attach(state, {attempt, results}, reason) do
    delete_attach_mark(attempt)
    images = for {_path, {:ok, image}} <- results, do: image
    refuse_images_and_follow_up_texts(state, files(images), reason, attempt.drop)
  end

  @spec refuse_images_and_follow_up_texts(
          State.t(),
          [%{path: String.t()}],
          ImageAttach.not_attached_reason(),
          ImageAttach.drop() | nil
        ) :: State.t()
  defp refuse_images_and_follow_up_texts(
         state,
         image_files,
         reason,
         %{follow_up_texts: [_ | _] = texts} = drop
       ) do
    cleaned_drop = drop |> Map.delete(:follow_up_texts) |> Map.delete(:follow_up_owner)

    failed_images_notice =
      ImageAttach.record_not_attached_images(image_files, reason, cleaned_drop)

    ImageAttach.report(
      state,
      {:texts_not_attached, texts, reason,
       Map.put(cleaned_drop, :failed_images_notice, failed_images_notice)}
    )
  end

  defp refuse_images_and_follow_up_texts(state, image_files, reason, drop) do
    ImageAttach.report(state, {:images_not_attached, image_files, reason, drop})
  end

  @spec delete_attach_mark(ImageAttach.attempt()) :: :ok
  defp delete_attach_mark(%{buffer: buffer, mark: mark})
       when is_pid(buffer) and is_binary(mark) do
    :ok = Buffer.delete_local_mark(buffer, mark)
  catch
    :exit, _reason -> :ok
  end

  defp delete_attach_mark(_attempt), do: :ok

  @spec disconnected_remote?(State.t(), Conversation.id()) :: boolean()
  defp disconnected_remote?(state, owner) do
    case Conversations.fetch(state, owner) do
      {:ok, %Conversation{remote_session: %{connection_status: :disconnected}}} ->
        true

      {:ok,
       %Conversation{
         remote_session: %MingaEditor.State.Conversation.RemoteSession{},
         remote_driver: nil
       }} ->
        true

      _other ->
        false
    end
  end

  @spec files([MingaAgent.ImageInput.image()]) :: [%{path: String.t()}]
  defp files(images), do: Enum.map(images, &%{path: &1.path})

  @spec capture_images(
          State.t(),
          UIState.t(),
          Conversation.id(),
          [MingaAgent.ImageInput.image(), ...],
          ImageAttach.attempt()
        ) :: {term(), UIState.t()}
  defp capture_images(state, ui, owner, images, attempt) do
    if disconnected_remote?(state, owner) do
      delete_attach_mark(attempt)
      {{:images_not_attached, files(images), :disconnected, attempt.drop}, ui}
    else
      capture_connected_images(state, ui, owner, images, attempt)
    end
  end

  @spec capture_connected_images(
          State.t(),
          UIState.t(),
          Conversation.id(),
          [MingaAgent.ImageInput.image(), ...],
          ImageAttach.attempt()
        ) :: {term(), UIState.t()}
  defp capture_connected_images(
         state,
         %UIState{
           draft_save: %DraftSave{buffer: buffer, replaced_buffer: old_buffer},
           panel: %{prompt_buffer: buffer}
         } = ui,
         owner,
         images,
         %{buffer: old_buffer} = attempt
       )
       when is_pid(old_buffer) and old_buffer != buffer do
    rebound = rebind_attempt_to_buffer(attempt, buffer)
    capture_connected_images(state, ui, owner, images, rebound)
  catch
    :exit, _reason ->
      {{:images_not_attached, files(images), :not_ready, attempt.drop}, ui}
  end

  defp capture_connected_images(
         state,
         %UIState{
           draft_save:
             %DraftSave{buffer: buffer, request: {:awaiting_authority, _}, target: {session, _}} =
               _save,
           panel: %{prompt_buffer: buffer}
         } = ui,
         _owner,
         images,
         %{buffer: buffer} = attempt
       )
       when is_pid(session) and node(session) != node() do
    if SessionClient.driver(state, session) != nil do
      {:unchanged, UIState.hold_image_attach(ui, ImageAttach.held(attempt, images))}
    else
      delete_attach_mark(attempt)
      {{:images_not_attached, files(images), :disconnected, attempt.drop}, ui}
    end
  end

  defp capture_connected_images(
         state,
         %UIState{
           draft_save: %DraftSave{buffer: buffer},
           panel: %{prompt_buffer: buffer}
         } = ui,
         owner,
         images,
         %{buffer: buffer} = attempt
       ) do
    case UIState.reserve_draft_images(ui, length(images)) do
      {object_ids, reserved} ->
        request_images(state, reserved, owner, images, attempt, object_ids)

      :exhausted ->
        delete_attach_mark(attempt)
        {{:images_not_attached, files(images), :exhausted, attempt.drop}, ui}
    end
  end

  # A newly opened connected remote conversation waits for its driver authority
  # receipt before `driver_reattached/2` binds `draft_save`. Hold the drop here
  # and drain it once ready, or flush it cleanly if the remote host disconnects.
  defp capture_connected_images(
         state,
         %UIState{
           draft_save: nil,
           connection: %{
             persistent_drafts?: true,
             remote_composer_drafts?: true,
             target: %{session: session}
           },
           panel: %{prompt_buffer: buffer}
         } = ui,
         _owner,
         images,
         %{buffer: buffer} = attempt
       )
       when is_pid(session) and node(session) != node() do
    if SessionClient.driver(state, session) != nil do
      {:unchanged, UIState.hold_image_attach(ui, ImageAttach.held(attempt, images))}
    else
      delete_attach_mark(attempt)
      {{:images_not_attached, files(images), :disconnected, attempt.drop}, ui}
    end
  end

  defp capture_connected_images(_state, ui, _owner, images, attempt) do
    delete_attach_mark(attempt)
    {{:images_not_attached, files(images), :not_ready, attempt.drop}, ui}
  end

  @spec request_images(
          State.t(),
          UIState.t(),
          Conversation.id(),
          [MingaAgent.ImageInput.image(), ...],
          ImageAttach.attempt(),
          [MingaAgent.DraftImages.object_id()]
        ) :: {term(), UIState.t()}
  defp request_images(
         state,
         %UIState{draft_save: %DraftSave{target: target} = save} = ui,
         owner,
         images,
         attempt,
         object_ids
       ) do
    ref = make_ref()
    marker = PromptBuffer.draft_marker(ui)
    numbers = MingaAgent.DraftImages.upcoming_numbers(ui.panel.draft_images, length(images))

    entries =
      [object_ids, numbers, images]
      |> Enum.zip()
      |> Enum.map(fn {object_id, number, image} ->
        provenance =
          Map.take(image, [
            :original_byte_size,
            :original_dimensions,
            :prepared_dimensions,
            :resized?
          ])

        {%{
           object_id: object_id,
           number: number,
           name: image.path,
           media_type: image.media_type,
           bytes: image.bytes
         },
         Map.merge(
           %{
             object_id: object_id,
             number: number,
             path: image.path,
             media_type: image.media_type,
             byte_size: image.byte_size
           },
           provenance
         )}
      end)

    {captures, files} = Enum.unzip(entries)

    with {:ok, revision, pending} <- DraftSave.begin_attachment(save, ref, marker),
         {:ok, draft} <- PromptBuffer.draft_snapshot(ui, save.attachments),
         draft =
           draft || %DraftSnapshot{text: "", cursor: {0, 0}, paste_blocks: [], attachments: []},
         :ok <- request(state, target, {owner, ref}, {:attach_images, revision, draft, captures}) do
      {:unchanged,
       ui
       |> UIState.project_draft_save(pending)
       |> UIState.track_image_attach(ref, ImageAttach.pending(attempt, files))}
    else
      # Another write of this draft is in flight, such as the save after typing: the
      # images wait for it rather than being refused, since a drop often follows typing.
      :pending ->
        if DraftSave.busy?(save) do
          {:unchanged, UIState.hold_image_attach(ui, ImageAttach.held(attempt, images))}
        else
          delete_attach_mark(attempt)
          {{:images_not_attached, files, :not_ready, attempt.drop}, ui}
        end

      {:error, :private_input} ->
        delete_attach_mark(attempt)
        {{:images_not_attached, files, :private, attempt.drop}, ui}

      {:error, reason} when reason in [:not_driver, :disconnected] ->
        delete_attach_mark(attempt)
        failure_reason = if node(elem(target, 0)) != node(), do: :disconnected, else: :not_ready
        {{:images_not_attached, files, failure_reason, attempt.drop}, ui}

      _not_ready ->
        delete_attach_mark(attempt)
        {{:images_not_attached, files, :not_ready, attempt.drop}, ui}
    end
  catch
    :exit, _reason ->
      delete_attach_mark(attempt)
      {{:images_not_attached, files(images), :not_ready, attempt.drop}, ui}
  end

  @doc "Removes only the identified captured revision from the still-bound composer."
  @spec remove_attachment(
          State.t(),
          Conversation.id(),
          DraftSave.target(),
          DraftAttachment.identity()
        ) ::
          State.t()
  def remove_attachment(state, owner, target, identity) do
    if MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner),
      do: NoticeWorkflow.publish(state, "Wait for the first task to finish sending."),
      else:
        update_origin(
          state,
          owner,
          &commit_attachment_removal(state, &1, owner, target, identity)
        )
  end

  @spec commit_attachment_removal(
          State.t(),
          UIState.t(),
          Conversation.id(),
          DraftSave.target(),
          DraftAttachment.identity()
        ) ::
          {term(), UIState.t()}
  defp commit_attachment_removal(
         state,
         %UIState{
           draft_save: %DraftSave{target: target, buffer: buffer} = save,
           panel: %{prompt_buffer: buffer}
         } = ui,
         owner,
         target,
         identity
       ) do
    ref = make_ref()
    marker = PromptBuffer.draft_marker(ui)

    with {:ok, revision, pending, remaining} <-
           DraftSave.begin_removal(save, ref, marker, identity),
         {:ok, snapshot} <- PromptBuffer.draft_snapshot(ui, remaining),
         :ok <- request(state, target, {owner, ref}, {:remove_attachment, revision, snapshot}) do
      {:unchanged, UIState.project_draft_save(ui, pending)}
    else
      {:error, :private_input} -> {:private_attachment, ui}
      _not_ready -> {:attachment_not_ready, ui}
    end
  catch
    :exit, _reason -> {:attachment_not_ready, ui}
  end

  defp commit_attachment_removal(_state, ui, _owner, _target, _identity),
    do: {:attachment_not_ready, ui}

  @spec capture_text(
          State.t(),
          UIState.t(),
          Conversation.id(),
          DraftSave.target(),
          DraftAttachment.text_snapshot()
        ) ::
          {term(), UIState.t()}
  defp capture_text(
         state,
         %UIState{
           draft_save: %DraftSave{target: target, buffer: buffer} = save,
           panel: %{prompt_buffer: buffer}
         } = ui,
         owner,
         target,
         snapshot
       ) do
    ref = make_ref()
    marker = PromptBuffer.draft_marker(ui)

    with {:ok, revision, pending} <- DraftSave.begin_attachment(save, ref, marker),
         {:ok, draft} <- PromptBuffer.draft_snapshot(ui, save.attachments),
         draft =
           draft || %DraftSnapshot{text: "", cursor: {0, 0}, paste_blocks: [], attachments: []},
         :ok <- request(state, target, {owner, ref}, {:attach_text, revision, draft, snapshot}) do
      {:unchanged, UIState.project_draft_save(ui, pending)}
    else
      {:error, :private_input} -> {:private_attachment, ui}
      _not_ready -> {:attachment_not_ready, ui}
    end
  catch
    :exit, _reason -> {:attachment_not_ready, ui}
  end

  defp capture_text(_state, ui, _owner, _target, _snapshot),
    do: {:attachment_not_ready, ui}

  @spec capture_texts(
          State.t(),
          UIState.t(),
          Conversation.id(),
          [DraftAttachment.text_snapshot(), ...],
          ImageAttach.attempt()
        ) :: {term(), UIState.t()}
  defp capture_texts(state, ui, owner, snapshots, attempt) do
    if disconnected_remote?(state, owner) do
      {{:texts_not_attached, snapshots, :disconnected, attempt.drop}, ui}
    else
      capture_connected_texts(state, ui, owner, snapshots, attempt)
    end
  end

  @spec capture_connected_texts(
          State.t(),
          UIState.t(),
          Conversation.id(),
          [DraftAttachment.text_snapshot(), ...],
          ImageAttach.attempt()
        ) :: {term(), UIState.t()}
  defp capture_connected_texts(
         state,
         %UIState{
           draft_save: %DraftSave{target: target, buffer: buffer} = save,
           panel: %{prompt_buffer: buffer}
         } = ui,
         owner,
         snapshots,
         attempt
       ) do
    ref = make_ref()
    marker = PromptBuffer.draft_marker(ui)

    operation = fn revision, draft ->
      case snapshots do
        [single] -> {:attach_text, revision, draft, single}
        many -> {:attach_texts, revision, draft, many}
      end
    end

    with {:ok, revision, pending} <- DraftSave.begin_attachment(save, ref, marker),
         {:ok, draft} <- PromptBuffer.draft_snapshot(ui, save.attachments),
         draft =
           draft || %DraftSnapshot{text: "", cursor: {0, 0}, paste_blocks: [], attachments: []},
         :ok <- request(state, target, {owner, ref}, operation.(revision, draft)) do
      {:unchanged,
       ui
       |> UIState.project_draft_save(pending)
       |> UIState.track_text_attach(ref, ImageAttach.pending_texts(attempt, snapshots))}
    else
      :pending ->
        if DraftSave.busy?(save) do
          {:unchanged, UIState.hold_text_attach(ui, ImageAttach.held_texts(attempt, snapshots))}
        else
          {{:texts_not_attached, snapshots, :not_ready, attempt.drop}, ui}
        end

      {:error, :private_input} ->
        {{:texts_not_attached, snapshots, :private, attempt.drop}, ui}

      {:error, reason} when reason in [:not_driver, :disconnected] ->
        failure_reason = if node(elem(target, 0)) != node(), do: :disconnected, else: :not_ready
        {{:texts_not_attached, snapshots, failure_reason, attempt.drop}, ui}

      _not_ready ->
        {{:texts_not_attached, snapshots, :not_ready, attempt.drop}, ui}
    end
  catch
    :exit, _reason -> {{:texts_not_attached, snapshots, :not_ready, attempt.drop}, ui}
  end

  defp capture_connected_texts(_state, ui, _owner, snapshots, attempt),
    do: {{:texts_not_attached, snapshots, :not_ready, attempt.drop}, ui}

  @doc "Submits against the displayed active turn of the original saved composer."
  @spec queue(State.t(), TurnExecution.prompt_kind(), TurnExecution.content()) ::
          {:saved, State.t()} | :ordinary
  def queue(%State{} = state, kind, content) do
    queue(state, kind, content, :current)
  end

  @doc "Submits only to the saved queue target echoed from the displayed control."
  @spec queue(
          State.t(),
          TurnExecution.prompt_kind(),
          TurnExecution.content(),
          Session.queue_target() | :current
        ) ::
          {:saved, State.t()} | :ordinary
  def queue(%State{} = state, kind, content, expected),
    do: queue(state, kind, content, expected, :now)

  @doc """
  Like `queue/4`, for a press made earlier: `press` is what that press took (`t:DraftSave.press/0`), or `:now` to take it at this call.
  """
  @spec queue(
          State.t(),
          TurnExecution.prompt_kind(),
          TurnExecution.content(),
          Session.queue_target() | :current,
          DraftSave.press() | :now
        ) ::
          {:saved, State.t()} | :ordinary
  def queue(%State{} = state, kind, content, expected, press) do
    if first_task_required?(state) do
      {:saved,
       NoticeWorkflow.publish(state, "Send the first task before queueing another message.")}
    else
      queue_active(state, kind, content, expected, press)
    end
  end

  @doc "Checks that a displayed queue press still has the saved composer and turn that offered it."
  @spec queue_offer?(State.t(), Session.queue_target()) :: boolean()
  def queue_offer?(state, expected) do
    with false <- first_task_required?(state),
         {:ok, _owner, destination, _target} <- queue_destination(state, expected),
         %UIState{
           draft_save: %DraftSave{target: ^destination, buffer: buffer},
           panel: %{prompt_buffer: buffer}
         } <- state.workspace.agent_ui do
      true
    else
      _unavailable -> false
    end
  end

  @spec first_task_required?(State.t()) :: boolean()
  defp first_task_required?(state) do
    owner = front_owner(state)

    MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner) or
      MingaEditor.Agent.SessionFollowUp.first_task_open?(state, owner)
  end

  @spec queue_active(
          State.t(),
          TurnExecution.prompt_kind(),
          TurnExecution.content(),
          Session.queue_target() | :current,
          DraftSave.press() | :now
        ) ::
          {:saved, State.t()} | :ordinary
  defp queue_active(state, kind, content, expected, press) do
    case queue_destination(state, expected) do
      {:ok, owner, destination, target} ->
        update =
          &capture_pressed_queue(&1, state, owner, destination, target, kind, content, press)

        {:saved, update_origin(state, owner, update)}

      :ordinary ->
        :ordinary
    end
  end

  @spec queue_destination(State.t(), Session.queue_target() | :current) ::
          {:ok, Conversation.id(), DraftSave.target(), Session.queue_target()} | :ordinary
  defp queue_destination(state, expected) do
    agent = TraditionalState.agent(state.shell_runtime.state)

    with {session, {record, _, _} = target} <- agent.queue_target,
         true <- expected in [:current, target],
         true <- supports_saved_queue?(state.workspace.agent_ui, session),
         ^session <- MingaEditor.State.Conversations.session(state),
         owner when is_binary(owner) <- front_owner(state) do
      {:ok, owner, {session, record}, target}
    else
      _no_active_target -> :ordinary
    end
  end

  @spec capture_pressed_queue(
          UIState.t(),
          State.t(),
          Conversation.id(),
          DraftSave.target(),
          Session.queue_target(),
          TurnExecution.prompt_kind(),
          TurnExecution.content(),
          DraftSave.press() | :now
        ) :: {term(), UIState.t()}
  defp capture_pressed_queue(ui, state, owner, destination, target, kind, content, :now),
    do: capture_queue(ui, state, owner, destination, target, kind, content)

  defp capture_pressed_queue(ui, state, owner, destination, target, kind, content, press),
    do: capture_queue(ui, state, owner, destination, target, kind, content, press)

  @doc """
  Whether the composer holds exactly `raw`, the text a press took, and nothing else. A message whose files a worker read goes only then, because nothing recorded what the press took.
  """
  @spec only_pressed_text?(State.t(), String.t()) :: boolean()
  def only_pressed_text?(%State{workspace: %{agent_ui: %UIState{} = ui}}, raw),
    do: PromptBuffer.draft_input_text(ui) == raw

  @doc """
  Whether `raw`, the text a held press took, is still at the front of the composer once the text a send or queue in flight has taken is left out. Only then may the press send: its text was not edited and no other press took it. Text after it (typing, or a press waiting behind it) stays in the composer, because a send removes only the text it took.
  """
  @spec pressed_text_in_front?(State.t(), String.t()) :: boolean()
  def pressed_text_in_front?(
        %State{workspace: %{agent_ui: %UIState{draft_save: save} = ui}},
        raw
      ),
      do:
        save
        |> DraftSave.not_in_flight(PromptBuffer.draft_input_text(ui))
        |> String.starts_with?(raw)

  @doc "Returns the retained conversation owning the currently projected composer."
  @spec front_owner(State.t()) :: Conversation.id() | nil
  def front_owner(%State{last_conversation: id}), do: id

  @doc "Runs the next waiting press after a released send was delivered."
  @spec release_next(State.t(), Conversation.id()) :: State.t()
  def release_next(state, owner) do
    update_origin(state, owner, fn
      %UIState{draft_save: %DraftSave{target: target}} = ui ->
        {:unchanged, ui}
        |> release_held_press(state, owner, target)
        |> release_held_recall(owner)

      ui ->
        {:unchanged, ui}
    end)
  end

  @doc "Drops the presses waiting behind a send that did not go; their text stays in the composer."
  @spec drop_held(State.t(), Conversation.id()) :: State.t()
  def drop_held(state, owner) do
    update_origin(state, owner, fn
      %UIState{draft_save: %DraftSave{} = save} = ui ->
        {:unchanged, UIState.project_draft_save(ui, DraftSave.drop_held(save))}

      ui ->
        {:unchanged, ui}
    end)
  end

  @doc "Whether presses are waiting their turn, so a new press must wait behind them."
  @spec holding?(State.t()) :: boolean()
  def holding?(%State{
        workspace: %{agent_ui: %UIState{draft_save: %DraftSave{held_presses: [_ | _]}}}
      }),
      do: true

  def holding?(%State{workspace: %{agent_ui: %UIState{draft_save: %DraftSave{sending: {_, _}}}}}),
    do: true

  def holding?(%State{}), do: false

  @doc "Records a send that already has a request, returning the raw input it took."
  @spec begin_send(State.t(), reference(), String.t() | :all) ::
          {:ok, String.t(), State.t()} | :pending
  def begin_send(state, ref, pressed) do
    with {:ok, raw, save} <- prepare_send(state, ref, pressed),
         do: {:ok, raw, accept_send(state, save)}
  end

  @doc """
  Prepares the text and draft state of a send press. `pressed` is its previously captured raw text, or `:all` to take all current input. The caller installs it with `accept_send/2` once the request starts.

  A composer without a saved draft keeps no line; its caller refuses a second send while one is out. `:pending` when this composer already has a send out.
  """
  @spec prepare_send(State.t(), reference(), String.t() | :all) ::
          {:ok, String.t(), DraftSave.t() | nil} | :pending
  def prepare_send(
        %State{workspace: %{agent_ui: %UIState{draft_save: save} = ui}},
        ref,
        pressed
      )
      when is_reference(ref) do
    raw = if pressed == :all, do: PromptBuffer.draft_input_text(ui), else: pressed

    case save do
      %DraftSave{} ->
        with {:ok, sending} <- DraftSave.begin_send(save, ref, raw) do
          {:ok, raw, sending}
        end

      nil ->
        {:ok, raw, nil}
    end
  end

  @doc "Installs a canonical draft send once its request starts."
  @spec accept_send(State.t(), DraftSave.t() | nil) :: State.t()
  def accept_send(state, save),
    do:
      Workflow.install_agent_ui(state, UIState.project_draft_save(state.workspace.agent_ui, save))

  @typedoc """
  What the Session answered to a send: `{:sent, toast}` took the text (an optional line is shown in that composer), `{:sent_attached, revision}` took it with the draft's attachments, and `:kept` refused it or never answered.
  """
  @type send_answer :: {:sent, String.t() | nil} | {:sent_attached, DraftSave.revision()} | :kept

  @doc """
  Applies the Session's answer to the send `ref` in the composer of workspace `owner`, in front or not.

  A send that went removes only the text it took: what was typed after the press stays, and if the user edited the pressed text itself the whole composer stays and one line says so. The next press waiting behind it then runs. A send that did not go keeps the composer as it is, and the presses behind it stop waiting; the caller says why.
  """
  @spec send_answered(
          State.t(),
          Conversation.id(),
          reference(),
          String.t(),
          send_answer(),
          reference() | nil
        ) ::
          State.t()
  def send_answered(state, owner, ref, raw, answer, adoption) do
    update_origin(state, owner, fn ui ->
      taken = if ui.draft_adoption == adoption, do: raw

      case end_send(ui, ref) do
        {:ok, ended} -> apply_send_answer(ended, state, owner, taken, answer)
        :stale -> {:unchanged, ui}
      end
    end)
  end

  @doc "Retires only the saved first-task revision that the drawer just admitted."
  @spec first_task_admitted(
          State.t(),
          Conversation.id(),
          DraftSave.target(),
          DraftSave.revision(),
          DraftSave.revision()
        ) ::
          State.t()
  def first_task_admitted(state, owner, target, previous, revision) do
    update_origin(state, owner, fn
      %UIState{
        draft_save: %DraftSave{
          target: ^target,
          request: {:ready, ^previous, marker}
        }
      } = ui ->
        unchanged? = marker == PromptBuffer.draft_marker(ui)

        taken =
          if unchanged?,
            do: ui |> PromptBuffer.return_to_draft() |> PromptBuffer.clear_input_and_scroll(),
            else: ui

        {:unchanged, taken |> consume_sent_draft(revision, unchanged?) |> arm(owner)}

      %UIState{draft_save: %DraftSave{target: ^target, request: {:loading, _, _}}} = ui ->
        {:unchanged, UIState.project_draft_save(ui, nil)}

      ui ->
        {:unchanged, ui}
    end)
  end

  @doc "Rearms editing after a definitely refused drawer first-turn request."
  @spec rearm_first_task(State.t(), Conversation.id()) :: State.t()
  def rearm_first_task(state, owner) do
    update_origin(state, owner, fn
      %UIState{draft_save: %DraftSave{}} = ui -> {:unchanged, arm(ui, owner)}
      ui -> {:unchanged, ui}
    end)
  end

  @doc "The current saved first-turn offer, only when no live composer edit or mutation is outstanding."
  @spec first_task_offer(State.t(), Conversation.id(), pid()) ::
          {:ok, :current | DraftSave.revision(), :current | [DraftAttachment.identity()]}
          | {:error, String.t()}
  def first_task_offer(state, owner, session) do
    case Conversations.fetch(state, owner) do
      {:ok,
       %Conversation{
         session: ^session,
         ui: %UIState{draft_save: nil, panel: %{prompt_buffer: nil}}
       }} ->
        {:ok, :current, :current}

      {:ok,
       %Conversation{
         session: ^session,
         ui:
           %UIState{
             draft_save: %DraftSave{
               target: {^session, ^owner},
               request: {:ready, revision, marker},
               buffer: buffer,
               sending: nil,
               held_presses: [],
               retirement: nil,
               attachments: attachments
             },
             panel: %{prompt_buffer: buffer}
           } = ui
       }} ->
        ready_first_task_offer(ui, marker, revision, attachments)

      :error ->
        {:ok, :current, :current}

      _not_ready ->
        {:error, "Wait for the first task's saved draft or attachment changes to finish."}
    end
  catch
    :exit, _reason -> {:error, "The first task's composer is unavailable."}
  end

  @spec ready_first_task_offer(UIState.t(), term(), DraftSave.revision(), [
          DraftSnapshot.attachment()
        ]) ::
          {:ok, DraftSave.revision(), [DraftAttachment.identity()]} | {:error, String.t()}
  defp ready_first_task_offer(ui, marker, revision, attachments) do
    if marker == PromptBuffer.draft_marker(ui) and
         String.trim(PromptBuffer.draft_prompt_text(ui)) != "" do
      shown = Enum.map(attachments, &DraftAttachment.identity/1)

      if nil in shown,
        do: {:error, "Remove unsupported attachments before sending."},
        else: {:ok, revision, shown}
    else
      {:error,
       "The first task's goal is empty or has unsaved edits. Save the draft and try again."}
    end
  end

  # A composer without a saved draft has no record of the send; its answer applies as it is.
  @spec end_send(UIState.t(), reference()) :: {:ok, UIState.t()} | :stale
  defp end_send(%UIState{draft_save: %DraftSave{} = save} = ui, ref) do
    with {:ok, ended} <- DraftSave.send_answered(save, ref),
         do: {:ok, UIState.project_draft_save(ui, ended)}
  end

  defp end_send(%UIState{draft_save: nil} = ui, _ref), do: {:ok, ui}

  @spec apply_send_answer(
          UIState.t(),
          State.t(),
          Conversation.id(),
          String.t() | nil,
          send_answer()
        ) ::
          {term(), UIState.t()}
  defp apply_send_answer(
         %UIState{draft_save: %DraftSave{} = save} = ui,
         _state,
         owner,
         _raw,
         :kept
       ),
       do: {:unchanged, ui |> UIState.project_draft_save(DraftSave.drop_held(save)) |> arm(owner)}

  defp apply_send_answer(ui, _state, _owner, _raw, :kept), do: {:unchanged, ui}

  defp apply_send_answer(ui, state, owner, raw, {:sent_attached, revision}) do
    {outcome, taken} = take_sent_text(ui, raw)

    taken
    |> consume_sent_draft(revision, PromptBuffer.draft_empty?(taken))
    |> release_after_send(outcome, state, owner)
  end

  defp apply_send_answer(ui, state, owner, raw, {:sent, toast}) do
    {outcome, taken} = take_sent_text(ui, raw)

    taken
    |> toast_sent(toast)
    |> release_after_send(outcome, state, owner)
  end

  # The composer still holds exactly the pressed text: clear it as a send always has
  # (the text joins the prompt history). Text typed after the press stays.
  @spec take_sent_text(UIState.t(), String.t() | nil) ::
          {:unchanged | :sent_older_draft, UIState.t()}
  defp take_sent_text(ui, nil), do: {:sent_older_draft, ui}

  defp take_sent_text(ui, raw) do
    if PromptBuffer.draft_input_text(ui) == raw do
      {:unchanged, PromptBuffer.clear_input_and_scroll(ui)}
    else
      case PromptBuffer.drop_prefix(ui, raw) do
        {:ok, kept} -> {:unchanged, UIState.scroll_to_bottom(kept)}
        :mismatch -> {:sent_older_draft, ui}
      end
    end
  end

  # An emptied composer is saved as the Session left it. Text that stays (typed after the
  # press) is newer than the record, so it has no saved marker and the next save writes it.
  @spec consume_sent_draft(UIState.t(), DraftSave.revision(), boolean()) :: UIState.t()
  defp consume_sent_draft(
         %UIState{draft_save: %DraftSave{request: {:ready, _, _}, buffer: buffer} = save} = ui,
         revision,
         emptied?
       ) do
    marker = if emptied?, do: Buffer.inspection_marker(buffer)
    UIState.project_draft_save(ui, DraftSave.sent(save, revision, marker))
  end

  defp consume_sent_draft(ui, _revision, _emptied?), do: ui

  @spec toast_sent(UIState.t(), String.t() | nil) :: UIState.t()
  defp toast_sent(ui, nil), do: ui
  defp toast_sent(ui, toast), do: UIState.push_toast(ui, toast, :info)

  @spec release_after_send(UIState.t(), term(), State.t(), Conversation.id()) ::
          {term(), UIState.t()}
  defp release_after_send(
         %UIState{draft_save: %DraftSave{target: target}} = ui,
         outcome,
         state,
         owner
       ),
       do:
         {outcome, arm(ui, owner)}
         |> release_held_press(state, owner, target)
         |> release_held_recall(owner)

  defp release_after_send(ui, outcome, _state, _owner), do: {outcome, ui}

  @doc """
  What a key press takes from the composer now: the text no earlier press has taken (`DraftSave.unsubmitted/2`), expanded and raw, and the composer marker.

  Every key that sends, queues or steers reads its text here, once, so a press never repeats text an earlier press took while that press's queue is still being answered.
  """
  @spec pressed(UIState.t()) :: DraftSave.press()
  def pressed(%UIState{draft_save: save, panel: %{prompt_buffer: buffer}} = ui)
      when is_pid(buffer) do
    raw = DraftSave.unsubmitted(save, PromptBuffer.draft_input_text(ui))

    {PromptBuffer.expand_text(ui, raw), raw, Buffer.inspection_marker(buffer)}
  end

  @doc """
  Holds a send, queue or steer pressed while the composer's own draft bookkeeping is busy (its saved draft loading, an earlier queue being answered, presses already waiting), so it runs when the draft answers instead of being refused. `kind` is what the press does: `:send_now`, or the prompt kind it sends or queues as.

  Returns `:not_busy` when nothing would hold the press, so the caller reports its own refusal.
  """
  @spec hold_while_busy(
          State.t(),
          :send_now | TurnExecution.prompt_kind(),
          TurnExecution.content()
        ) :: {:held, State.t()} | :not_busy
  def hold_while_busy(
        %State{
          workspace: %{
            agent_ui:
              %UIState{
                draft_save: %DraftSave{buffer: buffer} = save,
                panel: %{prompt_buffer: buffer}
              } =
                ui
          }
        } = state,
        kind,
        content
      ) do
    case queue_while_busy(state, kind, content) do
      {:saved, held} ->
        {:held, held}

      :ordinary ->
        case DraftSave.hold_press(save, {:send, kind, content, pressed(ui)}) do
          {:ok, held} ->
            {:held, Workflow.install_agent_ui(state, UIState.project_draft_save(ui, held))}

          :pending ->
            :not_busy
        end
    end
  catch
    :exit, _reason -> :not_busy
  end

  def hold_while_busy(%State{}, _kind, _content), do: :not_busy

  @doc """
  Takes a send, queue or steer whose text names files, and reads those files off the Editor: the press is held in its place in line now, and runs once `mentions_resolved/4` gives it its content. `expected` is the queue target the press was made for, or `:current`.

  Returns `:not_held` when this composer keeps no saved draft to hold the press on, so the caller resolves the mentions itself.
  """
  @spec resolve_then_deliver(
          State.t(),
          :send_now | TurnExecution.prompt_kind(),
          String.t(),
          Session.queue_target() | :current
        ) :: {:held, State.t()} | :not_held
  def resolve_then_deliver(
        %State{
          workspace: %{
            agent_ui:
              %UIState{
                draft_save: %DraftSave{buffer: buffer} = save,
                panel: %{prompt_buffer: buffer}
              } =
                ui
          }
        } = state,
        kind,
        text,
        expected
      ) do
    case front_owner(state) do
      nil ->
        :not_held

      owner ->
        ref = make_ref()
        pressed_tuple = {_expanded, raw, _marker} = pressed(ui)
        press = mention_press(state, ui, kind, {:resolving, ref}, pressed_tuple, expected)
        held = UIState.project_draft_save(ui, DraftSave.hold_resolving(save, press))
        read_mentions(state, owner, ref, text, ui, raw)
        {:held, Workflow.install_agent_ui(state, held)}
    end
  catch
    :exit, _reason -> :not_held
  end

  def resolve_then_deliver(%State{}, _kind, _text, _expected), do: :not_held

  # A press during a working turn queues into it; any other press sends.
  @spec mention_press(
          State.t(),
          UIState.t(),
          :send_now | TurnExecution.prompt_kind(),
          DraftSave.held_content(),
          DraftSave.press(),
          Session.queue_target() | :current
        ) :: DraftSave.held_press()
  defp mention_press(state, ui, kind, content, press, expected) when kind != :send_now do
    case TraditionalState.agent(state.shell_runtime.state).queue_target do
      {session, target} ->
        if expected in [:current, target] and supports_saved_queue?(ui, session),
          do: {:queue, target, kind, content, press},
          else: {:send, kind, content, press}

      nil ->
        {:send, kind, content, press}
    end
  end

  defp mention_press(_state, _ui, kind, content, press, _expected),
    do: {:send, kind, content, press}

  @unread_mentions "Could not read the files the message names."

  @spec read_mentions(
          State.t(),
          Conversation.id(),
          reference(),
          String.t(),
          UIState.t(),
          String.t() | nil
        ) :: :ok
  defp read_mentions(state, owner, ref, text, ui, raw),
    do:
      read_mentions_off_editor(
        state,
        text,
        ui,
        &{:composer_mentions_resolved, owner, ref, &1},
        raw
      )

  @doc """
  Reads the files `text` names and the project root in a worker, never on the Editor, and sends the Editor `reply.(result)`. The worker always answers: a crash or an exit is a failed read. Without an effect scheduler (bare test editors) the read happens here.
  """
  @spec read_mentions_off_editor(
          State.t(),
          String.t(),
          UIState.t(),
          ({:ok, TurnExecution.content()} | {:error, String.t()} -> term()),
          String.t() | nil
        ) :: :ok
  def read_mentions_off_editor(state, text, ui, reply, raw \\ nil)

  def read_mentions_off_editor(%State{effect_scheduler: scheduler} = state, text, ui, reply, raw)
      when scheduler != nil do
    editor = self()
    selection = shown_model_selection(ui)
    images_supported? = images_supported?(ui)
    project = state.interaction.project_server
    {resolved_text, mentions} = expand_mentions_for_read(ui, text, raw)

    read = fn ->
      send(
        editor,
        reply.(
          safe_resolve_mentions(project, resolved_text, mentions, selection, images_supported?)
        )
      )
    end

    case Task.Supervisor.start_child(EffectScheduler.task_supervisor(scheduler), read) do
      {:ok, _worker} -> :ok
      {:error, _reason} -> send(editor, reply.({:error, @unread_mentions}))
    end

    :ok
  end

  def read_mentions_off_editor(%State{} = state, text, ui, reply, raw) do
    {resolved_text, mentions} = expand_mentions_for_read(ui, text, raw)

    result =
      safe_resolve_mentions(
        state.interaction.project_server,
        resolved_text,
        mentions,
        shown_model_selection(ui),
        images_supported?(ui)
      )

    send(self(), reply.(result))
    :ok
  end

  @spec expand_mentions_for_read(UIState.t(), String.t(), String.t() | nil) ::
          {String.t(), [MingaAgent.FileMention.mention()]}
  defp expand_mentions_for_read(ui, _text, raw) when is_binary(raw) do
    PromptBuffer.expand_with_mentions(ui, raw)
  end

  defp expand_mentions_for_read(_ui, text, nil) do
    {text, MingaAgent.FileMention.extract_mentions(text)}
  end

  @spec safe_resolve_mentions(
          GenServer.server(),
          String.t(),
          [MingaAgent.FileMention.mention()],
          MingaAgent.ModelSelection.t() | nil,
          boolean()
        ) ::
          {:ok, TurnExecution.content()} | {:error, String.t()}
  defp safe_resolve_mentions(project, text, mentions, selection, images_supported?) do
    MingaAgent.FileMention.resolve_prompt(text, Minga.Project.workspace_root(project),
      mentions: mentions,
      model_selection: selection,
      images_supported?: images_supported?
    )
  rescue
    _error -> {:error, @unread_mentions}
  catch
    _kind, _reason -> {:error, @unread_mentions}
  end

  @spec shown_model_selection(UIState.t()) :: MingaAgent.ModelSelection.t() | nil
  defp shown_model_selection(%UIState{connection: %{model_selection: selection}}), do: selection
  defp shown_model_selection(%UIState{}), do: nil

  @spec images_supported?(UIState.t()) :: boolean()
  defp images_supported?(%UIState{connection: %ConnectionSnapshot{} = connection}),
    do: ConnectionSnapshot.images?(connection)

  defp images_supported?(%UIState{}), do: false

  @doc """
  Installs the content a worker read for a held press, then runs presses in order if the draft is ready. A mention that cannot be read drops its press, keeps its text in the composer and says why.
  """
  @spec mentions_resolved(
          State.t(),
          Conversation.id(),
          reference(),
          {:ok, TurnExecution.content()} | {:error, String.t()}
        ) :: State.t()
  def mentions_resolved(state, owner, ref, result) do
    update_origin(state, owner, &install_mentions(&1, state, owner, ref, result))
  end

  @spec install_mentions(
          UIState.t(),
          State.t(),
          Conversation.id(),
          reference(),
          {:ok, TurnExecution.content()} | {:error, String.t()}
        ) :: {term(), UIState.t()}
  defp install_mentions(
         %UIState{draft_save: %DraftSave{target: target} = save} = ui,
         state,
         owner,
         ref,
         result
       ) do
    case DraftSave.resolved(save, ref, mention_outcome(result)) do
      {:ok, updated} ->
        {mention_report(result), UIState.project_draft_save(ui, updated)}
        |> release_held_press(state, owner, target)
        |> release_held_recall(owner)

      :stale ->
        {:unchanged, ui}
    end
  end

  defp install_mentions(ui, _state, _owner, _ref, _result), do: {:unchanged, ui}

  @spec mention_outcome({:ok, TurnExecution.content()} | {:error, String.t()}) ::
          {:ok, TurnExecution.content()} | :failed
  defp mention_outcome({:ok, content}), do: {:ok, content}
  defp mention_outcome({:error, _message}), do: :failed

  @spec mention_report({:ok, TurnExecution.content()} | {:error, String.t()}) :: term()
  defp mention_report({:ok, _content}), do: :unchanged
  defp mention_report({:error, message}), do: {:mention_failed, message}

  # A queue or steer for a working turn waits in the draft workflow; a send waits
  # for the Editor.
  @spec queue_while_busy(
          State.t(),
          :send_now | TurnExecution.prompt_kind(),
          TurnExecution.content()
        ) :: {:saved, State.t()} | :ordinary
  defp queue_while_busy(_state, :send_now, _content), do: :ordinary
  defp queue_while_busy(state, kind, content), do: queue(state, kind, content)

  @spec supports_saved_queue?(UIState.t(), pid()) :: boolean()
  defp supports_saved_queue?(_ui, session) when node(session) == node(),
    do: Process.alive?(session)

  defp supports_saved_queue?(
         %UIState{connection: %{remote_composer_drafts?: true, target: %{session: session}}},
         session
       ),
       do: true

  defp supports_saved_queue?(_ui, _session), do: false

  @spec capture_queue(
          UIState.t(),
          State.t(),
          Conversation.id(),
          DraftSave.target(),
          Session.queue_target(),
          TurnExecution.prompt_kind(),
          TurnExecution.content()
        ) :: {term(), UIState.t()}
  defp capture_queue(
         %UIState{draft_save: %DraftSave{target: destination, retirement: retirement}} = ui,
         state,
         owner,
         destination,
         target,
         kind,
         content
       ) do
    # A receipt still retiring holds the press behind it; ask again for its retirement.
    ui = if retirement, do: retry_retirement(ui, state, owner), else: ui
    press = pressed(ui)

    # A new press never overtakes a held one; only a released press starts a queue
    # while others wait.
    case ui.draft_save do
      %DraftSave{held_presses: [_ | _]} = save ->
        hold_press(ui, save, {:queue, target, kind, content, press})

      _ready ->
        capture_queue(ui, state, owner, destination, target, kind, content, press)
    end
  catch
    :exit, _reason -> {:queue_not_ready, ui}
  end

  defp capture_queue(ui, _state, _owner, _destination, _target, _kind, _content),
    do: {:queue_not_ready, ui}

  # `press` is what the key press took. A press held behind the draft runs later
  # with it, so the queued item shows what was pressed and text typed after the
  # press stays in the composer.
  @spec capture_queue(
          UIState.t(),
          State.t(),
          Conversation.id(),
          DraftSave.target(),
          Session.queue_target(),
          TurnExecution.prompt_kind(),
          TurnExecution.content(),
          DraftSave.press()
        ) :: {term(), UIState.t()}
  defp capture_queue(
         %UIState{
           draft_save: %DraftSave{target: destination, buffer: buffer} = save,
           panel: %{prompt_buffer: buffer}
         } = ui,
         state,
         owner,
         {_session, record} = destination,
         {record, request, _sequence} = pressed,
         kind,
         content,
         {source, raw, marker} = press
       ) do
    {^record, ^request, sequence} =
      target = current_turn(state, pressed, DraftSave.next_input(save, request))

    ref = make_ref()
    token = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    shown = Enum.map(save.attachments, &DraftAttachment.identity/1)

    with false <- nil in shown,
         {:ok, revision, pending} <-
           DraftSave.begin_queue(save, ref, marker, {sequence, token, kind, request}, raw) do
      operation =
        {:queue, target, kind, {revision, token, shown, source}, content}

      case request(state, destination, {owner, ref}, operation) do
        :ok -> {:unchanged, UIState.project_draft_save(ui, pending)}
        {:error, _reason} -> {:queue_not_ready, ui}
      end
    else
      :pending -> hold_press(ui, save, {:queue, target, kind, content, press})
      _unavailable -> {:queue_not_ready, ui}
    end
  catch
    :exit, _reason -> {:queue_not_ready, ui}
  end

  defp capture_queue(ui, _state, _owner, _destination, _target, _kind, _content, _press),
    do: {:queue_not_ready, ui}

  # The composer's own draft is saving or loading: hold the press and run it when
  # the draft answers (`release_held_press/4`), so a fast typist is never refused.
  @spec hold_press(UIState.t(), DraftSave.t(), DraftSave.held_press()) ::
          {:unchanged | :queue_not_ready, UIState.t()}
  defp hold_press(ui, save, press) do
    case DraftSave.hold_press(save, press) do
      {:ok, held} -> {:unchanged, UIState.project_draft_save(ui, held)}
      :pending -> {:queue_not_ready, ui}
    end
  end

  # Runs a press held behind the draft once it has answered. A held queue runs
  # here; a held send goes back to the Editor, which delivers sends. An answer
  # that left the composer unable to take the press keeps its own failure report,
  # or reports the refusal the press would have shown.
  @spec release_held_press(
          {term(), UIState.t()},
          State.t(),
          Conversation.id(),
          DraftSave.target()
        ) :: {term(), UIState.t()}
  defp release_held_press(
         {outcome, %UIState{draft_save: %DraftSave{} = save} = ui},
         state,
         owner,
         destination
       ) do
    case DraftSave.release_held_press(save) do
      :none ->
        {outcome, ui}

      {:drop, released} ->
        {dropped_outcome(outcome), UIState.project_draft_save(ui, released)}

      {:run, {:queue, target, kind, content, press}, released} ->
        ui
        |> UIState.project_draft_save(released)
        |> capture_queue(state, owner, destination, target, kind, content, press)
        |> stop_line_on_failure()
        |> keep_outcome(outcome)

      {:run, {:send, kind, content, press}, released} ->
        send(self(), {:composer_held_send, owner, {kind, content, press}})
        {outcome, UIState.project_draft_save(ui, released)}
    end
  end

  defp release_held_press(result, _state, _owner, _destination), do: result

  # A held press queues into the turn it was pressed in. Each queued input moves
  # that turn's next-input number: take the latest of the press's number, the
  # number the turn shows and the one after the last confirmed queue, since the
  # turn's update can arrive after the confirmation. A turn that has since ended
  # keeps the press's own target, which the Session refuses.
  @spec current_turn(State.t(), Session.queue_target(), pos_integer() | nil) ::
          Session.queue_target()
  defp current_turn(state, {record, request, sequence} = pressed, confirmed_next) do
    case TraditionalState.agent(state.shell_runtime.state).queue_target do
      {_session, {^record, ^request, shown_next}} ->
        {record, request, Enum.max([shown_next, sequence, confirmed_next || 0])}

      _ended ->
        pressed
    end
  end

  # A released press that could not start its queue leaves the line with its text
  # still in the composer, so the presses behind it stop waiting too.
  @spec stop_line_on_failure({term(), UIState.t()}) :: {term(), UIState.t()}
  defp stop_line_on_failure({:queue_not_ready, %UIState{draft_save: %DraftSave{} = save} = ui}),
    do: {:queue_not_ready, UIState.project_draft_save(ui, DraftSave.drop_held(save))}

  defp stop_line_on_failure(result), do: result

  @doc "Ends a reason with the line every unsent press shows."
  @spec not_sent(String.t()) :: String.t()
  def not_sent(reason),
    do:
      String.trim_trailing(reason, ".") <>
        ". The message was not sent; it is still in the composer."

  @spec dropped_outcome(term()) :: term()
  defp dropped_outcome(:unchanged), do: :queue_not_ready
  defp dropped_outcome(:failed), do: :failed_with_press
  defp dropped_outcome(outcome), do: outcome

  # The save's own outcome stays unless the held queue has something to say.
  @spec keep_outcome({term(), UIState.t()}, term()) :: {term(), UIState.t()}
  defp keep_outcome({:unchanged, ui}, outcome), do: {outcome, ui}
  defp keep_outcome(result, _outcome), do: result

  @doc "Rebinds a saved local composer and checks any pending queue admission against the recovered owner."
  @spec reconcile_restarted_queue(State.t(), String.t(), pid(), pid()) :: State.t()
  def reconcile_restarted_queue(state, record, previous, replacement)
      when node(previous) == node() and node(replacement) == node() do
    case Conversations.fetch(state, record) do
      {:ok, %Conversation{session: ^replacement}} ->
        update_origin(
          state,
          record,
          &reconcile_restarted_draft(&1, state, record, {previous, record}, replacement)
        )

      _not_registered ->
        state
    end
  end

  def reconcile_restarted_queue(state, _record, _previous, _replacement), do: state

  @spec reconcile_restarted_draft(
          UIState.t(),
          State.t(),
          Conversation.id(),
          DraftSave.target(),
          pid()
        ) :: {term(), UIState.t()}
  defp reconcile_restarted_draft(
         %UIState{
           draft_save: %DraftSave{target: origin, buffer: buffer, request: pending} = save,
           panel: %{prompt_buffer: buffer}
         } = ui,
         state,
         owner,
         origin,
         replacement
       ) do
    reconcile_restarted_phase(pending, ui, save, state, owner, origin, replacement)
  end

  defp reconcile_restarted_draft(ui, _state, _owner, _origin, _replacement), do: {:unchanged, ui}

  @spec reconcile_restarted_phase(
          DraftSave.request(),
          UIState.t(),
          DraftSave.t(),
          State.t(),
          Conversation.id(),
          DraftSave.target(),
          pid()
        ) :: {term(), UIState.t()}
  defp reconcile_restarted_phase(
         {:queueing, _, _, _, _, _},
         ui,
         _save,
         state,
         owner,
         origin,
         replacement
       ),
       do: request_queue_receipt(ui, state, owner, origin, replacement)

  defp reconcile_restarted_phase({:ready, _, _}, ui, save, _state, owner, _origin, replacement) do
    rebound =
      ui
      |> UIState.project_draft_save(DraftSave.rebind_writer(save, replacement))
      |> arm(owner)

    {:unchanged, rebound}
  end

  defp reconcile_restarted_phase(
         {phase, old_ref, _, _, _},
         ui,
         save,
         state,
         owner,
         {_previous, record},
         replacement
       )
       when phase in [:saving, :reconciling_save] do
    # The old session may have written the draft before crashing without acknowledging it.
    # Read the replacement's persisted revision before rearming autosave or releasing held presses,
    # keeping the live edit buffer untouched.
    ref = make_ref()

    case request(state, {replacement, record}, {owner, ref}, :read) do
      :ok ->
        pending = DraftSave.reconcile_save(save, replacement, ref)
        {:unchanged, UIState.project_draft_save(ui, pending)}

      {:error, _reason} ->
        {:ok, blocked} = DraftSave.failed(save, old_ref, :blocked)
        rebound = DraftSave.rebind_target(blocked, replacement)

        {:failed, UIState.project_draft_save(ui, rebound)}
        |> release_held_press(state, owner, {replacement, record})
        |> release_held_recall(owner)
        |> release_held_images()
        |> release_held_texts()
    end
  end

  defp reconcile_restarted_phase(
         {phase, old_ref, _, _, _},
         ui,
         save,
         state,
         owner,
         {_previous, record},
         replacement
       )
       when phase in [:recalling, :reconciling_recall] do
    # The old session may have saved the recalled input before exiting unacknowledged.
    # Read the replacement's persisted draft before resuming or failing the recall.
    ref = make_ref()

    case request(state, {replacement, record}, {owner, ref}, :read) do
      :ok ->
        pending = DraftSave.reconcile_recall(save, replacement, ref)

        updated =
          ui
          |> UIState.project_draft_save(pending)
          |> UIState.install_queue(QueueSurface.rebind_edit(ui.queue, old_ref, ref))

        {:unchanged, updated}

      {:error, _reason} ->
        {:ok, blocked} = DraftSave.failed(save, old_ref, :blocked)
        rebound = DraftSave.rebind_target(blocked, replacement)

        ui
        |> UIState.project_draft_save(rebound)
        |> finish_queue_recall(old_ref, :recall_refused, {:error, :session_restarted})
        |> release_held_press(state, owner, {replacement, record})
        |> release_held_recall(owner)
        |> release_held_images()
        |> release_held_texts()
    end
  end

  defp reconcile_restarted_phase(
         {:attaching, ref, _, _, _},
         ui,
         save,
         state,
         owner,
         {_previous, record},
         replacement
       ) do
    {:ok, failed} = DraftSave.failed(save, ref, :blocked)
    rebound = DraftSave.rebind_target(failed, replacement)

    {outcome, settled_ui} =
      ui
      |> UIState.project_draft_save(rebound)
      |> ImageAttach.settle(ref, :failed, {:error, :session_restarted})

    {outcome, settled_ui}
    |> then(fn {o, u} -> ImageAttach.settle_texts(u, ref, o, {:error, :session_restarted}) end)
    |> release_held_press(state, owner, {replacement, record})
    |> release_held_recall(owner)
    |> release_held_images()
    |> release_held_texts()
  end

  defp reconcile_restarted_phase(
         {:removing, ref, _, _, _, _},
         ui,
         save,
         state,
         owner,
         {_previous, record},
         replacement
       ) do
    {:ok, failed} = DraftSave.failed(save, ref, :blocked)
    rebound = DraftSave.rebind_target(failed, replacement)

    {:failed, UIState.project_draft_save(ui, rebound)}
    |> release_held_press(state, owner, {replacement, record})
    |> release_held_recall(owner)
    |> release_held_images()
  end

  defp reconcile_restarted_phase(
         {:reloading_recall, ref, marker},
         ui,
         save,
         state,
         owner,
         {_previous, record},
         replacement
       ) do
    {:ok, conflicted} = DraftSave.failed(save, ref, :blocked)
    rebound = DraftSave.rebind_target(conflicted, replacement)

    reread_restarted_draft(ui, rebound, state, {replacement, record}, owner, fn new_ref ->
      DraftSave.reload_recall(rebound, new_ref, marker)
    end)
  end

  defp reconcile_restarted_phase(
         {:reviewing_attachments, ref},
         ui,
         save,
         state,
         owner,
         {_previous, record},
         replacement
       ) do
    {:ok, review} = DraftSave.failed(save, ref, :blocked)
    rebound = DraftSave.rebind_target(review, replacement)

    reread_restarted_draft(ui, rebound, state, {replacement, record}, owner, fn new_ref ->
      DraftSave.review_attachments(rebound, new_ref)
    end)
  end

  defp reconcile_restarted_phase(
         pending,
         ui,
         %DraftSave{buffer: buffer} = save,
         state,
         owner,
         {_previous, record},
         replacement
       ) do
    case initial_read_marker(pending) do
      {:ok, marker} ->
        load_remote_draft(ui, state, owner, {replacement, record}, buffer, marker)

      :not_initial ->
        {:unchanged, UIState.project_draft_save(ui, DraftSave.rebind_target(save, replacement))}
    end
  end

  @spec reread_restarted_draft(
          UIState.t(),
          DraftSave.t(),
          State.t(),
          DraftSave.target(),
          Conversation.id(),
          (reference() -> DraftSave.t())
        ) :: {term(), UIState.t()}
  defp reread_restarted_draft(ui, fallback, state, target, owner, build_pending) do
    ref = make_ref()

    case request(state, target, {owner, ref}, :read) do
      :ok -> {:unchanged, UIState.project_draft_save(ui, build_pending.(ref))}
      {:error, _reason} -> {:failed, UIState.project_draft_save(ui, fallback)}
    end
  end

  @spec request_queue_receipt(
          UIState.t(),
          State.t(),
          Conversation.id(),
          DraftSave.target(),
          pid()
        ) ::
          {term(), UIState.t()}
  defp request_queue_receipt(
         %UIState{draft_save: %DraftSave{buffer: buffer} = save, panel: %{prompt_buffer: buffer}} =
           ui,
         state,
         owner,
         {_previous, record} = origin,
         replacement
       ) do
    case DraftSave.rebind_queue(save, origin, replacement) do
      {:ok, ref, previous, {sequence, token, _kind, _request}, rebound} ->
        op = {:reconcile_queue, sequence, token, previous}

        case request(state, {replacement, record}, {owner, ref}, op) do
          :ok -> {:unchanged, UIState.project_draft_save(ui, rebound)}
          {:error, _reason} -> {:queue_receipt_unconfirmed, ui}
        end

      :stale ->
        {:unchanged, ui}
    end
  end

  defp request_queue_receipt(ui, _state, _owner, _origin, _replacement), do: {:unchanged, ui}

  @doc "Recalls saved input into the original workspace without blocking the Editor process."
  @spec recall(State.t(), pid()) :: {:saved, State.t()} | :volatile
  def recall(
        %State{workspace: %{agent_ui: %UIState{draft_save: %DraftSave{target: {session, _}}}}} =
          state,
        session
      ) do
    case front_owner(state) do
      nil ->
        {:saved, report(state, :recall_not_ready)}

      owner ->
        ref = make_ref()
        {:saved, update_origin(state, owner, &capture_recall(&1, owner, ref, :all))}
    end
  end

  def recall(
        %State{
          workspace: %{
            agent_ui: %UIState{
              connection: %{persistent_drafts?: true, target: %{session: session}}
            }
          }
        } = state,
        session
      ),
      do: {:saved, report(state, :recall_not_ready)}

  def recall(_state, _session), do: :volatile

  @doc "Moves one exact local queue entry into its original composer draft."
  @spec recall_one(
          State.t(),
          PromptInput.submission_owner(),
          Session.QueuedInputSummary.identity()
        ) ::
          State.t()
  def recall_one(state, {owner, session, record}, identity) when node(session) == node() do
    ref = make_ref()

    update_origin(state, owner, fn
      %UIState{draft_save: %DraftSave{target: {^session, ^record}}} = ui ->
        capture_recall(ui, owner, ref, {:one, identity})

      ui ->
        {{:queue_recall_refused, :recall_not_ready}, ui}
    end)
  end

  @doc "Starts volatile queue recall without waiting for the arriving local or remote Session."
  @spec recall_volatile(State.t(), pid(), keyword()) :: State.t()
  def recall_volatile(state, session, opts \\ []) when is_list(opts) do
    with %{target: %{session: ^session}, conversation: conversation}
         when is_reference(conversation) <-
           state.workspace.agent_ui.connection,
         owner when is_binary(owner) <- front_owner(state) do
      start_volatile_recall(state, session, conversation, owner, opts)
    else
      _unconfirmed -> state
    end
  end

  @spec start_volatile_recall(State.t(), pid(), reference(), String.t(), keyword()) :: State.t()
  defp start_volatile_recall(state, session, conversation, owner, opts)
       when node(session) == node() do
    :ok = Session.request_volatile_queue_recall(session, conversation, owner, opts)
    state
  end

  defp start_volatile_recall(state, session, conversation, owner, opts) do
    case begin_remote_volatile_recall(state, session, conversation, owner) do
      {:ok, recall_ref, unacked, state} ->
        dispatch_remote_volatile_recall(
          state,
          session,
          conversation,
          owner,
          recall_ref,
          unacked,
          opts
        )

      :stale ->
        state
    end
  end

  @spec begin_remote_volatile_recall(State.t(), pid(), reference(), Conversation.id()) ::
          {:ok, reference(), [reference()], State.t()} | :stale
  defp begin_remote_volatile_recall(state, session, conversation, owner) do
    case Conversations.fetch(state, owner) do
      {:ok,
       %Conversation{
         ui:
           %UIState{connection: %{target: %{session: ^session}, conversation: ^conversation}} = ui
       }} ->
        unacked = UIState.unacked_volatile_recall_refs(ui, session, conversation)
        {recall_ref, updated_ui} = UIState.begin_volatile_recall(ui, session, conversation)
        {:ok, recall_ref, unacked, install_conversation_ui(state, owner, updated_ui)}

      _stale ->
        :stale
    end
  end

  @spec dispatch_remote_volatile_recall(
          State.t(),
          pid(),
          reference(),
          Conversation.id(),
          reference(),
          [reference()],
          keyword()
        ) :: State.t()
  defp dispatch_remote_volatile_recall(
         %State{effect_scheduler: nil} = state,
         _session,
         _conversation,
         _owner,
         _recall_ref,
         _unacked,
         opts
       ),
       do: report_volatile_recall_unavailable(state, :not_driver, opts)

  defp dispatch_remote_volatile_recall(
         %State{} = state,
         session,
         conversation,
         owner,
         recall_ref,
         unacked,
         opts
       ) do
    editor = self()

    with %SessionClient.Attachment{} = driver <- SessionClient.driver(state, session),
         failure =
           {:volatile_queue_recall_failed, session, conversation, owner,
            Keyword.merge(opts, reason: :unavailable, recall_ref: recall_ref)},
         {:ok, _ref} <-
           Minga.Distribution.Work.start(
             SessionClient.target(driver, session),
             {:volatile_recall, failure},
             fn ->
               run_remote_volatile_recall(
                 driver,
                 editor,
                 session,
                 conversation,
                 owner,
                 recall_ref,
                 unacked,
                 opts
               )
             end
           ) do
      state
    else
      _unavailable ->
        report_volatile_recall_unavailable(state, :not_driver, opts)
    end
  catch
    :exit, _reason ->
      report_volatile_recall_unavailable(state, :not_driver, opts)
  end

  @spec run_remote_volatile_recall(
          SessionClient.Attachment.t(),
          pid(),
          pid(),
          reference(),
          Conversation.id(),
          reference(),
          [reference()],
          keyword()
        ) :: tuple()
  defp run_remote_volatile_recall(
         driver,
         editor,
         session,
         conversation,
         owner,
         recall_ref,
         unacked,
         opts
       ) do
    case settle_unacked_volatile_recalls(driver, editor, session, conversation, owner, unacked) do
      :ok ->
        remote_volatile_recall_message(driver, session, conversation, owner, recall_ref, opts)

      {:error, reason} ->
        reply_opts = Keyword.merge(opts, reason: reason, recall_ref: recall_ref)
        {:volatile_queue_recall_failed, session, conversation, owner, reply_opts}
    end
  end

  @spec settle_unacked_volatile_recalls(
          SessionClient.Attachment.t(),
          pid(),
          pid(),
          reference(),
          Conversation.id(),
          [reference()]
        ) :: :ok | {:error, term()}
  defp settle_unacked_volatile_recalls(driver, editor, session, conversation, owner, unacked) do
    Enum.reduce_while(unacked, :ok, fn old_ref, :ok ->
      case ack_volatile_recall_once(driver, editor, session, conversation, owner, old_ref) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @spec ack_volatile_recall_once(
          SessionClient.Attachment.t(),
          pid(),
          pid(),
          reference(),
          Conversation.id(),
          reference()
        ) :: :ok | {:error, term()}
  defp ack_volatile_recall_once(driver, editor, session, conversation, owner, recall_ref) do
    case SessionClient.drive(driver, {:ack_volatile_recall, conversation, recall_ref}) do
      :ok ->
        send_recall_ack(driver, editor, session, conversation, owner, recall_ref)

      {:error, reason} when reason in [:unsupported, :stale_target] ->
        send_recall_ack(driver, editor, session, conversation, owner, recall_ref)

      {:error, _reason} = error ->
        error
    end
  end

  defp send_recall_ack(driver, editor, session, conversation, owner, ref) do
    target = SessionClient.target(driver, session)
    receipt = Minga.Distribution.Work.handoff(target, editor, ref, :ok)
    send(editor, {:volatile_recall_acked, session, conversation, owner, ref, receipt})
    :ok
  end

  @spec remote_volatile_recall_message(
          SessionClient.Attachment.t(),
          pid(),
          reference(),
          String.t(),
          reference(),
          keyword()
        ) :: tuple()
  defp remote_volatile_recall_message(
         driver,
         session,
         conversation,
         owner,
         recall_ref,
         opts
       ) do
    case SessionClient.drive(driver, {:recall_volatile, conversation, recall_ref}) do
      {:ok, ^recall_ref, queued} when is_list(queued) ->
        reply_opts = Keyword.put(opts, :recall_ref, recall_ref)
        {:volatile_queue_recalled, session, conversation, owner, queued, reply_opts}

      {:error, reason} ->
        reply_opts = Keyword.merge(opts, reason: reason, recall_ref: recall_ref)
        {:volatile_queue_recall_failed, session, conversation, owner, reply_opts}
    end
  end

  @spec report_volatile_recall_unavailable(State.t(), term(), keyword()) :: State.t()
  defp report_volatile_recall_unavailable(state, reason, opts) do
    if Keyword.get(opts, :announce?, false),
      do: report(state, volatile_recall_failure_outcome(reason)),
      else: state
  end

  @spec volatile_recall_failure_outcome(term()) ::
          :recall_refused | :volatile_recall_unsupported | :volatile_recall_uncertain
  defp volatile_recall_failure_outcome(:unsupported), do: :volatile_recall_unsupported

  defp volatile_recall_failure_outcome(reason)
       when reason in [:not_driver, :saved_draft_required, :stale_target],
       do: :recall_refused

  defp volatile_recall_failure_outcome(_reason), do: :volatile_recall_uncertain

  @doc "Reports a failed remote volatile queue recall without disturbing unrelated notices."
  @spec apply_volatile_recall_failure(State.t(), pid(), reference(), String.t(), keyword()) ::
          State.t()
  def apply_volatile_recall_failure(state, session, conversation, owner, opts \\ []) do
    reason = Keyword.get(opts, :reason, :not_driver)
    recall_ref = Keyword.get(opts, :recall_ref)

    cond do
      Keyword.get(opts, :announce?, false) ->
        announce_volatile_recall_failure(state, session, conversation, owner, reason, recall_ref)

      reason == :unsupported ->
        clear_matching_volatile_recall(state, session, conversation, owner, recall_ref)

      true ->
        state
    end
  end

  @spec announce_volatile_recall_failure(
          State.t(),
          pid(),
          reference(),
          Conversation.id(),
          term(),
          reference() | nil
        ) :: State.t()
  defp announce_volatile_recall_failure(state, session, conversation, owner, reason, recall_ref) do
    outcome = volatile_recall_failure_outcome(reason)

    update_origin(state, owner, fn
      %UIState{connection: %{target: %{session: ^session}, conversation: ^conversation}} = ui ->
        updated =
          if reason == :unsupported,
            do: UIState.clear_volatile_recall(ui, session, conversation, recall_ref),
            else: ui

        {outcome, updated}

      ui ->
        {:unchanged, ui}
    end)
  end

  @doc "Restores recalled input to the originating conversation without replacing newer draft text."
  @spec apply_volatile_recall(
          State.t(),
          pid(),
          reference(),
          String.t(),
          [String.t() | [ReqLLM.Message.ContentPart.t()]],
          keyword()
        ) :: State.t()
  def apply_volatile_recall(state, session, conversation, owner, queued, opts \\ []) do
    announce? = Keyword.get(opts, :announce?, false)
    recall_ref = Keyword.get(opts, :recall_ref)

    if queued == [] and not announce? do
      clear_matching_volatile_recall(state, session, conversation, owner, recall_ref)
    else
      {installed?, next_state} =
        apply_volatile_recall_to_origin(
          state,
          session,
          conversation,
          owner,
          queued,
          recall_ref,
          announce?
        )

      next_state =
        if installed? and queued != [] and is_reference(recall_ref) and node(session) != node() do
          ack_remote_volatile_recalls(next_state, session, conversation, owner, [recall_ref])
        else
          next_state
        end

      if installed?, do: MingaEditor.schedule_render(next_state, 16), else: next_state
    end
  end

  @doc "Clears an installed remote volatile recall receipt after Session acknowledges it."
  @spec ack_volatile_recall_confirmed(
          State.t(),
          pid(),
          reference(),
          Conversation.id(),
          reference()
        ) :: State.t()
  def ack_volatile_recall_confirmed(state, session, conversation, owner, recall_ref)
      when is_pid(session) and is_reference(conversation) and is_binary(owner) and
             is_reference(recall_ref) do
    case Conversations.fetch(state, owner) do
      {:ok, %Conversation{ui: ui}} ->
        updated = UIState.ack_volatile_recall(ui, session, conversation, recall_ref)

        if updated == ui,
          do: state,
          else: install_conversation_ui(state, owner, updated)

      :error ->
        state
    end
  end

  @spec clear_matching_volatile_recall(
          State.t(),
          pid(),
          reference(),
          Conversation.id(),
          reference() | nil
        ) :: State.t()
  defp clear_matching_volatile_recall(state, _session, _conversation, _owner, nil), do: state

  defp clear_matching_volatile_recall(state, session, conversation, owner, recall_ref) do
    case Conversations.fetch(state, owner) do
      {:ok,
       %Conversation{
         ui: %UIState{pending_volatile_recall: {^session, ^conversation, ^recall_ref}} = ui
       }} ->
        install_conversation_ui(
          state,
          owner,
          UIState.clear_volatile_recall(ui, session, conversation, recall_ref)
        )

      _other ->
        state
    end
  end

  @spec apply_volatile_recall_to_origin(
          State.t(),
          pid(),
          reference(),
          Conversation.id(),
          [String.t() | [ReqLLM.Message.ContentPart.t()]],
          reference() | nil,
          boolean()
        ) :: {boolean(), State.t()}
  defp apply_volatile_recall_to_origin(
         state,
         session,
         conversation,
         owner,
         queued,
         nil,
         announce?
       ) do
    update_origin_tracked(state, owner, fn
      %UIState{connection: %{target: %{session: ^session}, conversation: ^conversation}} = ui ->
        {:applied, apply_volatile_queue_entries(ui, queued, announce?)}

      ui ->
        {:ignored, {:unchanged, ui}}
    end)
  end

  defp apply_volatile_recall_to_origin(
         state,
         session,
         conversation,
         owner,
         queued,
         recall_ref,
         announce?
       ) do
    update_origin_tracked(state, owner, fn
      %UIState{
        connection: %{target: %{session: ^session}, conversation: ^conversation},
        pending_volatile_recall: {^session, ^conversation, ^recall_ref}
      } = ui ->
        next_ui =
          if queued == [],
            do: UIState.clear_volatile_recall(ui, session, conversation, recall_ref),
            else: UIState.mark_volatile_recall_installed(ui, session, conversation, recall_ref)

        {:applied, apply_volatile_queue_entries(next_ui, queued, announce?)}

      ui ->
        {:ignored, {:unchanged, ui}}
    end)
  end

  @spec ack_remote_volatile_recalls(
          State.t(),
          pid(),
          reference(),
          Conversation.id(),
          [reference()]
        ) :: State.t()
  defp ack_remote_volatile_recalls(
         %State{effect_scheduler: nil} = state,
         _session,
         _conversation,
         _owner,
         _recall_refs
       ),
       do: state

  defp ack_remote_volatile_recalls(
         %State{} = state,
         session,
         conversation,
         owner,
         recall_refs
       ) do
    editor = self()

    case SessionClient.driver(state, session) do
      %SessionClient.Attachment{} = driver ->
        _ =
          Minga.Distribution.Work.child(SessionClient.target(driver, session), fn ->
            settle_unacked_volatile_recalls(
              driver,
              editor,
              session,
              conversation,
              owner,
              recall_refs
            )
          end)

        state

      _unavailable ->
        state
    end
  catch
    :exit, _reason -> state
  end

  @spec install_conversation_ui(State.t(), Conversation.id(), UIState.t()) :: State.t()
  defp install_conversation_ui(state, owner, updated) do
    if state.last_conversation == owner do
      Workflow.install_agent_ui(state, updated)
    else
      Conversations.put_ui(state, owner, updated)
    end
  end

  @spec apply_volatile_queue_entries(
          UIState.t(),
          [String.t() | [ReqLLM.Message.ContentPart.t()]],
          boolean()
        ) :: {term(), UIState.t()}
  defp apply_volatile_queue_entries(ui, [], _announce?), do: {:volatile_queue_empty, ui}

  defp apply_volatile_queue_entries(ui, queued, announce?) do
    restored = Session.combine_queue_entries_to_text(queued)
    draft = PromptBuffer.draft_prompt_text(ui)
    text = if draft == "", do: restored, else: restored <> "\n\n" <> draft
    outcome = if announce?, do: {:volatile_queue_restored, length(queued)}, else: :unchanged
    {outcome, PromptBuffer.set_prompt_text(ui, text)}
  end

  @typep recall_scope :: :all | {:one, Session.QueuedInputSummary.identity()}

  @spec capture_recall(UIState.t(), Conversation.id(), reference(), recall_scope()) ::
          {term(), UIState.t()}
  defp capture_recall(
         %UIState{
           draft_save: %DraftSave{target: {session, id}, buffer: buffer} = save,
           panel: %{prompt_buffer: buffer}
         } = ui,
         owner,
         ref,
         scope
       )
       when node(session) == node() do
    marker = PromptBuffer.draft_marker(ui)

    case DraftSave.begin_recall(save, ref, marker) do
      {:ok, revision, pending} ->
        dispatch_recall(ui, session, id, owner, ref, scope, revision, pending)

      :pending ->
        hold_or_refuse_recall(ui, save, scope)
    end
  catch
    :exit, _reason -> recall_not_ready(ui, scope)
  end

  defp capture_recall(ui, _owner, _ref, scope), do: recall_not_ready(ui, scope)

  @spec dispatch_recall(
          UIState.t(),
          pid(),
          String.t(),
          Conversation.id(),
          reference(),
          recall_scope(),
          DraftSave.revision(),
          DraftSave.t()
        ) :: {term(), UIState.t()}
  defp dispatch_recall(ui, session, id, owner, ref, scope, revision, pending) do
    case PromptBuffer.draft_snapshot(ui, pending.attachments) do
      {:ok, snapshot} ->
        :ok =
          Session.request_composer_draft(
            session,
            id,
            {owner, ref},
            recall_operation(scope, revision, snapshot)
          )

        ui = UIState.project_draft_save(ui, pending)
        {:unchanged, mark_queue_recall(ui, scope, ref)}

      _not_ready ->
        recall_not_ready(ui, scope)
    end
  end

  @spec hold_or_refuse_recall(UIState.t(), DraftSave.t(), recall_scope()) :: {term(), UIState.t()}
  defp hold_or_refuse_recall(ui, save, {:one, identity}) do
    case DraftSave.hold_recall(save, identity) do
      {:ok, held} -> {:queue_recall_waiting, UIState.project_draft_save(ui, held)}
      {:already_held, _save} -> {:queue_recall_waiting, ui}
      :pending -> recall_not_ready(ui, {:one, identity})
    end
  end

  defp hold_or_refuse_recall(ui, _save, scope), do: recall_not_ready(ui, scope)

  @spec release_held_recall({term(), UIState.t()}, Conversation.id()) :: {term(), UIState.t()}
  defp release_held_recall({outcome, %UIState{draft_save: %DraftSave{} = save} = ui}, owner) do
    case DraftSave.release_held_recall(save) do
      :none ->
        {outcome, ui}

      {:drop, released} ->
        {{:queue_recall_refused, :draft_not_ready}, UIState.project_draft_save(ui, released)}

      {:run, identity, released} ->
        case ui
             |> UIState.project_draft_save(released)
             |> capture_recall(owner, make_ref(), {:one, identity}) do
          {:unchanged, updated} ->
            {outcome, updated}

          {refusal, updated} ->
            {refusal, updated} |> release_held_recall(owner)
        end
    end
  end

  defp release_held_recall(result, _owner), do: result

  @spec recall_operation(recall_scope(), DraftSave.revision(), DraftSnapshot.t() | nil) ::
          Session.composer_draft_operation()
  defp recall_operation(:all, revision, snapshot),
    do: {:recall, revision, snapshot, :keep_running}

  defp recall_operation({:one, identity}, revision, snapshot),
    do: {:recall_one, identity, revision, snapshot}

  @spec mark_queue_recall(UIState.t(), recall_scope(), reference()) :: UIState.t()
  defp mark_queue_recall(ui, :all, _ref), do: ui

  defp mark_queue_recall(ui, {:one, _identity}, ref),
    do: UIState.install_queue(ui, QueueSurface.begin_edit(ui.queue, ref))

  @spec recall_not_ready(UIState.t(), recall_scope()) :: {term(), UIState.t()}
  # A recall that cannot start yet says so only when something is queued. A Session error recalls
  # the queue on every refusal; with nothing queued it has nothing to report, and the refusal's own
  # line stays.
  defp recall_not_ready(ui, :all) do
    if QueueSurface.empty?(ui.queue), do: {:unchanged, ui}, else: {:recall_not_ready, ui}
  end

  defp recall_not_ready(ui, {:one, _identity}),
    do: {{:queue_recall_refused, :recall_not_ready}, ui}

  @doc "Commits the newest prompt snapshot for the conversation that armed the timer."
  @spec due(State.t(), Conversation.id(), reference()) :: State.t()
  def due(state, owner, token),
    do: update_origin(state, owner, &save_due(state, &1, owner, token))

  @doc "Installs only a result for the original conversation, attached record and request."
  @spec handle_result(State.t(), pid(), String.t(), Conversation.id(), reference(), result()) ::
          State.t()
  def handle_result(state, session, id, owner, ref, result) do
    {next, _outcome} = handle_result_with_outcome(state, session, id, owner, ref, result)
    next
  end

  @doc "Installs a draft result and reports whether it matched the active request or failed."
  @spec handle_result_with_outcome(
          State.t(),
          pid(),
          String.t(),
          Conversation.id(),
          reference(),
          result()
        ) :: {State.t(), :ignored | :ok | {:error, term()}}
  def handle_result_with_outcome(state, session, id, owner, ref, :ok) do
    {applied?, next} =
      update_origin_tracked(state, owner, fn
        %UIState{draft_save: %DraftSave{target: {_, ^id}, retirement: {^ref, _}} = save} = ui ->
          retired = UIState.project_draft_save(ui, DraftSave.queue_receipt_retired(save, ref))
          # Presses held behind the retiring receipt run now, in order.
          {:applied,
           {:unchanged, retired}
           |> release_held_press(state, owner, {session, id})
           |> release_held_recall(owner)
           |> release_held_images()
           |> release_held_texts()}

        ui ->
          {:ignored, {:unchanged, ui}}
      end)

    {next, if(applied?, do: :ok, else: :ignored)}
  end

  def handle_result_with_outcome(state, session, id, owner, ref, result) do
    {applied?, next} =
      update_origin_tracked(state, owner, fn
        %UIState{
          draft_save: %DraftSave{target: {^session, ^id}, buffer: buffer} = save,
          panel: %{prompt_buffer: buffer}
        } = ui ->
          status = if request_ref_matches?(save, ref), do: :applied, else: :ignored
          {outcome, updated} = apply_draft_result(state, ui, save, owner, ref, result)
          {outcome, updated} = ImageAttach.settle(updated, ref, outcome, result)
          {outcome, updated} = ImageAttach.settle_texts(updated, ref, outcome, result)
          {outcome, updated} = finish_queue_recall(updated, ref, outcome, result)

          acknowledged =
            acknowledge_accepted_queue(updated, state, {session, id}, owner, outcome, result)

          {status,
           {outcome, acknowledged}
           |> release_held_press(state, owner, {session, id})
           |> release_held_recall(owner)
           |> release_held_images()
           |> release_held_texts()}

        ui ->
          {:ignored, {:unchanged, ui}}
      end)

    outcome =
      case {applied?, result} do
        {false, _} -> :ignored
        {true, {:error, reason}} -> {:error, reason}
        {true, _ok_result} -> :ok
      end

    {next, outcome}
  end

  @spec request_ref_matches?(DraftSave.t(), reference()) :: boolean()
  defp request_ref_matches?(%DraftSave{request: request}, ref)
       when is_tuple(request) and tuple_size(request) >= 2 do
    elem(request, 1) == ref
  end

  defp request_ref_matches?(_save, _ref), do: false

  # Held image attaches run again once no write of the draft is out, in order. One
  # that finds the draft busy again is held again; one that finds it unable to take
  # attachments (blocked, say) is refused and recorded like any other refusal.
  @spec release_held_images({term(), UIState.t()}) :: {term(), UIState.t()}
  defp release_held_images({outcome, %UIState{draft_save: %DraftSave{} = save} = ui} = result) do
    if DraftSave.busy?(save) or match?({:awaiting_authority, _}, save.request) do
      result
    else
      {held, ui} = UIState.take_held_image_attaches(ui)
      for {attempt, results} <- held, do: send(self(), {:composer_images_read, attempt, results})
      {outcome, ui}
    end
  end

  defp release_held_images(result), do: result

  # Held text snapshot batches re-enter through the Editor mailbox just like
  # held images so synchronous failures always report and remaining batches drain.
  @spec release_held_texts({term(), UIState.t()}) :: {term(), UIState.t()}
  defp release_held_texts({outcome, %UIState{draft_save: %DraftSave{} = save} = ui} = result) do
    if DraftSave.busy?(save) or match?({:awaiting_authority, _}, save.request) do
      result
    else
      {held, ui} = UIState.take_held_text_attaches(ui)

      for {attempt, snapshots} <- held,
          do: send(self(), {:composer_texts_read, attempt, snapshots})

      {outcome, ui}
    end
  end

  defp release_held_texts(result), do: result

  @spec apply_draft_result(
          State.t(),
          UIState.t(),
          DraftSave.t(),
          Conversation.id(),
          reference(),
          result()
        ) :: {term(), UIState.t()}
  defp apply_draft_result(
         state,
         ui,
         %DraftSave{request: {:loading, ref, _marker}, target: {session, _}} = save,
         owner,
         ref,
         {:error, :not_driver}
       )
       when node(session) != node() do
    if SessionClient.driver(state, session) != nil do
      case DraftSave.failed(save, ref, :awaiting_authority) do
        {:ok, waiting} -> {:unchanged, UIState.project_draft_save(ui, waiting)}
        :stale -> {:unchanged, ui}
      end
    else
      apply_result(ui, save, owner, ref, {:error, :not_driver})
    end
  end

  defp apply_draft_result(_state, ui, save, owner, ref, result),
    do: apply_result(ui, save, owner, ref, result)

  @spec finish_queue_recall(UIState.t(), reference(), term(), result()) :: {term(), UIState.t()}
  defp finish_queue_recall(ui, ref, outcome, result) do
    case QueueSurface.finish_edit(ui.queue, ref) do
      {:current, queue} ->
        {queue_recall_notice(outcome, result), UIState.install_queue(ui, queue)}

      :stale ->
        {outcome, ui}
    end
  end

  @spec queue_recall_notice(term(), result()) :: term()
  defp queue_recall_notice(:recalled, _result), do: :queue_recalled

  defp queue_recall_notice(_outcome, {:error, :no_pending_inputs}),
    do: {:queue_recall_refused, :already_consumed}

  defp queue_recall_notice(_outcome, {:error, reason}), do: {:queue_recall_refused, reason}
  defp queue_recall_notice(outcome, _result), do: outcome

  @spec acknowledge_accepted_queue(
          UIState.t(),
          State.t(),
          DraftSave.target(),
          Conversation.id(),
          term(),
          result()
        ) :: UIState.t()
  defp acknowledge_accepted_queue(ui, _state, {session, id}, _owner, outcome, {:ok, receipt})
       when node(session) == node() and
              (outcome == :queued_older_draft or elem(outcome, 0) == :queued) do
    Session.confirm_queue_receipt(session, id, receipt)
    ui
  end

  defp acknowledge_accepted_queue(
         %UIState{draft_save: %DraftSave{} = save} = ui,
         state,
         _target,
         owner,
         outcome,
         {:ok, receipt}
       )
       when outcome == :queued_older_draft or elem(outcome, 0) == :queued do
    save = DraftSave.retire_queue_receipt(save, make_ref(), receipt)
    retry_retirement(UIState.project_draft_save(ui, save), state, owner)
  end

  defp acknowledge_accepted_queue(ui, _state, _target, _owner, _outcome, _result), do: ui

  @spec retry_retirement(UIState.t(), State.t(), Conversation.id()) :: UIState.t()
  defp retry_retirement(
         %UIState{
           draft_save: %DraftSave{target: {previous, record}, retirement: {_, receipt}} = save,
           connection: %{target: %{session: session, session_id: record}}
         } = ui,
         state,
         owner
       )
       when node(previous) == node(session) do
    ref = make_ref()

    case request(state, {session, record}, {owner, ref}, {:confirm_queue_receipt, receipt}) do
      :ok -> UIState.project_draft_save(ui, DraftSave.retire_queue_receipt(save, ref, receipt))
      {:error, _reason} -> ui
    end
  end

  defp retry_retirement(ui, _state, _owner), do: ui

  @spec arm(UIState.t(), Conversation.id()) :: UIState.t()
  defp arm(%UIState{draft_save: %DraftSave{} = save} = ui, owner) do
    token = make_ref()

    case DraftSave.schedule(save, token) do
      {:ok, scheduled} ->
        Process.send_after(self(), {:composer_draft_due, owner, token}, 350)
        UIState.project_draft_save(ui, scheduled)

      :pending ->
        ui
    end
  end

  @spec save_due(State.t(), UIState.t(), Conversation.id(), reference()) :: {term(), UIState.t()}
  defp save_due(
         state,
         %UIState{draft_save: %DraftSave{buffer: buffer} = save, panel: %{prompt_buffer: buffer}} =
           ui,
         owner,
         token
       ) do
    case DraftSave.due(save, token) do
      {:ok, save} -> persist(state, UIState.project_draft_save(ui, save), save, owner)
      :stale -> {:unchanged, ui}
    end
  end

  defp save_due(_state, ui, _owner, _token), do: {:unchanged, ui}

  @spec persist(State.t(), UIState.t(), DraftSave.t(), Conversation.id()) :: {term(), UIState.t()}
  defp persist(state, ui, %DraftSave{} = save, owner) do
    if MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner),
      do: {:unchanged, ui},
      else: persist_ready(state, ui, save, owner)
  end

  @spec persist_ready(State.t(), UIState.t(), DraftSave.t(), Conversation.id()) ::
          {term(), UIState.t()}
  defp persist_ready(state, ui, %DraftSave{target: target} = save, owner) do
    ref = make_ref()
    marker = PromptBuffer.draft_marker(ui)

    with {:ok, revision, pending} <- DraftSave.begin_save(save, ref, marker),
         {:ok, snapshot} <- PromptBuffer.draft_snapshot(ui, save.attachments),
         :ok <- request(state, target, {owner, ref}, {:save, revision, snapshot}) do
      {:unchanged, UIState.project_draft_save(ui, pending)}
    else
      {:error, :private_input} -> {:unchanged, ui}
      {:error, _reason} -> {:failed, ui}
      _already_current_or_pending -> {:unchanged, ui}
    end
  catch
    :exit, _reason -> {:failed, ui}
  end

  @doc "Keeps submission blocked until a capable remote Session has offered its saved draft."
  @spec submission(State.t()) ::
          :ordinary
          | {:attached, DraftSave.target(), [DraftAttachment.identity()]}
          | {:remote, DraftSave.target()}
          | {:error, String.t()}
  def submission(%State{} = state) do
    owner = state.last_conversation

    cond do
      MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner) ->
        {:error, "Wait for the new task's captured context to be admitted."}

      MingaEditor.Agent.SessionFollowUp.first_task_open?(state, owner) ->
        session = Conversations.session(state)

        case {submission_for_composer(state), first_task_offer(state, owner, session)} do
          {{:error, message}, _} ->
            {:error, message}

          {_, {:error, message}} ->
            {:error, message}

          {_, {:ok, revision, shown}} when is_integer(revision) ->
            {:attached, {session, owner}, shown}

          _ ->
            {:error, "Wait for the first task's saved draft to load."}
        end

      true ->
        submission_for_composer(state)
    end
  end

  @spec submission_for_composer(State.t()) ::
          :ordinary
          | {:attached, DraftSave.target(), [DraftAttachment.identity()]}
          | {:remote, DraftSave.target()}
          | {:error, String.t()}
  defp submission_for_composer(%State{
         workspace: %{
           agent_ui: %UIState{
             draft_save: nil,
             connection: %{remote_composer_drafts?: true, target: %{session: session}}
           }
         }
       })
       when node(session) != node(),
       do: {:error, "Wait for the original Agent conversation to load its saved draft."}

  defp submission_for_composer(%State{
         workspace: %{
           agent_ui: %UIState{
             draft_save: %DraftSave{target: {session, id}},
             connection: %{target: %{session: current, session_id: current_id}}
           }
         }
       })
       when node(session) != node() and (session != current or id != current_id),
       do: {:error, "The Agent conversation changed. The draft was not sent."}

  defp submission_for_composer(%State{
         workspace: %{
           agent_ui: %UIState{
             draft_save: %DraftSave{request: :attachment_review_required, target: {session, _id}}
           }
         }
       })
       when node(session) != node(),
       do: {:error, "Open Draft attachments to reload the saved context before sending."}

  defp submission_for_composer(%State{
         workspace: %{
           agent_ui: %UIState{draft_save: %DraftSave{request: :blocked, target: {session, _id}}}
         }
       })
       when node(session) != node(),
       do:
         {:error,
          "The saved draft could not be confirmed. Reconnect to the original Agent conversation before sending."}

  defp submission_for_composer(%State{
         workspace: %{
           agent_ui: %UIState{draft_save: %DraftSave{target: {session, _} = target} = save}
         },
         frontend: frontend
       })
       when node(session) != node() do
    case DraftSave.submission(save, frontend.composer_input_offer) do
      :ordinary -> {:remote, target}
      result -> result
    end
  end

  defp submission_for_composer(%State{workspace: %{agent_ui: ui}, frontend: frontend}),
    do: DraftSave.submission(ui.draft_save, frontend.composer_input_offer)

  @doc "Submits the displayed attachments without blocking editing or changing another workspace."
  @spec submit_remote(
          State.t(),
          DraftSave.target(),
          [DraftAttachment.identity()],
          String.t() | [ReqLLM.Message.ContentPart.t()]
        ) :: State.t()
  def submit_remote(
        %State{
          workspace: %{
            agent_ui:
              %UIState{
                draft_save:
                  %DraftSave{target: target, buffer: buffer, request: {:ready, revision, _}} =
                    save,
                panel: %{prompt_buffer: buffer}
              } = ui
          }
        } = state,
        {session, _record} = target,
        shown,
        content
      )
      when node(session) != node() do
    with owner when is_binary(owner) <- front_owner(state),
         ^session <- MingaEditor.State.Conversations.session(state),
         ref = make_ref(),
         id = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false),
         {:ok, pending} <-
           DraftSave.begin_submission(
             save,
             ref,
             Buffer.inspection_marker(buffer),
             id,
             Buffer.sync_revision(buffer)
           ),
         :ok <- request(state, target, {owner, ref}, {:submit, revision, id, shown, content}) do
      Workflow.install_agent_ui(state, UIState.project_draft_save(ui, pending))
    else
      _reason -> report(state, :submission_refused)
    end
  catch
    :exit, _reason -> report(state, :submission_refused)
  end

  def submit_remote(state, _target, _shown, _content), do: report(state, :submission_refused)

  @spec apply_result(UIState.t(), DraftSave.t(), Conversation.id(), reference(), result()) ::
          {term(), UIState.t()}
  defp apply_result(
         ui,
         %DraftSave{request: {phase, ref, initial}} = save,
         owner,
         ref,
         {:ok, revision, draft}
       )
       when phase in [:loading, :reloading_recall] do
    case restore_loaded(ui, save, initial, draft) do
      {:ok, restored, restored_save, marker} ->
        installed =
          UIState.project_draft_save(
            restored,
            DraftSave.loaded(restored_save, revision, marker, draft)
          )

        {:restored, arm(installed, owner)}

      :edited when phase == :reloading_recall ->
        fail_result(ui, save, ref, :blocked)

      :edited when is_struct(draft, DraftSnapshot) and draft.attachments != [] ->
        {:failed, UIState.project_draft_save(ui, DraftSave.conflicted(save, draft))}

      :edited ->
        fail_result(ui, save, ref, :blocked)
    end
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:reconciling_save, ref, _, _, _}} = save,
         owner,
         ref,
         {:ok, revision, draft}
       )
       when is_struct(draft, DraftSnapshot) or is_nil(draft) do
    case DraftSave.save_reconciled(save, ref, revision, draft) do
      {:ok, ready} ->
        {:unchanged, arm(UIState.project_draft_save(ui, ready), owner)}

      :conflict ->
        fail_result(ui, save, ref, :blocked)

      :stale ->
        {:unchanged, ui}
    end
  end

  defp apply_result(
         ui,
         %DraftSave{
           request: {:queueing, ref, previous, _, initial, {sequence, token, kind, _request}},
           buffer: buffer
         } = save,
         owner,
         ref,
         {:ok, {sequence, token, kind, revision}}
       )
       when revision == previous + 1 do
    # Clear only a composer that holds exactly the queued text: a press that left
    # the line can leave its text in front without moving the marker.
    if Buffer.inspection_marker(buffer) == initial and
         PromptBuffer.draft_input_text(ui) == save.queued_raw do
      cleared = PromptBuffer.clear_input_and_scroll(ui)
      updated = DraftSave.queue_saved(save, ref, revision, Buffer.inspection_marker(buffer))
      {{:queued, kind}, UIState.project_draft_save(cleared, updated)}
    else
      updated = DraftSave.queue_saved(save, ref, revision, nil)
      keep_typed_after_press(ui, save, updated, kind, owner)
    end
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:queueing, ref, _, _, _, _}, target: {session, _}},
         _owner,
         ref,
         {:error, {:remote_unavailable, _reason}}
       )
       when node(session) != node(),
       do: {:queue_receipt_unconfirmed, ui}

  defp apply_result(
         ui,
         %DraftSave{request: {:queueing, ref, _, _, _, _}} = save,
         owner,
         ref,
         result
       ) do
    disposition =
      case result do
        {:error, {:stale_draft_revision, _}} -> :blocked
        {:error, :stale_target} -> :blocked
        {:error, :queue_receipt_unconfirmed} -> :blocked
        {:ok, _other_receipt} -> :blocked
        _refused -> :retryable
      end

    updated = DraftSave.queue_refused(save, ref, disposition)

    notice =
      case result do
        {:error, :queue_receipts_full} ->
          :queue_receipts_full

        {:error, :queue_receipt_unconfirmed} ->
          :queue_receipt_unconfirmed

        {:error, {:images_unsupported, count}} when is_integer(count) and count > 0 ->
          {:images_unsupported, count}

        _other ->
          :queue_refused
      end

    {notice, arm(UIState.project_draft_save(ui, updated), owner)}
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:reconciling_recall, ref, previous_rev, _, initial}} = save,
         owner,
         ref,
         {:ok, revision, draft}
       )
       when is_struct(draft, DraftSnapshot) or is_nil(draft) do
    cond do
      revision == previous_rev ->
        ready = DraftSave.recall_uncommitted(save, ref)
        {:recall_refused, arm(UIState.project_draft_save(ui, ready), owner)}

      revision == previous_rev + 1 and is_struct(draft, DraftSnapshot) ->
        apply_recalled_snapshot(ui, save, owner, ref, initial, revision, draft)

      true ->
        fail_result(ui, save, ref, :blocked)
    end
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:recalling, ref, _, _, initial}} = save,
         owner,
         ref,
         {:ok, revision, %DraftSnapshot{} = draft}
       ),
       do: apply_recalled_snapshot(ui, save, owner, ref, initial, revision, draft)

  defp apply_result(
         ui,
         %DraftSave{request: {:recalling, ref, _, _, _}} = save,
         owner,
         ref,
         {:error, :no_pending_inputs}
       ) do
    {:ok, ready} = DraftSave.failed(save, ref, :retryable)
    {:unchanged, arm(UIState.project_draft_save(ui, ready), owner)}
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:recalling, ref, _, _, _}} = save,
         _owner,
         ref,
         {:error, {:stale_draft_revision, _}}
       ),
       do: fail_result(ui, save, ref, :blocked)

  defp apply_result(
         ui,
         %DraftSave{request: {:recalling, ref, _, _, _}} = save,
         owner,
         ref,
         {:error, :stale_turn}
       ) do
    {:ok, ready} = DraftSave.failed(save, ref, :retryable)
    {:stale_stop, arm(UIState.project_draft_save(ui, ready), owner)}
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:recalling, ref, _, _, _}} = save,
         owner,
         ref,
         {:error, _reason}
       ) do
    {:ok, ready} = DraftSave.failed(save, ref, :retryable)
    {:recall_refused, arm(UIState.project_draft_save(ui, ready), owner)}
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:reviewing_attachments, ref}} = save,
         owner,
         ref,
         {:ok, revision, draft}
       )
       when is_struct(draft, DraftSnapshot) or is_nil(draft) do
    reviewed = DraftSave.attachments_reviewed(save, revision, draft)
    {:attachments_reloaded, arm(UIState.project_draft_save(ui, reviewed), owner)}
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:attaching, ref, _, _, _}} = save,
         owner,
         ref,
         {:ok, revision, {:images, _added}}
       ) do
    case DraftSave.images_attached(save, ref, revision) do
      {:ok, saved} -> {:images_attached, arm(UIState.project_draft_save(ui, saved), owner)}
      :stale -> {:unchanged, ui}
    end
  end

  defp apply_result(ui, save, owner, ref, {:ok, revision, {_kind, _, _, _, _} = attachment}) do
    case DraftSave.attached(save, ref, revision, attachment) do
      {:ok, saved} -> {:attached, arm(UIState.project_draft_save(ui, saved), owner)}
      :stale -> {:unchanged, ui}
    end
  end

  defp apply_result(ui, save, owner, ref, {:ok, revision, {:texts, attachments}}) do
    case DraftSave.texts_attached(save, ref, revision, attachments) do
      {:ok, saved} -> {:texts_attached, arm(UIState.project_draft_save(ui, saved), owner)}
      :stale -> {:unchanged, ui}
    end
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:removing, ref, _, _, _, _}} = save,
         owner,
         ref,
         {:ok, revision}
       ) do
    {:ok, saved} = DraftSave.saved(save, ref, revision)
    {:attachment_removed, arm(UIState.project_draft_save(ui, saved), owner)}
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:submitting, ref, _, _, _, _}} = save,
         owner,
         ref,
         {:ok, revision}
       ),
       do: settle_submission(ui, save, owner, ref, revision, :restored)

  defp apply_result(
         ui,
         %DraftSave{request: {:submitting, ref, _, _, _, _}} = save,
         owner,
         ref,
         {:accepted, revision, _reason}
       ),
       do: settle_submission(ui, save, owner, ref, revision, :submitted_offline)

  defp apply_result(
         ui,
         %DraftSave{request: {:submitting, ref, _, _, _, _}} = save,
         _owner,
         ref,
         {:error, reason}
       ) do
    {outcome, disposition} = submission_failure(reason)
    {:ok, failed} = DraftSave.failed(save, ref, disposition)
    {outcome, UIState.project_draft_save(ui, failed)}
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:checking_submission, ref, _, _, _}} = save,
         owner,
         ref,
         {:admitted, revision}
       ),
       do: settle_submission(ui, save, owner, ref, revision, :submission_recovered)

  defp apply_result(
         ui,
         %DraftSave{request: {:checking_submission, ref, _, _, _}} = save,
         _owner,
         ref,
         {:error, _reason}
       ) do
    {:ok, pending} = DraftSave.failed(save, ref, :unconfirmed)
    {:submission_uncertain, UIState.project_draft_save(ui, pending)}
  end

  defp apply_result(
         ui,
         %DraftSave{request: {:checking_submission, ref, _, _, _}} = save,
         owner,
         ref,
         {:not_admitted, revision}
       ) do
    ready = DraftSave.submission_refused(save, ref, revision)
    {:submission_refused, arm(UIState.project_draft_save(ui, ready), owner)}
  end

  defp apply_result(ui, save, owner, ref, {:ok, revision}) do
    case DraftSave.saved(save, ref, revision) do
      {:ok, saved} -> {:unchanged, arm(UIState.project_draft_save(ui, saved), owner)}
      :stale -> {:unchanged, ui}
    end
  end

  defp apply_result(ui, save, _owner, ref, {:error, {:stale_draft_revision, _}}),
    do: fail_result(ui, save, ref, :blocked)

  defp apply_result(
         ui,
         save,
         _owner,
         ref,
         {:error, {:draft_commit_uncertain, :attach_draft, _, _}}
       ),
       do: fail_result(ui, save, ref, :blocked)

  defp apply_result(
         ui,
         %DraftSave{request: {phase, _, _, _, _}} = save,
         _owner,
         ref,
         {:error, {:remote_unavailable, _}}
       )
       when phase in [:attaching],
       do: fail_result(ui, save, ref, :blocked)

  defp apply_result(
         ui,
         %DraftSave{request: {:removing, _, _, _, _, _}} = save,
         _owner,
         ref,
         {:error, {:remote_unavailable, _}}
       ),
       do: fail_result(ui, save, ref, :blocked)

  defp apply_result(ui, save, _owner, ref, {:error, reason})
       when reason in [:stale_target, :not_persistent],
       do: fail_result(ui, save, ref, :blocked)

  defp apply_result(
         ui,
         %DraftSave{request: {:saving, ref, _, _, _}, rearm_on_save_failure: true} = save,
         owner,
         ref,
         {:error, _reason}
       ) do
    {outcome, updated} = fail_result(ui, save, ref, :retryable)
    {outcome, arm(updated, owner)}
  end

  defp apply_result(ui, save, _owner, ref, {:error, _reason}),
    do: fail_result(ui, save, ref, :retryable)

  defp apply_result(ui, _save, _owner, _ref, _result), do: {:unchanged, ui}

  @spec apply_recalled_snapshot(
          UIState.t(),
          DraftSave.t(),
          Conversation.id(),
          reference(),
          DraftSave.marker(),
          DraftSave.revision(),
          DraftSnapshot.t()
        ) :: {term(), UIState.t()}
  defp apply_recalled_snapshot(ui, save, owner, ref, initial, revision, draft) do
    case install_snapshot(ui, save, initial, draft) do
      {:ok, restored, restored_save, marker} ->
        updated =
          DraftSave.recall_result(restored_save, ref, {:installed, revision, marker, draft})

        {:recalled, arm(UIState.project_draft_save(restored, updated), owner)}

      :edited ->
        {:recall_conflict,
         UIState.project_draft_save(ui, DraftSave.recall_result(save, ref, :conflict))}
    end
  end

  @spec settle_submission(
          UIState.t(),
          DraftSave.t(),
          Conversation.id(),
          reference(),
          DraftSave.revision(),
          atom()
        ) ::
          {atom(), UIState.t()}
  defp settle_submission(
         ui,
         %DraftSave{buffer: buffer, submission_revision: submission_revision} = save,
         owner,
         ref,
         revision,
         outcome
       ) do
    {ui, marker} =
      if submission_revision != nil and Buffer.sync_revision(buffer) == submission_revision do
        cleared = PromptBuffer.clear_input_and_scroll(ui)
        {cleared, Buffer.inspection_marker(buffer)}
      else
        {ui, nil}
      end

    {:ok, submitted} = DraftSave.submitted(save, ref, revision, marker)
    {outcome, arm(UIState.project_draft_save(ui, submitted), owner)}
  end

  @spec submission_failure(term()) :: {term(), :retryable | :blocked | :unconfirmed}
  defp submission_failure({:images_unsupported, count}) when is_integer(count) and count > 0,
    do: {{:images_unsupported, count}, :retryable}

  defp submission_failure({:remote_unavailable, _}), do: {:submission_uncertain, :unconfirmed}

  defp submission_failure({:conversation_persistence_failed, {:draft_commit_uncertain, _, _, _}}),
    do: {:submission_uncertain, :unconfirmed}

  defp submission_failure({:stale_draft_revision, _}),
    do: submission_failure(:draft_attachments_changed)

  defp submission_failure(:draft_attachments_changed),
    do:
      {{:submission_notice,
        "Saved attachments changed. Reopen the draft and review them before sending."}, :blocked}

  defp submission_failure(:draft_attachments_too_large),
    do:
      {{:submission_notice,
        "The attachments exceed the selected route's prompt limit. Remove context before sending."},
       :retryable}

  defp submission_failure(:attachment_route_unsupported),
    do:
      {{:submission_notice,
        "The selected route cannot send these attachments. Choose a text model."}, :retryable}

  defp submission_failure(:attachment_send_busy),
    do:
      {{:submission_notice,
        "Wait for the active turn before sending attachments. The draft was kept."}, :retryable}

  defp submission_failure(:not_driver),
    do:
      {{:submission_notice,
        "Reconnect as the original Agent conversation's driver. The draft was kept."}, :blocked}

  defp submission_failure(:stale_target),
    do:
      {{:submission_notice, "The original Agent conversation changed. The draft was kept."},
       :blocked}

  defp submission_failure(:credentials_not_configured),
    do:
      {{:submission_notice, "Configure a provider on the Agent daemon. The draft was kept."},
       :retryable}

  defp submission_failure(reason) when reason in [:credentials_pending, :provider_not_ready],
    do:
      {{:submission_notice, "The Agent daemon's provider is not ready. The draft was kept."},
       :retryable}

  defp submission_failure(_reason), do: {:submission_refused, :retryable}

  @spec restore_loaded(UIState.t(), DraftSave.t(), DraftSave.marker(), DraftSnapshot.t() | nil) ::
          {:ok, UIState.t(), DraftSave.t(), DraftSave.marker() | nil} | :edited
  defp restore_loaded(ui, save, _initial, nil) do
    marker = if PromptBuffer.draft_empty?(ui), do: PromptBuffer.draft_marker(ui)
    {:ok, ui, save, marker}
  catch
    :exit, _reason -> :edited
  end

  defp restore_loaded(ui, save, initial, %DraftSnapshot{} = draft) do
    if PromptBuffer.draft_empty?(ui),
      do: install_snapshot(ui, save, initial, draft),
      else: :edited
  end

  @spec install_snapshot(UIState.t(), DraftSave.t(), DraftSave.marker(), DraftSnapshot.t()) ::
          {:ok, UIState.t(), DraftSave.t(), DraftSave.marker()} | :edited
  defp install_snapshot(ui, %DraftSave{buffer: buffer} = save, initial, %DraftSnapshot{} = draft) do
    with ^initial <- PromptBuffer.draft_marker(ui),
         {:ok, restored} <-
           PromptBuffer.restore_draft(
             ui |> PromptBuffer.return_to_draft() |> UIState.detach_prompt_buffer(),
             draft
           ) do
      restored_buffer = restored.panel.prompt_buffer
      restored = rebind_held_image_attaches(restored, buffer, restored_buffer)
      GenServer.stop(buffer, :normal)

      {:ok, restored, DraftSave.restore_buffer(save, restored_buffer),
       Buffer.inspection_marker(restored_buffer)}
    else
      _changed -> :edited
    end
  catch
    :exit, _reason -> :edited
  end

  @spec rebind_held_image_attaches(UIState.t(), pid(), pid()) :: UIState.t()
  defp rebind_held_image_attaches(ui, old_buffer, new_buffer) do
    {rebound_attempts, updated_ui} =
      UIState.rebind_held_image_attaches(ui, old_buffer, new_buffer)

    cursor = Buffer.cursor(new_buffer)

    Enum.each(rebound_attempts, fn %{mark: mark} ->
      :ok = Buffer.set_local_mark_at(new_buffer, mark, cursor)
    end)

    updated_ui
  end

  @spec rebind_attempt_to_buffer(ImageAttach.attempt(), pid()) :: ImageAttach.attempt()
  defp rebind_attempt_to_buffer(%{mark: mark} = attempt, new_buffer) do
    :ok = Buffer.set_local_mark_at(new_buffer, mark, Buffer.cursor(new_buffer))
    %{attempt | buffer: new_buffer}
  end

  # The composer changed after the press. The text the press took leaves it and
  # what was typed after the press stays; if the user edited the pressed text
  # itself, the whole composer stays and one line says so.
  @spec keep_typed_after_press(
          UIState.t(),
          DraftSave.t(),
          DraftSave.t(),
          TurnExecution.prompt_kind(),
          Conversation.id()
        ) :: {term(), UIState.t()}
  defp keep_typed_after_press(ui, %DraftSave{queued_raw: raw}, updated, kind, owner)
       when is_binary(raw) do
    case PromptBuffer.drop_prefix(ui, raw) do
      {:ok, kept} -> {{:queued, kind}, arm(UIState.project_draft_save(kept, updated), owner)}
      :mismatch -> {:queued_older_draft, arm(UIState.project_draft_save(ui, updated), owner)}
    end
  end

  defp keep_typed_after_press(ui, _save, updated, _kind, owner),
    do: {:queued_older_draft, arm(UIState.project_draft_save(ui, updated), owner)}

  @spec fail_result(UIState.t(), DraftSave.t(), reference(), :retryable | :blocked) ::
          {term(), UIState.t()}
  defp fail_result(ui, save, ref, retry) do
    case DraftSave.failed(save, ref, retry) do
      {:ok, failed} -> {:failed, UIState.project_draft_save(ui, failed)}
      :stale -> {:unchanged, ui}
    end
  end

  @doc "Records a confirmed recalled prompt in its original conversation without consuming its draft."
  @spec recall_answered(State.t(), Conversation.id(), pid(), reference(), String.t()) :: State.t()
  def recall_answered(state, owner, session, selection, text) do
    case Conversations.fetch(state, owner) do
      {:ok, %Conversation{session: ^session}} ->
        update_origin(state, owner, fn ui ->
          {:unchanged, PromptBuffer.recall_admitted(ui, selection, text)}
        end)

      _detached ->
        state
    end
  end

  @spec update_origin(State.t(), Conversation.id(), (UIState.t() -> {term(), UIState.t()})) ::
          State.t()
  defp update_origin(state, owner, update) when is_binary(owner) do
    {_applied?, next} =
      update_origin_tracked(state, owner, fn ui -> {:applied, update.(ui)} end)

    next
  end

  @spec update_origin_tracked(
          State.t(),
          Conversation.id(),
          (UIState.t() -> {:applied | :ignored, {term(), UIState.t()}})
        ) :: {boolean(), State.t()}
  defp update_origin_tracked(state, owner, update) when is_binary(owner) do
    case Conversations.fetch(state, owner) do
      {:ok, %Conversation{ui: ui}} ->
        {status, {outcome, updated}} = update.(ui)

        next =
          if state.last_conversation == owner do
            state |> Workflow.install_agent_ui(updated) |> report(outcome)
          else
            state
            |> Conversations.put_ui(owner, updated)
            |> report_inactive(outcome, owner)
          end

        {status == :applied, next}

      :error ->
        {false, state}
    end
  end

  @spec report_inactive(State.t(), term(), String.t()) :: State.t()
  defp report_inactive(state, :failed_with_press, _label) do
    Minga.API.message(
      "An inactive Agent draft could not be saved or restored; its message was not sent."
    )

    state
  end

  defp report_inactive(state, :failed, _label) do
    Minga.API.message("An inactive Agent draft could not be saved or restored.")
    state
  end

  defp report_inactive(
         state,
         {:images_attached, files, %{follow_up_texts: [_ | _] = texts} = drop},
         owner
       ) do
    follow_up_drop =
      drop
      |> Map.delete(:follow_up_texts)
      |> Map.delete(:follow_up_owner)
      |> Map.put(:attached_images, files)

    _ = ImageAttach.record_attached_images(files, %{id: nil, skipped: [], source: :files})
    chain_follow_up_texts(state, owner, texts, follow_up_drop, :normal)
  end

  defp report_inactive(state, {:images_attached, _files, _drop} = outcome, _label),
    do: state |> ImageAttach.report(outcome) |> MingaEditor.schedule_render(16)

  defp report_inactive(
         state,
         {:images_not_attached, files, reason, %{follow_up_texts: [_ | _] = texts} = drop},
         owner
       ) do
    cleaned_drop = drop |> Map.delete(:follow_up_texts) |> Map.delete(:follow_up_owner)
    notice = ImageAttach.record_not_attached_images(files, reason, cleaned_drop)

    follow_up_drop = Map.put(cleaned_drop, :failed_images_notice, notice)

    chain_follow_up_texts(state, owner, texts, follow_up_drop, :normal)
  end

  defp report_inactive(state, {:images_not_attached, _files, _reason, _drop} = outcome, _label),
    do: report(state, outcome)

  defp report_inactive(state, {:texts_attached, _snapshots, _drop} = outcome, _label),
    do: state |> ImageAttach.report(outcome) |> MingaEditor.schedule_render(16)

  defp report_inactive(
         state,
         {:texts_not_attached, _snapshots, _reason, _drop} = outcome,
         _label
       ),
       do: ImageAttach.report(state, outcome)

  defp report_inactive(state, {:images_unsupported, _count} = outcome, _label),
    do: report(state, outcome)

  defp report_inactive(state, :attached, label) do
    state
    |> NoticeWorkflow.publish("Snapshot attached to #{label}.")
    |> MingaEditor.schedule_render(16)
  end

  defp report_inactive(state, outcome, _label)
       when outcome in [
              :private_attachment,
              :attachment_not_ready,
              :submission_uncertain,
              :submitted_offline
            ],
       do: report(state, outcome)

  defp report_inactive(state, outcome, _label)
       when outcome in [
              :recall_refused,
              :recall_conflict,
              :volatile_recall_unsupported,
              :volatile_recall_uncertain
            ],
       do: report(state, outcome)

  defp report_inactive(state, :queue_recall_waiting = outcome, _label),
    do: report(state, outcome)

  defp report_inactive(state, {:queue_recall_refused, _reason} = outcome, _label),
    do: report(state, outcome)

  defp report_inactive(state, outcome, _label)
       when outcome in [:queue_refused, :queue_receipt_unconfirmed, :queue_not_ready],
       do: report(state, outcome)

  defp report_inactive(state, :sent_older_draft, _label), do: report(state, :sent_older_draft)

  defp report_inactive(state, {:mention_failed, _message} = outcome, _label),
    do: report(state, outcome)

  defp report_inactive(state, _outcome, _label), do: state

  @spec report(State.t(), term()) :: State.t()
  defp report(state, {:mention_failed, message}) do
    full = not_sent(message)
    Minga.Log.message(:warning, :agent, full)
    NoticeWorkflow.publish(state, full)
  end

  defp report(state, :failed_with_press) do
    message =
      "Draft not saved or restored, so the message was not sent. It is still in the composer."

    Minga.API.message(message)

    state
    |> NoticeWorkflow.publish(message)
    |> MingaEditor.schedule_render(16)
  end

  defp report(state, :failed) do
    message = "Draft not saved or restored. Current input was kept."
    Minga.API.message(message)

    state
    |> NoticeWorkflow.publish(message)
    |> MingaEditor.schedule_render(16)
  end

  defp report(state, :restored), do: MingaEditor.schedule_render(state, 16)

  defp report(state, :submitted_offline),
    do:
      report(
        state,
        {:submission_notice,
         "Prompt saved in the conversation, but the provider could not start it."}
      )

  defp report(state, :submission_refused),
    do:
      report(
        state,
        {:submission_notice, "The prompt was not submitted. The draft was kept."}
      )

  defp report(state, :submission_uncertain),
    do:
      report(
        state,
        {:submission_notice,
         "Send could not be confirmed. The draft was kept. Open Draft attachments to check the exact submission."}
      )

  defp report(state, :submission_recovered),
    do:
      report(state, {:submission_notice, "The original conversation accepted the previous send."})

  defp report(state, {:submission_notice, message}),
    do: state |> NoticeWorkflow.publish(message) |> MingaEditor.schedule_render(16)

  defp report(state, :attachments_reloaded),
    do:
      state
      |> NoticeWorkflow.publish("Saved attachments reloaded. Open Attachments to review them.")
      |> MingaEditor.schedule_render(16)

  defp report(state, :attachment_removed),
    do:
      state
      |> NoticeWorkflow.publish("Snapshot removed from the draft.")
      |> MingaEditor.schedule_render(16)

  defp report(
         state,
         {:images_attached, files, %{follow_up_texts: [_ | _] = texts} = drop} = outcome
       ) do
    owner = Map.get(drop, :follow_up_owner)
    cleaned_drop = drop |> Map.delete(:follow_up_texts) |> Map.delete(:follow_up_owner)
    follow_up_drop = Map.put(cleaned_drop, :attached_images, files)

    state = ImageAttach.focus_after_drop(state, outcome)

    if is_binary(owner) and Conversations.fetch(state, owner) != :error and
         not MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner) do
      # Log image lines now; the text batch sends the single combined drop answer.
      _ = ImageAttach.record_attached_images(files, %{id: nil, skipped: [], source: :files})
      mode = if(Minga.Editing.mode(state) == :insert, do: :insert, else: :normal)
      chain_follow_up_texts(state, owner, texts, follow_up_drop, mode)
    else
      _ = ImageAttach.record_attached_images(files, %{id: nil, skipped: [], source: :files})
      ImageAttach.report(state, {:texts_not_attached, texts, :not_ready, follow_up_drop})
    end
  end

  defp report(state, {:images_attached, _files, _drop} = outcome),
    do:
      state
      |> ImageAttach.focus_after_drop(outcome)
      |> ImageAttach.report(outcome)
      |> MingaEditor.schedule_render(16)

  defp report(
         state,
         {:images_not_attached, files, reason, %{follow_up_texts: [_ | _] = texts} = drop}
       ) do
    owner = Map.get(drop, :follow_up_owner)
    cleaned_drop = drop |> Map.delete(:follow_up_texts) |> Map.delete(:follow_up_owner)

    if is_binary(owner) and Conversations.fetch(state, owner) != :error and
         not MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner) do
      notice = ImageAttach.record_not_attached_images(files, reason, cleaned_drop)
      follow_up_drop = Map.put(cleaned_drop, :failed_images_notice, notice)
      mode = if(Minga.Editing.mode(state) == :insert, do: :insert, else: :normal)
      chain_follow_up_texts(state, owner, texts, follow_up_drop, mode)
    else
      refuse_images_and_follow_up_texts(state, files, reason, drop)
    end
  end

  defp report(state, {:images_not_attached, _files, _reason, _drop} = outcome),
    do: ImageAttach.report(state, outcome)

  defp report(state, {:texts_attached, _snapshots, _drop} = outcome),
    do:
      state
      |> ImageAttach.focus_after_drop(outcome)
      |> ImageAttach.report(outcome)
      |> MingaEditor.schedule_render(16)

  defp report(state, {:texts_not_attached, _snapshots, _reason, _drop} = outcome),
    do: ImageAttach.report(state, outcome)

  defp report(state, {:images_unsupported, count}) when is_integer(count) and count > 0 do
    message =
      "Not sent: this model doesn't accept images (#{count} attached) · SPC a m to change model"

    Minga.Log.message(:warning, :agent, message)
    state |> NoticeWorkflow.publish(message) |> MingaEditor.schedule_render(16)
  end

  defp report(state, :attached),
    do:
      state
      |> NoticeWorkflow.publish("Snapshot attached.")
      |> MingaEditor.schedule_render(16)

  defp report(state, :private_attachment),
    do: NoticeWorkflow.publish(state, "Snapshots cannot be attached to credential input.")

  defp report(state, :attachment_not_ready),
    do:
      NoticeWorkflow.publish(
        state,
        "Attachment not saved. Select a ready Agent composer and try again."
      )

  defp report(state, :recalled),
    do:
      state
      |> NoticeWorkflow.publish("Queued input recalled to the composer.")
      |> MingaEditor.schedule_render(16)

  defp report(state, :queue_recalled), do: state |> QueueWorkflow.recalled() |> report(:recalled)

  defp report(state, :queue_recall_waiting),
    do:
      state
      |> NoticeWorkflow.publish(
        "Waiting for the composer draft to finish. That message will be recalled next."
      )
      |> MingaEditor.schedule_render(16)

  defp report(state, {:queue_recall_refused, reason}),
    do: state |> QueueWorkflow.refuse(reason) |> MingaEditor.schedule_render(16)

  defp report(state, :stale_stop),
    do: NoticeWorkflow.publish(state, "That Agent turn is no longer active.")

  defp report(state, :recall_not_ready),
    do:
      NoticeWorkflow.publish(
        state,
        "Wait for the composer draft to finish saving. Queued input was kept."
      )

  defp report(state, :recall_refused),
    do:
      NoticeWorkflow.publish(
        state,
        "Queued input could not be recalled. The queue and current draft were kept."
      )

  defp report(state, :volatile_recall_unsupported),
    do: NoticeWorkflow.publish(state, "Remote peer does not support queue recall.")

  defp report(state, :volatile_recall_uncertain),
    do:
      NoticeWorkflow.publish(
        state,
        "Could not confirm queue recall. Retry dequeue to recover any pending queued input."
      )

  defp report(state, :recall_conflict),
    do:
      NoticeWorkflow.publish(
        state,
        "Queued input was saved separately. Copy and clear your current edits, then select this session again in Sessions."
      )

  defp report(state, {:queued, kind}) do
    message =
      cond do
        kind == :steering and MingaEditor.Agent.QuestionResponse.waiting?(state) ->
          "Queued until you answer Minga's question"

        kind == :steering ->
          "Steering saved in the queue."

        true ->
          "Queued for the next turn."
      end

    state |> NoticeWorkflow.publish(message) |> MingaEditor.schedule_render(16)
  end

  defp report(state, :sent_older_draft),
    do: NoticeWorkflow.publish(state, "The message was sent. Newer edits were kept.")

  defp report(state, :queued_older_draft),
    do: NoticeWorkflow.publish(state, "The submitted input was queued. Newer edits were kept.")

  defp report(state, :queue_not_ready),
    do:
      NoticeWorkflow.publish(
        state,
        "Wait for the saved composer to be ready. The draft was kept."
      )

  defp report(state, :queue_refused),
    do:
      NoticeWorkflow.publish(
        state,
        "The queue did not accept this draft. Current input was kept."
      )

  defp report(state, :queue_receipt_unconfirmed),
    do:
      NoticeWorkflow.publish(
        state,
        "Could not verify the queue submission. Current input was kept. Check the saved session before sending again."
      )

  defp report(state, :queue_receipts_full),
    do:
      NoticeWorkflow.publish(
        state,
        "This session has too many unconfirmed queue replies. Your draft was kept. Use another session to queue new input."
      )

  defp report(state, :volatile_queue_empty),
    do: NoticeWorkflow.publish(state, "No queued messages")

  defp report(state, {:volatile_queue_restored, count}) do
    label = if count == 1, do: "message", else: "messages"
    NoticeWorkflow.publish(state, "Restored #{count} queued #{label} to editor")
  end

  defp report(state, :unchanged), do: state

  @spec chain_follow_up_texts(
          State.t(),
          Conversation.id(),
          [DraftAttachment.text_snapshot(), ...],
          ImageAttach.drop(),
          :insert | :normal
        ) :: State.t()
  defp chain_follow_up_texts(state, owner, texts, follow_up_drop, mode) do
    buffer =
      case Conversations.fetch(state, owner) do
        {:ok, %Conversation{ui: %UIState{panel: %{prompt_buffer: buf}}}} when is_pid(buf) -> buf
        _ -> self()
      end

    attempt = %{
      owner: owner,
      buffer: buffer,
      mark: "",
      text: "",
      paths: Enum.map(texts, &elem(&1, 1)),
      mode: mode,
      drop: follow_up_drop
    }

    attach_texts(state, owner, texts, attempt)
  end

  @doc "Reports whether the exact conversation owns the current composer projection."
  @spec active_owner?(State.t(), String.t()) :: boolean()
  def active_owner?(%State{last_conversation: id}, owner) when is_binary(owner), do: id == owner
end
