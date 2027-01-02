defmodule MingaEditor.UI.Picker.AgentHistorySourceTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionTarget
  alias MingaAgent.SessionManager
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Effect.{Outcome, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Frontend.Emit.Context, as: EmitContext
  alias MingaEditor.Handlers.{EventDispatcher, GuiActionHandler}
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.PickerBuilder
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.{AgentHistorySource, Candidate, FetchEffect, Item}
  alias MingaEditor.Window

  defmodule FailingHistorySession do
    use GenServer

    @spec start_link(term()) :: GenServer.on_start()
    def start_link(reply), do: GenServer.start_link(__MODULE__, reply)

    @impl true
    def init(reply), do: {:ok, reply}

    @impl true
    def handle_call({:transcript_history_before, _source, _anchor, _limit}, _from, reply) do
      {:reply, reply, reply}
    end
  end

  defp state_with_connection(%{target: %{session: session, session_id: id}} = connection) do
    source = Window.new_empty_state(1, 24, 80)
    windows = Windows.new(MingaEditor.WindowTree.new(1), 1, 2, %{1 => source})
    {:ok, prompt} = BufferProcess.start_link(content: "")

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(prompt)
      |> UIState.project_connection(connection)

    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())

    %EditorState{
      effect_scheduler: scheduler,
      frontend: %MingaEditor.State.Frontend{rendering: :disabled},
      workspace: %MingaEditor.Session.State{windows: windows, agent_ui: ui}
    }
    |> Conversations.open(Conversation.attach(Conversation.new(id, ui), session))
    |> Conversations.remember(id)
    |> Conversations.open_in_split(id)
  end

  defp apply_history_fetch(state, revision) do
    scheduler = state.effect_scheduler

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{
                      request: %Request{
                        resource: {:picker_fetch, AgentHistorySource},
                        effect: %FetchEffect{revision: ^revision}
                      }
                    } = outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    {next, finished} = FetchEffect.apply(state, outcome)
    assert :ok = EffectScheduler.finalize(scheduler, finished)
    next
  end

  test "paging older messages reloads in place and preserves the committed page when fetching fails" do
    {:ok, id, session} = SessionManager.start_session(persist?: false)
    on_exit(fn -> AgentSession.stop_session_pid(session) end)
    %{connection: connection} = Session.editor_snapshot(session)
    state = state_with_connection(connection)
    origin = {id, connection.target}

    {:ok, loading_state, rev1} =
      PickerUI.open_loading(state, AgentHistorySource, %{
        origin: origin,
        source: connection.target,
        anchor: :tail
      })

    older_item = %Item{
      id: {:older, 10},
      label: "Earlier retained messages",
      meta: %{origin: origin, intent: {:older, connection.target, 10}}
    }

    msg_item = %Item{
      id: {:message, 10},
      label: "Assistant #10",
      description: "First loaded page",
      meta: %{origin: origin, intent: {:copy, "First loaded page"}}
    }

    committed_items = [older_item, msg_item]

    {:ok, ready} =
      PickerUI.apply_fetch_result(
        loading_state,
        AgentHistorySource,
        rev1,
        {:ok, committed_items, Candidate.from_items(committed_items),
         %{status: "Select a message to copy its retained text."}}
      )

    assert AgentHistorySource.selection_disposition(older_item, nil) == {:stay_open, older_item}
    assert AgentHistorySource.selection_disposition(msg_item, nil) == :accept

    model = ready |> EmitContext.from_editor_state() |> PickerBuilder.build()
    [older_model | _] = model.items

    # Paging older messages stays open in :loading state while retaining committed items.
    reloading =
      GuiActionHandler.dispatch(
        ready,
        {:picker_item_activate, model.activation_generation, older_model.activation_id}
      )

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentHistorySource,
                load_status: :loading,
                fetch_revision: rev2,
                picker: %Picker{filtered: ^committed_items}
              }
            }} = reloading.shell_runtime.state.modal

    assert is_reference(rev2)
    assert rev2 != rev1

    # When the older-page fetch fails, the error surfaces while preserving the last-good page.
    assert {:ok, preserved} =
             PickerUI.apply_fetch_result(
               reloading,
               AgentHistorySource,
               rev2,
               {:error, "This message is no longer available. Reopen retained history."}
             )

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentHistorySource,
                load_status:
                  {:error, "This message is no longer available. Reopen retained history."},
                picker: %Picker{filtered: ^committed_items}
              }
            }} = preserved.shell_runtime.state.modal

    # Selecting Earlier retained messages again retries via a fresh fetch revision.
    retried =
      GuiActionHandler.dispatch(
        preserved,
        {:picker_item_activate, model.activation_generation, older_model.activation_id}
      )

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentHistorySource,
                load_status: :loading,
                fetch_revision: rev3,
                picker: %Picker{filtered: ^committed_items}
              }
            }} = retried.shell_runtime.state.modal

    assert is_reference(rev3)
    assert rev3 != rev2
    _ = apply_history_fetch(retried, rev3)
  end

  test "async_fetch reports :anchor_unavailable, :unauthorized, and disconnect errors cleanly" do
    for {reply, expected} <- [
          {{:error, :anchor_unavailable},
           "This message is no longer available. Reopen retained history."},
          {{:error, :unauthorized},
           "Retained history is not available for this session. Reconnect and try again."},
          {{:error, {:remote_unavailable, :noconnection}},
           "The original Agent session disconnected. Reconnect and try again."}
        ] do
      {:ok, pid} = start_supervised({FailingHistorySession, reply}, id: {:stub, reply})
      target = ConnectionTarget.new(pid, "conv-err", nil, make_ref())

      context =
        MingaEditor.UI.Picker.Context.from_editor_state(
          %EditorState{workspace: %MingaEditor.Session.State{}},
          %{
            origin: {"conv-err", target},
            source: target,
            anchor: 42
          }
        )

      assert {:error, ^expected} = AgentHistorySource.async_fetch(context)
    end

    # Session disconnect (:exit)
    {:ok, dead_pid} = FailingHistorySession.start_link(:ok)
    GenServer.stop(dead_pid)
    dead_target = ConnectionTarget.new(dead_pid, "conv-dead", nil, make_ref())

    dead_context =
      MingaEditor.UI.Picker.Context.from_editor_state(
        %EditorState{workspace: %MingaEditor.Session.State{}},
        %{
          origin: {"conv-dead", dead_target},
          source: dead_target,
          anchor: 42
        }
      )

    assert {:error, "The original Agent session is unavailable."} =
             AgentHistorySource.async_fetch(dead_context)
  end

  test "Enter on Earlier retained messages reloads in place while Enter on a message copies and closes" do
    {:ok, id, session} = SessionManager.start_session(persist?: false)
    on_exit(fn -> AgentSession.stop_session_pid(session) end)
    %{connection: connection} = Session.editor_snapshot(session)
    state = state_with_connection(connection)
    origin = {id, connection.target}

    {:ok, loading_state, rev1} =
      PickerUI.open_loading(state, AgentHistorySource, %{
        origin: origin,
        source: connection.target,
        anchor: :tail
      })

    older_item = %Item{
      id: {:older, 20},
      label: "Earlier retained messages",
      meta: %{origin: origin, intent: {:older, connection.target, 20}}
    }

    msg_item = %Item{
      id: {:message, 20},
      label: "You #20",
      description: "hello world",
      meta: %{origin: origin, intent: {:copy, "hello world"}}
    }

    items = [older_item, msg_item]

    {:ok, ready} =
      PickerUI.apply_fetch_result(
        loading_state,
        AgentHistorySource,
        rev1,
        {:ok, items, Candidate.from_items(items), %{}}
      )

    # Pressing Enter on index 0 (Earlier retained messages) keeps the picker open and starts a new fetch.
    reloading = PickerUI.handle_key(ready, 13, 0)

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentHistorySource,
                load_status: :loading,
                picker: %Picker{filtered: ^items}
              }
            }} = reloading.shell_runtime.state.modal

    # Moving to index 1 (message row) via Ctrl+J selects msg_item and Enter closes the picker.
    selected = PickerUI.handle_key(ready, ?j, 0x02)
    assert {:picker, %{picker_ui: %{picker: %{selected: 1}}}} = selected.shell_runtime.state.modal
    closed = PickerUI.handle_key(selected, 13, 0)
    assert closed.shell_runtime.state.modal == :none
  end

  test "stopping or detaching the session during an older-page read settles as failed while rejecting stale successes" do
    Minga.Events.subscribe(:agent_session_stopped)
    {:ok, id, session} = SessionManager.start_session(persist?: false)
    on_exit(fn -> AgentSession.stop_session_pid(session) end)
    %{connection: connection} = Session.editor_snapshot(session)
    state = state_with_connection(connection)
    origin = {id, connection.target}

    {:ok, loading_state, rev1} =
      PickerUI.open_loading(state, AgentHistorySource, %{
        origin: origin,
        source: connection.target,
        anchor: :tail
      })

    older_item = %Item{
      id: {:older, 30},
      label: "Earlier retained messages",
      meta: %{origin: origin, intent: {:older, connection.target, 30}}
    }

    msg_item = %Item{
      id: {:message, 30},
      label: "Assistant #30",
      description: "Committed history page",
      meta: %{origin: origin, intent: {:copy, "Committed history page"}}
    }

    committed_items = [older_item, msg_item]

    {:ok, ready} =
      PickerUI.apply_fetch_result(
        loading_state,
        AgentHistorySource,
        rev1,
        {:ok, committed_items, Candidate.from_items(committed_items), %{}}
      )

    model = ready |> EmitContext.from_editor_state() |> PickerBuilder.build()
    [older_model | _] = model.items

    reloading =
      GuiActionHandler.dispatch(
        ready,
        {:picker_item_activate, model.activation_generation, older_model.activation_id}
      )

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentHistorySource,
                load_status: :loading,
                fetch_revision: rev2,
                picker: %Picker{filtered: ^committed_items}
              }
            }} = reloading.shell_runtime.state.modal

    # Even if Conversations.ended detaches the session before an explicit error arrives, apply_fetch_result settles the error while still rejecting stale :ok results.
    detached = Conversations.ended(reloading, id, :idle)

    assert :stale =
             PickerUI.apply_fetch_result(
               detached,
               AgentHistorySource,
               rev2,
               {:ok, [msg_item], Candidate.from_items([msg_item]), %{}}
             )

    assert {:ok, error_settled} =
             PickerUI.apply_fetch_result(
               detached,
               AgentHistorySource,
               rev2,
               {:error, "The original Agent session disconnected. Reconnect and try again."}
             )

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentHistorySource,
                load_status:
                  {:error, "The original Agent session disconnected. Reconnect and try again."},
                picker: %Picker{filtered: ^committed_items}
              }
            }} = error_settled.shell_runtime.state.modal

    # Stopping the session while loading settles the picker cleanly without staying stuck in :loading.
    AgentSession.stop_session_pid(session)

    assert_receive {:minga_event, :agent_session_stopped,
                    %SessionManager.SessionStoppedEvent{session_id: ^id, pid: ^session} = event} =
                     message

    stopped = EventDispatcher.dispatch(reloading, :agent_session_stopped, event, message)

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentHistorySource,
                load_status: {:error, "The original Agent session is unavailable."},
                picker: %Picker{filtered: ^committed_items}
              }
            }} = stopped.shell_runtime.state.modal

    assert :stale =
             PickerUI.apply_fetch_result(
               stopped,
               AgentHistorySource,
               rev2,
               {:ok, [msg_item], Candidate.from_items([msg_item]), %{}}
             )
  end
end
