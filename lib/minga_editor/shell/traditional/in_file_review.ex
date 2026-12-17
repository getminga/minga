defmodule MingaEditor.Shell.Traditional.InFileReview do
  @moduledoc "Applies exact file review decisions and orders dependent Vim input across asynchronous requests."

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Core.Plural
  alias Minga.Keymap
  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Scope
  alias MingaEditor.FocusOwner
  alias MingaEditor.HighlightSync
  alias MingaEditor.Input.ClipboardPaste
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.Router
  alias MingaEditor.Input.Target
  alias MingaEditor.KeyDispatch
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.BlockedReviewWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.VimState
  alias MingaEditor.VimState.PendingKeep

  @normal_prefixes Keymap.NormalPrefixes.trie()
  @normal_defaults Keymap.Defaults.normal_bindings()

  @cmd 0x08
  @ctrl 0x02

  @blocker_reject_timeout 5_000

  @doc "The key that reaches a file review command from the active editing model."
  @spec source_key(State.t(), atom()) :: String.t()
  def source_key(state, command) do
    model = Minga.Editing.binding_state(state)
    editor_state = if model == :cua, do: :cua, else: :normal
    context = [keymap_server: state.interaction.keymap_server]

    Scope.single_key_bindings(:editor, editor_state, context)
    |> Enum.filter(fn {key, bound} ->
      bound == command and reachable_editor_key?(state, model, key)
    end)
    |> Enum.min_by(&editor_key_rank(elem(&1, 0)), fn -> nil end)
    |> case do
      {key, _} -> format_editor_key(key)
      nil -> leader_or_vim_key(state, model, command)
    end
  end

  @spec reachable_editor_key?(State.t(), atom(), Bindings.key()) :: boolean()
  defp reachable_editor_key?(state, model, {_cp, mods} = key) do
    cond do
      Bitwise.band(mods, @cmd) != 0 -> native_gui?(state)
      ctrl_return_or_backspace?(key) -> ctrl_enter?(state)
      true -> model == :cua
    end
  end

  @spec editor_key_rank(Bindings.key()) :: {0 | 1 | 2, Bindings.key()}
  defp editor_key_rank({_cp, mods} = key) do
    rank =
      cond do
        Bitwise.band(mods, @cmd) != 0 -> 0
        ctrl_return_or_backspace?(key) -> 1
        true -> 2
      end

    {rank, key}
  end

  @spec ctrl_return_or_backspace?(Bindings.key()) :: boolean()
  defp ctrl_return_or_backspace?({cp, mods}),
    do: cp in [13, 127] and Bitwise.band(mods, @ctrl) != 0

  @spec native_gui?(State.t()) :: boolean()
  defp native_gui?(%{frontend: %{backend: backend, capabilities: caps}}),
    do: backend != :gtk and caps.platform != :gtk4 and MingaEditor.Frontend.gui?(caps)

  @spec ctrl_enter?(State.t()) :: boolean()
  defp ctrl_enter?(%{frontend: frontend}) do
    MingaEditor.Frontend.gui?(frontend.capabilities) or
      kitty_keyboard?(MingaEditor.State.Frontend.terminal_report(frontend))
  end

  @spec kitty_keyboard?(MingaEditor.Frontend.TerminalReport.t() | nil) :: boolean()
  defp kitty_keyboard?(%MingaEditor.Frontend.TerminalReport{} = report),
    do: MingaEditor.Frontend.TerminalReport.status(report, :kitty_keyboard) == :detected

  defp kitty_keyboard?(nil), do: false

  @spec format_editor_key(Bindings.key()) :: String.t()
  defp format_editor_key({cp, mods} = key)
       when mods != 0 and (cp in [13, 127] or Bitwise.band(mods, @cmd) != 0),
       do: Keymap.PromptKeys.format_chord(key)

  defp format_editor_key(key), do: Bindings.format_key(key)

  @spec leader_or_vim_key(State.t(), atom(), atom()) :: String.t()
  defp leader_or_vim_key(state, model, command) do
    leader? =
      model in [:normal, :visual] or
        (model == :cua and
           Minga.Config.Options.get(state.interaction.options_server, :space_leader) != :off)

    leader = Keymap.leader_keys_for(state.interaction.keymap_server, command)

    if leader? and leader != nil do
      Bindings.format_sequence([Keymap.Defaults.leader_key() | leader])
    else
      vim_source_key(model, command, state.interaction.keymap_server)
    end
  end

  @spec vim_source_key(atom(), atom(), Keymap.server()) :: String.t()
  defp vim_source_key(:normal, command, server) do
    sequences = Bindings.sequences_for_command(@normal_prefixes, command)

    sequences =
      if command == :dot_repeat do
        for {key, {^command, _}} <- Keymap.normal_bindings(server),
            match?({^command, _}, Map.get(@normal_defaults, key)),
            do: [key]
      else
        sequences
      end

    case sequences do
      [] -> ""
      [keys | _] -> Enum.map_join(keys, "", &Bindings.format_key/1)
    end
  end

  defp vim_source_key(_model, _command, _server), do: ""

  @type decision :: :keep | :reject
  @typep selection_command ::
           {:decide_review_selection, Buffer.t(), BufferProcess.review_selection(),
            {decision(), PendingKeep.continuation()}}
  @typep result ::
           :ok
           | {:ok, [Minga.Buffer.UndoHistory.rejected_unit()]}
           | Minga.Buffer.UndoHistory.blocked()
           | {:error,
              BufferProcess.review_error() | :buffer_unavailable | :write_outcome_unconfirmed}

  @typep reject_request ::
           {:blocker_reject, Buffer.t(), Path.t(), reference(),
            NoticeWorkflow.publication_origin()}
  @typep reject_feedback ::
           {result(), Buffer.t(), Path.t(), NoticeWorkflow.publication_origin()}

  @spec decide(
          State.t(),
          Buffer.t(),
          BufferProcess.review_selection(),
          decision(),
          PendingKeep.continuation()
        ) :: State.t()
  def decide(state, buffer, selection, decision, continuation \\ :notice) do
    sequence(
      state,
      {:decide_review_selection, buffer, selection, {decision, continuation}},
      &decide_selection/2
    )
  end

  @doc "Acts on the submitted selection, not transient mode state at replay."
  @spec decide_selection(State.t(), selection_command()) :: State.t()
  def decide_selection(
        %{workspace: %{buffers: %{active: buffer}}} = state,
        {:decide_review_selection, buffer, selection, {decision, continuation}}
      ) do
    case Buffer.prepare_review(buffer, selection) do
      {:ok, target, _scope, count} ->
        decide_prepared(state, buffer, target, decision, count, continuation)

      :empty ->
        message =
          case selection do
            {:cursor, _} -> "No pending Minga change at the cursor"
            _ -> "No pending Minga changes in this range"
          end

        NoticeWorkflow.publish(state, message)

      {:error, :invalid_range} ->
        NoticeWorkflow.publish(state, "Invalid review range")

      {:error, :stale_selection} when elem(selection, 0) == :lines ->
        NoticeWorkflow.publish(state, "The selection changed. Select the lines again.")

      {:error, :stale_selection} when elem(selection, 0) == :presented_cursor ->
        NoticeWorkflow.publish(state, "The change moved. Inspect it again.")

      {:error, :stale_selection} ->
        NoticeWorkflow.publish(state, "The selection changed. Select the range again.")
    end
  end

  def decide_selection(state, _retargeted), do: state

  @doc "Moves only from the exact still-presented review target in its original window."
  @spec move_presented(
          State.t(),
          {:next_presented_review_change,
           {non_neg_integer(), pid(), non_neg_integer(), Minga.Buffer.ChangeLog.sequence(),
            pos_integer(), non_neg_integer()}}
        ) :: State.t()
  def move_presented(
        state,
        {:next_presented_review_change, {window, buffer, version, sequence, review, point}}
      ) do
    case SessionState.active_window_struct(state.workspace) do
      %MingaEditor.Window{id: ^window, content: {:buffer, ^buffer}} ->
        MingaEditor.Commands.Movement.execute(
          state,
          {:next_minga_change, buffer, version, sequence, review, point}
        )

      _changed ->
        state
    end
  end

  @doc "Activates a source modeline action only for the captured pending cursor change."
  @spec activate_presented(
          State.t(),
          :keep | :reject | :act,
          {non_neg_integer(), pid(), non_neg_integer(), Minga.Buffer.ChangeLog.sequence(),
           pos_integer(), non_neg_integer()}
        ) :: State.t()
  def activate_presented(state, action, {window, buffer, version, sequence, revision, point}) do
    with %{editing: %{mode: :normal}, buffers: %{active: ^buffer}} <- state.workspace,
         %MingaEditor.Window{id: ^window, content: {:buffer, ^buffer}} <-
           SessionState.active_window_struct(state.workspace) do
      selection = {:presented_cursor, version, sequence, revision, point}

      case action do
        :keep ->
          decide(state, buffer, selection, :keep, {:normal, nil})

        :reject ->
          MingaEditor.Shell.Traditional.RejectWorkflow.reject_change(
            state,
            buffer,
            {selection, {:normal, nil}}
          )

        :act ->
          MingaEditor.Shell.Traditional.ActMenuWorkflow.open_presented(
            state,
            window,
            buffer,
            selection
          )
      end
    else
      _retargeted -> NoticeWorkflow.publish(state, "The change moved. Inspect it again.")
    end
  end

  @doc "Keeps the exact already-offered blocker, not a reselected unit at the current cursor."
  @spec keep_blocker(State.t(), Buffer.t(), BufferProcess.review_target()) :: State.t()
  def keep_blocker(state, buffer, target),
    do: decide_prepared(state, buffer, target, :keep, 1, :blocking)

  @doc "Rejects the exact blocker, waiting for a file-backed write off the Editor's callback."
  @spec reject_blocker(State.t(), Buffer.t(), BufferProcess.review_target(), Path.t() | nil) ::
          State.t()
  def reject_blocker(state, buffer, target, nil) do
    BlockedReviewWorkflow.report_reject(
      state,
      Buffer.reject_from_review_buffer(buffer, target, :reject)
    )
  end

  def reject_blocker(state, buffer, target, path),
    do:
      request_decision(
        state,
        buffer,
        target,
        1,
        {:blocking_reject, state.workspace.windows.active},
        path
      )

  @doc "Whether synchronous operations must avoid the buffer while Reject is writing."
  @spec rejecting_buffer?(State.t(), pid() | nil) :: boolean()
  def rejecting_buffer?(%{interaction: %{keep_requests: requests}}, buffer)
      when is_map(requests) do
    Enum.any?(:gen_server.reqids_to_list(requests), fn
      {_request, {_, _, {:blocker_reject, ^buffer, _, _, _}}} -> true
      _keep_or_other_file -> false
    end)
  end

  def rejecting_buffer?(_state, _buffer), do: false

  @doc "Whether preparing a frame would synchronously consult a buffer that is writing a reject."
  @spec rejecting_visible_file?(State.t()) :: boolean()
  def rejecting_visible_file?(%State{interaction: %{keep_requests: nil}}), do: false

  def rejecting_visible_file?(%State{interaction: %{keep_requests: requests}} = state) do
    Enum.any?(:gen_server.reqids_to_list(requests), fn
      {_request, {_, _, {:blocker_reject, buffer, _, _, _}}} ->
        buffer in HighlightSync.shown_buffers(state)

      _keep ->
        false
    end)
  end

  @doc "Defers disk reconciliation for an exact file until its monitored Reject settles."
  @spec defer_disk_change(State.t(), String.t(), MingaEditor.FileWatcherHelpers.change_source()) ::
          {:held, State.t()} | :independent
  def defer_disk_change(%State{interaction: %{keep_requests: nil}}, _path, _source),
    do: :independent

  def defer_disk_change(%State{interaction: %{keep_requests: requests}} = state, path, source) do
    expanded = Path.expand(path)

    case Enum.find_value(:gen_server.reqids_to_list(requests), fn
           {_, {_, id, {:blocker_reject, _, ^expanded, _, _}}} -> id
           _unrelated -> nil
         end) do
      nil ->
        :independent

      id ->
        {:held,
         %{
           state
           | interaction:
               Interaction.defer_review_disk_change(state.interaction, id, path, source)
         }}
    end
  end

  @doc "Applies the exact captured offer; never prepares a new target after selection."
  @spec decide_offer(
          State.t(),
          Buffer.t(),
          BufferProcess.review_target(),
          decision(),
          pos_integer(),
          PendingKeep.continuation()
        ) ::
          State.t()
  def decide_offer(
        %{workspace: %{editing: %{pending_keep: nil}}} = state,
        buffer,
        target,
        decision,
        count,
        continuation
      ),
      do: decide_prepared(state, buffer, target, decision, count, continuation)

  def decide_offer(state, _buffer, _target, _decision, _count, _continuation),
    do: NoticeWorkflow.publish(state, "A review decision is still pending here")

  @spec decide_prepared(
          State.t(),
          Buffer.t(),
          BufferProcess.review_target(),
          decision(),
          pos_integer(),
          PendingKeep.continuation()
        ) :: State.t()
  defp decide_prepared(state, buffer, target, :keep, count, continuation) do
    case Buffer.file_path(buffer) do
      nil -> decide_now(state, buffer, target, :keep, count, continuation)
      _file -> request_decision(state, buffer, target, count, continuation, nil)
    end
  end

  defp decide_prepared(state, buffer, target, :reject, count, continuation),
    do: decide_now(state, buffer, target, :reject, count, continuation)

  @spec request_decision(
          State.t(),
          Buffer.t(),
          BufferProcess.review_target(),
          pos_integer(),
          PendingKeep.continuation(),
          Path.t() | nil
        ) :: State.t()
  defp request_decision(
         %State{workspace: %{editing: %{pending_keep: nil}}} = state,
         buffer,
         target,
         count,
         continuation,
         path
       ) do
    id = make_ref()
    requests = state.interaction.keep_requests || :gen_server.reqids_new()
    requests = send_decision(state, buffer, target, path, id, requests)
    vim = VimState.begin_keep(state.workspace.editing, id, buffer, count, continuation)

    state |> State.put_keep_requests(requests) |> put_editing(vim)
  end

  defp request_decision(state, _buffer, _target, _count, _continuation, _path),
    do: NoticeWorkflow.publish(state, "A review decision is still pending here")

  @spec send_decision(
          State.t(),
          Buffer.t(),
          BufferProcess.review_target(),
          Path.t() | nil,
          reference(),
          :gen_server.request_id_collection()
        ) :: :gen_server.request_id_collection()
  defp send_decision(state, buffer, target, nil, id, requests),
    do: Buffer.request_keep(buffer, target, {active_tab_id(state), id}, requests)

  defp send_decision(state, buffer, target, path, id, requests) do
    timer = Process.send_after(self(), {:blocker_reject_deadline, id}, @blocker_reject_timeout)
    origin = NoticeWorkflow.publication_origin(state, id)
    label = {active_tab_id(state), id, {:blocker_reject, buffer, path, timer, origin}}
    BufferProcess.request_blocker_reject(buffer, target, label, requests)
  end

  @doc "Queues a dependent file key without holding other editing contexts."
  @spec defer_key(State.t(), non_neg_integer(), non_neg_integer()) ::
          {:held, State.t()} | :independent
  def defer_key(state, codepoint, modifiers) do
    case VimState.hold_keep_key(
           state.workspace.editing,
           state.workspace.buffers.active,
           {codepoint, modifiers}
         ) do
      {:held, vim} ->
        {:held, put_editing(state, vim)}

      :independent ->
        defer_reject_input(state, state.workspace.buffers.active, {:key, {codepoint, modifiers}})
    end
  end

  @doc "Holds document paste in the same input sequence as keys while Reject is writing."
  @spec defer_paste(State.t(), String.t()) :: {:held, State.t()} | :independent
  def defer_paste(state, text) do
    buffer = state.workspace.buffers.active
    defer_reject_input(state, buffer, {:paste, buffer, text})
  end

  @doc "Defers an exact document operation before it consults the writing Buffer."
  @spec defer_reject_input(State.t(), pid() | nil, PendingKeep.input()) ::
          {:held, State.t()} | :independent
  def defer_reject_input(state, buffer, input) do
    case VimState.hold_reject_input(state.workspace.editing, buffer, input) do
      {:held, vim} ->
        {:held, put_editing(state, vim)}

      :independent ->
        if rejecting_buffer?(state, buffer),
          do:
            {:held,
             NoticeWorkflow.publish(
               state,
               "Reject is still writing this file. Try again when it finishes."
             )},
          else: :independent
    end
  end

  @doc "Orders a dependent command before it prepares or mutates a review target."
  @spec sequence(State.t(), Minga.Mode.command(), (State.t(), Minga.Mode.command() -> output)) ::
          State.t() | output
        when output: var
  def sequence(state, command, execute) do
    case VimState.hold_keep_command(
           state.workspace.editing,
           state.workspace.buffers.active,
           command
         ) do
      {:held, vim} -> put_editing(state, vim)
      :independent -> execute.(state, command)
    end
  end

  @doc "Resumes held input only in its original editing context and buffer."
  @spec resume_ready(State.t()) :: State.t()
  def resume_ready(state), do: resume_ready(state, &keep_state/2)

  @spec keep_state(State.t(), Ordered.outcome()) :: State.t()
  defp keep_state(state, _outcome), do: state

  @spec resume_ready(State.t(), (State.t(), Ordered.outcome() -> State.t())) :: State.t()
  defp resume_ready(state, finish) do
    buffer = state.workspace.buffers.active

    case VimState.take_keep_input(state.workspace.editing, buffer) do
      {:ok, {:blocking_reject, pane}, input, vim} ->
        source = {active_tab_id(state), pane, buffer}

        Ordered.replay(put_editing(state, vim), &replay_document_batch(&1, source, input), finish)

      {:ok, _keep, input, vim} ->
        state = Enum.reduce(input, put_editing(state, vim), &replay_keep(&2, buffer, &1))
        finish.(state, :resume)

      :none ->
        finish.(state, :resume)
    end
  end

  @spec replay_keep(State.t(), pid(), PendingKeep.input()) :: State.t()
  defp replay_keep(
         %{workspace: %{buffers: %{active: buffer}}} = state,
         buffer,
         {:key, {key, mods}}
       ),
       do: Router.route_key(state, key, mods)

  defp replay_keep(state, buffer, input), do: replay_document_input(state, buffer, input)

  @typep replay_source :: {Tab.id() | nil, MingaEditor.Window.id() | nil, pid()}

  @spec replay_document_batch(State.t(), replay_source(), [PendingKeep.input()]) :: State.t()
  defp replay_document_batch(state, source, input) do
    if FocusOwner.document_keyboard?(state), do: replay_reject(state, source, input), else: state
  end

  @spec replay_reject(State.t(), replay_source(), [PendingKeep.input()]) :: State.t()
  defp replay_reject(state, _source, []), do: state

  defp replay_reject(
         %{workspace: %{buffers: %{active: buffer}, windows: %{active: pane}}} = state,
         {tab, pane, buffer} = source,
         [input | rest]
       ) do
    if active_tab_id(state) == tab and replay_document_owner?(state) do
      case Ordered.replay_step(state, &replay_document_input(&1, buffer, input)) do
        {:continue, next} -> replay_reject_tail(next, source, rest)
        {:retired, next} -> next
      end
    else
      state
    end
  end

  defp replay_reject(state, _source, _retargeted), do: state

  @spec replay_document_owner?(State.t()) :: boolean()
  defp replay_document_owner?(state) do
    FocusOwner.document_keyboard?(state) or
      inline_document_owner?(Target.replay_owner(state), state)
  end

  @spec inline_document_owner?(Target.replay_owner(), State.t()) :: boolean()
  defp inline_document_owner?(
         %{
           focus: {_, _, _, _, :editor, %{responder: :editor_view, surface: :editor}},
           quit_generation: nil,
           modal: :none
         },
         state
       ),
       do: Minga.Editing.in_leader?(state) or FocusOwner.buffer_edit_target(state) == :document

  defp inline_document_owner?(
         %{
           focus: {_, _, _, _, :editor, %{responder: :editor_view, surface: :search}},
           quit_generation: nil,
           modal: :none
         },
         _state
       ),
       do: true

  # Ex typed by a replayed document key belongs to the same source, unlike
  # a picker, a conflict, or a drawer that takes focus away from that source.
  defp inline_document_owner?(
         %{
           focus: {_, _, _, _, :editor, %{surface: :prompt}},
           quit_generation: nil,
           modal: modal,
           prompt_mode: :command
         },
         _state
       )
       when modal in [:none, :command_prompt],
       do: true

  defp inline_document_owner?(_other, _state), do: false

  @spec replay_reject_tail(State.t(), replay_source(), [PendingKeep.input()]) :: State.t()
  defp replay_reject_tail(state, _source, []), do: state

  defp replay_reject_tail(state, source, rest) do
    if Ordered.suspended_replay?(state),
      do:
        Ordered.continue_replay(state, fn current, inner ->
          replay_reject(inner.(current), source, rest)
        end),
      else: replay_reject(state, source, rest)
  end

  @spec replay_document_input(State.t(), pid(), PendingKeep.input()) :: State.t()
  defp replay_document_input(
         %{workspace: %{buffers: %{active: buffer}}} = state,
         buffer,
         {:key, {key, mods}}
       ),
       do: Router.route_replay_key(state, key, mods)

  defp replay_document_input(
         %{workspace: %{buffers: %{active: buffer}}} = state,
         buffer,
         {:command, buffer, command}
       ),
       do: KeyDispatch.execute_admitted_command(state, command)

  defp replay_document_input(
         %{workspace: %{buffers: %{active: buffer}}} = state,
         buffer,
         {:paste, buffer, text}
       ) do
    if FocusOwner.buffer_edit_target(state) == :document,
      do: Router.route_replay_paste(state, text),
      else: state
  end

  defp replay_document_input(
         %{workspace: %{buffers: %{active: buffer}}} = state,
         buffer,
         {:clipboard, buffer, source}
       ),
       do: ClipboardPaste.replay(state, source)

  defp replay_document_input(state, _buffer, _input), do: state

  @doc "Claims a monitored Buffer reply and applies it only to the originating context."
  @spec response(State.t(), term()) :: {:handled, State.t()} | :unrelated
  def response(%State{interaction: %{keep_requests: nil}}, _message), do: :unrelated

  def response(
        %State{interaction: %{keep_requests: requests}} = state,
        {:blocker_reject_deadline, id}
      ) do
    # A deadline is only notice. The Buffer still owns the write, and the
    # request stays in the same input sequence until its receipt or DOWN.
    case Enum.find_value(:gen_server.reqids_to_list(requests), fn
           {_, {tab, ^id, {:blocker_reject, buffer, path, _, origin}}} ->
             {tab, buffer, path, origin}

           _other ->
             nil
         end) do
      nil ->
        :unrelated

      {tab, buffer, path, origin} ->
        feedback = {{:error, :write_outcome_unconfirmed}, buffer, path, origin}
        {:handled, state |> report_reject_feedback(tab, feedback) |> MingaEditor.do_render()}
    end
  end

  def response(%State{interaction: %{keep_requests: requests}} = state, message) do
    case :gen_server.check_response(message, requests, true) do
      {response, label, rest} when is_tuple(response) ->
        {:handled, finish_response(store_outstanding_requests(state, rest), label, response)}

      _unrelated ->
        :unrelated
    end
  end

  @spec finish_response(
          State.t(),
          {Tab.id() | nil, reference()}
          | {Tab.id() | nil, reference(), reject_request()},
          {:reply, result()} | {:error, term()}
        ) :: State.t()
  defp finish_response(
         state,
         {tab_id, id, {:blocker_reject, buffer, path, timer, origin}},
         response
       ) do
    Process.cancel_timer(timer, async: true, info: false)

    {report, result} =
      case response do
        {:reply, result} ->
          {result, result}

        {:error, failure} ->
          reason =
            if match?({:noproc, _}, failure),
              do: :buffer_unavailable,
              else: :write_outcome_unconfirmed

          {{:error, reason}, {:error, :buffer_unavailable}}
      end

    {events, interaction} = Interaction.take_review_disk_changes(state.interaction, id)

    state =
      Enum.reduce(events, %{state | interaction: interaction}, fn {change_path, source},
                                                                  current ->
        MingaEditor.reconcile_file_change(current, change_path, source)
      end)

    finish_request(state, tab_id, id, result, {report, buffer, path, origin})
  end

  defp finish_response(state, {tab_id, id}, {:reply, result}),
    do: finish_request(state, tab_id, id, result)

  defp finish_response(state, {tab_id, id}, {:error, _gone}),
    do: finish_request(state, tab_id, id, {:error, :buffer_unavailable})

  @spec store_outstanding_requests(State.t(), :gen_server.request_id_collection()) :: State.t()
  defp store_outstanding_requests(state, requests) do
    remaining = if :gen_server.reqids_size(requests) == 0, do: nil, else: requests
    State.put_keep_requests(state, remaining)
  end

  @spec finish_request(State.t(), Tab.id() | nil, reference(), result(), reject_feedback() | nil) ::
          State.t()
  defp finish_request(state, tab_id, id, result, feedback \\ nil) do
    if active_tab_id(state) == tab_id do
      finish_active(state, tab_id, id, result, feedback)
    else
      state |> finish_inactive(tab_id, id, result) |> report_without_replay(feedback)
    end
  end

  @spec finish_active(State.t(), Tab.id() | nil, reference(), result(), reject_feedback() | nil) ::
          State.t()
  defp finish_active(state, tab_id, id, result, feedback) do
    %{editing: vim, buffers: %{active: buffer}} = state.workspace

    selection = current_selection(vim, buffer, result)

    case VimState.finish_keep(vim, id, outcome(result), selection) do
      {:ok, keep, updated} ->
        snapshot = Router.capture_snapshot(state)

        state
        |> put_editing(updated)
        |> report_after_replay(tab_id, feedback, result, keep)
        |> Router.post_action_housekeeping(snapshot)

      :stale ->
        report_without_replay(state, feedback)
    end
  end

  @spec report_after_replay(
          State.t(),
          Tab.id() | nil,
          reject_feedback() | nil,
          result(),
          PendingKeep.t()
        ) ::
          State.t()
  defp report_after_replay(state, _tab_id, nil, result, keep),
    do: report(state, result, keep.count, keep.continuation)

  defp report_after_replay(state, tab_id, feedback, _result, _keep) do
    resume_ready(state, fn current, _outcome ->
      report_reject_feedback(current, tab_id, feedback)
    end)
  end

  @spec report_without_replay(State.t(), reject_feedback() | nil) :: State.t()
  defp report_without_replay(state, nil), do: state

  defp report_without_replay(state, {result, _buffer, path, _origin}) do
    state
    |> BlockedReviewWorkflow.report_reject(result, path, :messages)
    |> MingaEditor.do_render()
  end

  @spec report_reject_feedback(State.t(), Tab.id() | nil, reject_feedback()) :: State.t()
  defp report_reject_feedback(state, tab_id, {result, buffer, path, origin}) do
    destination =
      if active_tab_id(state) == tab_id and state.workspace.buffers.active == buffer and
           FocusOwner.document_keyboard?(state),
         do: origin,
         else: :messages

    BlockedReviewWorkflow.report_reject(state, result, path, destination)
  end

  @spec finish_inactive(State.t(), Tab.id() | nil, reference(), result()) :: State.t()
  defp finish_inactive(state, nil, _id, _result), do: state

  defp finish_inactive(state, tab_id, id, result) do
    with %ShellState{} = shell <- Runtime.state(state.shell_runtime),
         %TabBar{} = tab_bar <- ShellState.tab_bar(shell),
         %Tab{
           context: %TabContext{editing: %VimState{} = vim, buffers: %{active: buffer}} = context
         } <- TabBar.get(tab_bar, tab_id),
         selection = current_selection(vim, buffer, result),
         {:ok, _keep, updated} <- VimState.finish_keep(vim, id, outcome(result), selection) do
      context = TabContext.put_fields(context, editing: updated)
      shell = ShellState.install_tab_bar(shell, TabBar.update_context(tab_bar, tab_id, context))
      %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell)}
    else
      _closed_or_changed -> state
    end
  end

  @spec current_selection(VimState.t(), pid() | nil, result()) ::
          {pid() | nil, Buffer.position() | nil}
  defp current_selection(%VimState{mode_state: %Minga.Mode.VisualState{}}, buffer, :ok)
       when is_pid(buffer) do
    {buffer, Buffer.cursor(buffer)}
  catch
    :exit, _ -> {buffer, nil}
  end

  defp current_selection(_vim, buffer, _result), do: {buffer, nil}

  @spec outcome(result()) :: :ok | :refused | :gone
  defp outcome(:ok), do: :ok
  defp outcome({:error, :buffer_unavailable}), do: :gone
  defp outcome(_refused), do: :refused

  @spec active_tab_id(State.t()) :: Tab.id() | nil
  defp active_tab_id(state) do
    case Runtime.traditional_tab_bar(state.shell_runtime) do
      %TabBar{active_id: id} -> id
      nil -> nil
    end
  end

  @spec put_editing(State.t(), VimState.t()) :: State.t()
  defp put_editing(state, vim),
    do: %{state | workspace: SessionState.set_editing(state.workspace, vim)}

  @spec decide_now(
          State.t(),
          Buffer.t(),
          BufferProcess.review_target(),
          decision(),
          pos_integer(),
          PendingKeep.continuation()
        ) :: State.t()
  defp decide_now(state, buffer, target, decision, count, continuation) do
    same_visual? =
      case continuation do
        {:visual, visual, cursor} ->
          vim = state.workspace.editing
          vim.mode_state == visual and current_selection(vim, buffer, :ok) == {buffer, cursor}

        _other ->
          false
      end

    operation =
      case {decision, continuation, same_visual?} do
        {:reject, {:visual, _, _}, false} -> :reject_preserving_cursor
        _unchanged -> decision
      end

    result = Buffer.decide_review(buffer, target, operation)

    state =
      case result do
        :ok -> settle_now(state, :keep, count, continuation, same_visual?)
        {:ok, _} -> settle_now(state, :reject, count, continuation, same_visual?)
        _refused -> state
      end

    report(state, result, count, continuation)
  end

  @spec settle_now(State.t(), decision(), pos_integer(), PendingKeep.continuation(), boolean()) ::
          State.t()
  defp settle_now(state, decision, count, continuation, same_visual?) do
    vim =
      VimState.complete_review(
        state.workspace.editing,
        decision,
        count,
        continuation,
        same_visual?
      )

    put_editing(state, vim)
  end

  @spec report(State.t(), result(), pos_integer(), PendingKeep.continuation()) :: State.t()
  defp report(state, :ok, _count, :blocking),
    do: NoticeWorkflow.publish(state, "Kept the blocking Minga change")

  defp report(state, :ok, count, _continuation),
    do: NoticeWorkflow.publish(state, "Kept #{change_count(count)}")

  defp report(state, {:ok, _receipts}, count, _continuation),
    do: NoticeWorkflow.publish(state, "Rejected #{change_count(count)}")

  defp report(state, {:blocked, {:overlaps, :you}}, _count, _continuation),
    do: NoticeWorkflow.publish(state, "Nothing rejected. Your edit overlaps a selected change.")

  defp report(state, {:blocked, {:overlaps, key}}, _count, _continuation),
    do:
      NoticeWorkflow.publish(
        state,
        "Nothing rejected. An overlapping edit is still pending: #{inspect(key)}."
      )

  defp report(state, {:error, :stale_review}, _count, :blocking),
    do:
      NoticeWorkflow.publish(
        state,
        "Nothing changed. Try undo again to review the current blocker."
      )

  defp report(state, {:error, :stale_review}, _count, _continuation),
    do: NoticeWorkflow.publish(state, "The changes moved. Review the range again.")

  defp report(state, {:error, :buffer_unavailable}, _count, _continuation),
    do: NoticeWorkflow.publish(state, "Nothing changed. The original buffer is unavailable.")

  defp report(state, {:error, reason}, _count, _continuation),
    do: NoticeWorkflow.publish(state, "No review decision was applied: #{inspect(reason)}")

  @spec change_count(pos_integer()) :: String.t()
  defp change_count(count), do: Plural.count(count, "Minga change", "Minga changes")
end
