defmodule MingaEditor.State.ModalOverlay do
  @moduledoc """
  Pure tagged-union lifecycle owner for exclusive input-capturing modals.

  Conflict modals are sticky under `open/2`; `transition/2` is unconditional.
  Completion trigger bookkeeping and stale-tab dismissal receive the required
  active-tab context as values rather than reaching into Editor state.
  """

  alias Minga.Editing.Completion
  alias MingaEditor.CompletionTrigger
  alias MingaEditor.State.ModalOverlay.CommandCompletion, as: CommandCompletionPayload
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.ModalOverlay.Conflict, as: ConflictPayload
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.State.Onboarding, as: OnboardingPayload
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.ModalOverlay.Prompt, as: PromptPayload
  alias MingaEditor.State.Tab
  alias MingaEditor.Window

  @type variant ::
          :picker
          | :prompt
          | :completion
          | :command_completion
          | :conflict
          | :new_project
          | :onboarding
  @type active ::
          {:picker, PickerPayload.t()}
          | {:prompt, PromptPayload.t()}
          | {:completion, CompletionPayload.t()}
          | {:command_completion, CommandCompletionPayload.t()}
          | {:conflict, ConflictPayload.t()}
          | {:new_project, NewProjectPayload.t()}
          | {:onboarding, OnboardingPayload.t()}
  @type t :: :none | active()

  @variants [
    :picker,
    :prompt,
    :completion,
    :command_completion,
    :conflict,
    :new_project,
    :onboarding
  ]

  @doc "Returns every registered active modal tag."
  @spec variants() :: [variant()]
  def variants, do: @variants

  @doc "Returns the closed modal value."
  @spec none() :: t()
  def none, do: :none

  @doc "Returns a render-only modal value without sensitive prompt input."
  @spec render_snapshot(t()) :: t()
  def render_snapshot(:none), do: :none

  def render_snapshot({:prompt, %PromptPayload{} = payload} = modal) do
    case PromptPayload.render_snapshot(payload) do
      ^payload -> modal
      snapshot -> {:prompt, snapshot}
    end
  end

  def render_snapshot({:picker, %PickerPayload{} = payload}),
    do: {:picker, PickerPayload.render_snapshot(payload)}

  def render_snapshot({:completion, %CompletionPayload{}} = modal), do: modal
  def render_snapshot({:command_completion, %CommandCompletionPayload{}} = modal), do: modal
  def render_snapshot({:conflict, %ConflictPayload{}} = modal), do: modal
  def render_snapshot({:new_project, %NewProjectPayload{}} = modal), do: modal
  def render_snapshot({:onboarding, %OnboardingPayload{}} = modal), do: modal

  @doc "Returns the active tag, or `:none`."
  @spec tag(t()) :: :none | variant()
  def tag(:none), do: :none
  def tag({:picker, %PickerPayload{}}), do: :picker
  def tag({:prompt, %PromptPayload{}}), do: :prompt
  def tag({:completion, %CompletionPayload{}}), do: :completion
  def tag({:command_completion, %CommandCompletionPayload{}}), do: :command_completion
  def tag({:conflict, %ConflictPayload{}}), do: :conflict
  def tag({:new_project, %NewProjectPayload{}}), do: :new_project
  def tag({:onboarding, %OnboardingPayload{}}), do: :onboarding

  @doc "Returns whether a modal is active."
  @spec active?(t()) :: boolean()
  def active?(modal), do: tag(modal) != :none

  @doc "Returns whether the modal has the expected tag."
  @spec match(t(), :none | variant()) :: boolean()
  def match(modal, expected) when expected == :none or expected in @variants,
    do: tag(modal) == expected

  @doc "Opens an exact modal value without silently overwriting incompatible overlays."
  @spec open(t(), active()) :: t()
  def open({:conflict, %ConflictPayload{}} = modal, {:picker, %PickerPayload{}}), do: modal
  def open({:conflict, %ConflictPayload{}} = modal, {:prompt, %PromptPayload{}}), do: modal

  def open({:conflict, %ConflictPayload{}} = modal, {:completion, %CompletionPayload{}}),
    do: modal

  def open(
        {:conflict, %ConflictPayload{}} = modal,
        {:command_completion, %CommandCompletionPayload{}}
      ),
      do: modal

  def open({:conflict, %ConflictPayload{}} = modal, {:new_project, %NewProjectPayload{}}),
    do: modal

  def open({:conflict, %ConflictPayload{}} = modal, {:onboarding, %OnboardingPayload{}}),
    do: modal

  def open({:conflict, %ConflictPayload{}} = modal, {:conflict, %ConflictPayload{}}),
    do: modal

  def open(_modal, {:conflict, %ConflictPayload{}} = next), do: next

  def open(:none, {:new_project, %NewProjectPayload{}} = next), do: next

  def open({:new_project, %NewProjectPayload{}} = modal, {:new_project, %NewProjectPayload{}}),
    do: modal

  def open(modal, {:new_project, %NewProjectPayload{}}), do: modal

  def open(:none, {:onboarding, %OnboardingPayload{}} = next), do: next

  def open({:onboarding, %OnboardingPayload{}}, {:onboarding, %OnboardingPayload{}} = next),
    do: next

  def open(modal, {:onboarding, %OnboardingPayload{}}), do: modal

  def open(:none, {:picker, %PickerPayload{}} = next), do: next
  def open(modal, {:picker, %PickerPayload{}}), do: modal

  def open(:none, {:prompt, %PromptPayload{}} = next), do: next
  def open(modal, {:prompt, %PromptPayload{}}), do: modal

  def open(:none, {:completion, %CompletionPayload{}} = next), do: next

  def open({:completion, %CompletionPayload{}}, {:completion, %CompletionPayload{}} = next),
    do: next

  def open(modal, {:completion, %CompletionPayload{}}), do: modal

  def open(:none, {:command_completion, %CommandCompletionPayload{}} = next), do: next

  def open(
        {:command_completion, %CommandCompletionPayload{}},
        {:command_completion, %CommandCompletionPayload{}} = next
      ),
      do: next

  def open(modal, {:command_completion, %CommandCompletionPayload{}}), do: modal

  @doc "Transitions to an exact modal value while preserving an unresolved conflict."
  @spec transition(t(), active()) :: active()
  def transition({:conflict, %ConflictPayload{}} = modal, {:picker, %PickerPayload{}}), do: modal
  def transition({:conflict, %ConflictPayload{}} = modal, {:prompt, %PromptPayload{}}), do: modal

  def transition({:conflict, %ConflictPayload{}} = modal, {:completion, %CompletionPayload{}}),
    do: modal

  def transition(
        {:conflict, %ConflictPayload{}} = modal,
        {:command_completion, %CommandCompletionPayload{}}
      ),
      do: modal

  def transition(
        {:conflict, %ConflictPayload{}} = modal,
        {:new_project, %NewProjectPayload{}}
      ),
      do: modal

  def transition(
        {:conflict, %ConflictPayload{}} = modal,
        {:onboarding, %OnboardingPayload{}}
      ),
      do: modal

  def transition(
        {:conflict, %ConflictPayload{buffer: buffer}},
        {:conflict, %ConflictPayload{buffer: buffer}} = next
      ),
      do: next

  def transition({:conflict, %ConflictPayload{}} = modal, {:conflict, %ConflictPayload{}}),
    do: modal

  def transition(_modal, {:picker, %PickerPayload{}} = next), do: next
  def transition(_modal, {:prompt, %PromptPayload{}} = next), do: next
  def transition(_modal, {:completion, %CompletionPayload{}} = next), do: next
  def transition(_modal, {:command_completion, %CommandCompletionPayload{}} = next), do: next
  def transition(_modal, {:conflict, %ConflictPayload{}} = next), do: next
  def transition(_modal, {:new_project, %NewProjectPayload{}} = next), do: next
  def transition(_modal, {:onboarding, %OnboardingPayload{}} = next), do: next

  @doc "Closes a completed modal."
  @spec close(t()) :: :none
  def close(:none), do: :none
  def close({:picker, %PickerPayload{}}), do: :none
  def close({:prompt, %PromptPayload{}}), do: :none
  def close({:completion, %CompletionPayload{}}), do: :none
  def close({:command_completion, %CommandCompletionPayload{}}), do: :none
  def close({:conflict, %ConflictPayload{}}), do: :none
  def close({:new_project, %NewProjectPayload{}}), do: :none
  def close({:onboarding, %OnboardingPayload{}}), do: :none

  @doc "Dismisses a canceled modal."
  @spec dismiss(t()) :: :none
  def dismiss(:none), do: :none
  def dismiss({:picker, %PickerPayload{}}), do: :none
  def dismiss({:prompt, %PromptPayload{}}), do: :none
  def dismiss({:completion, %CompletionPayload{}}), do: :none
  def dismiss({:command_completion, %CommandCompletionPayload{}}), do: :none
  def dismiss({:conflict, %ConflictPayload{}}), do: :none
  def dismiss({:new_project, %NewProjectPayload{}}), do: :none
  def dismiss({:onboarding, %OnboardingPayload{}}), do: :none

  @doc "Returns the inner completion value when completion is active."
  @spec completion(t()) :: Completion.t() | nil
  def completion({:completion, %CompletionPayload{completion: completion}}), do: completion
  def completion(:none), do: nil
  def completion({:picker, %PickerPayload{}}), do: nil
  def completion({:prompt, %PromptPayload{}}), do: nil
  def completion({:command_completion, %CommandCompletionPayload{}}), do: nil
  def completion({:conflict, %ConflictPayload{}}), do: nil
  def completion({:new_project, %NewProjectPayload{}}), do: nil
  def completion({:onboarding, %OnboardingPayload{}}), do: nil

  @doc "Returns the source-owned generation for the active completion presentation."
  @spec completion_generation(t()) :: non_neg_integer()
  def completion_generation({:completion, %CompletionPayload{} = payload}),
    do: CompletionPayload.presentation_generation(payload)

  def completion_generation(_modal), do: 0

  @doc "Returns the active completion trigger or a fresh trigger."
  @spec completion_trigger(t()) :: CompletionTrigger.t()
  def completion_trigger({:completion, %CompletionPayload{trigger: trigger}}),
    do: trigger || CompletionTrigger.new()

  def completion_trigger(:none), do: CompletionTrigger.new()
  def completion_trigger({:picker, %PickerPayload{}}), do: CompletionTrigger.new()
  def completion_trigger({:prompt, %PromptPayload{}}), do: CompletionTrigger.new()

  def completion_trigger({:command_completion, %CommandCompletionPayload{}}),
    do: CompletionTrigger.new()

  def completion_trigger({:conflict, %ConflictPayload{}}), do: CompletionTrigger.new()
  def completion_trigger({:new_project, %NewProjectPayload{}}), do: CompletionTrigger.new()
  def completion_trigger({:onboarding, %OnboardingPayload{}}), do: CompletionTrigger.new()

  @doc "Installs or replaces the active inner completion value."
  @spec put_completion(t(), Completion.t()) :: t()
  def put_completion({:completion, %CompletionPayload{} = payload}, %Completion{} = completion) do
    {:completion, CompletionPayload.put_completion(payload, completion)}
  end

  def put_completion(modal, %Completion{}), do: modal

  @doc "Updates the active inner completion value."
  @spec update_completion(t(), (Completion.t() -> Completion.t())) :: t()
  def update_completion(
        {:completion, %CompletionPayload{completion: %Completion{} = completion} = payload},
        fun
      )
      when is_function(fun, 1) do
    {:completion, CompletionPayload.put_completion(payload, fun.(completion))}
  end

  def update_completion({:completion, %CompletionPayload{completion: nil}} = modal, fun)
      when is_function(fun, 1),
      do: modal

  def update_completion(:none, fun) when is_function(fun, 1), do: :none

  def update_completion({:picker, %PickerPayload{}} = modal, fun) when is_function(fun, 1),
    do: modal

  def update_completion({:prompt, %PromptPayload{}} = modal, fun) when is_function(fun, 1),
    do: modal

  def update_completion({:command_completion, %CommandCompletionPayload{}} = modal, fun)
      when is_function(fun, 1),
      do: modal

  def update_completion({:conflict, %ConflictPayload{}} = modal, fun) when is_function(fun, 1),
    do: modal

  def update_completion({:new_project, %NewProjectPayload{}} = modal, fun)
      when is_function(fun, 1),
      do: modal

  def update_completion({:onboarding, %OnboardingPayload{}} = modal, fun)
      when is_function(fun, 1),
      do: modal

  @doc "Updates completion through an explicit user-navigation transition."
  @spec navigate_completion(t(), (Completion.t() -> Completion.t())) :: t()
  def navigate_completion(
        {:completion, %CompletionPayload{completion: %Completion{} = completion} = payload},
        fun
      )
      when is_function(fun, 1) do
    {:completion, CompletionPayload.navigate(payload, fun.(completion))}
  end

  def navigate_completion({:completion, %CompletionPayload{completion: nil}} = modal, fun)
      when is_function(fun, 1),
      do: modal

  def navigate_completion(modal, fun) when is_function(fun, 1), do: modal

  @doc "Records completion-trigger lifecycle using explicit tab, pane, and buffer context."
  @spec put_completion_trigger(
          t(),
          CompletionTrigger.t(),
          Tab.id() | nil | {Tab.id() | nil, pid() | nil},
          pos_integer(),
          Window.id() | nil,
          pid() | nil
        ) :: t()
  def put_completion_trigger(
        modal,
        trigger,
        active_tab_or_source,
        presentation_generation,
        active_window_id \\ nil,
        active_buffer \\ nil
      )

  def put_completion_trigger(
        modal,
        %CompletionTrigger{} = trigger,
        {active_tab_id, buffer},
        presentation_generation,
        active_window_id,
        _active_buffer
      )
      when ((is_integer(active_tab_id) and active_tab_id > 0) or is_nil(active_tab_id)) and
             (is_pid(buffer) or is_nil(buffer)) and presentation_generation > 0,
      do:
        do_put_completion_trigger(
          modal,
          trigger,
          active_tab_id,
          presentation_generation,
          active_window_id,
          buffer
        )

  def put_completion_trigger(
        modal,
        %CompletionTrigger{} = trigger,
        active_tab_id,
        presentation_generation,
        active_window_id,
        active_buffer
      )
      when ((is_integer(active_tab_id) and active_tab_id > 0) or is_nil(active_tab_id)) and
             presentation_generation > 0,
      do:
        do_put_completion_trigger(
          modal,
          trigger,
          active_tab_id,
          presentation_generation,
          active_window_id,
          active_buffer
        )

  @spec do_put_completion_trigger(
          t(),
          CompletionTrigger.t(),
          Tab.id() | nil,
          pos_integer(),
          Window.id() | nil,
          pid() | nil
        ) :: t()
  defp do_put_completion_trigger(
         {:completion, %CompletionPayload{} = payload},
         %CompletionTrigger{phase: :idle, session: nil} = trigger,
         _active_tab_id,
         _presentation_generation,
         active_window_id,
         active_buffer
       ) do
    if Completion.has_candidates?(payload.completion) do
      {:completion,
       payload
       |> CompletionPayload.put_trigger(trigger)
       |> CompletionPayload.bind_origin(active_window_id, active_buffer)}
    else
      :none
    end
  end

  defp do_put_completion_trigger(
         {:completion, %CompletionPayload{} = payload},
         trigger,
         _active_tab_id,
         _presentation_generation,
         active_window_id,
         active_buffer
       ),
       do:
         {:completion,
          payload
          |> CompletionPayload.put_trigger(trigger)
          |> CompletionPayload.bind_origin(active_window_id, active_buffer)}

  defp do_put_completion_trigger(
         :none,
         %CompletionTrigger{phase: :idle},
         _active_tab_id,
         _presentation_generation,
         _active_window_id,
         _active_buffer
       ),
       do: :none

  defp do_put_completion_trigger(
         :none,
         trigger,
         active_tab_id,
         presentation_generation,
         active_window_id,
         active_buffer
       ) do
    {:completion,
     CompletionPayload.new(active_tab_id,
       trigger: trigger,
       presentation_generation: presentation_generation,
       window_id: active_window_id,
       buffer: active_buffer
     )}
  end

  defp do_put_completion_trigger(
         {:picker, %PickerPayload{}} = modal,
         _trigger,
         _active_tab_id,
         _presentation_generation,
         _active_window_id,
         _active_buffer
       ),
       do: modal

  defp do_put_completion_trigger(
         {:prompt, %PromptPayload{}} = modal,
         _trigger,
         _active_tab_id,
         _presentation_generation,
         _active_window_id,
         _active_buffer
       ),
       do: modal

  defp do_put_completion_trigger(
         {:command_completion, %CommandCompletionPayload{}} = modal,
         _trigger,
         _active_tab_id,
         _presentation_generation,
         _active_window_id,
         _active_buffer
       ),
       do: modal

  defp do_put_completion_trigger(
         {:conflict, %ConflictPayload{}} = modal,
         _trigger,
         _active_tab_id,
         _presentation_generation,
         _active_window_id,
         _active_buffer
       ),
       do: modal

  defp do_put_completion_trigger(
         {:new_project, %NewProjectPayload{}} = modal,
         _trigger,
         _active_tab_id,
         _presentation_generation,
         _active_window_id,
         _active_buffer
       ),
       do: modal

  defp do_put_completion_trigger(
         {:onboarding, %OnboardingPayload{}} = modal,
         _trigger,
         _active_tab_id,
         _presentation_generation,
         _active_window_id,
         _active_buffer
       ),
       do: modal

  @doc "Returns the active command-completion payload."
  @spec command_completion(t()) :: CommandCompletionPayload.t() | nil
  def command_completion({:command_completion, %CommandCompletionPayload{} = payload}),
    do: payload

  def command_completion(:none), do: nil
  def command_completion({:picker, %PickerPayload{}}), do: nil
  def command_completion({:prompt, %PromptPayload{}}), do: nil
  def command_completion({:completion, %CompletionPayload{}}), do: nil
  def command_completion({:conflict, %ConflictPayload{}}), do: nil
  def command_completion({:new_project, %NewProjectPayload{}}), do: nil
  def command_completion({:onboarding, %OnboardingPayload{}}), do: nil

  @doc "Returns whether completion matches the current active tab, pane, and buffer."
  @spec completion_origin_matches?(t(), Tab.id() | nil, Window.id() | nil, pid() | nil) ::
          boolean()
  def completion_origin_matches?(
        {:completion, %CompletionPayload{owner: owner} = payload},
        active_tab_id,
        active_window_id,
        active_buffer
      ) do
    tab_matches? = is_nil(owner) or is_nil(active_tab_id) or owner == active_tab_id
    tab_matches? and CompletionPayload.origin_matches?(payload, active_window_id, active_buffer)
  end

  def completion_origin_matches?(_modal, _active_tab_id, _active_window_id, _active_buffer),
    do: false

  @doc "Dismisses completion whose owner does not match the active tab id."
  @spec dismiss_if_stale(t(), Tab.id() | nil) :: t()
  def dismiss_if_stale({:completion, %CompletionPayload{owner: owner}} = modal, active_tab_id)
      when (is_integer(active_tab_id) and active_tab_id > 0) or is_nil(active_tab_id) do
    if owner == active_tab_id, do: modal, else: :none
  end

  def dismiss_if_stale(modal, active_tab_id)
      when (is_integer(active_tab_id) and active_tab_id > 0) or is_nil(active_tab_id),
      do: modal

  @doc "Dismisses completion whose owner tab, pane, or buffer no longer matches active state."
  @spec dismiss_if_stale(t(), Tab.id() | nil, Window.id() | nil, pid() | nil) :: t()
  def dismiss_if_stale(
        {:completion, %CompletionPayload{owner: owner} = payload} = modal,
        active_tab_id,
        active_window_id,
        active_buffer
      )
      when (is_integer(active_tab_id) and active_tab_id > 0) or is_nil(active_tab_id) do
    if owner == active_tab_id and
         CompletionPayload.origin_matches?(payload, active_window_id, active_buffer),
       do: modal,
       else: :none
  end

  def dismiss_if_stale(modal, active_tab_id, _active_window_id, _active_buffer)
      when (is_integer(active_tab_id) and active_tab_id > 0) or is_nil(active_tab_id),
      do: modal
end
