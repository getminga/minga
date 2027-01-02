# credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
# credo:disable-for-this-file Credo.Check.Refactor.Nesting

defmodule MingaEditor.Commands.BufferManagement do
  @moduledoc """
  Buffer management commands: save/reload/quit, buffer list/navigation/kill,
  ex-command dispatch, and line number style cycling.
  """

  use MingaEditor.Commands.Provider

  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias Minga.Buffer
  alias Minga.Buffer.CancellationGate
  alias Minga.Buffer.Document
  alias Minga.Buffer.Lines
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.TextSnapshot
  alias Minga.Session.RestartTarget
  alias Minga.Project.FileRef, as: ProjectFileRef
  alias Minga.Config

  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.State.Conversations
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.ConfigReloadEffect
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Commands.Movement
  alias MingaEditor.Commands.Search, as: SearchCommands
  alias MingaEditor.FileTree.Mutation, as: FileTreeMutation
  alias MingaEditor.Frontend.Capabilities, as: FrontendCapabilities
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.KeyDispatch
  alias MingaEditor.MessageLog
  alias MingaEditor.LiveDefinitionWorkflow
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.HighlightSync
  alias MingaEditor.PickerUI
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.BufferLifecycle.FileIdentities
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Frontend, as: FrontendState
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.QuitPrompt
  alias MingaEditor.State.Remote
  alias MingaEditor.State.Session, as: SessionState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias MingaEditor.Shell.Traditional.TaskRejectWrite
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.Shell.Workflow
  alias Minga.Frontend.WaitRequests
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias Minga.Mode
  alias MingaEditor.UI.Popup.Lifecycle, as: PopupLifecycle

  @type state :: EditorState.t()
  @behaviour MingaEditor.Remote.Operation
  @typep save_result :: {:ok | :error | :pending, state()}
  @typep reviewable_save :: :save | {:save_quit, save_quit_origin()}
  @type save_action ::
          reviewable_save()
          | {:review_source_save, reviewable_save(), LiveDefinitionWorkflow.save_context()}
          | {:save_as, Buffer.save_intent()}
          | {:confirmed_save_as, Buffer.save_intent(), reference()}
          | {:quit_save, QuitPrompt.origin(), [{pid(), String.t()}], String.t()}
          | {:then,
             {save_then(), [String.t()], BufferProcess.task_reject_offer() | nil,
              CancellationGate.reject_token() | nil}, confirmed_task_save()}
  @typep confirmed_task_save :: :in_file | {:task, CancellationGate.task_halt() | nil}
  @typedoc """
  What runs after `save_then/3` saves a buffer, or fails to: `apply(module, function, [state, outcome | args])`, where `outcome` is `:saved` or `{:not_saved, reason}`.
  """
  @type save_then :: {module(), atom(), list()}
  @typedoc "The tab, pane and document a `:wq` may close after its exact save."
  @type save_quit_origin :: {Tab.id() | nil, Window.id() | nil, pid() | nil}
  @type save_continuation :: {:save_after_format, pid(), TextSnapshot.identity(), save_action()}
  @type format_terminal ::
          {:committed, TextSnapshot.identity()}
          | :unchanged
          | {:failed, term()}
          | {:rejected, term()}
          | :stale
          | :canceled
  @typep kill_intent :: :ordinary | :force

  @application_quit_retry_ms 10
  @restart_exit_code 75
  # BEAMProcessManager owns the connected child. Socket EOF also stops the VM
  # cleanly with status 0, so only an editor quit may return this status.
  @connected_quit_exit_code 76

  @spec execute(state(), Mode.command()) :: state()

  # ── Save / quit ───────────────────────────────────────────────────────────

  @doc "Begins a native application-quit handshake without consulting confirm_quit."
  @spec handle_application_quit_request(state(), non_neg_integer()) :: state()
  def handle_application_quit_request(%EditorState{} = state, request_id)
      when request_id in 0..0xFFFFFFFF do
    case MingaEditor.State.Session.begin_application_quit(state.session, request_id) do
      {:started, session} ->
        state = EditorState.accept_application_quit_transition(state, session)

        case FileTreeMutation.require_idle(state) do
          {:ok, state} ->
            begin_application_quit_resolution(state, request_id)

          {_refused, state} ->
            prepare_application_quit_response(
              state,
              request_id,
              :inventory,
              :cancelled,
              0,
              "",
              ""
            )
        end

      # A repeated request keeps waiting for the answer already being given.
      {:duplicate, _session} ->
        state

      {:stale, _session} ->
        state
    end
  end

  @doc "Applies a correlated decision to the active native application-quit handshake."
  @spec handle_application_quit_decision(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_decision()
        ) :: state()
  def handle_application_quit_decision(
        %{session: %{application_quit: {:saving, id}, pending_quit: %QuitPrompt{saving: ref}}} =
          state,
        id,
        :cancel
      )
      when is_reference(ref),
      do: cancel_pending_quit(state)

  def handle_application_quit_decision(
        %{session: %{application_quit: {:saving, _}}} = state,
        _,
        _
      ),
      do: state

  def handle_application_quit_decision(%EditorState{} = state, request_id, decision) do
    state
    |> clear_application_quit_prompt(request_id)
    |> decide_application_quit(request_id, decision)
  end

  @spec clear_application_quit_prompt(state(), non_neg_integer()) :: state()
  defp clear_application_quit_prompt(
         %EditorState{session: %{pending_quit: %QuitPrompt{origin: {:application, request_id}}}} =
           state,
         request_id
       ),
       do: %{state | session: SessionState.clear_quit_request(state.session)}

  defp clear_application_quit_prompt(state, _request_id), do: state

  @doc "Cancels a visible or pending native quit prompt when a higher-priority conflict takes over."
  @spec cancel_pending_quit(state()) :: state()
  def cancel_pending_quit(
        %EditorState{
          session: %{application_quit: {:responding, request_id, intent, outcome}}
        } = state
      )
      when outcome != :cancelled and intent != :discard do
    state
    |> clear_quit_draft_save()
    |> Commands.Formatting.cancel_application_quit_format(request_id)
    |> answer_quit_prompt(:cancel)
    |> prepare_application_quit_response(request_id, intent, :cancelled, 0, "", "")
  end

  def cancel_pending_quit(
        %EditorState{session: %{application_quit: {:saving, request_id}}} = state
      ) do
    state
    |> clear_quit_draft_save()
    |> Commands.Formatting.cancel_application_quit_format(request_id)
    |> clear_application_quit_prompt(request_id)
    |> prepare_application_quit_response(request_id, :save, :cancelled, 0, "", "")
  end

  def cancel_pending_quit(
        %EditorState{session: %{application_quit: {:requesting, request_id}}} = state
      ) do
    state
    |> clear_quit_draft_save()
    |> prepare_application_quit_response(request_id, :inventory, :cancelled, 0, "", "")
  end

  def cancel_pending_quit(%EditorState{} = state) do
    state |> clear_quit_draft_save() |> answer_quit_prompt(:cancel)
  end

  @doc "Resumes a quit or restart save once a waited-on agent composer draft settles or restarts."
  @spec continue_quit_draft_save(state(), String.t(), :ignored | :ok | {:error, term()}) ::
          state()
  def continue_quit_draft_save(state, owner, outcome \\ :ok)

  def continue_quit_draft_save(%EditorState{} = state, _owner, :ignored), do: state

  def continue_quit_draft_save(
        %EditorState{session: %{quit_draft_save: {origin, owners}}} = state,
        owner,
        outcome
      )
      when is_binary(owner) do
    if owner in owners do
      state = clear_quit_draft_save(state)
      resume_quit_draft_save(state, origin, owner, outcome)
    else
      state
    end
  end

  def continue_quit_draft_save(%EditorState{} = state, _owner, _outcome), do: state

  @spec resume_quit_draft_save(state(), QuitPrompt.origin(), String.t(), :ok | {:error, term()}) ::
          state()
  defp resume_quit_draft_save(state, origin, owner, outcome) do
    if quit_origin_current?(state, origin) do
      case outcome do
        {:error, reason} ->
          state
          |> reveal_unsaved_conversation(owner)
          |> fail_quit_save(
            origin,
            "Agent draft",
            DraftWorkflow.quit_draft_failure_detail(reason)
          )

        :ok ->
          save_quit_buffers(state, origin, [])
      end
    else
      state
    end
  end

  @spec clear_quit_draft_save(state()) :: state()
  defp clear_quit_draft_save(%EditorState{session: %{quit_draft_save: nil}} = state), do: state

  defp clear_quit_draft_save(%EditorState{} = state),
    do: %{state | session: SessionState.clear_quit_draft_save(state.session)}

  @doc "Returns true when a format continuation still belongs to its active quit or save owner."
  @spec format_continuation_current?(state(), save_continuation() | nil) :: boolean()
  def format_continuation_current?(
        state,
        {:save_after_format, _buffer, _version, {:quit_save, origin, _rest, _name}}
      ),
      do: quit_origin_current?(state, origin)

  def format_continuation_current?(
        state,
        {:save_after_format, buffer, _, {:confirmed_save_as, _, ref}}
      ),
      do: InFileReview.confirmed_save_current?(state, buffer, ref)

  def format_continuation_current?(_state, {:save_after_format, _, _, {:then, _, {:task, halt}}}),
    do: CancellationGate.task_halt_current?(halt)

  def format_continuation_current?(_state, _continuation), do: true

  @spec quit_origin_current?(state(), QuitPrompt.origin()) :: boolean()
  defp quit_origin_current?(
         %EditorState{session: %{application_quit: {:saving, request_id}}},
         {:application, request_id}
       ),
       do: true

  defp quit_origin_current?(_state, {:application, _request_id}), do: false
  defp quit_origin_current?(_state, _origin), do: true

  @spec decide_application_quit(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_decision()
        ) :: state()
  defp decide_application_quit(
         %EditorState{session: %{application_quit: {:awaiting_decision, request_id}}} = state,
         request_id,
         :cancel
       ) do
    state
    |> prepare_application_quit_response(request_id, :cancel, :cancelled, 0, "", "")
    |> MingaEditor.Agent.ProjectMove.resume_pending_confirm(notify_if_blocked?: false)
  end

  defp decide_application_quit(
         %EditorState{session: %{application_quit: {:awaiting_decision, request_id}}} = state,
         request_id,
         :discard
       ) do
    prepare_application_quit_response(
      state,
      request_id,
      :discard,
      :proceeding,
      0,
      "",
      ""
    )
  end

  defp decide_application_quit(%EditorState{} = state, request_id, :save) do
    case MingaEditor.State.Session.start_application_quit_save(state.session, request_id) do
      {:ok, session} ->
        state
        |> EditorState.accept_application_quit_transition(session)
        |> save_quit_buffers({:application, request_id}, [])

      :stale ->
        state
    end
  end

  defp decide_application_quit(%EditorState{} = state, _request_id, _decision), do: state

  @doc "Retries one correlated lifecycle response after temporary transport pressure."
  @spec retry_application_quit_response(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_outcome(),
          non_neg_integer(),
          String.t(),
          String.t()
        ) :: state()
  def retry_application_quit_response(
        %EditorState{} = state,
        request_id,
        :proceeding,
        dirty_count,
        buffer_name,
        detail
      ) do
    case MingaEditor.State.Session.reconcile_application_quit_proceeding(
           state.session,
           request_id
         ) do
      {:inventory, session} ->
        state = EditorState.accept_application_quit_transition(state, session)
        begin_application_quit_resolution(state, request_id)

      {:save, session} ->
        state
        |> EditorState.accept_application_quit_transition(session)
        |> save_quit_buffers({:application, request_id}, [])

      {:discard, _session} ->
        deliver_application_quit_response(
          state,
          request_id,
          :proceeding,
          dirty_count,
          buffer_name,
          detail
        )

      :stale ->
        state
    end
  end

  # Re-inventory before delivering Needs decision so clean buffers proceed without Discard.
  def retry_application_quit_response(
        %EditorState{
          session: %{application_quit: {:responding, request_id, :inventory, :needs_decision}}
        } = state,
        request_id,
        :needs_decision,
        _dirty_count,
        buffer_name,
        detail
      ) do
    after_review_inventory(state, {:application_quit, request_id}, fn current ->
      case current.session.application_quit do
        {:responding, ^request_id, :inventory, :needs_decision} ->
          retry_application_quit_inventory(current, request_id, buffer_name, detail)

        _retired ->
          current
      end
    end)
  end

  def retry_application_quit_response(
        %EditorState{session: %{application_quit: {:responding, request_id, _intent, outcome}}} =
          state,
        request_id,
        outcome,
        dirty_count,
        buffer_name,
        detail
      ) do
    deliver_application_quit_response(
      state,
      request_id,
      outcome,
      dirty_count,
      buffer_name,
      detail
    )
  end

  def retry_application_quit_response(
        %EditorState{} = state,
        _request_id,
        _outcome,
        _dirty_count,
        _buffer_name,
        _detail
      ),
      do: state

  @spec retry_application_quit_inventory(state(), non_neg_integer(), String.t(), String.t()) ::
          state()
  defp retry_application_quit_inventory(state, request_id, buffer_name, detail) do
    modal_blocked? = overlay_blocks_quit_prompt?(state)

    if quit_prompt_blocked?(state) or InFileReview.parked_input?(state) do
      prepare_application_quit_response(state, request_id, :inventory, :cancelled, 0, "", "")
    else
      case quit_prompt(state, {:application, request_id}, true) do
        %QuitPrompt{} when modal_blocked? ->
          prepare_application_quit_response(state, request_id, :inventory, :cancelled, 0, "", "")

        %QuitPrompt{} = prompt ->
          state
          |> deliver_application_quit_response(
            request_id,
            :needs_decision,
            prompt.unsaved + prompt.unsaved_drafts,
            buffer_name,
            detail
          )
          |> show_application_quit_prompt(request_id, prompt)

        nil ->
          case MingaEditor.State.Session.reconcile_application_quit_needs_decision(
                 state.session,
                 request_id
               ) do
            {:ok, session} ->
              state
              |> EditorState.accept_application_quit_transition(session)
              |> begin_application_quit_resolution(request_id)

            :stale ->
              state
          end
      end
    end
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :save) do
    with :independent <- InFileReview.defer_reject_input(state, buf, {:command, buf, :save}),
         :not_editing_queued_input <- MingaEditor.Agent.QueuedInputEdit.save_if_active(state) do
      case Buffer.file_path(buf) do
        nil -> save_unnamed_buffer(state, buf)
        _path -> save_named_buffer(state)
      end
    else
      {:held, state} -> state
      {:handled, state} -> state
    end
  end

  def execute(state, :open_file_dialog), do: request_file_dialog(state, :open)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :save_as_dialog)
      when is_pid(buf),
      do: request_file_dialog(state, {:save_as, buf})

  def execute(state, :save_as_dialog), do: NoticeWorkflow.publish(state, "No active buffer")

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :force_save) do
    with :independent <- InFileReview.defer_reject_input(state, buf, {:command, buf, :force_save}),
         :local <- Buffer.storage(buf),
         :ok <- Buffer.force_save(buf) do
      name = Helpers.buffer_display_name(buf)
      NoticeWorkflow.publish(state, "Wrote #{name} (force)")
    else
      {:held, state} -> state
      {:remote, _, _} -> request_remote(state, buf, :force_save, :force_save)
      {:error, :no_file_path} -> NoticeWorkflow.publish(state, "No file name — use :w <filename>")
      {:error, reason} -> NoticeWorkflow.publish(state, "Force save failed: #{inspect(reason)}")
    end
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :reload) do
    case Buffer.storage(buf) do
      {:remote, _, _} -> request_remote(state, buf, :reload, :reload)
      :local -> execute(state, {:reload_reply, buf, Buffer.reload(buf)})
    end
  end

  def execute(state, {:reload_reply, buf, result}) do
    case result do
      :ok ->
        name = Helpers.buffer_display_name(buf)

        state
        |> MessageLog.record_file("Reloaded", Buffer.file_path(buf))
        |> NoticeWorkflow.publish("Reloaded #{name}")

      {:error, :no_file_path} ->
        NoticeWorkflow.publish(state, "No file to reload")

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Reload failed: #{inspect(reason)}"
        )
    end
  end

  def execute(state, :quit) do
    maybe_confirm_quit(state, :quit)
  end

  def execute(state, :quit_prompt_save), do: answer_quit_prompt(state, :save)
  def execute(state, :quit_prompt_discard), do: answer_quit_prompt(state, :discard)
  def execute(state, :quit_prompt_cancel), do: answer_quit_prompt(state, :cancel)

  def execute(state, :force_quit) do
    state = Workflow.ensure_available(state)

    if quit_would_exit_editor?(state) do
      force_quit_editor(state)
    else
      force_close_pane(state)
    end
  end

  def execute(state, :kill_other_buffers), do: kill_other_buffers(state)
  def execute(state, :kill_all_buffers), do: kill_all_buffers(state)
  def execute(state, :quit_all), do: maybe_confirm_quit(state, :quit_all)

  def execute(state, :restart_editor), do: maybe_confirm_restart(state)

  def execute(state, :force_quit_all) do
    case require_onboarding_save_idle(state) do
      {:ok, state} ->
        after_review_inventory(state, :force_quit_all, fn current ->
          if any_buffer_dirty?(current), do: WaitRequests.cancel_all("discarded without saving")
          shutdown_editor(current)
        end)

      {:blocked, state} ->
        state
    end
  end

  def execute(state, :abort_quit) do
    case require_onboarding_save_idle(state) do
      {:ok, state} -> abort_quit_editor(state)
      {:blocked, state} -> state
    end
  end

  # ── Buffer navigation ─────────────────────────────────────────────────────

  def execute(state, :buffer_list) do
    MingaEditor.FindFileWorkflow.open_switcher(state)
  end

  def execute(state, :buffer_list_all) do
    PickerUI.open(state, MingaEditor.UI.Picker.BufferAllSource)
  end

  def execute(state, :buffer_next), do: next_buffer(state)
  def execute(state, :buffer_prev), do: prev_buffer(state)

  def execute(state, :kill_buffer), do: kill_active_tab(state, :ordinary)

  def execute(state, :force_kill_buffer), do: kill_active_tab(state, :force)

  def execute(state, :new_buffer) do
    n = next_new_buffer_number(state.workspace.buffers.list)
    name = "Untitled-#{n}"

    case DynamicSupervisor.start_child(
           Minga.Buffer.Supervisor,
           {Minga.Buffer,
            content: "", buffer_name: name, options_server: state.interaction.options_server}
         ) do
      {:ok, pid} ->
        Commands.add_buffer(state, pid)

      {:error, reason} ->
        Minga.Log.error(:editor, "Failed to create buffer: #{inspect(reason)}")
        state
    end
  end

  def execute(state, :view_messages), do: MingaEditor.Handlers.Notifications.view_messages(state)
  def execute(state, :view_warnings), do: OutputDrawerWorkflow.open(state, :warnings)

  def execute(state, {:open_special_buffer, buffer_name, buffer_pid})
      when is_binary(buffer_name) and is_pid(buffer_pid) do
    open_special_buffer(state, buffer_name, buffer_pid)
  end

  # ── Line number style ─────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :cycle_line_numbers)
      when is_pid(buf) do
    current = Buffer.get_option(buf, :line_numbers)

    next =
      case current do
        :hybrid -> :absolute
        :absolute -> :relative
        :relative -> :none
        :none -> :hybrid
      end

    Buffer.set_option(buf, :line_numbers, next)
    state
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :toggle_wrap) when is_pid(buf) do
    current = Buffer.get_option(buf, :wrap)
    Buffer.set_option(buf, :wrap, !current)
    label = if current, do: "nowrap", else: "wrap"
    NoticeWorkflow.publish(state, "wrap #{label}")
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :toggle_invisible)
      when is_pid(buf) do
    current = Buffer.get_option(buf, :show_invisible)
    Buffer.set_option(buf, :show_invisible, !current)
    label = if current, do: "off", else: "on"
    NoticeWorkflow.publish(state, "invisible #{label}")
  end

  # ── Ex commands ───────────────────────────────────────────────────────────

  def execute(state, {:execute_ex_command, {:save, []}}) do
    execute(state, :save)
  end

  def execute(state, {:execute_ex_command, {:force_save, []}}) do
    execute(state, :force_save)
  end

  def execute(state, {:execute_ex_command, {:force_edit, []}}) do
    execute(state, :reload)
  end

  def execute(state, {:execute_ex_command, {:checktime, []}}) do
    Minga.FileWatcher.check_all()
    state
  end

  def execute(state, {:execute_ex_command, {:quit, []}}) do
    execute(state, :quit)
  end

  def execute(state, {:execute_ex_command, {:force_quit, []}}),
    do: execute(state, :force_quit)

  def execute(state, {:execute_ex_command, {:quit_all, []}}),
    do: execute(state, :quit_all)

  def execute(state, {:execute_ex_command, {:restart_editor, []}}),
    do: execute(state, :restart_editor)

  def execute(state, {:execute_ex_command, {:force_quit_all, []}}),
    do: execute(state, :force_quit_all)

  def execute(state, {:execute_ex_command, {:abort_quit, []}}),
    do: execute(state, :abort_quit)

  def execute(state, {:execute_ex_command, {:save_as, [path]}}) do
    save_buffer_as(state, path, overwrite: false)
  end

  def execute(state, {:execute_ex_command, {:force_save_as, [path]}}) do
    save_buffer_as(state, path, overwrite: true)
  end

  def execute(state, {:execute_ex_command, {:save_quit, []}}) do
    {_, _, buffer} = target = active_quit_target(state)
    save_quit_target(state, buffer, target)
  end

  def execute(state, {:execute_ex_command, {:save_all, []}}),
    do: save_every_buffer(state, :save_all)

  def execute(state, {:execute_ex_command, {:save_quit_all, []}}),
    do: save_every_buffer(state, :save_quit_all)

  def execute(state, {:execute_ex_command, {:edit, file_path}}) do
    state
    |> Workflow.ensure_available()
    |> open_file(file_path)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:goto_line, line_num}}
      ) do
    target_line = max(0, line_num - 1)
    Buffer.move_to(buf, {target_line, 0})
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :number}}
      )
      when is_pid(buf) do
    Buffer.set_option(buf, :line_numbers, :absolute)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :nonumber}}
      )
      when is_pid(buf) do
    Buffer.set_option(buf, :line_numbers, :none)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :relativenumber}}
      )
      when is_pid(buf) do
    current = Buffer.get_option(buf, :line_numbers)

    next =
      case current do
        :absolute -> :hybrid
        _ -> :relative
      end

    Buffer.set_option(buf, :line_numbers, next)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :norelativenumber}}
      )
      when is_pid(buf) do
    current = Buffer.get_option(buf, :line_numbers)

    next =
      case current do
        :hybrid -> :absolute
        _ -> :none
      end

    Buffer.set_option(buf, :line_numbers, next)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :wrap}}
      )
      when is_pid(buf) do
    Buffer.set_option(buf, :wrap, true)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :nowrap}}
      )
      when is_pid(buf) do
    Buffer.set_option(buf, :wrap, false)
    state
  end

  # ── :setglobal — writes to the global Options agent ───────────────────────

  def execute(state, {:execute_ex_command, {:setglobal, :number}}) do
    Config.set_option(:line_numbers, :absolute)
    state
  end

  def execute(state, {:execute_ex_command, {:setglobal, :nonumber}}) do
    Config.set_option(:line_numbers, :none)
    state
  end

  def execute(state, {:execute_ex_command, {:setglobal, :relativenumber}}) do
    current = Config.get(:line_numbers)

    next =
      case current do
        :absolute -> :hybrid
        _ -> :relative
      end

    Config.set_option(:line_numbers, next)
    state
  end

  def execute(state, {:execute_ex_command, {:setglobal, :norelativenumber}}) do
    current = Config.get(:line_numbers)

    next =
      case current do
        :hybrid -> :absolute
        _ -> :none
      end

    Config.set_option(:line_numbers, next)
    state
  end

  def execute(state, {:execute_ex_command, {:setglobal, :wrap}}) do
    Config.set_option(:wrap, true)
    state
  end

  def execute(state, {:execute_ex_command, {:setglobal, :nowrap}}) do
    Config.set_option(:wrap, false)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:substitute, range, pattern, replacement, flags}}
      ) do
    do_execute_substitute(
      state,
      buf,
      range,
      pattern,
      replacement,
      flags,
      state.workspace.editing.mode_state
    )
  end

  def execute(state, {:execute_ex_command, {:new_buffer, []}}) do
    execute(state, :new_buffer)
  end

  def execute(state, {:execute_ex_command, {:view_warnings, []}}) do
    execute(state, :view_warnings)
  end

  def execute(state, {:execute_ex_command, {:reload_highlights, []}}) do
    HighlightSync.setup_for_buffer(state)
  end

  def execute(state, {:execute_ex_command, {:split_vertical, []}}) do
    Movement.execute(state, :split_vertical)
  end

  def execute(state, {:execute_ex_command, {:split_horizontal, []}}) do
    Movement.execute(state, :split_horizontal)
  end

  def execute(state, {:execute_ex_command, {:window_close, []}}) do
    Movement.execute(state, :window_close)
  end

  def execute(state, {:execute_ex_command, {:set_filetype, [name]}}) do
    case resolve_filetype(name) do
      {:ok, filetype} -> apply_filetype_change(state, filetype)
      {:error, message} -> NoticeWorkflow.publish(state, message)
    end
  end

  def execute(state, {:execute_ex_command, {:buffers, []}}) do
    execute(state, :buffer_list_all)
  end

  def execute(state, {:execute_ex_command, {:buffer_next, []}}) do
    execute(state, :buffer_next)
  end

  def execute(state, {:execute_ex_command, {:buffer_prev, []}}) do
    execute(state, :buffer_prev)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:sort, range, flags}}
      )
      when is_pid(buf) do
    execute_sort(state, buf, range, flags, state.workspace.editing.mode_state)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:minga_review, range, decision}}
      )
      when is_pid(buf) do
    execute_minga_review(state, buf, range, decision, state.workspace.editing.mode_state)
  end

  def execute(state, {:execute_ex_command, {:task_review, []}}) do
    MingaEditor.Shell.Traditional.TaskReviewWorkflow.open_quickfix(state)
  end

  def execute(state, {:execute_ex_command, {:quickfix_do, command}}) do
    MingaEditor.QuickfixWorkflow.each(state, command)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:read, filename}}
      )
      when is_pid(buf) and is_binary(filename) do
    execute_read(state, buf, filename)
  end

  def execute(
        state,
        {:execute_ex_command, {:shell_command, command}}
      )
      when is_binary(command) do
    execute_shell_command(state, command)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:global, pattern, command}}
      )
      when is_pid(buf) and is_binary(pattern) and is_binary(command) do
    execute_global(state, buf, pattern, command)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:normal, range, keys}}
      )
      when is_pid(buf) and is_binary(keys) do
    execute_normal(state, buf, range, keys, state.workspace.editing.mode_state)
  end

  def execute(state, {:execute_ex_command, {:terminal, []}}) do
    execute_terminal(state)
  end

  def execute(state, {:execute_ex_command, {:unknown, raw}}) do
    Minga.Log.debug(:editor, "Unknown ex command: #{raw}")
    state
  end

  def execute(state, {:execute_ex_command, {:open_config, []}}), do: execute(state, :open_config)

  # ── Open config file ─────────────────────────────────────────────────────

  def execute(
        %{feedback: %{config_problem: {%Minga.Config.LoadFailure{path: path, line: line}, id}}} =
          state,
        :open_config
      ) do
    result =
      BufferRegistry.open_or_activate_path(state, path,
        existing_target: :tab,
        start_opts: [allow_missing: true]
      )

    case result do
      {:ok, opened, buffer, _disposition} ->
        if line, do: Buffer.move_to(buffer, {line - 1, 0})
        %{opened | feedback: MingaEditor.State.Feedback.dismiss_notification(opened.feedback, id)}

      {:error, reason} ->
        NoticeWorkflow.publish_failure(state, "Could not open #{path}: #{inspect(reason)}")
    end
  end

  def execute(state, :open_config) do
    config_path =
      try do
        Config.config_path()
      catch
        :exit, _ -> Path.join(Minga.UserPaths.config_dir!(), "config.exs")
      end

    config_dir = Path.dirname(config_path)
    File.mkdir_p(config_dir)

    unless File.exists?(config_path) do
      File.write!(config_path, """
      use Minga.Config

      # Logging: change to :debug when troubleshooting, then restart Minga
      set :log_level, :info

      # MCP server: lets external tools such as Claude Code or Codex connect to this running editor.
      #   :off        nothing can connect (default)
      #   :read_only  they can read editor context, diagnostics and messages, and jump to a location
      #   :sessions   the above, plus running Minga agent sessions
      # After enabling it, run :mcp-setup to connect a tool.
      set :mcp_server, :off

      # Agent permissions (beta): ask before the agent edits files or runs commands
      # set :agent_tool_approval, :destructive

      # Options
      # set :tab_width, 2
      # set :line_numbers, :hybrid
      # set :autopair, true
      # set :scroll_margin, 5

      # Enable LSP to start when opening a buffer
      # set :lsp_auto_start, true

      # Font (GUI backend only; no effect in TUI mode)
      # set :font_family, "JetBrains Mono"
      # set :font_size, 14
      # set :font_weight, :regular
      # set :font_ligatures, true

      # Per-filetype overrides
      # for_filetype :go, tab_width: 8
      # for_filetype :python, tab_width: 4

      # Keybindings
      # bind :normal, "SPC g s", :git_status, "Git status"

      # Custom commands
      # command :git_status, "Show git status" do
      #   {output, _} = System.cmd("git", ["status", "--short"])
      #   Minga.API.message(output)
      # end

      # Hooks
      # on :after_save, fn _buf, path ->
      #   System.cmd("mix", ["format", path])
      # end
      """)
    end

    case Commands.start_buffer(config_path, state.interaction.options_server) do
      {:ok, pid} ->
        MingaEditor.Handlers.BufferRegistry.add_buffer(state, pid)

      {:error, reason} ->
        Minga.Log.warning(:editor, "Failed to open config: #{inspect(reason)}")
        state
    end
  end

  @doc "Executes a parsed Ex command with an optional leaving mode state for range resolution."
  @spec execute_ex_command(state(), Minga.Command.Parser.parsed(), Mode.state() | nil) ::
          state()
  def execute_ex_command(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:substitute, range, pattern, replacement, flags},
        leaving_mode_state
      ) do
    do_execute_substitute(state, buf, range, pattern, replacement, flags, leaving_mode_state)
  end

  def execute_ex_command(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:sort, range, flags},
        leaving_mode_state
      )
      when is_pid(buf) do
    execute_sort(state, buf, range, flags, leaving_mode_state)
  end

  def execute_ex_command(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:minga_review, range, decision},
        leaving_mode_state
      )
      when is_pid(buf) do
    execute_minga_review(state, buf, range, decision, leaving_mode_state)
  end

  def execute_ex_command(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:normal, range, keys},
        leaving_mode_state
      )
      when is_pid(buf) and is_binary(keys) do
    execute_normal(state, buf, range, keys, leaving_mode_state)
  end

  def execute_ex_command(state, parsed, _leaving_mode_state),
    do: execute(state, {:execute_ex_command, parsed})

  @spec do_execute_substitute(
          state(),
          pid() | nil,
          Minga.Command.Parser.range(),
          String.t(),
          String.t(),
          [atom()],
          Mode.state() | nil
        ) :: state()
  defp do_execute_substitute(
         state,
         buf,
         range,
         pattern,
         replacement,
         flags,
         leaving_mode_state
       ) do
    global? = :global in flags
    confirm? = :confirm in flags

    case ex_line_target(leaving_mode_state || state.workspace.editing.mode_state, buf, range) do
      {:ok, target} ->
        if confirm? do
          SearchCommands.start_substitute_confirm(
            state,
            buf,
            target,
            pattern,
            replacement,
            global?
          )
        else
          SearchCommands.execute_substitute(state, buf, target, pattern, replacement, global?)
        end

      {:error, :stale_selection} ->
        stale_ex_selection(state)
    end
  end

  @doc "Applies a correlated native file-dialog result to its BEAM-owned origin."
  @spec handle_file_dialog_result(
          state(),
          non_neg_integer(),
          :cancel | {:open, [String.t()]} | {:save_as, String.t()}
        ) :: state()
  def handle_file_dialog_result(%EditorState{} = state, request_id, result)
      when request_id in 0..0xFFFFFFFF do
    case FrontendState.take_file_dialog(state.frontend, request_id) do
      {:ok, request, frontend} ->
        state
        |> EditorState.accept_file_dialog_transition(frontend)
        |> apply_file_dialog_result(request, result)

      :stale ->
        Minga.Log.warning(:editor, "Ignored stale native file-dialog result #{request_id}")
        state
    end
  end

  @spec save_unnamed_buffer(state(), pid()) :: state()
  defp save_unnamed_buffer(state, buf) do
    if FrontendCapabilities.gui?(state.frontend.capabilities) do
      request_file_dialog(state, {:save_as, buf})
    else
      NoticeWorkflow.publish(state, "No file name — use :w <filename>")
    end
  end

  @spec save_named_buffer(state()) :: state()
  defp save_named_buffer(state) do
    {_status, state} = save_buffer(state, state.workspace.buffers.active, :save)
    state
  end

  @spec request_file_dialog(state(), :open | {:save_as, pid()}) :: state()
  defp request_file_dialog(%EditorState{} = state, {:save_as, buffer} = request) do
    cond do
      InFileReview.rejecting_buffer?(state, buffer) ->
        EditorState.hold_review_operation(state, request, &request_file_dialog(&1, request))

      BufferRegistry.buffer_tracked?(state, buffer) ->
        request_available_file_dialog(state, request)

      true ->
        NoticeWorkflow.publish_failure(state, "Save As failed: original buffer is no longer open")
    end
  end

  defp request_file_dialog(%EditorState{} = state, :open),
    do: request_available_file_dialog(state, :open)

  @spec request_available_file_dialog(state(), :open | {:save_as, pid()}) :: state()
  defp request_available_file_dialog(state, request) do
    if FrontendCapabilities.gui?(state.frontend.capabilities) do
      begin_file_dialog_request(state, request)
    else
      NoticeWorkflow.publish(state, "Native file dialogs require the macOS GUI")
    end
  end

  @spec begin_file_dialog_request(state(), :open | {:save_as, pid()}) :: state()
  defp begin_file_dialog_request(state, request) do
    case FrontendState.begin_file_dialog(state.frontend, request) do
      {:ok, request_id, frontend} ->
        state = EditorState.accept_file_dialog_transition(state, frontend)
        emit_file_dialog_request(state, request_id, request)

      {:error, :busy} ->
        NoticeWorkflow.publish(state, "A file dialog is already open")
    end
  end

  @spec emit_file_dialog_request(state(), non_neg_integer(), :open | {:save_as, pid()}) :: state()
  defp emit_file_dialog_request(state, request_id, request) do
    {request_type, suggested_path} = file_dialog_request_payload(request)
    command = Protocol.encode_gui_request(request_id, request_type, suggested_path)

    case MingaEditor.Frontend.send_lifecycle_command(state.frontend.port_manager, command) do
      :accepted -> state
      admission -> reject_file_dialog_request(state, request_id, admission)
    end
  catch
    :exit, reason -> reject_file_dialog_request(state, request_id, reason)
  end

  @spec file_dialog_request_payload(:open | {:save_as, pid()}) ::
          {Protocol.file_dialog_request_type(), String.t()}
  defp file_dialog_request_payload(:open), do: {:open, ""}

  defp file_dialog_request_payload({:save_as, buffer}) do
    suggested_path = Buffer.file_path(buffer) || Helpers.buffer_display_name(buffer)
    {:save_as, suggested_path}
  end

  @spec reject_file_dialog_request(state(), non_neg_integer(), term()) :: state()
  defp reject_file_dialog_request(state, request_id, reason) do
    frontend = FrontendState.cancel_file_dialog(state.frontend, request_id)
    Minga.Log.warning(:editor, "Native file dialog was not admitted: #{inspect(reason)}")

    state
    |> EditorState.accept_file_dialog_transition(frontend)
    |> NoticeWorkflow.publish_failure("Could not open native file dialog")
  end

  @spec apply_file_dialog_result(
          state(),
          FrontendState.file_dialog_request(),
          :cancel | {:open, [String.t()]} | {:save_as, String.t()}
        ) :: state()
  defp apply_file_dialog_result(state, _request, :cancel), do: state

  defp apply_file_dialog_result(state, {:open, _request_id}, {:open, paths}),
    do: Enum.reduce(paths, state, &open_dialog_path/2)

  defp apply_file_dialog_result(
         state,
         {:save_as, _request_id, buffer},
         {:save_as, path}
       ),
       do: admit_confirmed_save_as(state, {:save_as, buffer, Path.expand(path), make_ref()})

  defp apply_file_dialog_result(state, request, result) do
    Minga.Log.warning(
      :editor,
      "Ignored mismatched native file-dialog result: request=#{inspect(request)} result=#{inspect(result)}"
    )

    state
  end

  @spec open_dialog_path(String.t(), state()) :: state()
  defp open_dialog_path(path, state) do
    case BufferRegistry.open_file_by_path_result(state, path) do
      {:ok, next_state} ->
        next_state

      {:error, reason} ->
        NoticeWorkflow.publish_failure(state, "Could not open #{path}: #{inspect(reason)}")
    end
  end

  # ── Filetype change ──────────────────────────────────────────────────────

  @doc """
  Changes the active buffer's filetype and triggers a highlight reparse.

  Used by the language picker (`LanguageSource.on_select`) and the `:set ft=`
  ex command. Centralizes the side effects so both paths stay in sync.
  """
  @spec apply_filetype_change(state(), atom()) :: state()
  def apply_filetype_change(state, filetype) when is_atom(filetype) do
    buf = state.workspace.buffers.active

    if is_pid(buf) do
      try do
        Buffer.set_filetype(buf, filetype)
        state = setup_highlight_or_defer(state)
        NoticeWorkflow.publish(state, "Language: #{filetype}")
      catch
        :exit, _ ->
          NoticeWorkflow.publish(state, "No active buffer")
      end
    else
      NoticeWorkflow.publish(state, "No active buffer")
    end
  end

  # ── Reload config ──────────────────────────────────────────────────────────

  # The reload reads project-local configuration from the project this editor has open.
  # The root travels as data with the request: the reload runs off the Editor and reads no directory of its own.
  @spec reload_config(state()) :: state()
  def reload_config(state),
    do: reload_config(state, Minga.Config, [state.workspace.file_tree.project_root])

  @doc "Schedules config reload through an explicit reload implementation."
  @spec reload_config(state(), module()) :: state()
  def reload_config(state, reload_module) when is_atom(reload_module),
    do: reload_config(state, reload_module, [])

  @spec reload_config(state(), (state() -> {:ok | {:error, String.t()}, state()})) :: state()
  def reload_config(state, reload_fun) when is_function(reload_fun, 1) do
    state = cleanup_reload_state(state)
    {result, state} = reload_fun.(state)
    ConfigReloadEffect.finish(state, result)
  end

  @doc "Schedules config reload with explicit data arguments for the reload implementation."
  @spec reload_config(state(), module(), [term()]) :: state()
  def reload_config(state, reload_module, reload_args)
      when is_atom(reload_module) and is_list(reload_args) do
    request = ConfigReloadEffect.request(reload_module, reload_args)

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _request_id, _disposition} ->
        state
        |> cleanup_reload_state()
        |> NoticeWorkflow.publish("Reloading config…")

      {:error, :queue_full} ->
        NoticeWorkflow.publish(state, "Config reload already in progress")

      {:error, reason} ->
        config_reload_admission_failure(state, reason)
    end
  catch
    :exit, reason -> config_reload_admission_failure(state, reason)
  end

  @spec config_reload_admission_failure(state(), term()) :: state()
  defp config_reload_admission_failure(state, reason) do
    ConfigReloadEffect.finish(
      state,
      {:error, "could not schedule config reload: #{inspect(reason)}"}
    )
  end

  @spec cleanup_reload_state(state()) :: state()
  defp cleanup_reload_state(state) do
    state
    |> MingaEditor.Handlers.Notifications.dismiss_config_reload_offer()
    |> MingaEditor.FeatureStateWorkflow.drop_source(:config)
    |> MingaEditor.FeatureStateWorkflow.drop_extension_sources()
  end

  # ── Alternate file ───────────────────────────────────────────────────────

  @spec alternate_file(state()) :: state()
  def alternate_file(%{workspace: %{buffers: %{active: buf}}} = state) when is_pid(buf) do
    file_path = Buffer.file_path(buf)
    filetype = Buffer.filetype(buf)
    open_alternate(state, file_path, filetype)
  end

  def alternate_file(state),
    do: NoticeWorkflow.publish(state, "No active buffer")

  @spec open_alternate(state(), String.t() | nil, atom()) :: state()
  defp open_alternate(state, nil, _filetype),
    do: NoticeWorkflow.publish(state, "Buffer has no file path")

  defp open_alternate(state, file_path, filetype) do
    project_root = Minga.Project.root() || Path.dirname(file_path)
    candidates = Minga.Project.alternate_candidates(file_path, filetype, project_root)

    case Enum.find(candidates, &File.exists?/1) do
      nil ->
        NoticeWorkflow.publish(
          state,
          "No alternate file found for #{Path.basename(file_path)}"
        )

      alt_path ->
        execute(state, {:execute_ex_command, {:edit, alt_path}})
    end
  end

  # ── Pinned files ──────────────────────────────────────────────────────────

  @doc "Opens the file pinned at the slot the command names (`pinned_goto_1` to `pinned_goto_4`)."
  @spec pinned_goto(state(), atom()) :: state()
  def pinned_goto(state, cmd) do
    case Atom.to_string(cmd) do
      "pinned_goto_" <> <<slot>> when slot in ?1..?4 ->
        MingaEditor.PinWorkflow.goto(state, slot - ?0)

      _other ->
        state
    end
  end

  # ── Private buffer helpers ────────────────────────────────────────────────

  @spec execute_terminal(state()) :: state()
  defp execute_terminal(state) do
    NoticeWorkflow.publish(state, "Terminal not yet available")
  end

  @spec open_file(state(), String.t()) :: state()
  defp open_file(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         file_path
       ) do
    file_ref = ProjectFileRef.from_file_path(file_path)

    case existing_file_tab(state, tb, file_ref) do
      %Tab{id: id} -> MingaEditor.TabWorkflow.switch(state, id)
      nil -> start_file_buffer(state, file_path)
    end
  end

  defp open_file(state, file_path) do
    start_file_buffer(state, file_path)
  end

  @spec existing_file_tab(state(), TabBar.t(), ProjectFileRef.t()) :: Tab.t() | nil
  defp existing_file_tab(state, tb, file_ref) do
    if active_buffer_matches_file_ref?(state, file_ref) do
      MingaEditor.Shell.Runtime.active_tab(state.shell_runtime)
    else
      TabBar.find_file_tab(tb, file_ref)
    end
  end

  @spec active_buffer_matches_file_ref?(state(), ProjectFileRef.t()) :: boolean()
  defp active_buffer_matches_file_ref?(
         %{workspace: %{buffers: %{active: active}}} = state,
         %ProjectFileRef{} = file_ref
       )
       when is_pid(active) do
    case outgoing_file_path(state, active) do
      path when is_binary(path) ->
        ProjectFileRef.equal?(ProjectFileRef.from_file_path(path), file_ref)

      nil ->
        false
    end
  end

  defp active_buffer_matches_file_ref?(_state, _file_ref), do: false

  @spec start_file_buffer(state(), String.t()) :: state()
  defp start_file_buffer(state, file_path) do
    case Commands.start_buffer(file_path, state.interaction.options_server,
           allow_missing: true,
           events_registry: state.extension_surfaces.events_registry
         ) do
      {:ok, pid} ->
        state
        |> Commands.add_buffer(pid)
        |> MessageLog.record_file("Opened", Buffer.file_path(pid))

      {:error, reason} ->
        NoticeWorkflow.publish_failure(state, "Could not open #{file_path}: #{inspect(reason)}")
    end
  end

  @spec switch_to_buffer(state(), non_neg_integer()) :: state()
  defp switch_to_buffer(
         %{
           shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}},
           workspace: %{buffers: %{list: buffers}}
         } = state,
         idx
       ) do
    target_buf = Enum.at(buffers, idx)

    case find_tab_for_buffer(tb, target_buf) do
      nil -> MingaEditor.BufferActivation.activate(state, idx)
      tab_id when tab_id == tb.active_id -> MingaEditor.BufferActivation.activate(state, idx)
      tab_id -> MingaEditor.TabWorkflow.switch(state, tab_id)
    end
  end

  defp switch_to_buffer(state, idx), do: MingaEditor.BufferActivation.activate(state, idx)

  @typep cycle_target :: {:buffer, pid()} | {:conversation, MingaEditor.State.Conversation.id()}

  @spec next_buffer(state()) :: state()
  defp next_buffer(%{workspace: %{buffers: %{list: buffers}}} = state) do
    buffers
    |> cycle_entries(state)
    |> cycle_from_active(state, current_cycle_target(state), 1)
  end

  defp next_buffer(state), do: state

  @spec prev_buffer(state()) :: state()
  defp prev_buffer(%{workspace: %{buffers: %{list: buffers}}} = state) do
    buffers
    |> cycle_entries(state)
    |> cycle_from_active(state, current_cycle_target(state), -1)
  end

  defp prev_buffer(state), do: state

  @spec current_cycle_target(state()) :: cycle_target() | nil
  defp current_cycle_target(state) do
    case MingaEditor.State.Conversations.focused_id(state) do
      id when is_binary(id) ->
        {:conversation, id}

      nil ->
        case state.workspace.buffers.active do
          pid when is_pid(pid) -> {:buffer, pid}
          _none -> nil
        end
    end
  end

  @spec cycle_entries([pid()], state()) :: [cycle_target()]
  defp cycle_entries(buffers, state) do
    buffer_entries =
      buffers
      |> buffer_cycle_order(state)
      |> Enum.map(&{:buffer, &1})

    conversation_entries =
      state.conversations
      |> Map.values()
      |> Enum.sort_by(& &1.opened_order)
      |> Enum.map(&{:conversation, &1.id})

    buffer_entries ++ conversation_entries
  end

  # Cycles through open buffers (current tab plus dedicated file tabs) and open conversations.
  # Dedicated buffer targets switch tab focus; inline targets switch in-place; conversations open or focus their pane.
  # Resting views such as `*home*` (where neither a buffer nor a conversation is focused) leave hidden files alone.
  @spec cycle_from_active([cycle_target()], state(), cycle_target() | nil, 1 | -1) :: state()
  defp cycle_from_active(_entries, state, nil, _step), do: state

  defp cycle_from_active([_, _ | _] = entries, state, current, step) do
    active_index = Enum.find_index(entries, &(&1 == current)) || 0
    target_index = rem(active_index + step + length(entries), length(entries))
    activate_cycle_target(state, Enum.at(entries, target_index))
  end

  defp cycle_from_active(_entries, state, _current, _step), do: state

  @spec activate_cycle_target(state(), cycle_target()) :: state()
  defp activate_cycle_target(state, {:conversation, id}),
    do: MingaEditor.State.Conversations.open_in_split(state, id)

  defp activate_cycle_target(state, {:buffer, target_buf}) do
    case MingaEditor.State.Windows.active_struct(state.workspace.windows) do
      %MingaEditor.Window{content: {:agent_chat, id}} when is_binary(id) ->
        focus_buffer_from_conversation(state, id, target_buf)

      %MingaEditor.Window{content: {:subagent_peek, {parent, _identity}}} ->
        focus_buffer_from_peek(state, parent, target_buf)

      _ordinary ->
        cycle_buffer_in_tab(state, target_buf)
    end
  end

  @spec focus_buffer_from_conversation(state(), MingaEditor.State.Conversation.id(), pid()) ::
          state()
  defp focus_buffer_from_conversation(state, conversation_id, target_buf) do
    case MingaEditor.State.Windows.find_by_buffer(state.workspace.windows, target_buf) do
      {window_id, _window} ->
        MingaEditor.WindowFocus.focus(state, window_id)

      nil ->
        focused = MingaEditor.Agent.ConversationWorkflow.focus_source(state, conversation_id)

        if ordinary_window_active?(focused),
          do: cycle_buffer_in_tab(focused, target_buf),
          else: focused
    end
  end

  @spec focus_buffer_from_peek(state(), MingaEditor.Window.id(), pid()) :: state()
  defp focus_buffer_from_peek(state, parent, target_buf) do
    case MingaEditor.State.Windows.find_by_buffer(state.workspace.windows, target_buf) do
      {window_id, _window} ->
        MingaEditor.WindowFocus.focus(state, window_id)

      nil ->
        case MingaEditor.State.Conversations.window_id(state.workspace.windows, parent) do
          id when is_binary(id) ->
            focus_buffer_from_conversation(state, id, target_buf)

          nil ->
            case MingaEditor.State.Windows.first_ordinary(state.workspace.windows) do
              nil ->
                state

              ordinary ->
                state
                |> MingaEditor.WindowFocus.focus(ordinary)
                |> cycle_buffer_in_tab(target_buf)
            end
        end
    end
  end

  @spec ordinary_window_active?(state()) :: boolean()
  defp ordinary_window_active?(state) do
    case MingaEditor.State.Windows.active_struct(state.workspace.windows) do
      %MingaEditor.Window{} = window -> MingaEditor.State.Windows.ordinary?(window)
      nil -> false
    end
  end

  @spec buffer_cycle_order([pid()], state()) :: [pid()]
  defp buffer_cycle_order(buffers, %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}}) do
    tab_buffers = visible_file_tab_buffers(tb)
    buffers ++ Enum.reject(tab_buffers, &(&1 in buffers))
  end

  defp buffer_cycle_order(buffers, _state), do: buffers

  @spec visible_file_tab_buffers(TabBar.t()) :: [pid()]
  defp visible_file_tab_buffers(%TabBar{} = tb) do
    Enum.flat_map(TabBar.visible_file_tabs(tb), fn tab ->
      case tab_context_active_buffer(tab) do
        pid when is_pid(pid) -> [pid]
        _ -> []
      end
    end)
  end

  @spec cycle_buffer_in_tab(state(), pid() | nil) :: state()
  defp cycle_buffer_in_tab(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         target_buf
       ) do
    case find_tab_for_buffer(tb, target_buf) do
      nil -> switch_to_buffer_pid(state, target_buf)
      tab_id when tab_id == tb.active_id -> switch_to_buffer_pid(state, target_buf)
      tab_id -> MingaEditor.TabWorkflow.switch(state, tab_id)
    end
  end

  defp cycle_buffer_in_tab(state, target_buf), do: switch_to_buffer_pid(state, target_buf)

  @spec switch_to_buffer_pid(state(), pid() | nil) :: state()
  defp switch_to_buffer_pid(state, nil), do: state

  defp switch_to_buffer_pid(%{workspace: %{buffers: %{list: buffers}}} = state, target_buf) do
    case Enum.find_index(buffers, &(&1 == target_buf)) do
      nil -> state
      idx -> MingaEditor.BufferActivation.activate(state, idx)
    end
  end

  # Finds the file tab whose snapshotted context has `target_buf` as the
  # active buffer. Returns `nil` when no tab matches (the buffer was
  # opened inline in the current tab via `:b<n>` or similar).
  @spec find_tab_for_buffer(TabBar.t(), pid() | nil) :: Tab.id() | nil
  defp find_tab_for_buffer(_tb, nil), do: nil

  defp find_tab_for_buffer(%TabBar{} = tb, target_buf) do
    Enum.find_value(TabBar.visible_file_tabs(tb), fn %{id: id} = tab ->
      case tab_context_active_buffer(tab) do
        ^target_buf -> id
        _ -> nil
      end
    end)
  end

  @spec tab_context_active_buffer(Tab.t() | term()) :: pid() | nil
  defp tab_context_active_buffer(%{context: context}) when is_map(context) do
    case TabContext.to_workspace_map(context) do
      %{buffers: %Buffers{active: pid}} when is_pid(pid) -> pid
      _ -> nil
    end
  end

  defp tab_context_active_buffer(_tab), do: nil

  @spec outgoing_file_path(state(), pid()) :: Path.t() | nil
  defp outgoing_file_path(state, buffer) do
    if InFileReview.rejecting_buffer?(state, buffer),
      do: FileIdentities.path(state.buffer_lifecycle.file_identities, buffer),
      else: Buffer.file_path(buffer)
  catch
    :exit, _ -> nil
  end

  @spec kill_active_tab(state(), kill_intent()) :: state()
  defp kill_active_tab(state, intent) do
    cond do
      MingaEditor.Shell.Traditional.TaskReviewWorkflow.focused(state) ->
        MingaEditor.Shell.Traditional.TaskReviewWorkflow.close(state)

      focused_help_popup?(state) ->
        PopupLifecycle.close_active_popup(state)

      true ->
        kill_active_listed_tab(state, intent)
    end
  end

  @spec focused_help_popup?(state()) :: boolean()
  defp focused_help_popup?(%{workspace: %{buffers: %{help: pid, active: pid}}} = state)
       when is_pid(pid),
       do: PopupLifecycle.active_is_popup?(state)

  defp focused_help_popup?(_state), do: false

  @spec kill_active_listed_tab(state(), kill_intent()) :: state()
  defp kill_active_listed_tab(%{workspace: %{windows: windows}} = state, intent) do
    case MingaEditor.State.Windows.active_struct(windows) do
      %{content: {:agent_chat, id}} when is_binary(id) ->
        MingaEditor.Agent.ConversationWorkflow.close_conversation(state, id)

      %{content: {:subagent_peek, _}} ->
        MingaEditor.Agent.SubagentPeekWorkflow.close(state)

      _ordinary ->
        remove_current_buffer(state, intent)
    end
  end

  @spec remove_current_buffer(state(), kill_intent()) :: state()
  defp remove_current_buffer(
         %{workspace: %{buffers: %{active: buf, list: [_ | _] = buffers, active_index: idx} = bs}} =
           state,
         intent
       )
       when is_pid(buf) do
    case kill_decision(buf, intent) do
      :persistent ->
        clear_persistent_buffer(state, buffers, idx, bs, buf)

      :refuse ->
        NoticeWorkflow.publish(state, "Buffer has unsaved changes. Use SPC b X to force kill.")

      :destroy ->
        destroy_current_buffer(state, buffers, idx, bs, buf)
    end
  end

  defp remove_current_buffer(state, _intent), do: state

  defp kill_decision(buf, intent) when is_pid(buf) do
    try do
      case {Buffer.persistent?(buf), intent} do
        {true, _} ->
          :persistent

        {false, :force} ->
          :destroy

        {false, :ordinary} ->
          if Buffer.dirty?(buf), do: :refuse, else: :destroy
      end
    catch
      :exit, _ -> :destroy
    end
  end

  defp kill_decision(_buf, _intent), do: :destroy

  defp clear_persistent_buffer(state, buffers, idx, bs, buf) do
    try do
      :ok = Buffer.replace_generated_content(buf, "")
      NoticeWorkflow.publish(state, "Buffer is persistent — content cleared")
    catch
      :exit, _ -> destroy_current_buffer(state, buffers, idx, bs, buf)
    end
  end

  @spec destroy_current_buffer(
          state(),
          [pid()],
          non_neg_integer(),
          Buffers.t(),
          pid()
        ) :: state()
  defp destroy_current_buffer(state, _buffers, _idx, _bs, buf) do
    case Buffer.prepare_close(buf) do
      :ok ->
        destroy_released_buffer(state, buf)

      {:error, reason} ->
        NoticeWorkflow.publish_failure(
          state,
          "Could not discard the buffer's swap: #{inspect(reason)}"
        )
    end
  end

  @spec destroy_released_buffer(state(), pid()) :: state()
  defp destroy_released_buffer(state, buf) do
    {buf_name, source} = close_source(buf)
    captured_cursor = BufferRegistry.capture_closed_cursor(state, buf, source)
    old_buffer = state.workspace.buffers.active

    :ok = complete_active_wait_on_close(state)

    try do
      Minga.Events.broadcast(
        :buffer_closed,
        %Minga.Events.BufferClosedEvent{buffer: buf, path: source || :scratch},
        state.extension_surfaces.events_registry
      )

      GenServer.stop(buf, :normal)
    catch
      :exit, _ -> :ok
    end

    state = HighlightSync.close_buffer(state, buf)

    state = MessageLog.log_file(state, "Closed", "Closed: #{buf_name}", source)

    state =
      state
      |> BufferRegistry.remove_retired_buffer(buf)
      |> BufferRegistry.record_captured_cursor(captured_cursor)

    case state.workspace.buffers.list do
      [] ->
        restore_after_last_buffer(state)

      _retained ->
        MingaEditor.BufferActivation.activate(state, state.workspace.buffers,
          notify_shell?: false,
          old_buffer: old_buffer
        )
    end
  end

  @doc """
  Handles Session notifications for an extension shell that owns its own attachment.
  The traditional shell's conversations are handled by the editor registry.
  """
  @spec handle_agent_session_down(state(), pid(), term()) :: state()
  def handle_agent_session_down(state, session_pid, reason) do
    state = Workflow.ensure_available(state)

    if reason == :noconnection or
         (is_tuple(reason) and elem(reason, 0) in [:noconnection, :nodedown]) do
      handle_remote_session_disconnected(state, session_pid)
    else
      {state, owned?} = update_active_shell_session_down(state, session_pid, reason)

      if owned?,
        do: finish_owned_session_down(state, reason),
        else: handle_unowned_session_down(state, session_pid, reason)
    end
  end

  @type session_restart_ownership :: {:owned, state()} | {:stale, state()}

  @doc "Normalizes shell identity and returns whether the old session is still owned."
  @spec prepare_agent_session_restart(state(), pid()) :: session_restart_ownership()
  def prepare_agent_session_restart(state, old_pid) when is_pid(old_pid) do
    state = Workflow.ensure_available(state)

    owned? =
      Runtime.owns_agent_session?(state.shell_runtime, Workflow.resolved_entries(state), old_pid)

    session_restart_ownership(state, owned?)
  end

  @spec session_restart_ownership(state(), boolean()) :: session_restart_ownership()
  defp session_restart_ownership(state, true), do: {:owned, state}
  defp session_restart_ownership(state, false), do: {:stale, state}

  @doc "Refreshes editor state after SessionManager restarts a managed session."
  @spec handle_agent_session_restarted(state(), String.t(), pid(), pid(), term()) :: state()
  def handle_agent_session_restarted(state, _session_id, old_pid, new_pid, reason) do
    state = Workflow.ensure_available(state)

    {runtime, _handled?, persistence_changes} =
      Runtime.route_session_restarted(
        state.shell_runtime,
        Workflow.resolved_entries(state),
        old_pid,
        new_pid,
        reason
      )

    %{state | shell_runtime: persist_shell_changes(runtime, persistence_changes)}
  end

  @spec update_active_shell_session_down(state(), pid(), term()) :: {state(), boolean()}
  defp update_active_shell_session_down(state, session_pid, reason) do
    {runtime, owned?, persistence_change} =
      Runtime.route_session_down(state.shell_runtime, session_pid, reason)

    runtime = persist_shell_changes(runtime, List.wrap(persistence_change))
    {%{state | shell_runtime: runtime}, owned?}
  end

  @spec handle_unowned_session_down(state(), pid(), term()) :: state()
  defp handle_unowned_session_down(state, session_pid, reason) do
    {state, owned?} = update_stashed_shell_session_down(state, session_pid, reason)
    if owned?, do: finish_owned_session_down(state, reason), else: state
  end

  @spec finish_owned_session_down(state(), term()) :: state()
  defp finish_owned_session_down(state, reason) do
    msg =
      if reason in [:normal, :shutdown], do: "Agent session ended", else: "Agent session crashed"

    state
    |> TraditionalWorkflow.install_agent_spinner_stop()
    |> TraditionalWorkflow.install_agent_cache_reset()
    |> NoticeWorkflow.publish(msg)
  end

  @spec update_stashed_shell_session_down(state(), pid(), term()) :: {state(), boolean()}
  defp update_stashed_shell_session_down(state, session_pid, reason) do
    {runtime, handled?, persistence_changes} =
      Runtime.route_stashed_session_down(
        state.shell_runtime,
        Workflow.resolved_entries(state),
        session_pid,
        reason
      )

    runtime = persist_shell_changes(runtime, persistence_changes)

    if handled? do
      Minga.Log.info(:agent, "Agent session update applied to a stashed shell")
    end

    {%{state | shell_runtime: runtime}, handled?}
  end

  @spec handle_remote_session_disconnected(state(), pid()) :: state()
  defp handle_remote_session_disconnected(state, session_pid) do
    {state, handled?} = update_active_shell_remote_disconnected(state, session_pid)

    if handled? do
      finish_remote_session_disconnected(state)
    else
      handle_stashed_remote_session_disconnected(state, session_pid)
    end
  end

  defp update_active_shell_remote_disconnected(state, session_pid) do
    {runtime, handled?, persistence_change} =
      Runtime.route_remote_session_disconnected(state.shell_runtime, session_pid)

    runtime = persist_shell_changes(runtime, List.wrap(persistence_change))
    {%{state | shell_runtime: runtime}, handled?}
  end

  @spec handle_stashed_remote_session_disconnected(state(), pid()) :: state()
  defp handle_stashed_remote_session_disconnected(state, session_pid) do
    {runtime, handled?, persistence_changes} =
      Runtime.route_stashed_remote_session_disconnected(
        state.shell_runtime,
        Workflow.resolved_entries(state),
        session_pid
      )

    runtime = persist_shell_changes(runtime, persistence_changes)
    state = %{state | shell_runtime: runtime}

    if handled? do
      Minga.Log.info(:agent, "Remote disconnect applied to a stashed shell")
      finish_remote_session_disconnected(state)
    else
      state
    end
  end

  @spec finish_remote_session_disconnected(state()) :: state()
  defp finish_remote_session_disconnected(state) do
    state
    |> TraditionalWorkflow.install_agent_spinner_stop()
    |> NoticeWorkflow.publish("Remote agent disconnected, reconnecting...")
  end

  @spec persist_shell_changes(Runtime.t(), [Runtime.persistence_change()]) :: Runtime.t()
  defp persist_shell_changes(runtime, changes) do
    Enum.reduce(changes, runtime, fn {entry, _old_state, new_state}, runtime_acc ->
      persisted_state = persist_shell_state(entry.module, new_state)
      Runtime.accept_persisted_state(runtime_acc, entry, persisted_state)
    end)
  end

  @spec persist_shell_state(module(), MingaEditor.Shell.shell_state()) ::
          MingaEditor.Shell.shell_state()
  defp persist_shell_state(module, shell_state) do
    if function_exported?(module, :persist_shell_state, 1),
      do: module.persist_shell_state(shell_state),
      else: shell_state
  end

  # `:q` closes the smallest container first, like Vim. Only an exit can abandon unsaved buffers.
  @spec maybe_confirm_quit(state(), :quit | :quit_all) :: state()
  defp maybe_confirm_quit(%MingaEditor.State{} = state, :quit) do
    state = Workflow.ensure_available(state)

    if quit_would_exit_editor?(state) do
      with {:ok, state} <- FileTreeMutation.require_idle(state),
           {:ok, state} <- require_onboarding_save_idle(state) do
        origin = active_quit_target(state)

        ask_or_quit(state, {:quit, origin}, &close_pane_or_quit/1)
      else
        {_refused, state} ->
          state
      end
    else
      state |> DraftWorkflow.flush_background(:active) |> close_pane_or_quit()
    end
  end

  defp maybe_confirm_quit(%MingaEditor.State{} = state, :quit_all) do
    with {:ok, state} <- FileTreeMutation.require_idle(state),
         {:ok, state} <- require_onboarding_save_idle(state) do
      ask_or_quit(state, :quit_all, &shutdown_editor/1)
    else
      {_refused, state} ->
        state
    end
  end

  @spec maybe_confirm_restart(state()) :: state()
  defp maybe_confirm_restart(%MingaEditor.State{} = state) do
    if restart_supported?() do
      with {:ok, state} <- FileTreeMutation.require_idle(state),
           {:ok, state} <- require_onboarding_save_idle(state) do
        ask_or_quit(state, :restart_editor, :restart, &restart_editor_now/1)
      else
        {_refused, state} ->
          state
      end
    else
      NoticeWorkflow.publish(
        state,
        "This launcher cannot restart Minga automatically. Quit with SPC q q and reopen Minga."
      )
    end
  end

  @spec restart_supported?() :: boolean()
  defp restart_supported? do
    case Application.get_env(:minga, :restart_supported_fn) do
      fun when is_function(fun, 0) -> fun.()
      _other -> System.get_env("MINGA_RESTART_SUPPORTED") == "1"
    end
  end

  # `:q!` on the last window gives up the unsaved edits in the buffer in front, as in Vim, but not the edits in
  # your other buffers or the tasks Minga is working on: those still ask, and `s` saves every other file.
  @spec force_quit_editor(state()) :: state()
  defp force_quit_editor(state) do
    case require_onboarding_save_idle(state) do
      {:ok, state} ->
        {_, _, buffer} = target = active_quit_target(state)

        abandoned =
          case Conversations.focused_id(state) do
            id when is_binary(id) -> {:conversation, id}
            nil -> buffer
          end

        origin = {:force_quit, abandoned}

        after_review_inventory(state, {:force_quit, target}, fn current ->
          if active_quit_target(current) == target and quit_would_exit_editor?(current),
            do: confirm_force_quit(current, origin),
            else: current
        end)

      {:blocked, state} ->
        state
    end
  end

  @spec force_close_pane(state()) :: state()
  defp force_close_pane(state) do
    target = active_quit_target(state)

    after_review_inventory(state, {:force_close_pane, target}, fn current ->
      if active_quit_target(current) == target and not quit_would_exit_editor?(current) do
        current
        |> cancel_active_wait_request("discarded without saving")
        |> close_pane_or_quit()
      else
        current
      end
    end)
  end

  @spec confirm_force_quit(state(), QuitPrompt.origin()) :: state()
  defp confirm_force_quit(state, origin) do
    case quit_prompt(state, origin, confirm_quit_enabled?(state)) do
      nil ->
        state
        |> cancel_active_wait_request("discarded without saving")
        |> close_pane_or_quit()

      %QuitPrompt{} = prompt ->
        show_quit_prompt(state, prompt)
    end
  end

  @spec active_quit_target(state()) :: {Tab.id() | nil, Window.id() | nil, pid() | nil}
  defp active_quit_target(state) do
    tab = Runtime.active_tab(state.shell_runtime)
    {if(tab, do: tab.id), state.workspace.windows.active, state.workspace.buffers.active}
  end

  @spec ask_or_quit(state(), term(), QuitPrompt.origin(), (state() -> state())) :: state()
  defp ask_or_quit(state, key, origin \\ :editor, quit) do
    after_review_inventory(state, key, fn current ->
      if current_quit_target?(current, key) do
        case quit_prompt(current, origin, confirm_quit_enabled?(current)) do
          nil -> quit.(current)
          %QuitPrompt{} = prompt -> show_quit_prompt(current, prompt)
        end
      else
        current
      end
    end)
  end

  @spec current_quit_target?(state(), term()) :: boolean()
  defp current_quit_target?(state, {:quit, target}),
    do: active_quit_target(state) == target and quit_would_exit_editor?(state)

  defp current_quit_target?(_state, :quit_all), do: true
  defp current_quit_target?(_state, :restart_editor), do: true

  @spec after_review_inventory(state(), term(), (state() -> state())) :: state()
  defp after_review_inventory(state, key, operation) do
    if InFileReview.document_writes_pending?(state) do
      EditorState.hold_review_operation(state, key, &resume_review_inventory(&1, key, operation))
    else
      operation.(state)
    end
  end

  @spec resume_review_inventory(state(), term(), (state() -> state())) :: state()
  defp resume_review_inventory(state, key, operation) do
    if InFileReview.document_writes_pending?(state),
      do: after_review_inventory(state, key, operation),
      else: Ordered.enqueue_action(state, &after_review_inventory(&1, key, operation))
  end

  # What a quit puts at stake: your unsaved files (unless `confirm_quit` is off for editor quits),
  # unconfirmed agent drafts, and the tasks Minga is working on.
  @spec quit_prompt(state(), QuitPrompt.origin(), boolean()) :: QuitPrompt.t() | nil
  defp quit_prompt(state, origin, count_unsaved?) do
    dirty = dirty_quit_buffers(state, origin)
    unsaved = if count_unsaved?, do: length(dirty), else: Enum.count(dirty, &remote_dirty?/1)

    unsaved_drafts = length(DraftWorkflow.unconfirmed_owners(state, draft_scope_for(origin)))

    working = MingaEditor.Agent.WorkspaceStatus.working(state)

    QuitPrompt.at_stake(origin, unsaved, working, unsaved_drafts)
  end

  @spec draft_scope_for(QuitPrompt.origin()) :: DraftWorkflow.close_scope()
  defp draft_scope_for({:force_quit, {:conversation, id}}), do: {:except, id}
  defp draft_scope_for(_origin), do: :all

  @spec show_quit_prompt(state(), QuitPrompt.t()) :: state()
  defp show_quit_prompt(
         %{session: %{pending_quit: nil}, shell_runtime: %{state: %{modal: modal}}} = state,
         %QuitPrompt{} = prompt
       ) do
    case MingaEditor.State.ModalOverlay.tag(modal) do
      tag when tag in [:conflict, :picker, :prompt] ->
        state

      :completion ->
        state
        |> MingaEditor.CompletionHandling.dismiss()
        |> ActMenuWorkflow.replace(nil)
        |> install_quit_prompt(prompt)

      :command_completion ->
        state
        |> MingaEditor.Shell.Traditional.ModalWorkflow.close()
        |> ActMenuWorkflow.replace(nil)
        |> install_quit_prompt(prompt)

      :none ->
        state
        |> ActMenuWorkflow.replace(nil)
        |> install_quit_prompt(prompt)

      tag when tag in [:onboarding, :new_project] ->
        state
    end
  end

  defp show_quit_prompt(%{session: %{pending_quit: nil}} = state, %QuitPrompt{} = prompt) do
    state
    |> MingaEditor.Shell.Traditional.ActMenuWorkflow.replace(nil)
    |> install_quit_prompt(prompt)
  end

  defp show_quit_prompt(state, %QuitPrompt{}), do: state

  # Set `pending_quit` before revealing the target so any deferred confirm inside
  # `ConversationWorkflow.open/2` sees the active quit prompt and stays deferred.
  @spec install_quit_prompt(state(), QuitPrompt.t()) :: state()
  defp install_quit_prompt(state, %QuitPrompt{} = prompt) do
    %{state | session: SessionState.request_quit(state.session, prompt)}
    |> reveal_unsaved_target(prompt)
  end

  @spec reveal_unsaved_target(state(), QuitPrompt.t()) :: state()
  defp reveal_unsaved_target(state, %QuitPrompt{unsaved: unsaved, origin: origin})
       when unsaved > 0 do
    dirty_pids = state |> dirty_quit_buffers(origin) |> Enum.map(&elem(&1, 0))

    if dirty_pids == [] or showing_dirty_buffer?(state, dirty_pids) do
      state
    else
      reveal_unsaved_buffer(state, hd(dirty_pids))
    end
  end

  defp reveal_unsaved_target(state, %QuitPrompt{unsaved_drafts: unsaved_drafts, origin: origin})
       when unsaved_drafts > 0 do
    owners = DraftWorkflow.unconfirmed_owners(state, draft_scope_for(origin))

    if owners == [] or Conversations.focused_id(state) in owners do
      state
    else
      reveal_unsaved_conversation(state, hd(owners))
    end
  end

  defp reveal_unsaved_target(state, _prompt), do: state

  @spec showing_dirty_buffer?(state(), [pid()]) :: boolean()
  defp showing_dirty_buffer?(%{workspace: %{windows: %{map: map}}} = state, dirty_pids)
       when map_size(map) == 0 do
    Conversations.focused_id(state) == nil and state.workspace.buffers.active in dirty_pids
  end

  defp showing_dirty_buffer?(%{workspace: %{windows: windows}}, dirty_pids) do
    case MingaEditor.State.Windows.active_struct(windows) do
      %Window{content: {:buffer, buf}} -> buf in dirty_pids
      _other -> false
    end
  end

  @spec reveal_unsaved_buffer(state(), pid()) :: state()
  defp reveal_unsaved_buffer(state, target_buf) when is_pid(target_buf) do
    case find_window_for_buffer(state.workspace.windows, target_buf) do
      window_id when is_integer(window_id) ->
        MingaEditor.WindowFocus.focus(state, window_id)

      nil ->
        reveal_buffer_in_tab_or_source(state, target_buf)
    end
  end

  @spec find_window_for_buffer(MingaEditor.State.Windows.t(), pid()) :: Window.id() | nil
  defp find_window_for_buffer(%{map: map}, target_buf) do
    Enum.find_value(map, fn
      {id, %Window{content: {:buffer, ^target_buf}}} -> id
      _other -> nil
    end)
  end

  @spec reveal_buffer_in_tab_or_source(state(), pid()) :: state()
  defp reveal_buffer_in_tab_or_source(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         target_buf
       ) do
    case find_tab_containing_buffer(tb, target_buf) do
      nil ->
        focus_source_and_switch_buffer(state, target_buf)

      tab_id ->
        state =
          if tab_id == tb.active_id,
            do: state,
            else: MingaEditor.TabWorkflow.switch(state, tab_id)

        case find_window_for_buffer(state.workspace.windows, target_buf) do
          window_id when is_integer(window_id) ->
            MingaEditor.WindowFocus.focus(state, window_id)

          nil ->
            focus_source_and_switch_buffer(state, target_buf)
        end
    end
  end

  defp reveal_buffer_in_tab_or_source(state, target_buf),
    do: focus_source_and_switch_buffer(state, target_buf)

  @spec find_tab_containing_buffer(TabBar.t(), pid()) :: Tab.id() | nil
  defp find_tab_containing_buffer(%TabBar{} = tb, target_buf) do
    find_tab_for_buffer(tb, target_buf) ||
      Enum.find_value(TabBar.visible_file_tabs(tb), fn %{id: id} = tab ->
        if target_buf in tab_context_buffers(tab), do: id, else: nil
      end)
  end

  @spec tab_context_buffers(Tab.t() | term()) :: [pid()]
  defp tab_context_buffers(%{context: context}) when is_map(context) do
    case TabContext.to_workspace_map(context) do
      %{buffers: %Buffers{list: list}} when is_list(list) -> list
      _ -> []
    end
  end

  defp tab_context_buffers(_tab), do: []

  @spec focus_source_and_switch_buffer(state(), pid()) :: state()
  defp focus_source_and_switch_buffer(state, target_buf) do
    state =
      if Conversations.focused_id(state) != nil,
        do: ConversationWorkflow.focus_source(state),
        else: state

    switch_to_buffer_pid(state, target_buf)
  end

  @spec reveal_unsaved_conversation(state(), String.t()) :: state()
  defp reveal_unsaved_conversation(%{workspace: %{windows: %{map: map}}} = state, _owner)
       when map_size(map) == 0,
       do: state

  defp reveal_unsaved_conversation(state, owner) when is_binary(owner) do
    if Conversations.focused_id(state) == owner,
      do: state,
      else: ConversationWorkflow.open(state, owner)
  end

  @spec quit_prompt_blocked?(state()) :: boolean()
  defp quit_prompt_blocked?(%{session: %{pending_quit: pending}}) when pending != nil, do: true

  defp quit_prompt_blocked?(%{interaction: interaction, shell_runtime: %{state: %{modal: modal}}}) do
    Interaction.onboarding_save?(interaction) or
      MingaEditor.State.ModalOverlay.tag(modal) in [:conflict, :picker, :prompt]
  end

  defp quit_prompt_blocked?(%{interaction: interaction}),
    do: Interaction.onboarding_save?(interaction)

  defp quit_prompt_blocked?(_state), do: false

  @spec overlay_blocks_quit_prompt?(state()) :: boolean()
  defp overlay_blocks_quit_prompt?(%{shell_runtime: %{state: %{modal: modal}}}) do
    MingaEditor.State.ModalOverlay.tag(modal) in [:onboarding, :new_project]
  end

  defp overlay_blocks_quit_prompt?(_state), do: false

  @spec require_onboarding_save_idle(state()) :: {:ok, state()} | {:blocked, state()}
  defp require_onboarding_save_idle(state) do
    if Interaction.onboarding_save?(state.interaction) do
      {:blocked,
       NoticeWorkflow.publish(state, "Setup save in progress. Try again when it finishes.")}
    else
      {:ok, state}
    end
  end

  @spec answer_quit_prompt(state(), QuitPrompt.choice()) :: state()
  defp answer_quit_prompt(%{session: %{pending_quit: %QuitPrompt{saving: ref}}} = state, choice)
       when is_reference(ref) and choice != :cancel, do: state

  defp answer_quit_prompt(
         %{session: %{application_quit: {:saving, _}, pending_quit: %QuitPrompt{saving: ref}}} =
           state,
         :cancel
       )
       when is_reference(ref), do: cancel_pending_quit(state)

  defp answer_quit_prompt(
         %MingaEditor.State{session: %{pending_quit: %QuitPrompt{origin: origin}}} = state,
         choice
       ) do
    state = %{state | session: SessionState.clear_quit_request(state.session)}

    answer_quit(state, origin, choice)
  end

  defp answer_quit_prompt(state, _choice), do: state

  @spec answer_quit(state(), QuitPrompt.origin(), QuitPrompt.choice()) :: state()
  defp answer_quit(state, {:application, request_id}, choice),
    do: decide_application_quit(state, request_id, choice)

  defp answer_quit(state, :editor, :cancel),
    do: MingaEditor.Agent.ProjectMove.resume_pending_confirm(state, notify_if_blocked?: false)

  defp answer_quit(state, :restart, :cancel),
    do: MingaEditor.Agent.ProjectMove.resume_pending_confirm(state, notify_if_blocked?: false)

  defp answer_quit(state, {:force_quit, _abandoned}, :cancel),
    do: MingaEditor.Agent.ProjectMove.resume_pending_confirm(state, notify_if_blocked?: false)

  defp answer_quit(state, {:force_quit, _abandoned} = origin, :save),
    do: save_quit_buffers(state, origin, [])

  defp answer_quit(state, {:force_quit, _abandoned}, :discard) do
    after_review_inventory(state, :discard_quit, fn current ->
      :ok = WaitRequests.cancel_all("discarded after quit confirmation")
      current |> transition_quit_to_normal() |> shutdown_editor()
    end)
  end

  defp answer_quit(state, :editor, :save), do: save_quit_buffers(state, :editor, [])

  defp answer_quit(state, :restart, :save), do: save_quit_buffers(state, :restart, [])

  defp answer_quit(state, :editor, :discard) do
    after_review_inventory(state, :discard_quit, fn current ->
      if any_buffer_dirty?(current),
        do: WaitRequests.cancel_all("discarded after quit confirmation")

      current |> transition_quit_to_normal() |> shutdown_editor()
    end)
  end

  defp answer_quit(state, :restart, :discard) do
    after_review_inventory(state, :discard_restart, fn current ->
      if any_buffer_dirty?(current),
        do: WaitRequests.cancel_all("discarded after restart confirmation")

      current |> transition_quit_to_normal() |> restart_editor_now()
    end)
  end

  @spec transition_quit_to_normal(state()) :: state()
  defp transition_quit_to_normal(%{workspace: %{editing: %{mode: :normal} = vim}} = state) do
    cleaned = vim |> VimState.normalize() |> VimState.cancel_normal_input()
    %{state | workspace: MingaEditor.Session.State.set_editing(state.workspace, cleaned)}
  end

  defp transition_quit_to_normal(state) do
    workspace = MingaEditor.Session.State.transition_mode(state.workspace, :normal)
    cleaned = VimState.cancel_normal_input(workspace.editing)
    %{state | workspace: MingaEditor.Session.State.set_editing(workspace, cleaned)}
  end

  @spec any_buffer_dirty?(state()) :: boolean()
  defp any_buffer_dirty?(state) do
    Enum.any?(BufferRegistry.buffer_inventory(state), fn pid ->
      try do
        Buffer.dirty?(pid)
      catch
        :exit, _ -> false
      end
    end)
  end

  @spec confirm_quit_enabled?(state()) :: boolean()
  defp confirm_quit_enabled?(state) do
    Minga.Config.Options.get(state.interaction.options_server, :confirm_quit)
  end

  # Validates a filetype name string against the Language registry.
  # Uses String.to_existing_atom to avoid atom table pollution from typos.
  @spec resolve_filetype(String.t()) :: {:ok, atom()} | {:error, String.t()}
  defp resolve_filetype(name) do
    atom = String.to_existing_atom(name)

    case Minga.Language.Registry.get(atom) do
      %Minga.Language{} -> {:ok, atom}
      nil -> {:error, "Unknown language: #{name}"}
    end
  rescue
    ArgumentError -> {:error, "Unknown language: #{name}"}
  end

  # Quitting a split closes only that pane. Only quitting the last window can exit the editor.
  @spec close_pane_or_quit(state()) :: state()
  defp close_pane_or_quit(%{workspace: %{windows: windows}} = state) do
    case MingaEditor.State.Windows.active_struct(windows) do
      %{content: {:agent_chat, id}} when is_binary(id) ->
        MingaEditor.Agent.ConversationWorkflow.close_conversation(state, id)

      %{content: {:subagent_peek, _}} ->
        MingaEditor.Agent.SubagentPeekWorkflow.close(state)

      _ordinary ->
        close_ordinary_pane_or_quit(state)
    end
  end

  @spec close_ordinary_pane_or_quit(state()) :: state()
  defp close_ordinary_pane_or_quit(state) do
    {state, active_tab} = Workflow.resolve_active_tab(state)

    case active_tab do
      %Tab{} -> close_ordinary_window(state)
      _ -> shutdown_editor(state)
    end
  end

  @spec close_ordinary_window(state()) :: state()
  defp close_ordinary_window(state) do
    if split?(state),
      do: MingaEditor.Commands.Movement.execute(state, :window_close),
      else: close_last_window(state)
  end

  @spec split?(state()) :: boolean()
  defp split?(%{workspace: %{windows: %{tree: {:split, _, _, _, _}}}}), do: true
  defp split?(_state), do: false

  @spec close_last_window(state()) :: state()
  defp close_last_window(state) do
    case quit_last_tab_option(state) do
      :empty_state -> remove_current_buffer(state, :force)
      _ -> shutdown_editor(state)
    end
  end

  @spec quit_last_tab_option(state()) :: :quit | :empty_state
  defp quit_last_tab_option(state) do
    Minga.Config.Options.get(state.interaction.options_server, :quit_last_tab)
  catch
    :exit, _ -> :quit
  end

  @spec quit_would_exit_editor?(state()) :: boolean()
  defp quit_would_exit_editor?(%{workspace: %{keymap_scope: scope}})
       when scope in [:agent, :queue, :subagent_peek],
       do: false

  defp quit_would_exit_editor?(%{shell_runtime: %{state: %{tab_bar: %TabBar{}}}} = state) do
    case MingaEditor.Shell.Runtime.active_tab(state.shell_runtime) do
      %Tab{} ->
        not split?(state) and quit_last_tab_option(state) == :quit

      _ ->
        true
    end
  end

  defp quit_would_exit_editor?(_state), do: true

  # Closes every other clean buffer in the editor. Unsaved and persistent buffers stay open, and the echo area says
  # how many were kept for their unsaved changes; persistent buffers such as *Messages* always stay, so they are
  # not counted.
  @spec kill_other_buffers(state()) :: state()
  defp kill_other_buffers(%{workspace: %{buffers: %Buffers{active: active, list: list}}} = state) do
    {state, kept} =
      list
      |> Enum.reject(&(&1 == active))
      |> Enum.reduce({state, 0}, fn buffer, {state, kept} ->
        case kill_decision(buffer, :ordinary) do
          :destroy -> close_other_buffer(state, buffer, kept)
          :refuse -> {state, kept + 1}
          :persistent -> {state, kept}
        end
      end)

    state =
      if is_nil(active) do
        %{
          state
          | workspace:
              MingaEditor.Session.State.set_buffers(
                state.workspace,
                Buffers.set_active_override(state.workspace.buffers, nil)
              )
        }
      else
        state
      end

    Minga.Log.info(:editor, "Closed other buffers")

    state
    |> EditorState.prune_buffer_identities()
    |> publish_kept_buffers(kept)
  end

  @spec close_other_buffer(state(), pid(), non_neg_integer()) :: {state(), non_neg_integer()}
  defp close_other_buffer(state, buffer, kept) do
    case MingaEditor.Handlers.BufferRegistry.close_if_clean(state, buffer) do
      {:ok, state} ->
        :ok = complete_wait_on_close(buffer)
        {state, kept}

      {:error, :unsaved_changes} ->
        {state, kept + 1}

      {:error, _reason} ->
        {state, kept}
    end
  end

  @spec publish_kept_buffers(state(), non_neg_integer()) :: state()
  defp publish_kept_buffers(state, 0), do: state

  defp publish_kept_buffers(state, 1),
    do: NoticeWorkflow.publish(state, "Kept 1 buffer with unsaved changes")

  defp publish_kept_buffers(state, count),
    do: NoticeWorkflow.publish(state, "Kept #{count} buffers with unsaved changes")

  @spec kill_all_buffers(state()) :: state()
  defp kill_all_buffers(state) do
    state
    |> kill_other_buffers()
    |> execute(:kill_buffer)
  end

  # The native Quit asks the same question in the same prompt as `SPC q q`, so the frontend shows no
  # dialog of its own: the correlated request waits for the answer while the prompt shows. Native
  # Quit counts unsaved files whatever `confirm_quit` says, because macOS expects the question.
  @doc "Resolves or cancels a native application quit that arrived while an onboarding save was in flight."
  @spec resume_application_quit_after_onboarding_save(state(), :completed | :failed | :canceled) ::
          state()
  def resume_application_quit_after_onboarding_save(
        %EditorState{session: %{application_quit: {:requesting, request_id}}} = state,
        :completed
      ) do
    begin_application_quit_resolution(state, request_id)
  end

  def resume_application_quit_after_onboarding_save(
        %EditorState{session: %{application_quit: {:requesting, request_id}}} = state,
        status
      )
      when status in [:failed, :canceled] do
    prepare_application_quit_response(state, request_id, :inventory, :cancelled, 0, "", "")
  end

  def resume_application_quit_after_onboarding_save(%EditorState{} = state, _status), do: state

  @spec begin_application_quit_resolution(state(), non_neg_integer()) :: state()
  defp begin_application_quit_resolution(state, request_id) do
    after_review_inventory(state, {:application_quit, request_id}, fn current ->
      case current.session.application_quit do
        {:requesting, ^request_id} ->
          if Interaction.onboarding_save?(current.interaction) do
            NoticeWorkflow.publish(current, "Waiting for setup save to finish...")
          else
            resolve_application_quit(current, request_id)
          end

        _retired ->
          current
      end
    end)
  end

  @spec resolve_application_quit(state(), non_neg_integer()) :: state()
  defp resolve_application_quit(state, request_id) do
    if quit_prompt_blocked?(state) or InFileReview.parked_input?(state) do
      prepare_application_quit_response(state, request_id, :inventory, :cancelled, 0, "", "")
    else
      case quit_prompt(state, {:application, request_id}, true) do
        nil ->
          proceed_application_quit(state, request_id, :inventory)

        %QuitPrompt{} = prompt ->
          if overlay_blocks_quit_prompt?(state) do
            prepare_application_quit_response(
              state,
              request_id,
              :inventory,
              :cancelled,
              0,
              "",
              ""
            )
          else
            # Needs decision tells the frontend that Minga asks in its own prompt, so the frontend stops
            # holding the native quit and waits for the outcome.
            state
            |> prepare_application_quit_response(
              request_id,
              :inventory,
              :needs_decision,
              prompt.unsaved + prompt.unsaved_drafts,
              "",
              ""
            )
            |> show_application_quit_prompt(request_id, prompt)
          end
      end
    end
  end

  # The prompt shows only once the frontend has Needs decision, so an answer always finds the request
  # waiting for it. A retried response shows it when the retry is delivered; a lost frontend shows none.
  @spec show_application_quit_prompt(state(), non_neg_integer(), QuitPrompt.t()) :: state()
  defp show_application_quit_prompt(
         %{session: %{application_quit: {:awaiting_decision, request_id}}} = state,
         request_id,
         prompt
       ),
       do: show_quit_prompt(state, prompt)

  defp show_application_quit_prompt(state, _request_id, _prompt), do: state

  # The unsaved files a quit puts at stake. A `:q!` has already given up the buffer it was typed in.
  @spec dirty_quit_buffers(state(), QuitPrompt.origin()) :: [{pid(), String.t()}]
  defp dirty_quit_buffers(state, origin \\ :editor) do
    abandoned =
      case origin do
        {:force_quit, buffer} when is_pid(buffer) -> buffer
        _origin -> nil
      end

    state
    |> BufferRegistry.buffer_inventory()
    |> Enum.reject(&(&1 == abandoned))
    |> Enum.reduce([], fn buffer, dirty ->
      try do
        if Buffer.dirty?(buffer),
          do: [{buffer, Helpers.buffer_display_name(buffer)} | dirty],
          else: dirty
      catch
        :exit, _reason -> dirty
      end
    end)
    |> Enum.reverse()
    |> Enum.sort_by(&remote_dirty?/1)
  end

  defp remote_dirty?({buf, _}) do
    Buffer.storage(buf) != :local
  catch
    :exit, _ -> false
  end

  # The quit prompt's `s`, whichever quit asked, saves each unsaved file through format-on-save, one at a
  # time, then quits. The first file that cannot be formatted or saved cancels the quit and says why.
  @spec save_quit_buffers(state(), QuitPrompt.origin(), [{pid(), String.t()}]) ::
          state()
  defp save_quit_buffers(state, origin, buffers) do
    after_review_inventory(state, {:save_quit, origin}, fn current ->
      if quit_origin_current?(current, origin),
        do: save_available_quit_buffers(current, origin, buffers),
        else: current
    end)
  end

  @spec save_available_quit_buffers(state(), QuitPrompt.origin(), [{pid(), String.t()}]) ::
          state()
  defp save_available_quit_buffers(state, origin, []) do
    case dirty_quit_buffers(state, origin) do
      [] ->
        Minga.Log.info(:editor, "Saved every unsaved file before quitting")
        finish_quit_save(state, origin)

      dirty_buffers ->
        save_available_quit_buffers(state, origin, dirty_buffers)
    end
  end

  defp save_available_quit_buffers(state, origin, [{buffer, name} | rest]) do
    try do
      save_quit_buffer(state, origin, buffer, name, rest)
    catch
      :exit, reason ->
        fail_quit_save(state, origin, name, "buffer closed: #{inspect(reason)}")
    end
  end

  @spec save_quit_buffer(
          state(),
          QuitPrompt.origin(),
          pid(),
          String.t(),
          [{pid(), String.t()}]
        ) :: state()
  defp save_quit_buffer(state, origin, buffer, name, rest) do
    case {Buffer.dirty?(buffer), Buffer.file_path(buffer)} do
      {false, _path} ->
        save_quit_buffers(state, origin, rest)

      {true, nil} ->
        state
        |> reveal_unsaved_buffer(buffer)
        |> fail_quit_save(
          origin,
          name,
          "A destination is required. Use :w <filename> before quitting."
        )

      {true, _path} ->
        snapshot = Buffer.file_sync_revision(buffer)
        action = {:quit_save, origin, rest, name}
        continuation = {:save_after_format, buffer, snapshot, action}

        case format_quit_buffer(state, buffer, continuation) do
          {:pending, state} ->
            state

          {:not_configured, state} ->
            opts = [expected_snapshot: snapshot]
            elem(finish_save_continuation(state, continuation, :unchanged, opts), 1)

          {:failed, reason, state} ->
            fail_quit_save(
              state,
              origin,
              name,
              application_quit_setup_failure_detail(reason)
            )
        end
    end
  end

  @spec format_quit_buffer(state(), pid(), save_continuation()) ::
          {:pending, state()}
          | {:not_configured, state()}
          | {:failed, Commands.Formatting.application_quit_setup_failure(), state()}
  defp format_quit_buffer(state, buffer, continuation) do
    if Buffer.get_option(buffer, :format_on_save) do
      Commands.Formatting.format_for_application_quit(state, buffer, continuation)
    else
      {:not_configured, state}
    end
  end

  @spec application_quit_setup_failure_detail(
          Commands.Formatting.application_quit_setup_failure()
        ) :: String.t()
  defp application_quit_setup_failure_detail({:formatter_not_found, command}),
    do: "formatter not found: #{command}"

  defp application_quit_setup_failure_detail({:lsp_request_rejected, reason}),
    do: "LSP format request rejected: #{reason}"

  defp application_quit_setup_failure_detail(:scheduler_unavailable),
    do: "formatter scheduler unavailable"

  defp application_quit_setup_failure_detail({:scheduling_rejected, reason}),
    do: "format was not scheduled: #{reason}"

  @spec proceed_application_quit(
          state(),
          non_neg_integer(),
          MingaEditor.State.Session.application_quit_policy_intent()
        ) :: state()
  defp proceed_application_quit(state, origin, intent) when intent in [:inventory, :save] do
    prepare_application_quit_response(state, origin, intent, :proceeding, 0, "", "")
  end

  @spec fail_quit_save(
          state(),
          QuitPrompt.origin(),
          String.t(),
          String.t()
        ) :: state()
  defp fail_quit_save(state, origin, buffer_name, detail) do
    verb = if origin == :restart, do: "Restart", else: "Quit"
    state = NoticeWorkflow.publish(state, "#{verb} cancelled: #{buffer_name}: #{detail}")

    case origin do
      {:application, request_id} ->
        after_review_inventory(state, {:save_quit, origin}, fn current ->
          if quit_origin_current?(current, origin) do
            prepare_application_quit_response(
              current,
              request_id,
              :save,
              :save_failed,
              length(dirty_quit_buffers(current)) +
                length(DraftWorkflow.unconfirmed_owners(current, :all)),
              buffer_name,
              detail
            )
          else
            current
          end
        end)

      _editor ->
        state
    end
  end

  # Every file is saved: flush unconfirmed agent drafts, then shut down, restart, or proceed.
  @spec finish_quit_save(state(), QuitPrompt.origin()) :: state()
  defp finish_quit_save(state, origin) do
    case DraftWorkflow.flush_for_quit(state, draft_scope_for(origin)) do
      {:saved, state} ->
        complete_quit_save(state, origin)

      {:pending, state, owners} ->
        %{state | session: SessionState.start_quit_draft_save(state.session, origin, owners)}

      {:failed, state, owner, detail} ->
        state
        |> reveal_unsaved_conversation(owner)
        |> fail_quit_save(origin, "Agent draft", detail)
    end
  end

  @spec complete_quit_save(state(), QuitPrompt.origin()) :: state()
  defp complete_quit_save(state, :editor),
    do: state |> transition_quit_to_normal() |> shutdown_editor()

  defp complete_quit_save(state, :restart),
    do: state |> transition_quit_to_normal() |> restart_editor_now()

  defp complete_quit_save(state, {:force_quit, _abandoned}),
    do: state |> transition_quit_to_normal() |> shutdown_editor()

  defp complete_quit_save(state, {:application, request_id}),
    do: state |> transition_quit_to_normal() |> proceed_application_quit(request_id, :save)

  @spec prepare_application_quit_response(
          state(),
          non_neg_integer(),
          MingaEditor.State.Session.application_quit_policy_intent(),
          MingaEditor.Frontend.Protocol.application_quit_outcome(),
          non_neg_integer(),
          String.t(),
          String.t()
        ) :: state()
  defp prepare_application_quit_response(
         state,
         request_id,
         intent,
         outcome,
         dirty_count,
         buffer_name,
         detail
       ) do
    case MingaEditor.State.Session.prepare_application_quit_response(
           state.session,
           request_id,
           intent,
           outcome
         ) do
      {:ok, session} ->
        state = EditorState.accept_application_quit_transition(state, session)

        deliver_application_quit_response(
          state,
          request_id,
          outcome,
          dirty_count,
          buffer_name,
          detail
        )

      :stale ->
        state
    end
  end

  @spec deliver_application_quit_response(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_outcome(),
          non_neg_integer(),
          String.t(),
          String.t()
        ) :: state()
  defp deliver_application_quit_response(
         state,
         request_id,
         outcome,
         dirty_count,
         buffer_name,
         detail
       ) do
    case emit_application_quit_response(
           state,
           request_id,
           outcome,
           dirty_count,
           buffer_name,
           detail
         ) do
      {:accepted, state} ->
        complete_application_quit_response(state, request_id, outcome)

      {:unwritable, state} ->
        Process.send_after(
          self(),
          {:retry_application_quit_response, request_id, outcome, dirty_count, buffer_name,
           detail},
          @application_quit_retry_ms
        )

        state

      {:disconnected, state} ->
        cancel_unreachable_application_quit(state, request_id)
    end
  end

  @spec complete_application_quit_response(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_outcome()
        ) :: state()
  defp complete_application_quit_response(state, request_id, outcome) do
    case MingaEditor.State.Session.complete_application_quit_response(
           state.session,
           request_id,
           outcome
         ) do
      {:ok, session, intent} ->
        state
        |> EditorState.accept_application_quit_transition(session)
        |> finish_application_quit_response(intent, outcome)

      :stale ->
        state
    end
  end

  @spec finish_application_quit_response(
          state(),
          MingaEditor.State.Session.application_quit_policy_intent(),
          MingaEditor.Frontend.Protocol.application_quit_outcome()
        ) :: state()
  defp finish_application_quit_response(state, :discard, :proceeding) do
    :ok = WaitRequests.cancel_all("discarded after native quit confirmation")
    state |> transition_quit_to_normal() |> shutdown_editor()
  end

  defp finish_application_quit_response(state, intent, :proceeding)
       when intent in [:inventory, :save],
       do: shutdown_editor(state)

  defp finish_application_quit_response(state, _intent, _outcome), do: state

  @spec cancel_unreachable_application_quit(state(), non_neg_integer()) :: state()
  defp cancel_unreachable_application_quit(state, request_id) do
    case MingaEditor.State.Session.cancel_application_quit(state.session, request_id) do
      {:ok, session} ->
        state
        |> EditorState.accept_application_quit_transition(session)
        |> NoticeWorkflow.publish("Quit cancelled: native frontend communication is unavailable")

      :stale ->
        state
    end
  end

  @spec emit_application_quit_response(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_outcome(),
          non_neg_integer(),
          String.t(),
          String.t()
        ) :: {MingaEditor.Frontend.Manager.lifecycle_admission(), state()}
  defp emit_application_quit_response(
         state,
         request_id,
         outcome,
         dirty_count,
         buffer_name,
         detail
       ) do
    response =
      MingaEditor.Frontend.Protocol.encode_application_quit_response(
        request_id,
        outcome,
        dirty_count,
        buffer_name,
        detail
      )

    admission = MingaEditor.Frontend.send_lifecycle_command(state.frontend.port_manager, response)
    {admission, state}
  catch
    :exit, _reason -> {:disconnected, state}
  end

  @spec save_quit_target(state(), pid() | nil, save_quit_origin()) :: state()
  defp save_quit_target(state, buffer, target) do
    cond do
      InFileReview.document_write_pending?(state, buffer) ->
        EditorState.hold_review_operation(
          state,
          {:save_quit, target},
          &save_quit_target(&1, buffer, target)
        )

      is_pid(buffer) and BufferRegistry.buffer_tracked?(state, buffer) ->
        {_status, state} = save_buffer(state, buffer, {:save_quit, target})
        state

      true ->
        NoticeWorkflow.publish_failure(state, "Save failed: original buffer is no longer open")
    end
  end

  @spec save_buffer(state(), pid(), :save | {:save_quit, save_quit_origin()}) ::
          save_result() | {:pending, state()}
  defp save_buffer(state, buf, action) do
    try do
      snapshot = Buffer.file_sync_revision(buf)
      action = review_save_action(state, buf, snapshot, action)
      continuation = {:save_after_format, buf, snapshot, action}

      case maybe_format_on_save(state, buf, continuation) do
        {:pending, state} ->
          {:pending, state}

        {:rejected, state} ->
          {:error, state}

        {:ready, state} ->
          finish_save_continuation(state, continuation, :unchanged, expected_snapshot: snapshot)
      end
    catch
      :exit, reason ->
        {:error, NoticeWorkflow.publish_failure(state, "Save failed: #{inspect(reason)}")}
    end
  end

  defp save_every_buffer(state, action) do
    case require_onboarding_save_idle(state) do
      {:ok, state} -> after_review_inventory(state, action, &save_inventory(&1, action))
      {:blocked, state} -> state
    end
  end

  defp save_inventory(state, action) do
    cond do
      Enum.any?(BufferRegistry.buffer_inventory(state), &(not Process.alive?(&1))) ->
        NoticeWorkflow.publish_failure(state, "Save cancelled: a buffer closed")

      action == :save_quit_all ->
        save_quit_buffers(state, :editor, [])

      true ->
        save_all_inventory(state, dirty_quit_buffers(state))
    end
  end

  defp save_all_inventory(state, [{buffer, _name}] = buffers) do
    {path, _, _} = snapshot = Buffer.file_sync_revision(buffer)

    case {Buffer.storage(buffer), LiveDefinitionWorkflow.capture_save(state, path)} do
      {:local, {_workspace, _id, _grant, _group, _member} = context} ->
        case save_review_source(state, buffer, snapshot, context, []) do
          {updated, :ok} -> updated
          {updated, error} -> elem(saved_reply(updated, buffer, error), 1)
        end

      _other ->
        save_all_buffers(state, buffers)
    end
  catch
    :exit, _reason -> save_all_buffers(state, buffers)
  end

  defp save_all_inventory(state, buffers), do: save_all_buffers(state, buffers)

  defp save_all_buffers(state, []) do
    if dirty_quit_buffers(state) == [],
      do: NoticeWorkflow.publish(state, "Saved all files"),
      else: NoticeWorkflow.publish_failure(state, "Not all changes were saved")
  end

  defp save_all_buffers(state, [{buf, name} | rest]) do
    case Buffer.storage(buf) do
      :local ->
        {state, reply} = save_local_inventory_member(state, buf)
        save_all_reply(state, name, rest, reply)

      {:remote, _, _} ->
        request_remote(state, buf, :save, {:save_all, name, rest})
    end
  catch
    :exit, _ -> save_all_reply(state, name, rest, {:error, :buffer_closed})
  end

  defp save_local_inventory_member(state, buffer) do
    {path, _, _} = snapshot = Buffer.file_sync_revision(buffer)

    case LiveDefinitionWorkflow.capture_save(state, path) do
      {_workspace, _id, _grant, group, _member} = context when is_reference(group) ->
        save_review_source(state, buffer, snapshot, context, [])

      _other ->
        {state, Buffer.save(buffer)}
    end
  end

  defp save_all_reply(state, _, rest, :ok), do: save_all_buffers(state, rest)

  defp save_all_reply(state, name, _, {:error, reason}),
    do: NoticeWorkflow.publish_failure(state, "Could not save #{name}: #{inspect(reason)}")

  @spec complete_active_wait_on_close(state()) :: :ok
  defp complete_active_wait_on_close(%{workspace: %{buffers: %{active: buffer}}}) do
    complete_wait_on_close(buffer)
  end

  @spec complete_wait_on_close(pid() | nil) :: :ok
  defp complete_wait_on_close(buffer) when is_pid(buffer) do
    if Buffer.dirty?(buffer) do
      WaitRequests.cancel(buffer, "closed with unsaved changes")
    else
      case Buffer.file_path(buffer) do
        path when is_binary(path) -> WaitRequests.close(buffer, path)
        _other -> WaitRequests.cancel(buffer, "buffer closed without the requested target")
      end
    end
  catch
    :exit, _ -> WaitRequests.cancel(buffer, "buffer closed unexpectedly")
  end

  defp complete_wait_on_close(_buffer), do: :ok

  @spec cancel_active_wait_request(state(), String.t()) :: state()
  defp cancel_active_wait_request(
         %{workspace: %{buffers: %{active: buffer}}} = state,
         reason
       )
       when is_pid(buffer) do
    if Buffer.dirty?(buffer), do: WaitRequests.cancel(buffer, reason)
    state
  catch
    :exit, _ ->
      :ok = WaitRequests.cancel(buffer, reason)
      state
  end

  defp cancel_active_wait_request(state, _reason), do: state

  @spec shutdown_editor(state()) :: state()
  defp shutdown_editor(state) do
    with {:ok, state} <- FileTreeMutation.require_idle(state),
         {:ok, state} <- require_onboarding_save_idle(state) do
      exit_editor(state, 0)
    else
      {_refused, state} -> state
    end
  end

  @spec restart_editor_now(state()) :: state()
  defp restart_editor_now(state) do
    with {:ok, state} <- FileTreeMutation.require_idle(state),
         {:ok, state} <- require_onboarding_save_idle(state) do
      exit_editor(state, @restart_exit_code)
    else
      {_refused, state} -> state
    end
  end

  # The shutdown function is injectable via application config so the chaos
  # fuzzer can prevent `System.stop/1` from killing the VM mid-test.
  @spec exit_editor(state(), 0 | 75) :: state()
  defp exit_editor(state, requested_status) do
    # The next `minga .` in this project picks up exactly where this quit left off.
    :ok = MingaEditor.Handlers.SessionHandler.save_now(state)
    exit_status = release_swap_exit_status(state, requested_status)

    if exit_status == @restart_exit_code and SessionState.project_session?(state.session) do
      project_root = MingaEditor.Session.State.project_root(state.workspace)

      case RestartTarget.write(project_root, SessionState.session_opts(state.session)) do
        :ok ->
          :ok

        {:error, reason} ->
          Minga.Log.warning(
            :editor,
            "Restart could not record active project #{inspect(project_root)}: #{inspect(reason)}"
          )
      end
    end

    if any_buffer_dirty?(state) do
      :ok = WaitRequests.cancel_all("editor closed with unsaved changes")
    else
      :ok = WaitRequests.accept_all()
    end

    shutdown_fn = Application.get_env(:minga, :shutdown_fn, &System.stop/1)
    shutdown_fn.(editor_exit_status(exit_status))
    state
  end

  @spec editor_exit_status(0 | 1 | 75) :: 0 | 1 | 75 | 76
  defp editor_exit_status(0) do
    if Application.get_env(:minga, :port_mode) == :connected,
      do: @connected_quit_exit_code,
      else: 0
  end

  defp editor_exit_status(status), do: status

  # A quit is the user's decision about every open buffer: its changes are saved, or given up.
  # The supervisor stops buffers without running their `terminate/2`, so their swap files are released here.
  # After a crash, a kill or a lost frontend nobody decided, and the swap files stay for the next start.
  @spec release_swap_exit_status(state(), 0 | 1 | 75) :: 0 | 1 | 75
  defp release_swap_exit_status(state, requested) do
    case Keyword.get(MingaEditor.State.Session.swap_opts(state.session), :swap_dir) do
      swap_dir when is_binary(swap_dir) ->
        case Minga.Buffer.release_swaps(swap_dir) do
          :ok ->
            requested

          {:error, failed} ->
            Enum.each(failed, fn {path, reason} ->
              Minga.Log.warning(
                :editor,
                "Quit did not discard the swap for #{path}: #{inspect(reason)}. It may still be available for recovery."
              )
            end)

            1
        end

      nil ->
        requested
    end
  end

  # Aborts the editor with a non-zero exit code. Used by `:cq` / `:cquit`
  # so external tools (like `git commit`) can detect the user cancelled.
  @spec abort_quit_editor(state()) :: state()
  defp abort_quit_editor(state) do
    :ok = WaitRequests.cancel_all("editor aborted")
    exit_status = release_swap_exit_status(state, 1)
    shutdown_fn = Application.get_env(:minga, :shutdown_fn, &System.stop/1)
    shutdown_fn.(exit_status)
    state
  end

  @spec close_source(pid()) :: {String.t(), String.t() | nil}
  defp close_source(buffer) when is_pid(buffer) do
    {Helpers.buffer_display_name(buffer), Buffer.file_path(buffer)}
  catch
    :exit, _reason -> {"[unknown]", nil}
  end

  @doc "Shows project Home when the last file buffer closes."
  @spec restore_after_last_buffer(state()) :: state()
  def restore_after_last_buffer(state), do: EditorState.enter_empty_state(state)

  # Returns the lowest unused untitled number so long sessions reuse freed
  # names instead of drifting to Untitled-14.
  @spec next_new_buffer_number([pid()]) :: pos_integer()
  defp next_new_buffer_number(buffers) do
    used =
      buffers
      |> Enum.flat_map(fn buf ->
        try do
          [Buffer.buffer_name(buf)]
        catch
          :exit, _ -> []
        end
      end)
      |> Enum.flat_map(fn
        "Untitled-" <> rest ->
          case Integer.parse(rest) do
            {n, ""} -> [n]
            _ -> []
          end

        _ ->
          []
      end)
      |> MapSet.new()

    Enum.find(Stream.iterate(1, &(&1 + 1)), &(not MapSet.member?(used, &1)))
  end

  # ── Save-as ──────────────────────────────────────────────────────────────

  # Writes the active buffer to `path` and adopts it as the buffer's
  # identity: the buffer drops any scratch display name (e.g. Untitled-1),
  # re-detects filetype, and the tab label / picker / statusline all derive
  # from the new basename.
  @spec save_buffer_as(state(), String.t(), overwrite: boolean()) :: state()
  defp save_buffer_as(%{workspace: %{buffers: %{active: buf}}} = state, path,
         overwrite: overwrite
       )
       when is_pid(buf) do
    save_buffer_as(state, buf, path, overwrite: overwrite)
  end

  defp save_buffer_as(state, _path, _opts) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  @spec admit_confirmed_save_as(state(), InFileReview.confirmed_save()) :: state()
  defp admit_confirmed_save_as(state, save),
    do: Ordered.enqueue_action(state, &route_confirmed_save_as(&1, save))

  @spec route_confirmed_save_as(state(), InFileReview.confirmed_save()) :: state()
  defp route_confirmed_save_as(state, {:save_as, buffer, path, ref} = save) do
    case InFileReview.defer_save_as(state, save) do
      {:held, held} -> held
      :independent -> save_buffer_as(state, buffer, path, true, ref)
    end
  end

  @doc "Applies only the confirmed Buffer and path once the document action reaches its turn."
  @spec execute_confirmed_save_as(state(), InFileReview.confirmed_save()) :: state()
  def execute_confirmed_save_as(state, {:save_as, buffer, path, ref} = save) do
    if InFileReview.document_write_pending?(state, buffer),
      do: route_confirmed_save_as(state, save),
      else: save_buffer_as(state, buffer, path, true, ref)
  end

  @spec save_buffer_as(state(), pid(), String.t(), overwrite: boolean()) :: state()
  defp save_buffer_as(state, buf, path, overwrite: overwrite),
    do: save_buffer_as(state, buf, Path.expand(path), overwrite, nil)

  @spec save_buffer_as(state(), pid(), Path.t(), boolean(), reference() | nil) :: state()
  defp save_buffer_as(state, buf, path, overwrite, request) do
    cond do
      InFileReview.document_write_pending?(state, buf) ->
        key = {:save_as, buf, path, overwrite, request}

        EditorState.hold_review_operation(state, key, fn current ->
          Ordered.enqueue_action(current, &save_buffer_as(&1, buf, path, overwrite, request))
        end)

      BufferRegistry.buffer_tracked?(state, buf) ->
        prepare_save_as(state, buf, path, overwrite, request)

      true ->
        NoticeWorkflow.publish_failure(state, "Save As failed: original buffer is no longer open")
    end
  end

  @spec prepare_save_as(state(), pid(), Path.t(), boolean(), reference() | nil) :: state()
  defp prepare_save_as(state, buf, path, overwrite, request) do
    if Buffer.storage(buf) == :local do
      prepare_reply(state, buf, path, request, Buffer.prepare_save_as(buf, path, overwrite))
    else
      request_remote(
        state,
        buf,
        {:prepare_save_as, path, overwrite},
        {:prepare, path, request, Buffer.file_sync_revision(buf)}
      )
    end
  end

  defp prepare_reply(state, buf, path, request, result) do
    case result do
      {:ok, intent} ->
        write_buffer_as(state, buf, intent, request)

      {:error, :file_exists} ->
        NoticeWorkflow.publish(state, "File exists: #{Path.basename(path)} (use :w! to override)")

      {:error, :destination_open} ->
        NoticeWorkflow.publish(state, save_destination_open_message(path))

      {:error, reason} ->
        NoticeWorkflow.publish_failure(state, "Save failed: #{inspect(reason)}")
    end
  end

  @spec save_destination_open_message(String.t()) :: String.t()
  defp save_destination_open_message(path),
    do: "Save As failed: #{Path.basename(path)} is already open in another buffer"

  @spec write_buffer_as(state(), pid(), Buffer.save_intent(), reference() | nil) :: state()
  defp write_buffer_as(state, buf, intent, request) do
    adopt_target_filetype(buf, intent.target)
    snapshot = Buffer.file_sync_revision(buf)
    action = if request, do: {:confirmed_save_as, intent, request}, else: {:save_as, intent}
    continuation = {:save_after_format, buf, snapshot, action}

    case maybe_format_on_save(state, buf, continuation) do
      {:pending, state} ->
        if request, do: InFileReview.begin_confirmed_save(state, buf, request), else: state

      {:rejected, state} ->
        state

      {:ready, state} ->
        opts = [expected_snapshot: snapshot]
        elem(finish_save_continuation(state, continuation, :unchanged, opts), 1)
    end
  end

  # Pre-save transforms (format-on-save) must run against the filetype the
  # buffer is about to become, not the scratch default, so the first
  # `:w foo.ex` of an untitled buffer formats as Elixir. The `save_as`
  # handler re-detects afterwards, which is idempotent with this.
  @spec adopt_target_filetype(pid(), String.t()) :: :ok
  defp adopt_target_filetype(buf, target) do
    if Buffer.file_path(buf) == nil do
      first_line = buf |> Buffer.lines(0, 1) |> List.first("")
      Buffer.set_filetype(buf, Minga.Language.detect_filetype_from_content(target, first_line))
    end

    :ok
  end

  @doc """
  Saves `buffer` through the normal save path, format on save and save transforms included, then runs `then` with the outcome.

  The save call itself first drops the Minga edits of `drop_tasks` that wait on the buffer, so the save never lets one of them land.

  A save that stops at its own prompt (the file changed on disk) shows that prompt as `:w` would, and `then` hears `{:not_saved, :file_changed}`. A reject that saves first (ADR-0012, decision 6) uses it, so it never writes your unsaved text and never rejects in a file the save did not reach.
  """
  @spec save_then(state(), pid(), save_then(), [String.t()]) :: state()
  def save_then(state, buffer, {module, function, args} = then, drop_tasks \\ [])
      when is_pid(buffer) and is_atom(module) and is_atom(function) and is_list(args) do
    reject_token = CancellationGate.begin_reject_save(buffer, drop_tasks)

    try do
      snapshot = Buffer.file_sync_revision(buffer)
      save_then_snapshot(state, buffer, snapshot, {then, drop_tasks, nil, reject_token})
    catch
      :exit, _reason ->
        CancellationGate.end_reject_save(reject_token)
        run_save_then(state, then, {:not_saved, :buffer_closed})
    end
  end

  @doc "Saves only the offered file revision, carrying the exact Reject units through formatting."
  @spec save_then_reject(state(), BufferProcess.task_reject_offer(), save_then(), [String.t()]) ::
          state()
  @spec save_then_reject(
          state(),
          BufferProcess.task_reject_offer(),
          save_then(),
          [String.t()],
          confirmed_task_save()
        ) :: state()
  def save_then_reject(
        state,
        %{buffer: buffer, version: version} = offer,
        then,
        drop_tasks,
        scope \\ :in_file
      ) do
    reject_token =
      if scope == :in_file, do: CancellationGate.begin_reject_save(buffer, drop_tasks)

    try do
      if BufferProcess.task_reject_current?(buffer, offer) do
        case Buffer.file_sync_revision(buffer) do
          {_, ^version, _} = snapshot ->
            save_then_snapshot(
              state,
              buffer,
              snapshot,
              {then, drop_tasks, offer, reject_token},
              scope
            )

          _stale ->
            CancellationGate.end_reject_save(reject_token)
            run_save_then(state, then, {:not_saved, :stale_review})
        end
      else
        CancellationGate.end_reject_save(reject_token)
        run_save_then(state, then, {:not_saved, :stale_review})
      end
    catch
      :exit, _reason ->
        CancellationGate.end_reject_save(reject_token)
        run_save_then(state, then, {:not_saved, :buffer_closed})
    end
  end

  @spec save_then_snapshot(
          state(),
          pid(),
          TextSnapshot.identity(),
          {save_then(), [String.t()], BufferProcess.task_reject_offer() | nil,
           CancellationGate.reject_token() | nil},
          confirmed_task_save()
        ) :: state()
  defp save_then_snapshot(state, buffer, {_, _, _} = snapshot, then, scope \\ :in_file) do
    continuation = {:save_after_format, buffer, snapshot, {:then, then, scope}}

    case maybe_format_on_save(state, buffer, continuation) do
      {:pending, state} ->
        state

      {:rejected, state} ->
        state

      {:ready, state} ->
        opts = [expected_snapshot: snapshot]
        elem(finish_save_continuation(state, continuation, :unchanged, opts), 1)
    end
  end

  @spec saved_snapshot(format_terminal(), TextSnapshot.identity()) ::
          {:ok, TextSnapshot.identity()} | {:not_saved, term()}
  defp saved_snapshot(:unchanged, requested), do: {:ok, requested}
  defp saved_snapshot({:committed, {_, _, _} = committed}, _requested), do: {:ok, committed}
  defp saved_snapshot({:failed, :not_alive}, _requested), do: {:not_saved, :buffer_closed}

  defp saved_snapshot({:failed, %Minga.Editing.Formatter.Failure{}}, _requested),
    do: {:not_saved, :formatter_failed}

  defp saved_snapshot({:rejected, reason}, _requested),
    do: {:not_saved, {:format_rejected, reason}}

  # Like `:w`, a formatter that could not run does not stop the save.
  defp saved_snapshot({:failed, _reason}, requested), do: {:ok, requested}
  defp saved_snapshot(_stale_or_canceled, _requested), do: {:not_saved, :changed_during_format}

  @spec save_then_now(
          state(),
          pid(),
          TextSnapshot.identity(),
          {save_then(), [String.t()], BufferProcess.task_reject_offer() | nil,
           CancellationGate.reject_token() | nil},
          keyword()
        ) :: save_result()
  defp save_then_now(
         state,
         buffer,
         {_, version, _} = snapshot,
         {then, drop_tasks, offer, reject_token},
         opts
       ) do
    opts = [drop_minga_waits: drop_tasks] ++ opts ++ save_transform_opts(buffer)

    try do
      request =
        if offer do
          {:save_task_reject, version, offer, Keyword.put_new(opts, :expected_snapshot, snapshot)}
        else
          case save_snapshot_for_revision(buffer, snapshot, opts) do
            {:ok, exact} -> {:save_if_snapshot, exact, opts}
            {:error, :stale} -> :stale
          end
        end

      case {request, Buffer.storage(buffer)} do
        {:stale, _} ->
          finish_save_then(state, buffer, then, reject_token, {:error, :stale})

        {_, {:remote, _, _}} ->
          {:pending, request_remote(state, buffer, request, {:then, then, reject_token})}

        {{:save_task_reject, _, _, options}, :local} ->
          finish_save_then(
            state,
            buffer,
            then,
            reject_token,
            BufferProcess.save_task_reject(buffer, version, offer, options)
          )

        {{:save_if_snapshot, exact, _}, :local} ->
          finish_save_then(
            state,
            buffer,
            then,
            reject_token,
            Buffer.save_if_snapshot(buffer, exact, opts)
          )
      end
    catch
      :exit, _reason ->
        finish_save_then(state, buffer, then, reject_token, {:error, :buffer_closed})
    end
  end

  defp finish_save_then(state, buffer, then, reject_token, saved) do
    try do
      case saved do
        :ok ->
          {:ok, run_save_then(state, then, :saved)}

        {:ok, exact} ->
          {:ok, run_save_then(state, then, {:saved, exact})}

        {:error, {:file_changed, row, origin}} ->
          state = handle_remote_file_changed_on_save(state, buffer, row, origin)
          {:error, run_save_then(state, then, {:not_saved, :file_changed})}

        {:error, :file_changed} ->
          state = handle_file_changed_on_save(state, buffer)
          {:error, run_save_then(state, then, {:not_saved, :file_changed})}

        {:error, reason} ->
          {:error, run_save_then(state, then, {:not_saved, reason})}
      end
    catch
      :exit, _reason -> {:error, run_save_then(state, then, {:not_saved, :buffer_closed})}
    after
      CancellationGate.end_reject_save(reject_token)
    end
  end

  @doc "Performs the exact confirmed save outside the Editor mailbox."
  @spec run_task_reject_save(
          BufferProcess.task_reject_offer(),
          TextSnapshot.identity(),
          keyword(),
          CancellationGate.reject_step()
        ) :: {:ok, BufferProcess.task_reject_offer()} | {:error, term()}
  def run_task_reject_save(%{buffer: buffer} = offer, {_, version, _} = snapshot, opts, step) do
    opts =
      [reject_step: step] ++
        Keyword.put_new(opts, :expected_snapshot, snapshot) ++ save_transform_opts(buffer)

    BufferProcess.save_task_reject(buffer, version, offer, opts)
  catch
    :exit, _reason -> {:error, :buffer_closed}
  end

  @doc "Settles a confirmed save using the normal save conflict and continuation outcomes."
  @spec finish_task_reject_save(
          state(),
          pid(),
          save_then(),
          {:ok, BufferProcess.task_reject_offer()} | {:error, term()}
        ) :: state()
  def finish_task_reject_save(state, _buffer, then, {:ok, exact}),
    do: run_save_then(state, then, {:saved, exact})

  def finish_task_reject_save(state, buffer, then, {:error, :file_changed}) do
    state = handle_file_changed_on_save(state, buffer)
    run_save_then(state, then, {:not_saved, :file_changed})
  end

  def finish_task_reject_save(state, _buffer, then, {:error, reason}),
    do: run_save_then(state, then, {:not_saved, reason})

  @spec run_save_then(
          state(),
          save_then(),
          :saved | {:saved, BufferProcess.task_reject_offer()} | {:not_saved, term()}
        ) :: state()
  defp run_save_then(state, {module, function, args}, outcome),
    do: apply(module, function, [state, outcome | args])

  # ── Pre-save transforms ─────────────────────────────────────────────────

  @spec maybe_format_on_save(state(), pid(), save_continuation()) ::
          {:pending, state()} | {:ready, state()} | {:rejected, state()}
  defp maybe_format_on_save(state, buf, continuation) do
    if Buffer.get_option(buf, :format_on_save) do
      Commands.Formatting.format_for_save(state, buf, continuation)
    else
      {:ready, state}
    end
  end

  @spec continue_after_format(state(), save_continuation(), format_terminal(), keyword()) ::
          state()
  def continue_after_format(
        state,
        continuation,
        terminal,
        opts \\ []
      ) do
    if format_continuation_current?(state, continuation),
      do: complete_current_format_save(state, continuation, terminal, opts),
      else: state
  end

  @spec complete_current_format_save(state(), save_continuation(), format_terminal(), keyword()) ::
          state()
  defp complete_current_format_save(
         state,
         {:save_after_format, buffer, _, action} = continuation,
         terminal,
         opts
       ) do
    # Even a formatter failure can fall back to saving the submitted revision.
    # The exact receipt may arrive while Reject has that Buffer's mailbox.
    terminal = if InFileReview.rejecting_buffer?(state, buffer), do: :stale, else: terminal

    opts =
      case terminal do
        {:committed, identity} -> Keyword.put(opts, :expected_snapshot, identity)
        _ -> opts
      end

    {_result, state} = finish_save_continuation(state, continuation, terminal, opts)

    case action do
      {:confirmed_save_as, _, ref} -> InFileReview.settle_confirmed_save(state, buffer, ref)
      _ -> state
    end
  end

  @spec finish_save_continuation(state(), save_continuation(), format_terminal(), keyword()) ::
          save_result()
  defp finish_save_continuation(
         state,
         {:save_after_format, _, requested_snapshot, {:then, save, {:task, halt}}},
         terminal,
         opts
       ) do
    {then, drop_tasks, offer, nil} = save

    if CancellationGate.task_halt_current?(halt) do
      case saved_snapshot(terminal, requested_snapshot) do
        {:ok, snapshot} ->
          job = {:save, offer, snapshot, [drop_minga_waits: drop_tasks] ++ opts, then}

          case TaskRejectWrite.schedule(state, halt, job) do
            :ok ->
              {:ok, state}

            {:error, :write_not_started} ->
              {:error, run_save_then(state, then, {:not_saved, :write_not_started})}

            {:error, :write_outcome_unconfirmed} ->
              {:error, RejectWorkflow.task_write_lost(state, halt)}
          end

        {:not_saved, reason} ->
          {:error, run_save_then(state, then, {:not_saved, reason})}
      end
    else
      {:error, state}
    end
  end

  defp finish_save_continuation(
         state,
         {:save_after_format, buf, requested_snapshot, {:then, then, :in_file}},
         terminal,
         opts
       ) do
    case saved_snapshot(terminal, requested_snapshot) do
      {:ok, snapshot} ->
        save_then_now(state, buf, snapshot, then, opts)

      {:not_saved, reason} ->
        CancellationGate.end_reject_save(elem(then, 3))
        {:error, run_save_then(state, elem(then, 0), {:not_saved, reason})}
    end
  end

  defp finish_save_continuation(
         state,
         {:save_after_format, buffer, requested_snapshot, {:quit_save, origin, rest, name}},
         terminal,
         opts
       ) do
    finish_quit_format(
      state,
      buffer,
      requested_snapshot,
      origin,
      rest,
      name,
      terminal,
      opts
    )
  end

  defp finish_save_continuation(
         state,
         {:save_after_format, buf, requested_snapshot, action},
         terminal,
         opts
       ) do
    case terminal do
      :stale ->
        stale_save(state)

      :canceled ->
        stale_save(state)

      {:failed, :not_alive} ->
        {:error, NoticeWorkflow.publish_failure(state, "Save failed: buffer closed")}

      :unchanged ->
        save_continued(state, buf, requested_snapshot, action, opts)

      {:failed, %Minga.Editing.Formatter.Failure{}} ->
        {:error, NoticeWorkflow.publish(state, "Save skipped: formatter failed")}

      {:rejected, reason} ->
        {:error,
         NoticeWorkflow.publish(
           state,
           "Save skipped: LSP format request rejected (#{format_rejection_reason(reason)})"
         )}

      {:failed, _reason} ->
        save_continued(state, buf, requested_snapshot, action, opts)

      {:committed, {_, _, _} = committed_snapshot} ->
        save_continued(state, buf, committed_snapshot, action, opts)
    end
  catch
    :exit, _reason ->
      {:error, NoticeWorkflow.publish_failure(state, "Save failed: buffer closed")}
  end

  defp stale_save(state) do
    {:error, NoticeWorkflow.publish(state, "Save skipped: buffer changed during formatting")}
  end

  @spec finish_quit_format(
          state(),
          pid(),
          TextSnapshot.identity(),
          QuitPrompt.origin(),
          [{pid(), String.t()}],
          String.t(),
          format_terminal(),
          keyword()
        ) :: save_result()
  defp finish_quit_format(
         state,
         buffer,
         requested_snapshot,
         origin,
         rest,
         name,
         terminal,
         opts
       ) do
    if quit_origin_current?(state, origin) do
      finish_active_quit_format(
        state,
        buffer,
        requested_snapshot,
        origin,
        rest,
        name,
        terminal,
        opts
      )
    else
      {:error, state}
    end
  end

  @spec finish_active_quit_format(
          state(),
          pid(),
          TextSnapshot.identity(),
          QuitPrompt.origin(),
          [{pid(), String.t()}],
          String.t(),
          format_terminal(),
          keyword()
        ) :: save_result()
  defp finish_active_quit_format(
         state,
         buffer,
         requested_snapshot,
         origin,
         rest,
         name,
         :unchanged,
         opts
       ),
       do:
         save_continued(
           state,
           buffer,
           requested_snapshot,
           {:quit_save, origin, rest, name},
           opts
         )

  defp finish_active_quit_format(
         state,
         buffer,
         _requested_snapshot,
         origin,
         rest,
         name,
         {:committed, {_, _, _} = committed_snapshot},
         opts
       ),
       do:
         save_continued(
           state,
           buffer,
           committed_snapshot,
           {:quit_save, origin, rest, name},
           opts
         )

  defp finish_active_quit_format(
         state,
         _buffer,
         _requested_snapshot,
         origin,
         _rest,
         name,
         terminal,
         _opts
       ) do
    detail = application_quit_format_failure_detail(terminal)
    {:error, fail_quit_save(state, origin, name, detail)}
  end

  @spec application_quit_format_failure_detail(format_terminal()) :: String.t()
  defp application_quit_format_failure_detail(:stale),
    do: "buffer changed during formatting"

  defp application_quit_format_failure_detail(:canceled), do: "formatting was cancelled"
  defp application_quit_format_failure_detail({:failed, :not_alive}), do: "buffer closed"

  defp application_quit_format_failure_detail({:failed, %Minga.Editing.Formatter.Failure{}}),
    do: "formatter failed"

  defp application_quit_format_failure_detail({:rejected, reason}),
    do: "LSP format request rejected: #{format_rejection_reason(reason)}"

  defp application_quit_format_failure_detail({:failed, reason}),
    do: "formatting failed: #{inspect(reason)}"

  @spec format_rejection_reason(term()) :: String.t()
  defp format_rejection_reason({:client_exited, _reason}), do: "client_unavailable"
  defp format_rejection_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_rejection_reason(reason), do: inspect(reason)

  @spec save_snapshot_for_revision(pid(), TextSnapshot.identity(), keyword()) ::
          {:ok, TextSnapshot.identity()} | {:error, :stale}
  defp save_snapshot_for_revision(buffer, {_path, _version, _seq} = expected_snapshot, opts) do
    case Keyword.get(opts, :expected_snapshot) do
      ^expected_snapshot ->
        {:ok, expected_snapshot}

      {_, _, _} ->
        {:error, :stale}

      nil ->
        case Buffer.file_sync_revision(buffer) do
          ^expected_snapshot -> {:ok, expected_snapshot}
          _stale -> {:error, :stale}
        end
    end
  end

  @spec save_with_snapshot(
          pid(),
          TextSnapshot.identity(),
          keyword(),
          (TextSnapshot.identity(), keyword() -> result)
        ) :: result | {:error, :stale}
        when result: term()
  defp save_with_snapshot(buf, expected_snapshot, opts, save_fn) do
    full_opts = opts ++ save_transform_opts(buf)

    case save_snapshot_for_revision(buf, expected_snapshot, full_opts) do
      {:ok, snapshot} -> save_fn.(snapshot, full_opts)
      {:error, :stale} -> {:error, :stale}
    end
  end

  defp review_save_action(state, buffer, {path, _version, _sequence}, action) do
    with :local <- Buffer.storage(buffer),
         {_workspace, _id, _grant, _group, _member} = context <-
           LiveDefinitionWorkflow.capture_save(state, path) do
      {:review_source_save, action, context}
    else
      _other -> action
    end
  end

  defp save_continued(state, buf, snapshot, action, opts) do
    case Buffer.storage(buf) do
      :local ->
        save_local(state, buf, snapshot, action, opts)

      {:remote, _, _} ->
        save_with_snapshot(buf, snapshot, opts, fn exact, options ->
          request =
            case action do
              {:save_as, intent} -> {:save_as_if_snapshot, exact, intent, options}
              {:confirmed_save_as, intent, _} -> {:save_as_if_snapshot, exact, intent, options}
              _ -> {:save_if_snapshot, exact, options}
            end

          {:pending, request_remote(state, buf, request, action)}
        end)
        |> case do
          {:error, :stale} -> {:error, remote_reply(state, buf, action, {:error, :stale})}
          pending -> pending
        end
    end
  end

  defp save_local(state, buf, snapshot, {:review_source_save, action, context}, opts) do
    case save_review_source(state, buf, snapshot, context, opts) do
      {updated, :ok} -> {:ok, after_review_save(updated, action)}
      {updated, error} -> saved_reply(updated, buf, error)
    end
  end

  defp save_local(state, buf, snapshot, :save, opts) do
    saved_reply(
      state,
      buf,
      save_with_snapshot(buf, snapshot, opts, &Buffer.save_if_snapshot(buf, &1, &2))
    )
  end

  defp save_local(state, buf, snapshot, {:save_quit, origin}, opts) do
    case save_local(state, buf, snapshot, :save, opts) do
      {:ok, state} -> {:ok, close_saved_window_or_quit(state, origin)}
      error -> error
    end
  end

  defp save_local(state, buffer, snapshot, {:quit_save, origin, rest, name}, opts) do
    if quit_origin_current?(state, origin) do
      reply = save_with_snapshot(buffer, snapshot, opts, &Buffer.save_if_snapshot(buffer, &1, &2))
      quit_save_reply(state, origin, rest, name, reply)
    else
      {:error, state}
    end
  catch
    :exit, reason ->
      {:error, fail_quit_save(state, origin, name, "buffer closed: #{inspect(reason)}")}
  end

  defp save_local(state, buf, snapshot, {:confirmed_save_as, intent, _ref}, opts),
    do: save_local(state, buf, snapshot, {:save_as, intent}, opts)

  defp save_local(state, buf, snapshot, {:save_as, intent}, opts) do
    reply =
      save_with_snapshot(buf, snapshot, opts, &Buffer.save_as_if_snapshot(buf, &1, intent, &2))

    save_as_reply(state, buf, intent, reply)
  end

  defp save_review_source(state, buf, snapshot, context, opts) do
    case save_with_snapshot(
           buf,
           snapshot,
           opts,
           &Buffer.save_if_snapshot_with_receipt(buf, &1, &2)
         ) do
      {:ok, {path, digest}} ->
        {:ok, written} = saved_reply(state, buf, :ok)
        {LiveDefinitionWorkflow.saved(written, path, digest, context), :ok}

      reply ->
        {state, reply}
    end
  end

  defp after_review_save(state, :save), do: state

  defp after_review_save(state, {:save_quit, origin}),
    do: close_saved_window_or_quit(state, origin)

  defp saved_reply(state, buf, reply) do
    case reply do
      :ok ->
        name = Helpers.buffer_display_name(buf)
        {:ok, NoticeWorkflow.publish(state, "Wrote #{name}")}

      {:error, :stale} ->
        stale_save(state)

      {:error, {:file_changed, row, origin}} ->
        {:error, handle_remote_file_changed_on_save(state, buf, row, origin)}

      {:error, :file_changed} ->
        {:error, handle_file_changed_on_save(state, buf)}

      {:error, :no_file_path} ->
        {:error, NoticeWorkflow.publish(state, "No file name — use :w <filename>")}

      {:error, reason} ->
        {:error, NoticeWorkflow.publish_failure(state, "Save failed: #{inspect(reason)}")}
    end
  end

  defp save_as_reply(state, buf, intent, reply) do
    case reply do
      :ok ->
        state =
          state
          |> MingaEditor.BufferFileIdentity.rebind(buf, intent.target)
          |> MingaEditor.BufferActivation.refresh_presentation()
          |> setup_highlight_or_defer()
          |> NoticeWorkflow.publish("Wrote #{Path.basename(intent.target)}")

        {:ok, state}

      {:error, :stale} ->
        stale_save(state)

      {:error, {:file_changed, row, origin}} ->
        {:error, handle_remote_file_changed_on_save(state, buf, row, origin)}

      {:error, :file_changed} ->
        {:error, handle_file_changed_on_save(state, buf)}

      {:error, :file_exists} ->
        {:error,
         NoticeWorkflow.publish(
           state,
           "File exists: #{Path.basename(intent.target)} (use :w! to override)"
         )}

      {:error, :destination_open} ->
        {:error, NoticeWorkflow.publish(state, save_destination_open_message(intent.target))}

      {:error, reason} ->
        {:error, NoticeWorkflow.publish_failure(state, "Save failed: #{inspect(reason)}")}
    end
  end

  defp quit_save_reply(state, origin, rest, name, reply) do
    case reply do
      :ok ->
        {:ok, save_quit_buffers(state, origin, rest)}

      {:error, :stale} ->
        {:error, fail_quit_save(state, origin, name, "buffer changed before save")}

      {:error, :file_changed} ->
        {:error, fail_quit_save(state, origin, name, "file changed outside Minga")}

      {:error, :no_file_path} ->
        {:error,
         fail_quit_save(
           state,
           origin,
           name,
           "A destination is required. Use :w <filename> before quitting."
         )}

      {:error, reason} ->
        {:error, fail_quit_save(state, origin, name, inspect(reason))}
    end
  catch
    :exit, reason ->
      {:error, fail_quit_save(state, origin, name, "buffer closed: #{inspect(reason)}")}
  end

  # A `:wq` whose format finished after you moved to another window or a conversation only saves: closing the window
  # you are in now, or quitting from it, would act on something you did not ask to close.
  @spec close_saved_window_or_quit(state(), save_quit_origin()) :: state()
  defp close_saved_window_or_quit(state, target) do
    if active_quit_target(state) == target, do: maybe_confirm_quit(state, :quit), else: state
  end

  defp save_transform_opts(buf) do
    [
      trim_trailing_whitespace: Buffer.get_option(buf, :trim_trailing_whitespace),
      insert_final_newline: Buffer.get_option(buf, :insert_final_newline)
    ]
  end

  # Opens a special buffer (like *Messages* or *Warnings*) as a popup if a
  # matching popup rule exists, otherwise falls back to normal buffer switching.
  # If the buffer is already open in a popup, toggles it closed.
  @doc """
  Opens a special buffer in a popup window or switches to it.
  """
  @spec open_special_buffer(state(), String.t(), pid()) :: state()
  def open_special_buffer(state, buffer_name, buffer_pid) do
    case find_popup_for_buffer(state, buffer_pid) do
      {:ok, popup_window_id} ->
        # Toggle: close the existing popup
        PopupLifecycle.close_popup(state, popup_window_id)

      :none ->
        open_special_buffer_new(state, buffer_name, buffer_pid)
    end
  end

  @doc "Shows a special buffer without toggling an already open popup closed."
  @spec show_special_buffer(state(), String.t(), pid()) :: state()
  def show_special_buffer(%{workspace: %{windows: %{map: map}}} = state, _name, buffer_pid)
      when map_size(map) == 0,
      do: switch_or_add_buffer(state, buffer_pid)

  def show_special_buffer(state, buffer_name, buffer_pid) do
    case find_popup_for_buffer(state, buffer_pid) do
      {:ok, popup_window_id} -> MingaEditor.WindowFocus.focus(state, popup_window_id)
      :none -> open_special_buffer_new(state, buffer_name, buffer_pid)
    end
  end

  # Opens a new popup for the buffer, or falls back to normal buffer switching.
  # Always focuses the popup since this is an explicit user command (not an
  # automatic popup trigger where the rule's focus setting would apply).
  @spec open_special_buffer_new(state(), String.t(), pid()) :: state()
  defp open_special_buffer_new(state, buffer_name, buffer_pid) do
    case PopupLifecycle.open_popup(state, buffer_name, buffer_pid) do
      {:ok, new_state} ->
        focus_popup_window(new_state, buffer_pid)

      :no_match ->
        switch_or_add_buffer(state, buffer_pid)
    end
  end

  # Ensures the popup window displaying the given buffer is focused.
  @spec focus_popup_window(state(), pid()) :: state()
  defp focus_popup_window(state, buffer_pid) do
    case find_popup_for_buffer(state, buffer_pid) do
      {:ok, popup_window_id} ->
        MingaEditor.WindowFocus.focus(state, popup_window_id)

      :none ->
        state
    end
  end

  @spec switch_or_add_buffer(state(), pid()) :: state()
  def switch_or_add_buffer(state, buffer_pid) do
    case MingaEditor.State.Windows.active_struct(state.workspace.windows) do
      %Window{content: {:agent_chat, id}} when is_binary(id) ->
        show_buffer_from_conversation(state, id, buffer_pid)

      %Window{content: {:subagent_peek, {parent, _identity}}} ->
        show_buffer_from_peek(state, parent, buffer_pid)

      _ordinary ->
        switch_or_add_buffer_in_active_pane(state, buffer_pid)
    end
  end

  @spec show_buffer_from_conversation(state(), MingaEditor.State.Conversation.id(), pid()) ::
          state()
  defp show_buffer_from_conversation(state, conversation_id, buffer_pid) do
    case MingaEditor.State.Windows.find_by_buffer(state.workspace.windows, buffer_pid) do
      {window_id, _window} ->
        MingaEditor.WindowFocus.focus(state, window_id)

      nil ->
        focused = MingaEditor.Agent.ConversationWorkflow.focus_source(state, conversation_id)

        if ordinary_window_active?(focused),
          do: switch_or_add_buffer_in_active_pane(focused, buffer_pid),
          else: focused
    end
  end

  @spec show_buffer_from_peek(state(), MingaEditor.Window.id(), pid()) :: state()
  defp show_buffer_from_peek(state, parent, buffer_pid) do
    case MingaEditor.State.Windows.find_by_buffer(state.workspace.windows, buffer_pid) do
      {window_id, _window} ->
        MingaEditor.WindowFocus.focus(state, window_id)

      nil ->
        case MingaEditor.State.Conversations.window_id(state.workspace.windows, parent) do
          id when is_binary(id) ->
            show_buffer_from_conversation(state, id, buffer_pid)

          nil ->
            case MingaEditor.State.Windows.first_ordinary(state.workspace.windows) do
              nil ->
                state

              ordinary ->
                state
                |> MingaEditor.WindowFocus.focus(ordinary)
                |> switch_or_add_buffer_in_active_pane(buffer_pid)
            end
        end
    end
  end

  @spec switch_or_add_buffer_in_active_pane(state(), pid()) :: state()
  defp switch_or_add_buffer_in_active_pane(state, buffer_pid) do
    idx = Enum.find_index(state.workspace.buffers.list, &(&1 == buffer_pid))

    case idx do
      nil -> Commands.add_buffer(state, buffer_pid)
      i -> switch_to_buffer(state, i)
    end
  end

  # Finds an existing popup window displaying the given buffer pid.
  @spec find_popup_for_buffer(state(), pid()) :: {:ok, Window.id()} | :none
  defp find_popup_for_buffer(state, buffer_pid) do
    result =
      Enum.find(state.workspace.windows.map, fn {_id, window} ->
        Window.popup?(window) and match?({:buffer, ^buffer_pid}, window.content)
      end)

    case result do
      {id, _window} -> {:ok, id}
      nil -> :none
    end
  end

  command(:save, "Save the current file", requires_buffer: true)
  command(:open_file_dialog, "Open files with the native dialog", requires_buffer: false)
  command(:save_as_dialog, "Save the current file as", requires_buffer: true)
  command(:force_save, "Force save the current file", requires_buffer: true)
  command(:reload, "Reload file from disk", requires_buffer: true)
  command(:quit, "Close window or quit", requires_buffer: false)
  command(:force_quit, "Force close window or quit", requires_buffer: false)
  command(:kill_other_buffers, "Close the other buffers", requires_buffer: false)
  command(:kill_all_buffers, "Close all buffers", requires_buffer: false)
  command(:quit_all, "Quit the editor", requires_buffer: false)
  command(:restart_editor, "Restart the editor", requires_buffer: false)
  command(:force_quit_all, "Force quit the editor", requires_buffer: false)
  command(:abort_quit, "Abort and quit with error exit code", requires_buffer: false)
  command(:quit_prompt_save, "Quit prompt: save all and quit", requires_buffer: false)
  command(:quit_prompt_discard, "Quit prompt: discard and quit", requires_buffer: false)
  command(:quit_prompt_cancel, "Quit prompt: cancel", requires_buffer: false)
  command(:buffer_list, "Switch buffer", requires_buffer: false)
  command(:buffer_list_all, "Switch buffer (all)", requires_buffer: false)
  command(:buffer_next, "Next buffer", requires_buffer: false)
  command(:buffer_prev, "Previous buffer", requires_buffer: false)
  command(:kill_buffer, "Kill current buffer", requires_buffer: false)
  command(:force_kill_buffer, "Force kill current buffer", requires_buffer: false)

  command(:quickfix_next, "Next quickfix location",
    execute: &MingaEditor.QuickfixWorkflow.step(&1, :next)
  )

  command(:quickfix_previous, "Previous quickfix location",
    execute: &MingaEditor.QuickfixWorkflow.step(&1, :previous)
  )

  command(:view_messages, "Show messages", requires_buffer: false)
  command(:view_warnings, "Show warnings and errors", requires_buffer: false)
  command(:open_config, "Open config file", requires_buffer: false)
  command(:new_buffer, "Create new empty buffer", requires_buffer: false)
  command(:reload_config, "Reload config", requires_buffer: false, execute: &reload_config/1)

  command(:alternate_file, "Switch to alternate file",
    requires_buffer: true,
    execute: &alternate_file/1
  )

  numbered_commands(:pinned_goto, 1..4, "Open pinned file",
    requires_buffer: false,
    execute: &pinned_goto/2
  )

  command(:cycle_line_numbers, "Cycle line number style (hybrid → absolute → relative → none)",
    requires_buffer: true,
    option_toggle:
      {:line_numbers,
       fn
         :hybrid -> :absolute
         :absolute -> :relative
         :relative -> :none
         :none -> :hybrid
       end}
  )

  command(:toggle_wrap, "Toggle word wrap",
    requires_buffer: true,
    option_toggle: :wrap
  )

  command(:toggle_invisible, "Toggle invisible characters",
    requires_buffer: true,
    option_toggle: :show_invisible
  )

  # In headless mode, apply highlight setup synchronously; otherwise defer.
  @spec setup_highlight_or_defer(state()) :: state()
  defp setup_highlight_or_defer(%{frontend: %{backend: :headless}} = state),
    do: HighlightSync.setup_for_buffer(state)

  defp setup_highlight_or_defer(state) do
    send(self(), :setup_highlight)
    state
  end

  @spec execute_minga_review(
          state(),
          pid(),
          Minga.Command.Parser.range(),
          :keep | :reject,
          Mode.state() | nil
        ) :: state()
  defp execute_minga_review(state, buffer, range, decision, leaving_mode_state) do
    case ex_line_target(
           leaving_mode_state || state.workspace.editing.mode_state,
           buffer,
           range
         ) do
      {:ok, selection} ->
        InFileReview.decide(state, buffer, selection, decision)

      {:error, :stale_selection} ->
        stale_ex_selection(state)
    end
  end

  @spec stale_ex_selection(state()) :: state()
  defp stale_ex_selection(state),
    do: NoticeWorkflow.publish(state, "The selection changed. Select the lines again.")

  @spec ex_line_target(Mode.state(), pid(), Minga.Command.Parser.range()) ::
          {:ok, SearchCommands.line_target()} | {:error, :stale_selection}
  defp ex_line_target(
         %Minga.Mode.CommandState{visual_lines: {buffer, revision, first, last}},
         buffer,
         :visual
       ),
       do: {:ok, {:lines, {first, last}, revision}}

  defp ex_line_target(_mode, _buffer, :visual), do: {:error, :stale_selection}
  defp ex_line_target(_mode, _buffer, :whole_buffer), do: {:ok, {:lines, :whole, :current}}

  defp ex_line_target(_mode, buffer, :current_line) do
    %{line: line, version: version, sequence: sequence} = Buffer.cursor_context(buffer)
    {:ok, {:lines, {line, line}, {version, sequence}}}
  end

  defp ex_line_target(_mode, _buffer, :last_line), do: {:ok, {:lines, :last, :current}}

  defp ex_line_target(_mode, _buffer, {:absolute, first, last}),
    do: {:ok, {:lines, {first - 1, last - 1}, :current}}

  # ── :sort command ──────────────────────────────────────────────────────────

  @spec execute_sort(
          state(),
          pid(),
          Minga.Command.Parser.range(),
          [Minga.Command.Parser.sort_flag()],
          Mode.state() | nil
        ) :: state()
  defp execute_sort(state, buf, range, flags, leaving_mode_state) do
    with {:ok, target} <-
           ex_line_target(leaving_mode_state || state.workspace.editing.mode_state, buf, range),
         %TextSnapshot{version: version, sequence: sequence, content: content} =
           snapshot = Buffer.text_snapshot(buf),
         doc = Document.new(content),
         {:ok, first, last} <-
           resolve_text_rows(target, Lines.last_text_line(doc), {version, sequence}) do
      sort_addressed_lines(state, buf, doc, TextSnapshot.identity(snapshot), first, last, flags)
    else
      error -> report_ex_range_error(state, error)
    end
  end

  @spec resolve_text_rows(
          SearchCommands.line_target(),
          non_neg_integer(),
          {non_neg_integer(), Minga.Buffer.ChangeLog.sequence()}
        ) ::
          {:ok, non_neg_integer(), non_neg_integer()}
          | {:error, :stale_selection | {:invalid_range, integer(), integer()}}
  defp resolve_text_rows({:lines, _address, {_v, _s} = expected}, _final, revision)
       when expected != revision,
       do: {:error, :stale_selection}

  defp resolve_text_rows({:lines, :whole, _}, final, _revision), do: {:ok, 0, final}
  defp resolve_text_rows({:lines, :last, _}, final, _revision), do: {:ok, final, final}

  defp resolve_text_rows({:lines, {first, last}, expected}, final, _revision) do
    # A Visual endpoint or current cursor can sit after the final newline.
    # A typed numeric address cannot: reject it rather than editing a different line.
    {first, last} =
      if is_tuple(expected), do: {min(first, final), min(last, final)}, else: {first, last}

    if first <= last and last <= final,
      do: {:ok, first, last},
      else: {:error, {:invalid_range, first, last}}
  end

  @spec report_ex_range_error(
          state(),
          {:error, :stale_selection | {:invalid_range, integer(), integer()}}
        ) :: state()
  defp report_ex_range_error(state, {:error, :stale_selection}), do: stale_ex_selection(state)

  defp report_ex_range_error(state, {:error, {:invalid_range, first, last}}),
    do: NoticeWorkflow.publish(state, "Invalid range: #{first + 1},#{last + 1}")

  @spec sort_addressed_lines(
          state(),
          pid(),
          Document.t(),
          TextSnapshot.identity(),
          non_neg_integer(),
          non_neg_integer(),
          [Minga.Command.Parser.sort_flag()]
        ) :: state()
  defp sort_addressed_lines(state, buf, doc, identity, first, last, flags) do
    start = Lines.start_of(doc, first)
    stop = Lines.start_of(doc, last) + Lines.content_length(doc, last)
    original = Document.slice_byte_range(doc, start, stop - start)
    separators = ["\r\n", "\n"]
    lines = :binary.split(original, separators, [:global])
    [head | tail] = sorted = do_sort(lines, flags)

    {length, replacement} =
      if sorted == lines do
        {0, ""}
      else
        endings = :binary.matches(original, separators)

        following =
          Enum.zip_with(endings, tail, fn {pos, len}, line ->
            [binary_part(original, pos, len), line]
          end)

        {byte_size(original), IO.iodata_to_binary([head | following])}
      end

    case Buffer.replace_byte_range_if_snapshot(buf, identity, {first, 0}, length, replacement) do
      {:ok, _identity} -> NoticeWorkflow.publish(state, "Sorted lines #{first + 1}-#{last + 1}")
      {:error, :stale} -> stale_ex_selection(state)
      {:error, :read_only} -> NoticeWorkflow.publish(state, "Buffer is read-only, sort skipped")
      {:error, :invalid_range} -> NoticeWorkflow.publish(state, "Invalid sort range")
    end
  end

  @spec do_sort([String.t()], [Minga.Command.Parser.sort_flag()]) :: [String.t()]
  defp do_sort(selected, flags) do
    sorted =
      if :numeric in flags do
        Enum.sort_by(selected, &numeric_sort_key/1)
      else
        Enum.sort(selected)
      end

    sorted = if :reverse in flags, do: Enum.reverse(sorted), else: sorted
    if :unique in flags, do: Enum.uniq(sorted), else: sorted
  end

  @spec numeric_sort_key(String.t()) :: integer()
  defp numeric_sort_key(line) do
    case Integer.parse(String.trim_leading(line)) do
      {num, _} -> num
      :error -> 0
    end
  end

  # ── :read command ──────────────────────────────────────────────────────────

  @spec execute_read(state(), pid(), String.t()) :: state()
  defp execute_read(state, buf, filename) do
    expanded_path = Path.expand(filename)
    checkpoint = Buffer.cursor_checkpoint(buf)

    case File.read(expanded_path) do
      {:ok, content} ->
        case Buffer.insert_file_lines_if_current(buf, checkpoint, content) do
          :ok ->
            NoticeWorkflow.publish(state, "Read #{expanded_path}")

          {:error, :read_only} ->
            NoticeWorkflow.publish(state, "Buffer is read-only, read skipped")

          {:error, :stale} ->
            stale_ex_selection(state)

          {:error, :invalid_range} ->
            NoticeWorkflow.publish(state, "Invalid text in #{filename}")
        end

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Failed to read #{filename}: #{inspect(reason)}"
        )
    end
  end

  # ── :! command ─────────────────────────────────────────────────────────────

  @spec execute_shell_command(state(), String.t()) :: state()
  defp execute_shell_command(state, command) do
    Minga.CommandOutput.run("*shell*", command,
      events_registry: state.extension_surfaces.events_registry
    )

    case Minga.CommandOutput.buffer("*shell*") do
      nil ->
        NoticeWorkflow.publish(
          state,
          "Failed to create output buffer"
        )

      buffer_pid ->
        Commands.add_buffer(state, buffer_pid)
    end
  end

  @spec handle_file_changed_on_save(state(), GenServer.server()) :: state()
  defp handle_file_changed_on_save(state, buf) do
    case Buffer.storage(buf) do
      {:remote, node, _base_path} ->
        handle_remote_file_changed_on_save(state, buf, node, active_quit_target(state))

      _ ->
        NoticeWorkflow.publish(
          state,
          "WARNING: File changed on disk. Use :w! to force save."
        )
    end
  catch
    :exit, _reason ->
      NoticeWorkflow.publish(
        state,
        "WARNING: File changed on disk. Use :w! to force save."
      )
  end

  @doc "Requests a remote file operation on the original buffer, not the next active window."
  @spec request_remote(state(), pid(), term(), term()) :: state()
  def request_remote(state, buf, request, action) do
    ref = BufferProcess.request_remote(buf, request)

    remote =
      MingaEditor.State.Remote.track(
        state.remote,
        ref,
        __MODULE__,
        {ref, buf, action, active_quit_target(state)},
        nil
      )

    state = %{state | remote: remote}

    case action do
      {:quit_save, origin, _, _} -> await_remote_quit(state, origin, ref)
      {:save_quit, _} -> await_remote_quit(state, :editor, ref)
      {:api, _} -> state
      {:prepare, _, _, _} -> NoticeWorkflow.publish(state, "Checking remote destination…")
      {:offered, _} -> NoticeWorkflow.publish(state, "Reloading remote file…")
      {:conflict, _, _, _} -> NoticeWorkflow.publish(state, "Reading remote changes…")
      :reload -> NoticeWorkflow.publish(state, "Reloading remote file…")
      :acknowledge_disk_change -> state
      _ -> NoticeWorkflow.publish(state, "Saving remote changes…")
    end
  end

  defp await_remote_quit(state, origin, ref) do
    %{state | session: SessionState.request_quit(state.session, QuitPrompt.saving(origin, ref))}
  end

  @impl true
  @spec remote_result(state(), term(), term()) :: state()
  def remote_result(state, {ref, buf, action, origin}, reply) do
    result =
      case reply do
        {:error, {:file_changed, row}} -> conflict_result(action, row, origin)
        {:error, :file_changed} -> conflict_result(action, nil, origin)
        other -> other
      end

    settle_remote(state, {ref, buf, action}, result)
  end

  defp conflict_result(action, _, _) when elem(action, 0) in [:api, :save_all, :quit_save],
    do: {:error, :file_changed}

  defp conflict_result(_, row, origin), do: {:error, {:file_changed, row, origin}}

  defp settle_remote(state, {_, _, {:api, from}}, reply) do
    GenServer.reply(from, reply)
    state
  end

  defp settle_remote(state, {ref, buf, action}, reply)
       when elem(action, 0) in [:quit_save, :save_quit] do
    case state.session.pending_quit do
      %QuitPrompt{saving: ^ref, origin: origin} ->
        current = %{state | session: SessionState.clear_quit_request(state.session)}

        if quit_origin_current?(current, origin),
          do: remote_reply(current, buf, action, checked_write(current, buf, reply)),
          else: current

      _ ->
        state
    end
  end

  defp settle_remote(state, {_, buf, {:then, then, token}}, reply) do
    result = checked_write(state, buf, reply)
    elem(finish_save_then(state, buf, then, token, result), 1)
  end

  defp settle_remote(state, {_, buf, {:save_all, name, rest}}, reply),
    do: save_all_reply(state, name, rest, checked_write(state, buf, reply))

  defp settle_remote(state, {_, buf, action}, reply) do
    if BufferRegistry.buffer_tracked?(state, buf) and Process.alive?(buf),
      do: remote_reply(state, buf, action, reply),
      else: state
  catch
    :exit, _ -> state
  end

  defp checked_write(state, buf, :ok) do
    cond do
      not BufferRegistry.buffer_tracked?(state, buf) -> {:error, :buffer_closed}
      Buffer.dirty?(buf) -> {:error, :stale}
      true -> :ok
    end
  catch
    :exit, _ -> {:error, :buffer_closed}
  end

  defp checked_write(_, _, error), do: error

  defp remote_reply(state, _, {:quit_save, origin, rest, name}, reply),
    do: elem(quit_save_reply(state, origin, rest, name, reply), 1)

  defp remote_reply(state, buf, {:save_quit, target}, :ok),
    do: state |> remote_reply(buf, :save, :ok) |> close_saved_window_or_quit(target)

  defp remote_reply(state, buf, {:save_quit, _}, error),
    do: remote_reply(state, buf, :save, error)

  defp remote_reply(state, buf, :save, reply),
    do: elem(saved_reply(state, buf, checked_write(state, buf, reply)), 1)

  defp remote_reply(state, _, {:offered, path}, result),
    do: MingaEditor.UI.Picker.RemoteFileConflictSource.reload_reply(state, path, result)

  defp remote_reply(state, buf, :reload, result), do: execute(state, {:reload_reply, buf, result})
  defp remote_reply(state, buf, :force_save, result), do: remote_reply(state, buf, :save, result)
  defp remote_reply(state, _, :acknowledge_disk_change, :ok), do: state

  defp remote_reply(state, _, :acknowledge_disk_change, _),
    do: NoticeWorkflow.publish_failure(state, "Could not check remote changes")

  defp remote_reply(state, buf, {:conflict, snapshot, target, row}, result) do
    if current_review?(state, buf, target) and
         Buffer.file_sync_revision(buf) == TextSnapshot.identity(snapshot),
       do: show_remote_conflict(state, buf, snapshot, row, result),
       else: deferred_conflict(state)
  end

  defp remote_reply(state, buf, {:prepare, path, request, identity}, result) do
    if Buffer.file_sync_revision(buf) == identity,
      do: prepare_reply(state, buf, path, request, result),
      else: elem(stale_save(state), 1)
  end

  defp remote_reply(state, buf, {:confirmed_save_as, intent, _}, result),
    do: remote_reply(state, buf, {:save_as, intent}, result)

  defp remote_reply(state, buf, {:save_as, _intent}, :ok) do
    remote = state.remote

    case Enum.find(Remote.all_buffers(remote), fn {_, _, pid} -> pid == buf end) do
      {server, _, _} ->
        next =
          remote
          |> Remote.retire_buffer(buf)
          |> Remote.put_buffer(server, Buffer.file_path(buf), buf)

        remote_reply(%{state | remote: next}, buf, :save, :ok)

      nil ->
        remote_reply(state, buf, :save, :ok)
    end
  end

  defp remote_reply(state, buf, {:save_as, intent}, error),
    do: elem(save_as_reply(state, buf, intent, error), 1)

  defp handle_remote_file_changed_on_save(state, buf, target, origin) do
    if current_review?(state, buf, origin) do
      snapshot = Buffer.text_snapshot(buf)
      request = if is_map(target), do: {:review, target, :conflict}, else: :conflict
      request_remote(state, buf, request, {:conflict, snapshot, origin, target})
    else
      deferred_conflict(state)
    end
  end

  defp current_review?(state, buf, {_, _, buf} = origin) do
    active_quit_target(state) == origin and state.session.pending_quit == nil and
      MingaEditor.State.ModalOverlay.tag(state.shell_runtime.state.modal) == :none
  end

  defp current_review?(_, _, _), do: false

  defp deferred_conflict(state),
    do:
      NoticeWorkflow.publish_failure(
        state,
        "File changed on server. Save again to review the conflict."
      )

  defp show_remote_conflict(state, buf, snapshot, row, result) do
    case result do
      {:ok, content} ->
        state
        |> NoticeWorkflow.publish(
          "File changed on server since you opened it. Reload first, keep editing, show diff, or force save."
        )
        |> PickerUI.open(MingaEditor.UI.Picker.RemoteFileConflictSource, %{
          buffer: buf,
          snapshot: snapshot,
          destination: row,
          content: content
        })

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "File changed on server since you opened it. Reload first, or force save. Could not load remote version: #{inspect(reason)}"
        )
    end
  catch
    :exit, reason ->
      NoticeWorkflow.publish(
        state,
        "File changed on server since you opened it. Reload first, or force save. Could not inspect remote conflict: #{inspect(reason)}"
      )
  end

  # ── :global command ────────────────────────────────────────────────────────

  @spec execute_global(state(), pid(), String.t(), String.t()) :: state()
  defp execute_global(state, buf, pattern, command) do
    %{content: content, sequence: sequence} = Buffer.text_snapshot(buf)
    lines = String.splitter(content, ["\r\n", "\n"])
    lines = if String.ends_with?(content, "\n"), do: Stream.drop(lines, -1), else: lines

    matches? =
      case Regex.compile(pattern) do
        {:ok, regex} -> &Regex.match?(regex, &1)
        {:error, _reason} -> &String.contains?(&1, pattern)
      end

    matching_indexes = for {line, index} <- Stream.with_index(lines), matches?.(line), do: index

    case matching_indexes do
      [] ->
        NoticeWorkflow.publish(
          state,
          "Pattern not found: #{pattern}"
        )

      indexes ->
        case Buffer.start_line_traversal(buf, sequence, indexes) do
          {:ok, traversal} ->
            nested_command = {:execute_ex_command, Minga.Command.Parser.parse(command)}

            visit_global_lines(state, buf, traversal, nested_command)

          :stale ->
            NoticeWorkflow.publish(state, "Buffer changed during global command")
        end
    end
  end

  @spec visit_global_lines(state(), pid(), reference(), {:execute_ex_command, term()}) :: state()
  defp visit_global_lines(
         %{workspace: %{buffers: %{active: buf}}} = state,
         buf,
         traversal,
         command
       ) do
    case Buffer.visit_next_line(buf, traversal) do
      :done ->
        end_global(state, buf, traversal)

      :ok ->
        next = KeyDispatch.dispatch_command(state, command)

        if Ordered.suspended_replay?(next) do
          Ordered.after_replay(next, fn
            state, :resume -> visit_global_lines(state, buf, traversal, command)
            state, :abort -> end_global(state, buf, traversal)
          end)
        else
          visit_global_lines(next, buf, traversal, command)
        end
    end
  end

  defp visit_global_lines(state, buf, traversal, _command), do: end_global(state, buf, traversal)

  @spec end_global(state(), pid(), reference()) :: state()
  defp end_global(state, buf, traversal) do
    Buffer.end_line_traversal(buf, traversal)
    state
  end

  # ── :normal command ────────────────────────────────────────────────────────

  @spec execute_normal(
          state(),
          pid(),
          :cursor | Minga.Command.Parser.range(),
          String.t(),
          Mode.state() | nil
        ) :: state()
  defp execute_normal(state, _buf, :cursor, keys, _leaving_mode_state) do
    feed_keys_to_fsm(state, normal_keys(keys), fn state ->
      NoticeWorkflow.publish(state, "Normal executed at cursor")
    end)
  end

  defp execute_normal(state, buf, range, keys, leaving_mode_state) do
    with {:ok, target} <-
           ex_line_target(leaving_mode_state || state.workspace.editing.mode_state, buf, range),
         {final, revision} = Buffer.text_row_extent(buf),
         {:ok, first, last} <- resolve_text_rows(target, final, revision) do
      feed_keys_on_range(state, buf, first, last, normal_keys(keys), fn state ->
        NoticeWorkflow.publish(state, "Normal executed on #{first + 1}-#{last + 1}")
      end)
    else
      error -> report_ex_range_error(state, error)
    end
  end

  @spec normal_keys(String.t()) :: [Mode.key()]
  defp normal_keys(keys), do: keys |> String.graphemes() |> Enum.map(&string_to_key_tuple/1)

  @spec feed_keys_on_range(
          state(),
          pid(),
          non_neg_integer(),
          non_neg_integer(),
          [Mode.key()],
          Ordered.continuation()
        ) :: state()
  defp feed_keys_on_range(state, _buf, row, last, _keys, finish) when row > last,
    do: finish.(state)

  defp feed_keys_on_range(
         %{workspace: %{buffers: %{active: buf}}} = state,
         buf,
         row,
         last,
         keys,
         finish
       ) do
    # Earlier iterations may have shortened the file. Like Vim, visit the
    # then-current last text row rather than clamping to a phantom EOF caret.
    Buffer.apply_motion(buf, fn doc, _cursor ->
      {min(row, Lines.last_text_line(doc)), 0}
    end)

    feed_keys_to_fsm(state, keys, &feed_keys_on_range(&1, buf, row + 1, last, keys, finish))
  end

  defp feed_keys_on_range(state, _buf, _row, _last, _keys, _finish), do: state

  @spec feed_keys_to_fsm(state(), [Mode.key()], Ordered.continuation()) :: state()
  defp feed_keys_to_fsm(state, keys, finish) do
    state = install_normal_input(state)
    feed_normal_keys(state, keys, finish, Ordered.focus_stamp(state))
  end

  @spec feed_normal_keys(state(), [Mode.key()], Ordered.continuation(), Ordered.focus_stamp()) ::
          state()
  defp feed_normal_keys(state, [], finish, _focus),
    do: state |> finish_normal_input() |> finish.()

  defp feed_normal_keys(state, [key | rest], finish, focus) do
    state = KeyDispatch.normal_command_key(state, key)

    if Ordered.suspended_replay?(state) do
      Ordered.after_replay(state, fn
        state, :resume ->
          feed_normal_keys(state, rest, finish, Ordered.focus_stamp(state))

        state, :abort ->
          if Ordered.focus_stamp(state) == focus, do: finish_normal_input(state), else: state
      end)
    else
      feed_normal_keys(state, rest, finish, focus)
    end
  end

  # On entry from the command line the current mode is Normal, but the submitting
  # command can still see the old CommandState. Each addressed row starts in Normal.
  @spec install_normal_input(state()) :: state()
  defp install_normal_input(state) do
    %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)}
  end

  @spec finish_normal_input(state()) :: state()
  defp finish_normal_input(%{workspace: %{editing: %{mode: mode}}} = state)
       when mode in [:normal, :visual] do
    state
    |> MingaEditor.Editing.update_mode_state(&Mode.clear_pending/1)
    |> MingaEditor.Editing.reset_active_register()
  end

  defp finish_normal_input(%{workspace: %{editing: %{mode: mode}}} = state)
       when mode in [:insert, :replace, :operator_pending, :search, :command] do
    state
    |> KeyDispatch.normal_command_key({27, 0})
    |> MingaEditor.Editing.reset_active_register()
  end

  defp finish_normal_input(state), do: state

  @spec string_to_key_tuple(String.t()) :: Minga.Mode.key()
  defp string_to_key_tuple(key_str) do
    case key_str do
      "^" ->
        {94, 0}

      "$" ->
        {36, 0}

      "\\" ->
        {92, 0}

      c ->
        case String.to_charlist(c) do
          [code] -> {code, 0}
          _ -> {32, 0}
        end
    end
  end
end
