defmodule MingaEditor.Shell.Traditional.ModalWorkflow do
  @moduledoc "Editor-state workflow around the pure `ModalOverlay` value owner."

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
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Tab

  @doc "Opens an exact modal value, enforcing conflict stickiness, quit exclusivity, and no silent overwrites."
  @spec open(EditorState.t(), ModalOverlay.active()) :: EditorState.t()
  def open(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        modal
      ) do
    previous = state.shell_runtime.state.modal
    variant = ModalOverlay.tag(modal)

    if open_admitted?(state, previous, variant) do
      next = ModalOverlay.open(previous, modal)

      state =
        if variant == :conflict and state.session.pending_quit != nil do
          %{state | session: MingaEditor.State.Session.clear_quit_request(state.session)}
        else
          state
        end

      state =
        state
        |> retire_displaced_completion(previous, next)
        |> suppress_lower_surfaces(variant)

      update_shell_state(state, &ShellState.open_modal(&1, next, output_reveal_offer(&1, next)))
    else
      if ModalOverlay.match(previous, :conflict) and variant != :conflict do
        Minga.Log.info(
          :editor,
          "ModalOverlay.open(#{inspect(variant)}) suppressed: conflict prompt is active"
        )
      end

      state
    end
  end

  def open(%EditorState{} = state, _modal), do: state

  @doc "Transitions to an exact modal value, preserving conflict stickiness and mode preconditions."
  @spec transition(EditorState.t(), ModalOverlay.active()) :: EditorState.t()
  def transition(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{modal: previous}}} = state,
        modal
      ) do
    previous = state.shell_runtime.state.modal
    variant = ModalOverlay.tag(modal)

    if transition_admitted?(state, previous, variant) do
      state =
        if variant == :conflict and state.session.pending_quit != nil do
          %{state | session: MingaEditor.State.Session.clear_quit_request(state.session)}
        else
          state
        end

      state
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

  @spec open_admitted?(EditorState.t(), ModalOverlay.t(), ModalOverlay.variant()) :: boolean()
  defp open_admitted?(_state, previous, :conflict),
    do: not ModalOverlay.match(previous, :conflict)

  defp open_admitted?(%{session: %{pending_quit: pq}}, previous, variant)
       when variant in [:picker, :prompt],
       do: is_nil(pq) and previous == :none

  defp open_admitted?(%{session: %{pending_quit: pq}} = state, previous, :completion),
    do:
      is_nil(pq) and Minga.Editing.inserting?(state) and
        ModalOverlay.tag(previous) in [:none, :completion]

  defp open_admitted?(%{session: %{pending_quit: pq}} = state, previous, :command_completion),
    do:
      is_nil(pq) and Minga.Editing.mode(state) == :command and
        ModalOverlay.tag(previous) in [:none, :command_completion]

  @spec transition_admitted?(EditorState.t(), ModalOverlay.t(), ModalOverlay.variant()) ::
          boolean()
  defp transition_admitted?(state, previous, variant) do
    if ModalOverlay.match(previous, :conflict) do
      variant == :conflict
    else
      transition_non_conflict_admitted?(state, previous, variant)
    end
  end

  @spec transition_non_conflict_admitted?(
          EditorState.t(),
          ModalOverlay.t(),
          ModalOverlay.variant()
        ) :: boolean()
  defp transition_non_conflict_admitted?(_state, _previous, :conflict), do: true

  defp transition_non_conflict_admitted?(_state, {:picker, _payload}, :picker), do: true

  defp transition_non_conflict_admitted?(%{session: %{pending_quit: pq}}, previous, variant)
       when variant in [:picker, :prompt],
       do: is_nil(pq) and ModalOverlay.tag(previous) in [:none, variant]

  defp transition_non_conflict_admitted?(state, previous, :completion),
    do: open_admitted?(state, previous, :completion)

  defp transition_non_conflict_admitted?(state, previous, :command_completion),
    do: open_admitted?(state, previous, :command_completion)

  @doc "Closes a completed modal."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{shell_runtime: %Runtime{state: %ShellState{modal: modal}}} = state) do
    state
    |> retire_completion(modal)
    |> WhichKeyWorkflow.dismiss_scope()
    |> update_shell_state(&ShellState.close_modal(&1, output_reveal_offer(&1, :none)))
  end

  def close(%EditorState{} = state), do: state

  @doc "Dismisses a canceled modal and clears all completion lifecycle ownership."
  @spec dismiss(EditorState.t()) :: EditorState.t()
  def dismiss(%EditorState{shell_runtime: %Runtime{state: %ShellState{modal: modal}}} = state) do
    state
    |> retire_completion(modal)
    |> WhichKeyWorkflow.dismiss_scope()
    |> update_shell_state(&ShellState.dismiss_modal(&1, output_reveal_offer(&1, :none)))
  end

  def dismiss(%EditorState{} = state), do: state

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

  @doc "Retires completion work when the active buffer is no longer its owner."
  @spec reconcile_completion_buffer(EditorState.t()) :: EditorState.t()
  def reconcile_completion_buffer(
        %EditorState{
          workspace: %{buffers: %{active: active}},
          shell_runtime: %{
            state: %ShellState{modal: {:completion, %CompletionPayload{buffer: buffer}}}
          }
        } = state
      )
      when is_pid(buffer) and buffer != active,
      do: dismiss(state)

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

  @doc "Records completion-trigger lifecycle with current tab context."
  @spec put_completion_trigger(EditorState.t(), MingaEditor.CompletionTrigger.t()) ::
          EditorState.t()
  def put_completion_trigger(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{modal: modal}}} = state,
        trigger
      ) do
    tag = ModalOverlay.tag(modal)
    idle_reset? = trigger.phase == :idle and tag in [:none, :completion]

    active_insert? =
      is_nil(state.session.pending_quit) and Minga.Editing.inserting?(state) and
        tag in [:none, :completion]

    if idle_reset? or active_insert? do
      {state, active_tab} = ShellWorkflow.resolve_active_tab(state)
      active_tab_id = if match?(%Tab{}, active_tab), do: active_tab.id, else: nil

      update_shell_state(
        state,
        &ShellState.put_modal_completion_trigger(
          &1,
          trigger,
          {active_tab_id, state.workspace.buffers.active},
          next_completion_generation()
        )
      )
    else
      state
    end
  end

  def put_completion_trigger(%EditorState{} = state, _trigger), do: state

  @doc "Builds a new completion presentation with a source-owned generation."
  @spec new_completion_payload(Tab.id() | nil, keyword()) :: CompletionPayload.t()
  def new_completion_payload(active_tab_id, opts \\ []) do
    CompletionPayload.new(
      active_tab_id,
      Keyword.put(opts, :presentation_generation, next_completion_generation())
    )
  end

  @spec next_completion_generation() :: pos_integer()
  defp next_completion_generation,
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
          next_completion_generation()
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

  @doc "Dismisses completion owned by a different active tab."
  @spec dismiss_if_stale(EditorState.t()) :: EditorState.t()
  def dismiss_if_stale(%EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state) do
    {state, active_tab} = ShellWorkflow.resolve_active_tab(state)
    active_tab_id = if match?(%Tab{}, active_tab), do: active_tab.id, else: nil
    dismiss_stale_completion(state, state.shell_runtime.state.modal, active_tab_id)
  end

  def dismiss_if_stale(%EditorState{} = state), do: state

  @spec dismiss_stale_completion(EditorState.t(), ModalOverlay.t(), Tab.id() | nil) ::
          EditorState.t()
  defp dismiss_stale_completion(
         state,
         {:completion, %CompletionPayload{owner: owner}} = modal,
         active_tab_id
       )
       when owner != active_tab_id do
    state
    |> retire_completion(modal)
    |> update_shell_state(&ShellState.dismiss_stale_modal_completion(&1, active_tab_id))
  end

  defp dismiss_stale_completion(state, _modal, active_tab_id),
    do: update_shell_state(state, &ShellState.dismiss_stale_modal_completion(&1, active_tab_id))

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

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
  end
end
