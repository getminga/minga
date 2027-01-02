defmodule MingaEditor.Shell.Traditional.TasksDrawerWorkflow do
  @moduledoc """
  Opens, closes and drives the tasks drawer (`*minga-tasks*`).

  Stable row IDs select and navigate tasks; decisions must also name the exact request shown by the frontend. The Session still owns the final approval check.

  The drawer shows its list, or one task's request diff (`=`) or output (`o`); `q` and `esc` step back from a view to the list, and from the list close the drawer. Stopping a task (`x`) asks first. Opening the drawer from a notification arms it: single-letter actions are ignored for 300 ms, so a letter typed in a file cannot answer an approval.

  Inspect opens a task's conversation, or a child agent in the peek beside its parent's conversation. Review opens today's pending reviews until the review buffer (#4051) replaces it.
  """

  alias MingaAgent.Session
  alias MingaEditor.Agent.Arrival
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.SessionFollowUp
  alias MingaEditor.Agent.ErrorWords
  alias MingaEditor.Agent.SubagentPeekWorkflow
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.TaskOutput
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.FocusOwner
  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversations
  alias MingaAgent.ToolApproval.Offer

  @typedoc "How an approval is answered."
  @type decision :: TaskWorkflow.decision()

  @typedoc "A drawer command, as the `:tasks` keymap scope names it."
  @type command ::
          :tasks_next
          | :tasks_prev
          | :tasks_filter
          | :tasks_approve
          | :tasks_approve_session
          | :tasks_approve_turn
          | :tasks_approve_rule
          | :tasks_deny
          | :tasks_show_diff
          | :tasks_new
          | :tasks_retry
          | :tasks_ask_fix
          | :tasks_output
          | :tasks_inspect
          | :tasks_stop
          | :tasks_open
          | :tasks_next_change
          | :tasks_act_menu
          | :tasks_prev_change
          | :tasks_back
          | :tasks_clear_filter
          | :tasks_next_reference
          | :tasks_prev_reference

  @type child_inspect :: {String.t(), pid(), MingaEditor.Agent.Tasks.Subagent.identity()}
  @type presented :: {non_neg_integer(), boolean()}

  @arming_ms 300

  # A decision key answers with whatever the request's card offers on that key: `a` is "always for this session"
  # on a standard card and "always for this project" on a shell rule card, and `l` exists only on a rule card.
  @decisions %{
    tasks_approve: "y",
    tasks_approve_session: "a",
    tasks_approve_turn: "t",
    tasks_approve_rule: "l",
    tasks_deny: "n"
  }

  defguardp request_action?(command)
            when is_map_key(@decisions, command) or command == :tasks_show_diff

  # A click names the key its control shows.
  @click_commands %{
    "y" => :tasks_approve,
    "a" => :tasks_approve_session,
    "t" => :tasks_approve_turn,
    "l" => :tasks_approve_rule,
    "n" => :tasks_deny,
    "=" => :tasks_show_diff,
    "r" => :tasks_retry,
    "f" => :tasks_ask_fix,
    "o" => :tasks_output,
    "i" => :tasks_inspect,
    "x" => :tasks_stop,
    "↩" => :tasks_open,
    "c" => :tasks_new,
    "/" => :tasks_filter,
    "esc" => :tasks_clear_filter,
    "q" => :tasks_back
  }

  # Single letters that act; arming ignores them, never movement or esc.
  @letters [
    :tasks_approve,
    :tasks_approve_session,
    :tasks_approve_turn,
    :tasks_approve_rule,
    :tasks_deny,
    :tasks_show_diff,
    :tasks_new,
    :tasks_retry,
    :tasks_ask_fix,
    :tasks_output,
    :tasks_inspect,
    :tasks_stop,
    :tasks_open
  ]

  @doc "True while the tasks drawer is on screen and has the keyboard."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell |> TraditionalState.drawers() |> Drawers.focused?(:tasks)

  def focused?(%EditorState{}), do: false

  @doc """
  `SPC a l`: opens the drawer with the keyboard, or closes it when it already has the keyboard.

  A drawer on screen without the keyboard takes it back instead of closing.
  """
  @spec toggle(EditorState.t()) :: EditorState.t()
  def toggle(%EditorState{} = state) do
    if focused?(state), do: close(state), else: open(state)
  end

  @doc """
  Opens the drawer with the keyboard. A drawer that was not on screen opens on the first task that needs you, so its keys answer it at once; a drawer already on screen keeps its selection.
  """
  @spec open(EditorState.t()) :: EditorState.t()
  def open(%EditorState{} = state) do
    target_row =
      if Drawers.showing?(drawers(state), :tasks), do: nil, else: preferred_open_row(state)

    state
    |> leave_text_entry()
    |> update(fn shell ->
      shell = TraditionalState.open_tasks_drawer(shell)
      if target_row, do: TraditionalState.select_task_row(shell, target_row), else: shell
    end)
  end

  @doc "Opens the tasks drawer directly on the given task's output view when that task is followed."
  @spec open_task_output(EditorState.t(), pid(), String.t()) :: EditorState.t()
  def open_task_output(%EditorState{} = state, session, task_id)
      when is_pid(session) and is_binary(task_id) do
    case Tasks.fetch(state.agent_connection.tasks, session, task_id) do
      {:ok, %Entry{seq: seq} = entry} ->
        row = "t#{seq}"

        state
        |> leave_text_entry()
        |> resolve_output_refs(entry)
        |> update(fn shell ->
          shell
          |> TraditionalState.open_tasks_drawer()
          |> TraditionalState.select_task_row(row)
          |> TraditionalState.show_drawer_view({:output, row})
        end)

      :error ->
        state
    end
  end

  @doc "Keeps the row already shown when a background admission changes the task order."
  @spec keep_presented_selection(EditorState.t(), EditorState.t()) :: EditorState.t()
  def keep_presented_selection(
        %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = next,
        previous
      ) do
    drawer = drawers(previous)

    if Drawers.showing?(drawer, :tasks) do
      case selected(previous) do
        row when is_binary(row) and row != drawer.selected ->
          shell = TraditionalState.select_task_row(shell, row)
          %{next | shell_runtime: Runtime.install_traditional_state(next.shell_runtime, shell)}

        _remembered_or_empty ->
          next
      end
    else
      next
    end
  end

  def keep_presented_selection(next, _previous), do: next

  @doc """
  Opens the drawer on the task `session`, for a notification. Single-letter actions are ignored for the first 300 ms.
  """
  @spec open_on(EditorState.t(), pid()) :: EditorState.t()
  def open_on(%EditorState{} = state, session) when is_pid(session),
    do: open_armed(state, row_for(state.agent_connection.tasks, session))

  @doc """
  Opens the drawer directly on the diff preview for the exact approval `{session, offer}`.
  """
  @spec open_approval_diff(EditorState.t(), pid(), non_neg_integer()) :: EditorState.t()
  def open_approval_diff(%EditorState{} = state, session, offer)
      when is_pid(session) and is_integer(offer) and offer > 0 do
    row = row_for(state.agent_connection.tasks, session)

    case TasksDrawerBuilder.approval_for(state.agent_connection.tasks, row, offer) do
      %Entry{} ->
        state
        |> leave_text_entry()
        |> update(fn shell ->
          shell
          |> TraditionalState.open_tasks_drawer()
          |> TraditionalState.select_task_row(row)
          |> TraditionalState.filter_tasks("", row)
          |> TraditionalState.show_drawer_view({:diff, row, offer})
        end)

      nil ->
        state
    end
  end

  def open_approval_diff(%EditorState{} = state, _session, _offer), do: state

  @doc """
  Opens the drawer for a click on the "needs you" alert `alert`, on the task it was posted for, as `open_on/2` does.

  The click acts on nothing: the row shows the task as it is now, answered or not. An alert for a task Minga no longer follows opens the drawer on the first task that needs you.
  """
  @spec open_alert(EditorState.t(), <<_::128>>) :: EditorState.t()
  def open_alert(%EditorState{} = state, <<_::128>> = alert) do
    case Tasks.alerted_session(state.agent_connection.tasks, alert) do
      {:ok, session} -> open_on(state, session)
      :error -> open_armed(state, first_needs_you(state))
    end
  end

  @spec open_armed(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp open_armed(state, row) do
    state
    |> leave_text_entry()
    |> update(fn shell ->
      shell
      |> TraditionalState.open_tasks_drawer()
      |> TraditionalState.select_task_row(row)
      |> TraditionalState.filter_tasks("", row)
      |> TraditionalState.arm_drawer(now() + @arming_ms)
    end)
  end

  @doc "Closes the drawer; the drawer it replaced comes back, or the keyboard returns to the window."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{} = state) do
    update(state, fn shell ->
      offer = OutputDrawerWorkflow.offer_on_uncover(shell, :tasks)
      TraditionalState.close_tasks_drawer(shell, offer)
    end)
  end

  @doc "Remembers the start of a two-key binding (`]h`), or clears it with nil."
  @spec await_key(EditorState.t(), Minga.Keymap.Bindings.node_t() | nil) :: EditorState.t()
  def await_key(%EditorState{} = state, prefix),
    do: update(state, &TraditionalState.await_drawer_key(&1, prefix))

  @doc "The start of a two-key binding the drawer is waiting to finish, or nil."
  @spec awaited_key(EditorState.t()) :: Minga.Keymap.Bindings.node_t() | nil
  def awaited_key(%EditorState{} = state), do: drawers(state).prefix

  @doc "Selects a row by its identity without moving the keyboard."
  @spec select_row(EditorState.t(), String.t()) :: EditorState.t()
  def select_row(%EditorState{} = state, row_id) when is_binary(row_id),
    do: update(state, &TraditionalState.select_task_row(&1, row_id))

  @doc """
  Runs one drawer command from a key, on the selected row.

  What a command does depends on what the drawer shows: a pending stop takes only its answer, a diff answers its own request and scrolls, an output retries and scrolls, and the list does everything. While the drawer is arming, single letters are ignored.
  """
  @spec run(EditorState.t(), command(), presented()) :: EditorState.t()
  def run(state, command, presented \\ {0, false})

  def run(%EditorState{} = state, :tasks_act_menu, {offer, _visible?}),
    do: state |> refresh_view() |> open_act_menu(:selected, offer)

  def run(%EditorState{} = state, :tasks_clear_filter, offer) do
    case drawers(state) do
      %Drawers{view: :list, pending: nil, task_filter: query} when query != "" ->
        apply_filter(state, "")

      _other ->
        run(state, :tasks_back, offer)
    end
  end

  def run(%EditorState{} = state, command, offer) do
    if command in @letters and arming?(state) do
      state
    else
      state = state |> forget_vanished_stop() |> refresh_view()
      dispatch_key(state, drawers(state), command, target_row(state, command), offer)
    end
  end

  @spec dispatch_key(EditorState.t(), Drawers.t(), command(), String.t() | nil, presented()) ::
          EditorState.t()
  defp dispatch_key(
         state,
         %Drawers{pending: {:stop, row, target, offer}},
         :tasks_approve,
         _,
         {offer, true}
       ),
       do: state |> confirm_stop(nil) |> stop(row, target)

  defp dispatch_key(state, %Drawers{pending: {:stop, _, _, offer}}, :tasks_deny, _, {offer, _}),
    do: confirm_stop(state, nil)

  defp dispatch_key(state, %Drawers{pending: {:stop, _, _, _}}, command, _, _offer)
       when command != :tasks_back,
       do: state

  defp dispatch_key(state, %Drawers{view: {:diff, row, offer}}, command, _, {offer, true})
       when is_map_key(@decisions, command),
       do: act_on_approval(state, row, command, offer)

  defp dispatch_key(
         state,
         %Drawers{view: {:output, row}, offset: offset, reference: reference},
         command,
         _,
         {identity, _}
       )
       when command in [:tasks_open, :tasks_retry, :tasks_ask_fix] do
    output_action(state, row, {offset, reference}, command, identity)
  end

  defp dispatch_key(state, %Drawers{view: :list}, command, row, {offer, visible?})
       when request_action?(command),
       do:
         if(visible? or command == :tasks_show_diff,
           do: act_on_approval(state, row, command, offer),
           else: state
         )

  defp dispatch_key(state, drawer, command, row, {identity, _}) do
    if TaskOutput.output_offer?(identity) and
         command in [:tasks_open, :tasks_retry, :tasks_ask_fix],
       do: state,
       else: dispatch(state, drawer, command, row)
  end

  @doc """
  Applies a click from the drawer: `focus` (a click on empty space) gives the drawer the keyboard, `select` selects the row, a key the row shows runs its command on that row, and `q` steps back or closes. A click names the row it was on, so it acts on that task even if rows moved since the frame it saw.
  """
  @spec click(EditorState.t(), String.t(), String.t(), presented()) :: EditorState.t()
  def click(state, row, action, presented \\ {0, false})

  def click(
        %EditorState{
          shell_runtime: %{
            state: %{
              modal: {:prompt, _}
            }
          }
        } = state,
        _row,
        _action,
        _offer
      ),
      do: state

  def click(%EditorState{} = state, "", "focus", _offer), do: focus(state)

  def click(%EditorState{} = state, "", "empty:" <> id, _offer) do
    case drawers(state) do
      %Drawers{stack: [:tasks | _], view: :list, task_filter: "", pending: nil} ->
        if row_ids(state) == [] do
          command = Enum.find(TasksDrawerBuilder.empty_commands(), &(Atom.to_string(&1) == id))
          run_empty_action(command, state)
        else
          state
        end

      _changed ->
        state
    end
  end

  def click(%EditorState{} = state, "", "/", _offer) do
    if Drawers.showing?(drawers(state), :tasks) and not MingaEditor.PromptUI.open?(state),
      do: state |> focus() |> run(:tasks_filter),
      else: state
  end

  def click(%EditorState{} = state, "", "esc", _offer) do
    case drawers(state) do
      %Drawers{stack: [:tasks | _], view: :list, pending: nil, task_filter: query}
      when query != "" ->
        state |> focus() |> apply_filter("")

      _stale ->
        state
    end
  end

  def click(%EditorState{} = state, row, "select", _offer), do: select(state, row)

  def click(%EditorState{} = state, row, key, offer) when is_map_key(@click_commands, key) do
    click_command(state, row, Map.fetch!(@click_commands, key), offer)
  end

  def click(%EditorState{} = state, _row, _action, _offer), do: state

  @spec run_empty_action(atom() | nil, EditorState.t()) :: EditorState.t()
  defp run_empty_action(nil, state), do: state
  defp run_empty_action(:agent_new_task, state), do: state |> focus() |> new_task()

  defp run_empty_action(command, state),
    do: state |> focus() |> MingaEditor.Commands.execute(command) |> command_state()

  @spec click_command(EditorState.t(), String.t(), command(), presented()) ::
          EditorState.t()
  defp click_command(state, row, command, {identity, _})
       when command in [:tasks_open, :tasks_retry, :tasks_ask_fix] do
    case drawers(state) do
      %Drawers{stack: [:tasks | _], view: {:output, target}, offset: offset, reference: reference}
      when row == "" ->
        output_action(state, target, {offset, reference}, command, identity)

      %Drawers{view: {:output, _}} ->
        state

      _other ->
        if TaskOutput.output_offer?(identity),
          do: state,
          else: click_list_command(state, row, command)
    end
  end

  # A decision clicked in a diff answers the request that diff shows, only while the click's offer is still the
  # diff's and its question was fully on screen: the same gate as the key.
  defp click_command(state, "", command, {offer, true}) when is_map_key(@decisions, command) do
    state = state |> forget_vanished_stop() |> refresh_view()

    case drawers(state) do
      %Drawers{stack: [:tasks | _], view: {:diff, row, ^offer}, pending: nil} ->
        act_on_approval(state, row, command, offer)

      _changed ->
        state
    end
  end

  defp click_command(state, row, command, {offer, visible?}) when request_action?(command) do
    state = state |> forget_vanished_stop() |> refresh_view()
    drawer = drawers(state)

    if (visible? or command == :tasks_show_diff) and Drawers.showing?(drawer, :tasks) and
         drawer.view == :list and
         row in row_ids(state) and not stop_on_row?(drawer.pending, row) do
      act_on_approval(state, row, command, offer, select?: true)
    else
      state
    end
  end

  defp click_command(state, row, command, _offer), do: click_list_command(state, row, command)

  @spec click_list_command(EditorState.t(), String.t(), command()) :: EditorState.t()
  defp click_list_command(state, "", command) do
    state = state |> forget_vanished_stop() |> refresh_view()
    dispatch(state, drawers(state), command, nil)
  end

  defp click_list_command(state, row, command) do
    state = refresh_view(state)
    drawer = drawers(state)

    inspectable? =
      command != :tasks_inspect or (Drawers.showing?(drawer, :tasks) and drawer.view == :list)

    if inspectable? and row in row_ids(state) do
      state = state |> forget_vanished_stop() |> leave_other_stop(row) |> select(row)
      dispatch(state, drawers(state), command, row)
    else
      state
    end
  end

  @spec stop_on_row?(Drawers.pending_stop() | nil, String.t()) :: boolean()
  defp stop_on_row?({:stop, row, _target, _offer}, row), do: true
  defp stop_on_row?(_pending, _row), do: false

  @doc "Opens the offered task menu, or first reveals an approval on a collapsed row."
  @spec open_act_menu(EditorState.t(), String.t() | :selected, non_neg_integer()) ::
          EditorState.t()
  def open_act_menu(state, :selected, offer) do
    case selected(state) do
      nil -> state
      row -> open_act_menu(state, row, offer)
    end
  end

  def open_act_menu(%EditorState{shell_runtime: %{state: %{modal: {:prompt, _}}}} = state, _, _),
    do: state

  def open_act_menu(state, id, offer) do
    drawer = drawers(state)

    if Drawers.showing?(drawer, :tasks) and drawer.view == :list and is_nil(drawer.pending) do
      model = TasksDrawerBuilder.build_for_editor(state, false)

      case Enum.find(model.rows, &(&1.id == id)) do
        %{approval_offer: ^offer} = row -> open_row_offer(state, row, entry(state, id))
        _stale -> NoticeWorkflow.publish(state, "The agent changed. Open the act menu again.")
      end
    else
      state
    end
  end

  @spec open_row_offer(EditorState.t(), Minga.RenderModel.UI.TasksDrawer.Row.t(), Entry.t() | nil) ::
          EditorState.t()
  defp open_row_offer(state, %{approval_offer: 0} = row, %Entry{approval: %PendingApproval{}}),
    do: select(state, row.id)

  defp open_row_offer(state, %{detail: [request | _rest]} = row, %Entry{
         pid: pid,
         approval: %PendingApproval{
           approval: %{target: target, offer: approval_offer},
           offer: offer
         }
       })
       when request != "Open the agent to inspect its request." do
    {lead, trust} = ActMenuWorkflow.approval_choices(approval_offer, :task_approval)
    choices = [{"This agent", "=", "Show diff", "=", "", false, {:task, "="}} | trust]
    title = Enum.join(row.detail, " · ")

    menu =
      ActMenu.new(title, :minga, nil, {:task, row.id, {pid, target, offer}}, lead, choices)

    ActMenuWorkflow.replace(state, menu)
  end

  defp open_row_offer(state, row, _entry) do
    choices =
      Enum.map(row.actions, fn {key, label} ->
        {"This agent", key, label, key, "", key == "x", {:task, key}}
      end)

    lead = [{"This agent", "↩", "Open agent", "↩", "", false, {:task, "↩"}}]
    role = if row.state == :failed, do: :failure, else: :neutral
    offer = ActMenu.new(row.title, role, nil, {:task, row.id, nil}, lead, choices)
    ActMenuWorkflow.replace(state, offer)
  end

  @spec dispatch(EditorState.t(), Drawers.t(), command(), String.t() | nil) :: EditorState.t()
  defp dispatch(state, %Drawers{pending: {:stop, _, _, _}}, :tasks_back, _selected),
    do: confirm_stop(state, nil)

  defp dispatch(state, %Drawers{pending: {:stop, _, _, _}}, _command, _selected), do: state

  defp dispatch(state, %Drawers{view: view} = drawers, command, _selected)
       when view != :list and command in [:tasks_next, :tasks_prev],
       do:
         scroll(
           state,
           drawers,
           view_lines(state, view),
           if(command == :tasks_next, do: 1, else: -1)
         )

  defp dispatch(state, %Drawers{view: {:output, row}}, :tasks_back, _selected),
    do: state |> show(:list) |> select(row)

  defp dispatch(state, %Drawers{view: view}, :tasks_back, _selected) when view != :list,
    do: show(state, :list)

  defp dispatch(state, %Drawers{view: {:diff, _, _} = view, offset: offset}, command, _selected)
       when command in [:tasks_next_change, :tasks_prev_change],
       do: jump_change(state, view_lines(state, view), offset, command)

  defp dispatch(
         state,
         %Drawers{view: {:output, row}, offset: offset, reference: reference},
         command,
         _selected
       )
       when command in [:tasks_next_reference, :tasks_prev_reference] do
    case entry(state, row) do
      %Entry{} = entry ->
        direction = if command == :tasks_next_reference, do: :next, else: :previous

        case TaskOutput.jump(output_rows(state, entry), {offset, reference}, direction) do
          {target, ordinal} -> update(state, &TraditionalState.scroll_drawer(&1, target, ordinal))
          nil -> state
        end

      nil ->
        state
    end
  end

  defp dispatch(state, %Drawers{view: view}, _command, _selected) when view != :list, do: state

  defp dispatch(state, %Drawers{}, :tasks_filter, _selected),
    do:
      MingaEditor.PromptUI.open(state, MingaEditor.UI.Prompt.TasksFilter,
        default: drawers(state).task_filter
      )

  defp dispatch(state, %Drawers{} = drawers, :tasks_open, nil) do
    if drawers.task_filter == "" and row_ids(state) == [],
      do: empty_step(state, drawers, :tasks_open),
      else: state
  end

  defp dispatch(state, %Drawers{}, :tasks_open, row), do: open_row(state, row)

  defp dispatch(state, %Drawers{} = drawers, command, _selected)
       when command in [:tasks_next, :tasks_prev] do
    case row_ids(state) do
      [] when drawers.task_filter == "" -> empty_step(state, drawers, command)
      [] -> state
      _ids -> move(state, if(command == :tasks_next, do: 1, else: -1))
    end
  end

  defp dispatch(state, %Drawers{}, :tasks_back, _selected), do: close(state)
  defp dispatch(state, %Drawers{}, :tasks_new, _selected), do: new_task(state)

  defp dispatch(state, %Drawers{}, :tasks_output, row),
    do: show_if_task(state, row, {:output, row})

  defp dispatch(state, %Drawers{}, :tasks_retry, row), do: retry(state, row)
  defp dispatch(state, %Drawers{}, :tasks_stop, row), do: ask_stop(state, row)
  defp dispatch(state, %Drawers{}, :tasks_inspect, row), do: inspect_row(state, row)
  defp dispatch(state, %Drawers{}, _change, _row), do: state

  # A drawer with no tasks shows its empty state: j/k move between its next steps and ↩ runs the selected one.
  @spec empty_step(EditorState.t(), Drawers.t(), :tasks_next | :tasks_prev | :tasks_open) ::
          EditorState.t()
  defp empty_step(state, %Drawers{empty_selected: index}, :tasks_open),
    do: run_empty_action(Enum.at(TasksDrawerBuilder.empty_commands(), index), state)

  defp empty_step(state, %Drawers{empty_selected: index}, command) do
    delta = if command == :tasks_next, do: 1, else: -1
    target = clamp(index + delta, length(TasksDrawerBuilder.empty_commands()))
    update(state, &TraditionalState.select_drawer_empty_action(&1, target))
  end

  @spec command_state(EditorState.t() | {EditorState.t(), term()}) :: EditorState.t()
  defp command_state({%EditorState{} = state, _follow_up}), do: state
  defp command_state(%EditorState{} = state), do: state

  @doc "Moves the selection `delta` rows down (positive) or up (negative), stopping at the ends."
  @spec move(EditorState.t(), integer()) :: EditorState.t()
  def move(%EditorState{} = state, delta) when is_integer(delta) do
    ids = row_ids(state)
    current = selected(state)
    index = Enum.find_index(ids, &(&1 == current)) || 0
    target = Enum.at(ids, clamp(index + delta, length(ids)))
    update(state, &TraditionalState.select_task_row(&1, target))
  end

  @doc "Gives the keyboard back to the window in front; the drawer stays on screen. For a conversation another surface brought forward."
  @spec release(EditorState.t()) :: EditorState.t()
  def release(%EditorState{} = state), do: update(state, &TraditionalState.blur_drawer/1)

  @doc "Gives the drawer the keyboard without changing its selection, for a click on its empty space."
  @spec focus(EditorState.t()) :: EditorState.t()
  def focus(%EditorState{} = state) do
    if Drawers.showing?(drawers(state), :tasks),
      do: state |> leave_text_entry() |> update(&TraditionalState.focus_drawer/1),
      else: state
  end

  @doc "Selects a row by its identity and gives the drawer the keyboard, for a click."
  @spec select(EditorState.t(), String.t()) :: EditorState.t()
  def select(%EditorState{} = state, row_id) when is_binary(row_id) do
    if row_id in row_ids(state) do
      state
      |> leave_text_entry()
      |> update(fn shell ->
        shell |> TraditionalState.focus_drawer() |> TraditionalState.select_task_row(row_id)
      end)
    else
      state
    end
  end

  @spec act_on_approval(
          EditorState.t(),
          String.t() | nil,
          command(),
          non_neg_integer(),
          keyword()
        ) ::
          EditorState.t()
  defp act_on_approval(state, row, command, offer, opts \\ []) do
    case TasksDrawerBuilder.approval_for(state.agent_connection.tasks, row, offer) do
      %Entry{} = entry ->
        state = if opts[:select?], do: state |> leave_other_stop(row) |> select(row), else: state
        perform_approval_action(state, entry, row, command, offer)

      nil ->
        state
    end
  end

  @spec perform_approval_action(EditorState.t(), Entry.t(), String.t(), command(), pos_integer()) ::
          EditorState.t()
  defp perform_approval_action(state, _entry, row, :tasks_show_diff, offer),
    do: show(state, {:diff, row, offer})

  defp perform_approval_action(
         state,
         %Entry{pid: pid, approval: %{approval: %{target: target, offer: offer}}},
         _,
         command,
         _
       ) do
    case Offer.decision_for_key(offer, Map.fetch!(@decisions, command)) do
      nil ->
        state

      decision ->
        state
        |> TaskWorkflow.answer_presented(pid, target, decision)
        |> refresh_view()
    end
  end

  # Reconcile against what the builder presents, without carrying input
  # identity over from an invalidated diff.
  @spec refresh_view(EditorState.t()) :: EditorState.t()
  defp refresh_view(state) do
    view = drawers(state).view

    case TasksDrawerBuilder.current_view(state.agent_connection.tasks, view) do
      ^view -> state
      current -> show(state, current)
    end
  end

  @doc "Refreshes `file:line` references asynchronously when a task's output changes while its output view is open."
  @spec task_changed(EditorState.t(), Tasks.t(), pid()) :: EditorState.t()
  def task_changed(%EditorState{} = state, %Tasks{} = _before, session) when is_pid(session) do
    drawer = drawers(state)

    if Drawers.showing?(drawer, :tasks) do
      maybe_refresh_open_output(state, drawer.view, session)
    end

    state
  end

  @spec maybe_refresh_open_output(EditorState.t(), Drawers.view(), pid()) :: :ok
  defp maybe_refresh_open_output(state, {:output, row}, session) do
    case entry(state, row) do
      %Entry{pid: ^session} = entry ->
        start_output_ref_refresh(entry, Map.get(state.conversations, entry.task_id))

      _other ->
        :ok
    end
  end

  defp maybe_refresh_open_output(_state, _view, _session), do: :ok

  @spec start_output_ref_refresh(Entry.t(), MingaEditor.State.Conversation.t() | nil) :: :ok
  defp start_output_ref_refresh(entry, conversation) do
    if needs_output_ref_refresh?(entry, conversation) do
      editor = self()

      Task.start(fn ->
        resolved = TaskOutput.resolve_refs(entry, conversation)
        send(editor, {:task_output_refs_resolved, entry.pid, entry.task_id, resolved})
      end)
    end

    :ok
  end

  @doc "Stores asynchronously resolved `file:line` references only when the task output evidence key still matches."
  @spec apply_output_refs(EditorState.t(), pid(), String.t() | nil, Entry.output_refs()) ::
          EditorState.t()
  def apply_output_refs(%EditorState{} = state, pid, task_id, {key, _refs} = resolved)
      when is_pid(pid) do
    case Tasks.fetch(state.agent_connection.tasks, pid) do
      {:ok, %Entry{task_id: ^task_id} = entry} ->
        conversation = Map.get(state.conversations, task_id)

        if TaskOutput.evidence_key(entry, conversation) == key do
          EditorState.put_task_output_refs(state, pid, task_id, resolved)
        else
          state
        end

      _stale_or_missing ->
        state
    end
  end

  @spec needs_output_ref_refresh?(Entry.t(), MingaEditor.State.Conversation.t() | nil) ::
          boolean()
  defp needs_output_ref_refresh?(%Entry{output_refs: {existing_key, _}} = entry, conversation) do
    TaskOutput.evidence_key(entry, conversation) != existing_key
  end

  defp needs_output_ref_refresh?(%Entry{task_id: task_id}, conversation)
       when is_binary(task_id) do
    not is_nil(conversation)
  end

  defp needs_output_ref_refresh?(%Entry{}, _conversation), do: false

  @spec show_if_task(EditorState.t(), String.t() | nil, Drawers.view()) :: EditorState.t()
  defp show_if_task(state, row, {:output, _row} = view) do
    case entry(state, row) do
      %Entry{} = entry ->
        state
        |> resolve_output_refs(entry)
        |> show(view)

      nil ->
        state
    end
  end

  @spec resolve_output_refs(EditorState.t(), Entry.t()) :: EditorState.t()
  defp resolve_output_refs(state, %Entry{} = entry) do
    conversation = Map.get(state.conversations, entry.task_id)
    resolved = TaskOutput.resolve_refs(entry, conversation)
    EditorState.put_task_output_refs(state, entry.pid, entry.task_id, resolved)
  end

  @spec show(EditorState.t(), Drawers.view()) :: EditorState.t()
  defp show(state, view), do: update(state, &TraditionalState.show_drawer_view(&1, view))

  # The offset stays on a line of the view, so moving back answers at once and ↩ reads the lines on screen.
  @spec scroll(EditorState.t(), Drawers.t(), [String.t()], integer()) :: EditorState.t()
  defp scroll(state, %Drawers{offset: offset}, lines, delta) do
    target = (offset + delta) |> min(max(length(lines) - 1, 0)) |> max(0)
    update(state, &TraditionalState.scroll_drawer(&1, target))
  end

  @spec view_lines(EditorState.t(), Drawers.view()) :: [String.t()]
  defp view_lines(state, {:diff, row, offer}) do
    state.agent_connection.tasks
    |> TasksDrawerBuilder.approval_for(row, offer)
    |> TasksDrawerBuilder.diff_lines()
  end

  defp view_lines(state, {:output, row}),
    do: Enum.map(output_rows(state, entry(state, row)), &elem(&1, 0))

  @spec output_rows(EditorState.t(), Entry.t()) :: [TaskOutput.row()]
  defp output_rows(state, entry),
    do:
      TaskOutput.rows(
        entry,
        Map.get(state.conversations, entry.task_id),
        TaskOutput.width(state.frontend)
      )

  # ]h and [h step between runs of added or removed lines.
  @spec jump_change(EditorState.t(), [String.t()], non_neg_integer(), command()) ::
          EditorState.t()
  defp jump_change(state, lines, offset, command) do
    starts = change_starts(lines)

    target =
      case command do
        :tasks_next_change -> Enum.find(starts, &(&1 > offset))
        :tasks_prev_change -> starts |> Enum.filter(&(&1 < offset)) |> List.last()
      end

    if target, do: update(state, &TraditionalState.scroll_drawer(&1, target)), else: state
  end

  @spec output_action(
          EditorState.t(),
          String.t(),
          TaskOutput.position(),
          command(),
          non_neg_integer()
        ) :: EditorState.t()
  defp output_action(state, row, position, command, identity) do
    case entry(state, row) do
      %Entry{} = entry ->
        offer =
          TaskOutput.offer(
            entry,
            position,
            Map.get(state.conversations, entry.task_id),
            output_rows(state, entry),
            retry_action(state, entry)
          )

        if offer.identity == identity,
          do: perform_output_action(state, entry, row, command, offer),
          else: state

      nil ->
        state
    end
  end

  @spec perform_output_action(
          EditorState.t(),
          Entry.t(),
          String.t(),
          command(),
          TaskOutput.offer()
        ) :: EditorState.t()
  defp perform_output_action(state, _entry, _row, :tasks_retry, %{retry: nil}), do: state

  defp perform_output_action(state, entry, row, :tasks_retry, %{retry: action}),
    do: state |> show(:list) |> select(row) |> retry_entry(entry, action)

  defp perform_output_action(state, entry, _row, :tasks_open, %{
         location: {_, path, line, source} = location
       }) do
    if TaskOutput.valid_location?(entry, Map.get(state.conversations, entry.task_id), location) do
      open_output_location(state, path, line, source)
    else
      NoticeWorkflow.publish(state, "Location target changed")
    end
  end

  defp perform_output_action(state, entry, _row, :tasks_ask_fix, %{ask?: true}) do
    opened = MingaEditor.Commands.Agent.open_session(state, entry.task_id)

    if Conversations.focused_id(opened) == entry.task_id do
      alias MingaEditor.Agent.{DraftWorkflow, PromptBuffer}
      alias MingaEditor.Shell.Traditional.Workflow

      ui = PromptBuffer.ensure(opened.workspace.agent_ui)

      text =
        "\n\nPlease fix the failed task: #{Entry.title(entry)}\n\n" <>
          TaskOutput.text(entry) <> "\n\n"

      ui = PromptBuffer.insert_char(ui, text)

      opened
      |> close()
      |> update(&TraditionalState.blur_drawer/1)
      |> Workflow.install_agent_ui(ui)
      |> DraftWorkflow.edited(ui.panel.prompt_buffer)
      |> MingaEditor.Commands.Agent.scope_focus_input()
    else
      NoticeWorkflow.publish(state, "Cannot open this agent's view to draft a fix")
    end
  end

  defp perform_output_action(state, _entry, _row, _command, _offer), do: state

  @spec open_output_location(EditorState.t(), String.t(), pos_integer(), String.t()) ::
          EditorState.t()
  defp open_output_location(state, path, line, source) do
    case MingaEditor.LspLocationNavigation.jump(
           state,
           path,
           {line - 1, 0},
           {:matching_line, source}
         ) do
      {:ok, opened} ->
        close(opened)

      {:error, reason, unchanged} ->
        NoticeWorkflow.publish(
          unchanged,
          MingaEditor.LspLocationNavigation.failure_message(reason)
        )
    end
  end

  # ── Task actions ─────────────────────────────────────────────────────────

  @doc "Opens the \"New task ›\" prompt over the drawer, so the new task appears selected when it starts."
  @spec new_task(EditorState.t()) :: EditorState.t()
  def new_task(%EditorState{} = state) do
    context = MingaEditor.UI.Prompt.NewTask.context(state)
    state = if focused?(state), do: state, else: open(state)

    state
    |> Arrival.cancel_child_inspect()
    |> MingaEditor.UI.Prompt.NewTask.open(context)
  end

  @doc "Returns focus and Visual selection to the exact invoking source when New Task is canceled."
  @spec cancel_new_task(EditorState.t(), tuple()) :: EditorState.t()
  def cancel_new_task(state, {window, buffer, mode, mode_state, input_focused, drawer, focused?}) do
    state = if drawer == :tasks, do: state, else: close(state)
    state = if focused?, do: state, else: update(state, &TraditionalState.blur_drawer/1)

    case state.workspace do
      %{windows: %{active: ^window}, buffers: %{active: ^buffer}} ->
        if input_focused do
          MingaEditor.Commands.Agent.scope_focus_input(state)
        else
          %{
            state
            | workspace:
                MingaEditor.Session.State.transition_mode(state.workspace, mode, mode_state)
          }
        end

      _changed ->
        state
    end
  end

  @doc "Commits a query from the shared text prompt, preserving an admitted visible row."
  @spec apply_filter(EditorState.t(), String.t()) :: EditorState.t()
  def apply_filter(%EditorState{} = state, query) do
    query = String.trim(query)

    nodes =
      TasksDrawerBuilder.visible_nodes(
        MingaEditor.Agent.WorkspaceStatus.tasks_for_drawer(state),
        query
      )

    row = TasksDrawerBuilder.selected_id(nodes, selected(state) || drawers(state).selected)
    update(state, &TraditionalState.filter_tasks(&1, query, row))
  end

  @spec retry(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp retry(state, row) do
    case entry(state, row) do
      %Entry{pid: pid} when node(pid) != node() ->
        NoticeWorkflow.publish(state, "Retry a remote agent from its own view")

      %Entry{} = entry ->
        retry_entry(state, entry, retry_action(state, entry))

      nil ->
        state
    end
  end

  @spec retry_action(EditorState.t(), Entry.t()) :: Entry.retry_action() | nil
  defp retry_action(state, entry),
    do: Entry.retry_action(entry, SessionFollowUp.retryable_attached_tasks(state))

  @spec retry_entry(EditorState.t(), Entry.t(), Entry.retry_action() | nil) :: EditorState.t()
  defp retry_entry(state, %Entry{pid: pid, task_id: task}, :retry_start) do
    case SessionFollowUp.retry_attached_task(state, pid, task) do
      {:handled, retried} -> retried
      :unrelated -> state
    end
  end

  defp retry_entry(state, %Entry{pid: pid}, {:retry_waiting, target}) do
    result =
      with :ok <- Session.stop_turn(pid, target) do
        Session.continue_stopped(pid, target)
      end

    continued(state, result)
  catch
    :exit, _reason -> NoticeWorkflow.publish(state, "That agent's session is not running")
  end

  defp retry_entry(state, %Entry{pid: pid}, {:continue, target}) do
    continued(state, Session.continue_stopped(pid, target))
  catch
    :exit, _reason -> NoticeWorkflow.publish(state, "That agent's session is not running")
  end

  defp retry_entry(state, _entry, nil), do: state

  @spec continued(EditorState.t(), :ok | {:error, term()}) :: EditorState.t()
  defp continued(state, :ok), do: state

  defp continued(state, {:error, reason}),
    do: NoticeWorkflow.publish(state, "Could not retry the agent: #{ErrorWords.describe(reason)}")

  @spec ask_stop(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp ask_stop(state, row) do
    case TasksDrawerBuilder.job_for(state.agent_connection.tasks, row) do
      {session, job} -> stop_job(state, session, job)
      nil -> ask_stop_task(state, row)
    end
  end

  # A shell job or service stops at once: its session sends TERM to its process group, then KILL a second later.
  # The task itself keeps working.
  @spec stop_job(EditorState.t(), pid(), MingaAgent.Session.JobLedger.Record.t()) ::
          EditorState.t()
  defp stop_job(state, session, job) do
    label = if job.name, do: "service #{job.name}", else: job.id

    case Session.cancel_job(session, job.id) do
      :ok ->
        NoticeWorkflow.publish(state, "Stopped #{label}")

      {:error, _ended} ->
        NoticeWorkflow.publish(state, "#{String.capitalize(label)} already ended")
    end
  catch
    :exit, _reason -> NoticeWorkflow.publish(state, "That agent's session is not running")
  end

  @spec ask_stop_task(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp ask_stop_task(state, row) do
    case entry(state, row) do
      %Entry{stop_target: {_session_id, _request_id} = target} ->
        confirm_stop(state, {row, target})

      %Entry{} ->
        NoticeWorkflow.publish(state, "This agent is not running")

      nil ->
        state
    end
  end

  @spec confirm_stop(EditorState.t(), {String.t(), {String.t(), String.t()}} | nil) ::
          EditorState.t()
  defp confirm_stop(state, row), do: update(state, &TraditionalState.confirm_drawer_stop(&1, row))

  # The stop names the exact turn the task showed when you pressed x, so a turn that ended since is left alone. The
  # conversation in front stops through its own path, which keeps the draft; another task's queued input goes back
  # into that task's draft.
  @spec stop(EditorState.t(), String.t(), {String.t(), String.t()}) :: EditorState.t()
  defp stop(state, row, target) do
    case entry(state, row) do
      %Entry{pid: pid} when node(pid) == node() ->
        if MingaEditor.State.Conversations.session(state) == pid,
          do: MingaEditor.Commands.Agent.stop_displayed_turn(state, target),
          else: stopped(state, Session.stop_turn(pid, target))

      %Entry{parent: parent, spawn: %{child_id: child_id}}
      when is_pid(parent) and node(parent) == node() and is_binary(child_id) ->
        case Session.stop_child(parent, child_id) do
          :ok -> NoticeWorkflow.publish(state, "Stopping #{child_id}...")
          {:error, _other} -> NoticeWorkflow.publish(state, "That agent is no longer running")
        end

      %Entry{} ->
        NoticeWorkflow.publish(state, "Stop a remote agent from its own view")

      nil ->
        state
    end
  catch
    :exit, _reason -> NoticeWorkflow.publish(state, "That agent's session is not running")
  end

  # The session keeps queued input across a stop and sends it after the next turn.
  @spec stopped(
          EditorState.t(),
          :ok | {:error, :stale_turn | :stop_unconfirmed | :effect_reconciliation_failed}
        ) :: EditorState.t()
  defp stopped(state, :ok),
    do: NoticeWorkflow.publish(state, "Stopped. Queued messages stay queued.")

  defp stopped(state, {:error, :stale_turn}),
    do: NoticeWorkflow.publish(state, "That agent is no longer running")

  defp stopped(state, {:error, reason}),
    do: NoticeWorkflow.publish(state, ErrorWords.describe(reason))

  @spec open_row(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp open_row(state, "failed-conversation:" <> id = row) do
    if row in TasksDrawerBuilder.row_ids(
         MingaEditor.Agent.WorkspaceStatus.tasks_for_drawer(state)
       ) do
      state
      |> close()
      |> update(&TraditionalState.blur_drawer/1)
      |> MingaEditor.Commands.Agent.open_session(id)
    else
      state
    end
  end

  defp open_row(state, row) do
    case TasksDrawerBuilder.owner_for(state.agent_connection.tasks, row) do
      # A child agent's row opens its full conversation; its parent reviews the changes.
      %Entry{spawn: %{child_id: child}} = entry when is_binary(child) ->
        open_conversation(state, entry)

      %Entry{} = entry ->
        if Entry.state(entry) == :done and entry == entry(state, row),
          do: review(state, entry),
          else: open_conversation(state, entry)

      nil ->
        state
    end
  end

  @spec inspect_row(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp inspect_row(state, row) do
    case TasksDrawerBuilder.inspect_target(state.agent_connection.tasks, row) do
      %Entry{} = entry -> open_conversation(state, entry)
      {session, child} -> inspect_child(state, {row, session, child})
      nil -> state
    end
  end

  @spec inspect_child(EditorState.t(), child_inspect()) :: EditorState.t()
  defp inspect_child(state, {_row, session, {id, _child}} = target) do
    case Conversations.fetch(state, id) do
      {:ok, %{session: ^session}} ->
        next = state |> Conversations.open_in_split(id) |> focus()

        case Arrival.defer_child_inspect(next, target) do
          {:ok, waiting} -> waiting
          :not_waiting -> finish_child_inspect(next, target, :ready)
        end

      _unavailable ->
        child_parent_unavailable(state)
    end
  end

  @doc "Completes the selected row's Inspect only while the same drawer action still owns focus."
  @spec finish_child_inspect(EditorState.t(), child_inspect(), :ready | :unavailable) ::
          EditorState.t()
  def finish_child_inspect(%EditorState{} = state, {row, session, child}, outcome) do
    with %Drawers{selected: ^row, view: :list, pending: nil} <- drawers(state),
         {^session, ^child} <-
           TasksDrawerBuilder.inspect_target(state.agent_connection.tasks, row) do
      case FocusOwner.derive(state) do
        %{surface: :tasks} -> open_selected_child(state, child, outcome)
        _elsewhere -> state
      end
    else
      _stale -> state
    end
  end

  @spec open_selected_child(
          EditorState.t(),
          MingaEditor.Agent.Tasks.Subagent.identity(),
          :ready | :unavailable
        ) :: EditorState.t()
  defp open_selected_child(state, child, :ready) do
    case SubagentPeekWorkflow.inspect_current(state, child) do
      {:ok, opened} -> opened |> close() |> update(&TraditionalState.blur_drawer/1)
      {:error, :unavailable} -> child_parent_unavailable(state)
    end
  end

  defp open_selected_child(state, _child, :unavailable), do: child_parent_unavailable(state)

  @spec child_parent_unavailable(EditorState.t()) :: EditorState.t()
  defp child_parent_unavailable(state),
    do:
      NoticeWorkflow.publish(
        state,
        "Cannot open this subagent's parent agent in this window"
      )

  @doc "Opens the exact task's conversation workspace and reviews its changes."
  @spec review(EditorState.t(), Entry.t()) :: EditorState.t()
  def review(%EditorState{} = state, %Entry{pid: pid, task_id: task} = entry) do
    if Conversations.id_for_session(state, pid) do
      focused = open_conversation(state, entry)

      case focused.workspace.agent_ui.connection do
        %{target: %{session: ^pid, session_id: ^task}} when is_binary(task) ->
          TaskReviewWorkflow.open(focused)

        _unavailable ->
          NoticeWorkflow.publish(focused, "That agent's review is not connected")
      end
    else
      NoticeWorkflow.publish(state, "That agent has no review in this window")
    end
  end

  @doc "Closes the drawer and opens the task's exact conversation split."
  @spec open_conversation(EditorState.t(), Entry.t()) :: EditorState.t()
  def open_conversation(%EditorState{} = state, %Entry{pid: pid, task_id: task} = entry) do
    case Conversations.fetch(state, task) do
      {:ok, %{session: session, remote_session: remote}}
      when session == pid or (is_nil(remote) and is_pid(pid) and node(pid) == node()) ->
        state
        |> close()
        |> update(&TraditionalState.blur_drawer/1)
        |> MingaEditor.Commands.Agent.open_session(task)
        |> focus_question(entry)

      :error when is_binary(task) and is_pid(pid) and node(pid) == node() ->
        state |> close() |> MingaEditor.Commands.Agent.open_session(task) |> focus_question(entry)

      _unavailable ->
        NoticeWorkflow.publish(state, "That agent's view is unavailable")
    end
  end

  @spec focus_question(EditorState.t(), Entry.t()) :: EditorState.t()
  defp focus_question(state, %Entry{task_id: task, question: {_, _}}) do
    if Conversations.focused_id(state) == task,
      do: MingaEditor.Commands.Agent.scope_unfocus_input(state),
      else: state
  end

  defp focus_question(state, _entry), do: state

  # ── Helpers ──────────────────────────────────────────────────────────────

  @doc "Where each run of added or removed lines begins in a diff, for `]h` and `[h`."
  @spec change_starts([String.t()]) :: [non_neg_integer()]
  def change_starts(lines) do
    lines
    |> Enum.with_index()
    |> Enum.chunk_by(fn {line, _index} -> changed?(line) end)
    |> Enum.flat_map(fn
      [{line, index} | _run] -> if changed?(line), do: [index], else: []
    end)
  end

  @spec changed?(String.t()) :: boolean()
  defp changed?(line), do: String.starts_with?(line, ["+", "-"])

  # A filter may hide a still-live row, in which case the builder highlights the first match.
  # If the exact row identity vanished or was rebound, never activate another task implicitly.
  # Movement, closing and starting a task need no row.
  @spec target_row(EditorState.t(), command()) :: String.t() | nil
  defp target_row(state, command)
       when command in [
              :tasks_next,
              :tasks_prev,
              :tasks_back,
              :tasks_new,
              :tasks_filter,
              :tasks_clear_filter
            ],
       do: selected(state)

  defp target_row(state, _command) do
    ids = row_ids(state)
    drawer = drawers(state)

    case drawer.selected do
      nil ->
        List.first(ids)

      row ->
        cond do
          row in ids ->
            row

          ids != [] and drawer.task_filter != "" and
              row in TasksDrawerBuilder.row_ids(
                MingaEditor.Agent.WorkspaceStatus.tasks_for_drawer(state)
              ) ->
            List.first(ids)

          true ->
            nil
        end
    end
  end

  # A stop question about a row that is gone is dropped, so the drawer never waits on a question it no longer shows.
  @spec forget_vanished_stop(EditorState.t()) :: EditorState.t()
  defp forget_vanished_stop(state) do
    case drawers(state).pending do
      {:stop, row, _target, _offer} ->
        if row in row_ids(state), do: state, else: confirm_stop(state, nil)

      nil ->
        state
    end
  end

  # A click on another row leaves the stop question unanswered; it never confirms it.
  @spec leave_other_stop(EditorState.t(), String.t()) :: EditorState.t()
  defp leave_other_stop(state, row_id) do
    case drawers(state).pending do
      {:stop, ^row_id, _target, _offer} -> state
      {:stop, _other, _target, _offer} -> confirm_stop(state, nil)
      nil -> state
    end
  end

  # The drawer takes keys only in Normal state, so it leaves the composer, Insert and Visual first.
  @spec leave_text_entry(EditorState.t()) :: EditorState.t()
  defp leave_text_entry(
         %EditorState{workspace: %{agent_ui: %{panel: %{input_focused: true}}}} = state
       ) do
    state
    |> MingaEditor.CompletionHandling.dismiss()
    |> MingaEditor.Commands.Agent.scope_unfocus_input()
  end

  defp leave_text_entry(%EditorState{workspace: %{editing: %{mode: mode}}} = state)
       when mode in [:insert, :replace, :visual] do
    state = MingaEditor.CompletionHandling.dismiss(state)

    %{
      state
      | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)
    }
  end

  defp leave_text_entry(state), do: MingaEditor.CompletionHandling.dismiss(state)

  @spec row_ids(EditorState.t()) :: [String.t()]
  defp row_ids(state) do
    MingaEditor.Agent.WorkspaceStatus.tasks_for_drawer(state)
    |> TasksDrawerBuilder.visible_nodes(drawers(state).task_filter)
    |> Enum.map(&TasksDrawerBuilder.row_id/1)
  end

  @spec preferred_open_row(EditorState.t()) :: String.t() | nil
  defp preferred_open_row(state) do
    first_needs_you(state) || focused_task_row(state) || first_working_row(state)
  end

  @spec first_needs_you(EditorState.t()) :: String.t() | nil
  defp first_needs_you(state) do
    MingaEditor.Agent.WorkspaceStatus.tasks_for_drawer(state)
    |> Tasks.tree()
    |> Enum.find_value(fn node ->
      if MingaEditor.Agent.WorkspaceStatus.attention_node?(state, node),
        do: TasksDrawerBuilder.row_id(node)
    end)
  end

  @spec focused_task_row(EditorState.t()) :: String.t() | nil
  defp focused_task_row(state) do
    case MingaEditor.State.Conversations.focused_id(state) do
      id when is_binary(id) ->
        MingaEditor.Agent.WorkspaceStatus.tasks_for_drawer(state)
        |> Tasks.tree()
        |> Enum.find_value(fn
          %{depth: 0, item: %Entry{task_id: ^id}} = node -> TasksDrawerBuilder.row_id(node)
          _other -> nil
        end)

      nil ->
        nil
    end
  end

  @spec first_working_row(EditorState.t()) :: String.t() | nil
  defp first_working_row(state) do
    MingaEditor.Agent.WorkspaceStatus.tasks_for_drawer(state)
    |> Tasks.tree()
    |> Enum.find_value(fn
      %{depth: 0, item: %Entry{} = entry} = node ->
        if Entry.state(entry) == :working, do: TasksDrawerBuilder.row_id(node)

      %{depth: 0, item: %MingaEditor.Agent.Tasks.Starting{} = start} = node ->
        if MingaEditor.Agent.Tasks.Starting.state(start) == :working,
          do: TasksDrawerBuilder.row_id(node)

      _other ->
        nil
    end)
  end

  @spec entry(EditorState.t(), String.t() | nil) :: Entry.t() | nil
  defp entry(state, row), do: TasksDrawerBuilder.entry_for(state.agent_connection.tasks, row)

  @spec row_for(Tasks.t(), pid()) :: String.t() | nil
  defp row_for(tasks, session) do
    case Tasks.fetch(tasks, session) do
      {:ok, %Entry{seq: seq}} -> "t#{seq}"
      :error -> nil
    end
  end

  @spec selected(EditorState.t()) :: String.t() | nil
  defp selected(state) do
    TasksDrawerBuilder.selected_id(
      TasksDrawerBuilder.visible_nodes(
        MingaEditor.Agent.WorkspaceStatus.tasks_for_drawer(state),
        drawers(state).task_filter
      ),
      drawers(state).selected
    )
  end

  @spec arming?(EditorState.t()) :: boolean()
  defp arming?(state), do: state |> drawers() |> Drawers.arming?(now())

  @spec drawers(EditorState.t()) :: Drawers.t()
  defp drawers(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.drawers(shell)

  defp drawers(%EditorState{}), do: %Drawers{}

  @spec clamp(integer(), non_neg_integer()) :: non_neg_integer()
  defp clamp(_index, 0), do: 0
  defp clamp(index, count), do: index |> max(0) |> min(count - 1)

  # The terminal reserves the drawer's rows, so a change in what is on screen changes the layout.
  @spec update(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  defp update(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state,
         fun
       ) do
    state = Arrival.cancel_child_inspect(state)

    %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, fun.(shell))}
    |> MingaEditor.Layout.invalidate()
  end

  defp update(%EditorState{} = state, _fun), do: state

  @spec now() :: integer()
  defp now, do: System.os_time(:millisecond)
end
