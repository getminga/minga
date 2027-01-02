defmodule MingaEditor.Shell.Traditional.ModalWorkflow do
  @moduledoc "Editor-state workflow around the pure `ModalOverlay` value owner."

  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.CompletionTrigger
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.ModalOverlay.CommandCompletion, as: CommandCompletionPayload
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.ModalOverlay.Conflict, as: ConflictPayload
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Tab
  alias MingaEditor.Window

  @doc "Opens an exact modal value and reports whether admission succeeded."
  @spec open_result(EditorState.t(), ModalOverlay.active()) ::
          {:ok, EditorState.t()} | {:error, :modal_busy}
  def open_result(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        modal
      ) do
    previous = state.shell_runtime.state.modal
    modal = bind_completion_origin(state, modal)
    variant = ModalOverlay.tag(modal)

    if open_admitted?(state, previous, modal, variant) do
      state = prepare_modal_preemption(state, previous, variant)
      next = ModalOverlay.open(state.shell_runtime.state.modal, modal)

      state =
        state
        |> cancel_superseded_quit(variant)
        |> retire_displaced_completion(previous, next)
        |> suppress_lower_surfaces(variant)

      {:ok,
       update_shell_state(state, &ShellState.open_modal(&1, next, output_reveal_offer(&1, next)))}
    else
      if ModalOverlay.match(previous, :conflict) and variant != :conflict do
        Minga.Log.info(
          :editor,
          "ModalOverlay.open(#{inspect(variant)}) suppressed: conflict prompt is active"
        )
      end

      {:error, :modal_busy}
    end
  end

  def open_result(%EditorState{}, _modal), do: {:error, :modal_busy}

  @doc "Opens an exact modal value, enforcing conflict stickiness, quit exclusivity, and no silent overwrites."
  @spec open(EditorState.t(), ModalOverlay.active()) :: EditorState.t()
  def open(%EditorState{} = state, modal) do
    case open_result(state, modal) do
      {:ok, opened} -> opened
      {:error, :modal_busy} -> state
    end
  end

  @doc "Opens a buffer conflict with its own choice identity."
  @spec open_conflict(EditorState.t(), pid(), String.t(), ConflictPayload.reason()) ::
          EditorState.t()
  def open_conflict(state, buffer, path, reason) do
    conflict =
      ConflictPayload.new(buffer, path, reason: reason, generation: next_offer_generation())

    state
    |> EditorState.clear_deferred_conflict(buffer)
    |> open({:conflict, conflict})
  end

  @doc "Transitions to an exact modal value, preserving conflict stickiness and mode preconditions."
  @spec transition(EditorState.t(), ModalOverlay.active()) :: EditorState.t()
  def transition(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        modal
      ) do
    previous = state.shell_runtime.state.modal
    modal = bind_completion_origin(state, modal)
    variant = ModalOverlay.tag(modal)

    if transition_admitted?(state, previous, modal, variant) do
      state = prepare_modal_preemption(state, previous, variant)

      state
      |> cancel_superseded_quit(variant)
      |> retire_displaced_completion(previous, modal)
      |> suppress_lower_surfaces(variant)
      |> update_shell_state(
        &ShellState.transition_modal(&1, modal, output_reveal_offer(&1, modal))
      )
    else
      state
    end
  end

  def transition(%EditorState{} = state, _modal), do: state

  @doc "Checks the same admission rule as `open/2` before a caller prepares effects for the modal."
  @spec admit_open(EditorState.t(), ModalOverlay.variant()) :: :ok | {:error, :modal_busy}
  def admit_open(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{modal: previous}}} = state,
        variant
      ) do
    if open_variant_admitted?(state, previous, variant), do: :ok, else: {:error, :modal_busy}
  end

  def admit_open(%EditorState{}, _variant), do: {:error, :modal_busy}

  @spec cancel_superseded_quit(EditorState.t(), ModalOverlay.variant()) :: EditorState.t()
  defp cancel_superseded_quit(state, :conflict), do: BufferManagement.cancel_pending_quit(state)
  defp cancel_superseded_quit(state, _variant), do: state

  @spec bind_completion_origin(EditorState.t(), ModalOverlay.active()) :: ModalOverlay.active()
  defp bind_completion_origin(state, {:completion, %CompletionPayload{} = payload}) do
    {:completion,
     CompletionPayload.bind_origin(
       payload,
       state.workspace.windows.active,
       state.workspace.buffers.active
     )}
  end

  defp bind_completion_origin(_state, modal), do: modal

  @spec prepare_modal_preemption(EditorState.t(), ModalOverlay.t(), ModalOverlay.variant()) ::
          EditorState.t()
  defp prepare_modal_preemption(state, {:picker, _}, :conflict),
    do: MingaEditor.PickerUI.teardown_for_preemption(state)

  defp prepare_modal_preemption(state, {:onboarding, onboarding}, :conflict),
    do: MingaEditor.Commands.Onboarding.teardown_for_preemption(state, onboarding)

  defp prepare_modal_preemption(state, :none, _variant) do
    case state.remote.effects[:remote_credential_prepare] do
      {id, _} -> MingaEditor.EffectScheduler.revoke(state.effect_scheduler, id)
      nil -> :ok
    end

    %{state | remote: MingaEditor.State.Remote.dismiss_credentials(state.remote)}
  end

  defp prepare_modal_preemption(state, _previous, _variant), do: state

  @spec open_admitted?(
          EditorState.t(),
          ModalOverlay.t(),
          ModalOverlay.active(),
          ModalOverlay.variant()
        ) :: boolean()
  defp open_admitted?(state, previous, modal, :completion),
    do:
      open_variant_admitted?(state, previous, :completion) and
        completion_payload_origin_matches?(state, modal)

  defp open_admitted?(state, previous, _modal, variant),
    do: open_variant_admitted?(state, previous, variant)

  @spec open_variant_admitted?(EditorState.t(), ModalOverlay.t(), ModalOverlay.variant()) ::
          boolean()
  defp open_variant_admitted?(_state, previous, :conflict),
    do: not ModalOverlay.match(previous, :conflict)

  defp open_variant_admitted?(%{session: %{pending_quit: pq}}, previous, variant)
       when variant in [:picker, :prompt],
       do: is_nil(pq) and previous == :none

  defp open_variant_admitted?(%{session: %{pending_quit: pq}} = state, previous, :completion),
    do:
      is_nil(pq) and Minga.Editing.inserting?(state) and
        ModalOverlay.tag(previous) in [:none, :completion]

  defp open_variant_admitted?(
         %{session: %{pending_quit: pq}} = state,
         previous,
         :command_completion
       ),
       do:
         is_nil(pq) and Minga.Editing.mode(state) == :command and
           ModalOverlay.tag(previous) in [:none, :command_completion]

  defp open_variant_admitted?(%{session: %{pending_quit: pq}}, previous, variant)
       when variant in [:new_project, :onboarding],
       do: is_nil(pq) and ModalOverlay.tag(previous) in [:none, variant]

  @spec transition_admitted?(
          EditorState.t(),
          ModalOverlay.t(),
          ModalOverlay.active(),
          ModalOverlay.variant()
        ) :: boolean()
  defp transition_admitted?(
         _state,
         {:conflict, %ConflictPayload{buffer: buffer}},
         {:conflict, %ConflictPayload{buffer: buffer}},
         :conflict
       ),
       do: true

  defp transition_admitted?(state, previous, modal, variant) do
    if ModalOverlay.match(previous, :conflict) do
      false
    else
      transition_non_conflict_admitted?(state, previous, modal, variant)
    end
  end

  @spec transition_non_conflict_admitted?(
          EditorState.t(),
          ModalOverlay.t(),
          ModalOverlay.active(),
          ModalOverlay.variant()
        ) :: boolean()
  defp transition_non_conflict_admitted?(_state, _previous, _modal, :conflict), do: true

  defp transition_non_conflict_admitted?(_state, {:picker, _payload}, _modal, :picker), do: true

  defp transition_non_conflict_admitted?(
         %{session: %{pending_quit: pq}},
         previous,
         _modal,
         variant
       )
       when variant in [:picker, :prompt, :new_project, :onboarding],
       do: is_nil(pq) and ModalOverlay.tag(previous) in [:none, variant]

  defp transition_non_conflict_admitted?(state, previous, modal, :completion),
    do: open_admitted?(state, previous, modal, :completion)

  defp transition_non_conflict_admitted?(state, previous, modal, :command_completion),
    do: open_admitted?(state, previous, modal, :command_completion)

  @doc "Closes a completed modal, leaving unresolved conflicts active."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{modal: {:conflict, _}}}} = state
      ),
      do: state

  def close(%EditorState{shell_runtime: %Runtime{state: %ShellState{modal: modal}}} = state) do
    state
    |> retire_completion(modal)
    |> teardown_onboarding(modal)
    |> WhichKeyWorkflow.dismiss_scope()
    |> update_shell_state(&ShellState.close_modal(&1, output_reveal_offer(&1, :none)))
  end

  def close(%EditorState{} = state), do: state

  @doc "Dismisses a canceled modal and clears all completion lifecycle ownership, leaving unresolved conflicts active."
  @spec dismiss(EditorState.t()) :: EditorState.t()
  def dismiss(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{modal: {:conflict, _}}}} = state
      ),
      do: state

  def dismiss(%EditorState{shell_runtime: %Runtime{state: %ShellState{modal: modal}}} = state) do
    state
    |> retire_completion(modal)
    |> teardown_onboarding(modal)
    |> WhichKeyWorkflow.dismiss_scope()
    |> update_shell_state(&ShellState.dismiss_modal(&1, output_reveal_offer(&1, :none)))
  end

  def dismiss(%EditorState{} = state), do: state

  @spec teardown_onboarding(EditorState.t(), ModalOverlay.t()) :: EditorState.t()
  defp teardown_onboarding(state, {:onboarding, onboarding}),
    do: MingaEditor.Commands.Onboarding.teardown_for_preemption(state, onboarding)

  defp teardown_onboarding(state, _modal), do: state

  @doc "Clears the disk conflict owned by `buffer` after explicit user resolution or buffer retirement."
  @spec resolve_conflict(EditorState.t(), term(), keyword()) :: EditorState.t()
  def resolve_conflict(state, buffer, opts \\ [])

  def resolve_conflict(
        %EditorState{
          shell_runtime: %Runtime{
            state: %ShellState{modal: {:conflict, %ConflictPayload{buffer: buffer}}}
          }
        } = state,
        buffer,
        opts
      )
      when is_list(opts) do
    closed =
      update_shell_state(state, &ShellState.close_modal(&1, output_reveal_offer(&1, :none)))

    if Keyword.get(opts, :resume_pending_confirm?, true) do
      MingaEditor.Agent.ProjectMove.resume_pending_confirm(closed, notify_if_blocked?: false)
    else
      closed
    end
  end

  def resolve_conflict(%EditorState{} = state, _buffer, opts) when is_list(opts), do: state

  @spec output_reveal_offer(ShellState.t(), ModalOverlay.t()) ::
          MingaEditor.OutputDrawer.offer() | nil
  defp output_reveal_offer(shell, next) do
    unless ShellState.switcher_modal?(next),
      do: OutputDrawerWorkflow.offer_on_uncover(shell, :switcher)
  end

  @doc "Returns the active inner completion value."
  @spec completion(EditorState.t() | Input.t()) :: Minga.Editing.Completion.t() | nil
  def completion(%EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell_state}}),
    do: shell_state |> ShellState.modal() |> ModalOverlay.completion()

  def completion(%Input{intent: %{frame: %{shell_state: %ShellState{} = shell_state}}}),
    do: shell_state |> ShellState.modal() |> ModalOverlay.completion()

  def completion(%EditorState{}), do: nil
  def completion(%Input{}), do: nil

  @doc "Returns the source-owned generation of the active completion presentation."
  @spec completion_generation(EditorState.t() | Input.t()) :: non_neg_integer()
  def completion_generation(%EditorState{
        shell_runtime: %Runtime{state: %ShellState{} = shell_state}
      }),
      do: shell_state |> ShellState.modal() |> ModalOverlay.completion_generation()

  def completion_generation(%Input{
        intent: %{frame: %{shell_state: %ShellState{} = shell_state}}
      }),
      do: shell_state |> ShellState.modal() |> ModalOverlay.completion_generation()

  def completion_generation(%EditorState{}), do: 0
  def completion_generation(%Input{}), do: 0

  @doc "Returns the active completion trigger or a fresh trigger."
  @spec completion_trigger(EditorState.t() | Input.t()) :: MingaEditor.CompletionTrigger.t()
  def completion_trigger(%EditorState{
        shell_runtime: %Runtime{state: %ShellState{} = shell_state}
      }),
      do: shell_state |> ShellState.modal() |> ModalOverlay.completion_trigger()

  def completion_trigger(%Input{intent: %{frame: %{shell_state: %ShellState{} = shell_state}}}),
    do: shell_state |> ShellState.modal() |> ModalOverlay.completion_trigger()

  def completion_trigger(%EditorState{}), do: MingaEditor.CompletionTrigger.new()
  def completion_trigger(%Input{}), do: MingaEditor.CompletionTrigger.new()

  @doc "Returns whether the completion lifecycle belongs to this exact buffer."
  @spec completion_owned_by?(EditorState.t(), pid() | nil) :: boolean()
  def completion_owned_by?(
        %EditorState{
          shell_runtime: %{
            state: %ShellState{modal: {:completion, %CompletionPayload{buffer: buffer}}}
          }
        },
        buffer
      )
      when is_pid(buffer),
      do: true

  def completion_owned_by?(%EditorState{}, _buffer), do: false

  @doc "Retires completion work when the active pane or buffer is no longer its owner."
  @spec reconcile_completion_buffer(EditorState.t()) :: EditorState.t()
  def reconcile_completion_buffer(
        %EditorState{
          shell_runtime: %{
            state: %ShellState{modal: {:completion, %CompletionPayload{}} = modal}
          }
        } = state
      ) do
    if completion_payload_origin_matches?(state, modal), do: state, else: dismiss(state)
  end

  def reconcile_completion_buffer(%EditorState{} = state), do: state

  @doc "Installs or replaces the active completion value."
  @spec put_completion(EditorState.t(), Minga.Editing.Completion.t()) :: EditorState.t()
  def put_completion(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        %Minga.Editing.Completion{} = completion
      ),
      do: update_shell_state(state, &ShellState.put_modal_completion(&1, completion))

  def put_completion(%EditorState{} = state, %Minga.Editing.Completion{}), do: state

  @doc "Updates the active completion value."
  @spec update_completion(EditorState.t(), (Minga.Editing.Completion.t() ->
                                              Minga.Editing.Completion.t())) ::
          EditorState.t()
  def update_completion(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        update
      ),
      do: update_shell_state(state, &ShellState.update_modal_completion(&1, update))

  def update_completion(%EditorState{} = state, _update), do: state

  @doc "Updates completion after explicit user navigation."
  @spec navigate_completion(EditorState.t(), (Minga.Editing.Completion.t() ->
                                                Minga.Editing.Completion.t())) ::
          EditorState.t()
  def navigate_completion(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        update
      ),
      do: update_shell_state(state, &ShellState.navigate_modal_completion(&1, update))

  def navigate_completion(%EditorState{} = state, _update), do: state

  @doc "Records completion-trigger lifecycle using current tab, pane, and buffer context."
  @spec put_completion_trigger(EditorState.t(), MingaEditor.CompletionTrigger.t()) ::
          EditorState.t()
  def put_completion_trigger(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{modal: modal}}} = state,
        trigger
      ) do
    {state, modal} =
      if ModalOverlay.match(modal, :completion) and not completion_origin_matches?(state) do
        cleaned = dismiss_if_stale(state)
        {cleaned, cleaned.shell_runtime.state.modal}
      else
        {state, modal}
      end

    tag = ModalOverlay.tag(modal)
    idle_reset? = trigger.phase == :idle and tag in [:none, :completion]

    active_insert? =
      is_nil(state.session.pending_quit) and Minga.Editing.inserting?(state) and
        tag in [:none, :completion]

    if idle_reset? or active_insert? do
      {state, active_tab} = ShellWorkflow.resolve_active_tab(state)
      active_tab_id = if match?(%Tab{}, active_tab), do: active_tab.id, else: nil
      active_window_id = state.workspace.windows.active
      active_buffer = state.workspace.buffers.active

      update_shell_state(
        state,
        &ShellState.put_modal_completion_trigger(
          &1,
          trigger,
          active_tab_id,
          next_offer_generation(),
          active_window_id,
          active_buffer
        )
      )
    else
      state
    end
  end

  def put_completion_trigger(%EditorState{} = state, _trigger), do: state

  @doc "Returns whether the active completion modal matches the active tab, pane, and buffer."
  @spec completion_origin_matches?(EditorState.t()) :: boolean()
  def completion_origin_matches?(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{modal: modal}}} = state
      ) do
    completion_payload_origin_matches?(state, modal)
  end

  def completion_origin_matches?(_state), do: false

  @spec completion_payload_origin_matches?(EditorState.t(), ModalOverlay.t()) :: boolean()
  defp completion_payload_origin_matches?(state, {:completion, %CompletionPayload{} = payload}) do
    active_window_id = state.workspace.windows.active
    active_buffer = state.workspace.buffers.active

    CompletionPayload.origin_matches?(payload, active_window_id, active_buffer) and
      active_window_owns_buffer?(state, active_window_id, active_buffer)
  end

  defp completion_payload_origin_matches?(_state, _modal), do: false

  @spec active_window_owns_buffer?(EditorState.t(), Window.id() | nil, pid() | nil) :: boolean()
  defp active_window_owns_buffer?(_state, _win_id, nil), do: false

  defp active_window_owns_buffer?(state, win_id, buffer) do
    case Map.get(state.workspace.windows.map, win_id) do
      nil -> true
      %Window{content: {:buffer, ^buffer}} -> true
      %Window{} -> false
    end
  end

  @doc "Builds a new completion presentation with a source-owned generation."
  @spec new_completion_payload(Tab.id() | nil, keyword()) :: CompletionPayload.t()
  def new_completion_payload(active_tab_id, opts \\ []) do
    CompletionPayload.new(
      active_tab_id,
      Keyword.put(opts, :presentation_generation, next_offer_generation())
    )
  end

  @spec next_offer_generation() :: pos_integer()
  defp next_offer_generation,
    do: Integer.mod(System.unique_integer([:positive, :monotonic]), 4_294_967_295) + 1

  @doc "Builds command completion, retaining identity only while its input and candidates match."
  @spec new_command_completion_payload(EditorState.t(), keyword()) :: CommandCompletionPayload.t()
  def new_command_completion_payload(state, opts) do
    input = Keyword.get(opts, :filter_text, "")
    candidates = Keyword.get(opts, :candidates, [])

    generation =
      case command_completion(state) do
        %CommandCompletionPayload{
          filter_text: ^input,
          candidates: ^candidates,
          generation: generation
        }
        when generation > 0 ->
          generation

        _ ->
          next_offer_generation()
      end

    CommandCompletionPayload.new(Keyword.put(opts, :generation, generation))
  end

  @doc "Returns the active command-completion payload."
  @spec command_completion(EditorState.t() | Input.t()) ::
          MingaEditor.State.ModalOverlay.CommandCompletion.t() | nil
  def command_completion(%EditorState{
        shell_runtime: %Runtime{state: %ShellState{} = shell_state}
      }),
      do: shell_state |> ShellState.modal() |> ModalOverlay.command_completion()

  def command_completion(%Input{intent: %{frame: %{shell_state: %ShellState{} = shell_state}}}),
    do: shell_state |> ShellState.modal() |> ModalOverlay.command_completion()

  def command_completion(%EditorState{}), do: nil
  def command_completion(%Input{}), do: nil

  @doc "Dismisses completion owned by a different active tab, pane, or buffer."
  @spec dismiss_if_stale(EditorState.t()) :: EditorState.t()
  def dismiss_if_stale(%EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state) do
    {state, active_tab} = ShellWorkflow.resolve_active_tab(state)
    active_tab_id = if match?(%Tab{}, active_tab), do: active_tab.id, else: nil
    active_window_id = state.workspace.windows.active
    active_buffer = state.workspace.buffers.active

    dismiss_stale_completion(
      state,
      state.shell_runtime.state.modal,
      active_tab_id,
      active_window_id,
      active_buffer
    )
  end

  def dismiss_if_stale(%EditorState{} = state), do: state

  @spec dismiss_stale_completion(
          EditorState.t(),
          ModalOverlay.t(),
          Tab.id() | nil,
          Window.id() | nil,
          pid() | nil
        ) :: EditorState.t()
  defp dismiss_stale_completion(
         state,
         {:completion, %CompletionPayload{owner: owner} = payload} = modal,
         active_tab_id,
         active_window_id,
         active_buffer
       ) do
    stale? =
      owner != active_tab_id or
        not CompletionPayload.origin_matches?(payload, active_window_id, active_buffer) or
        not active_window_owns_buffer?(state, active_window_id, active_buffer)

    if stale? do
      state
      |> retire_completion(modal)
      |> update_shell_state(&ShellState.dismiss_modal(&1, output_reveal_offer(&1, :none)))
    else
      state
    end
  end

  defp dismiss_stale_completion(
         state,
         _modal,
         active_tab_id,
         active_window_id,
         active_buffer
       ),
       do:
         update_shell_state(
           state,
           &ShellState.dismiss_stale_modal_completion(
             &1,
             active_tab_id,
             active_window_id,
             active_buffer
           )
         )

  @spec suppress_lower_surfaces(EditorState.t(), atom()) :: EditorState.t()
  defp suppress_lower_surfaces(state, next_tag) do
    state
    |> WhichKeyWorkflow.dismiss_under_modal(next_tag)
    |> update_shell_state(&ShellState.suppress_lower_transients/1)
  end

  @spec retire_displaced_completion(EditorState.t(), ModalOverlay.t(), ModalOverlay.t()) ::
          EditorState.t()
  defp retire_displaced_completion(
         state,
         {:completion, %CompletionPayload{owner: owner, buffer: buffer, trigger: trigger}},
         {:completion, %CompletionPayload{owner: owner, buffer: buffer, trigger: trigger}}
       ),
       do: state

  defp retire_displaced_completion(state, previous, _next), do: retire_completion(state, previous)

  @spec retire_completion(EditorState.t(), ModalOverlay.t()) :: EditorState.t()
  defp retire_completion(state, {:completion, %CompletionPayload{}} = modal) do
    case ModalOverlay.completion(modal) do
      %{resolve_timer: timer} when is_reference(timer) -> Process.cancel_timer(timer)
      _completion -> :ok
    end

    _trigger = modal |> ModalOverlay.completion_trigger() |> CompletionTrigger.dismiss()
    Map.update!(state, :lsp, &LSPState.drop_completion_requests/1)
  end

  defp retire_completion(state, _modal), do: state

  @spec update_shell_state(EditorState.t(), (MingaEditor.Shell.Traditional.State.t() ->
                                               MingaEditor.Shell.Traditional.State.t())) ::
          EditorState.t()
  defp update_shell_state(%EditorState{} = state, transition) when is_function(transition, 1) do
    shell_state = state.shell_runtime |> MingaEditor.Shell.Runtime.state() |> transition.()

    updated = %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }

    prior = MingaEditor.FocusOwner.exclusive_modal(state)

    case MingaEditor.FocusOwner.exclusive_modal(updated) do
      ^prior ->
        updated

      :none ->
        updated
        |> MingaEditor.Extension.Sidebar.View.interrupt_focus()
        |> MingaEditor.Extension.NativeFocus.restore_covered_rail()

      _modal ->
        updated
        |> MingaEditor.Extension.Sidebar.View.interrupt_focus()
        |> MingaEditor.Extension.NativeFocus.interrupt()
    end
  end
end
