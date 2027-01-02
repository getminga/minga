defmodule Minga.Test.FakeTaskSession do
  @moduledoc """
  A stand-in agent session for tests and storyboards that need tasks in the tasks drawer without a provider.

  `start/2` starts one under the test supervisor and replays the events that put it in the requested state. An answer replies `:ok`, resolves the approval and reports `{:fake_task_answered, pid, target, decision}` to `:observer`. Cancelling a shell job clears the task's jobs and reports `{:fake_job_cancelled, pid, job_id}`.

  Seeds, as `{title, state}`: `:needs_you`, `:waiting_for_save` (an edit that waits for you to save `lib/ledger.ex`), `:working`, `:waiting`, `:stopped`, `:failed`, `:done`, `{:working, subagents: [titles]}` (a working task with one working child agent per title, announced beneath it the way `MingaAgent.SessionManager` announces background children), or `:opened`, a conversation that was opened and never prompted, so it has no goal and is not a task (its title is unused).
  """

  use GenServer

  alias MingaAgent.Event.ToolEnd
  alias MingaAgent.ToolApproval
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target

  @typedoc "The state a fake task starts in."
  @type seed ::
          :needs_you
          | :question
          | :waiting_for_save
          | :working
          | :waiting
          | :stopped
          | :failed
          | :failed_output
          | :done
          | :opened
          | {:working, keyword()}

  @doc "Starts a fake task titled `title` in `seed`, attached to `editor`. Options: `:observer`."
  @spec start(pid(), String.t(), seed(), keyword()) :: pid()
  def start(editor, title, seed, opts \\ [])

  def start(editor, title, {:working, subagents: titles}, opts) do
    parent = start(editor, title, :working, opts)
    call = {"fake-request", "fake-checkpoint", "fake-task-call"}

    titles
    |> Enum.with_index(1)
    |> Enum.each(fn {child, index} -> start_child(editor, parent, child, {call, index}, opts) end)

    parent
  end

  def start(editor, title, seed, opts) do
    pid = start_process(editor, opts)
    send(editor, {:agent_event, pid, {:credentials_status, true}})
    Enum.each(events(pid, title, seed), &send(editor, {:agent_event, pid, &1}))
    pid
  end

  # Announces the child the way `SessionManager` does for one a `task` call started.
  @spec start_child(
          pid(),
          pid(),
          String.t(),
          {MingaAgent.Tool.Invocation.key(), pos_integer()},
          keyword()
        ) ::
          pid()
  defp start_child(editor, parent, title, {call, index}, opts) do
    pid = start_process(editor, opts)
    id = "fake-child-#{System.unique_integer([:positive])}"

    handle =
      MingaAgent.Subagent.Handle.new(
        session_id: id,
        pid: pid,
        parent_pid: parent,
        task: title,
        call: call,
        child_id: "child-#{index}"
      )

    send(editor, {:minga_event, :background_subagent_started, handle})
    send(editor, {:agent_event, pid, {:credentials_status, true}})
    Enum.each(events(pid, title, :working), &send(editor, {:agent_event, pid, &1}))
    pid
  end

  @spec start_process(pid(), keyword()) :: pid()
  defp start_process(editor, opts) do
    id = {__MODULE__, System.unique_integer([:positive])}

    ExUnit.Callbacks.start_supervised!(
      %{
        id: id,
        start: {GenServer, :start_link, [__MODULE__, {editor, opts}]}
      },
      []
    )
  end

  @path "test/minga_agent/usage_limit_test.exs"

  # The file a `:needs_you` fake task asks to create: a real multiline write, so its preview is the real one.
  @content """
  defmodule MingaAgent.UsageLimitTest do
    use ExUnit.Case, async: true

    alias MingaAgent.UsageLimit

    describe "classify/1" do
      test "a 429 with usage_limit_reached is a usage limit" do
        error = %{status: 429, body: %{"error" => %{"type" => "usage_limit_reached"}}}
        assert UsageLimit.classify(error) == :usage_limit
      end

      test "a 429 without a usage limit body is a rate limit" do
        error = %{status: 429, body: %{"error" => %{"type" => "rate_limit_exceeded"}}}
        assert UsageLimit.classify(error) == :rate_limit
      end

      test "any other error is not a limit" do
        assert UsageLimit.classify(%{status: 500, body: %{}}) == :other
      end
    end
  end
  """

  @doc "The path a `:needs_you` fake task asks to create."
  @spec path() :: String.t()
  def path, do: @path

  @doc "The content a `:needs_you` fake task asks to write."
  @spec content() :: String.t()
  def content, do: @content

  @doc "The approval a `:needs_you` fake task asks for: creating `path/0` with `content/0`, previewed as the real approval is."
  @spec approval(pid()) :: Public.t()
  def approval(pid) do
    Public.new(
      Target.new("fake-#{inspect(pid)}", "request-1", "call-1"),
      "write_file",
      %{"path" => @path, "content" => @content},
      ToolApproval.build_write_preview(@path, :absent, @content)
    )
  end

  @spec events(pid(), String.t(), seed()) :: [term()]
  defp events(_pid, _title, :opened), do: []

  # Stopped by the user mid-turn: the session reports :stopped until the next turn starts.
  defp events(_pid, title, :stopped),
    do: [
      {:title_changed, title},
      {:status_changed, :thinking},
      {:status_changed, :stopped},
      {:continue_target_changed, {"fake", "request-1"}}
    ]

  defp events(pid, title, :needs_you),
    do: [
      {:title_changed, title},
      {:status_changed, :tool_executing},
      {:approval_pending, approval(pid)}
    ]

  defp events(_pid, title, :question) do
    {:ok, question} =
      MingaAgent.Question.new(
        "Should the countdown stay visible in All projects view?",
        ["Yes, keep visible", "Current project only"]
      )

    [
      {:title_changed, title},
      {:status_changed, :thinking},
      {:stop_target_changed, {"fake", "request-1"}},
      {:question_requested, {"fake", "q-1"}, question}
    ]
  end

  defp events(_pid, title, :waiting_for_save),
    do: [
      {:title_changed, title},
      {:status_changed, :tool_executing},
      {:stop_target_changed, {"fake", "request-1"}},
      {:tool_started,
       %MingaAgent.Event.ToolStart{
         tool_call_id: "edit-1",
         name: "edit_file",
         args: %{"path" => "lib/ledger.ex"}
       }},
      {:tool_update, "edit-1", "edit_file", "Waiting for you to save lib/ledger.ex"},
      {:tool_waiting_for_save, "edit-1", "lib/ledger.ex"}
    ]

  defp events(_pid, title, :working),
    do: [
      {:title_changed, title},
      {:status_changed, :tool_executing},
      {:stop_target_changed, {"fake", "request-1"}},
      {:tool_started, %MingaAgent.Event.ToolStart{tool_call_id: "edit-1", name: "edit_file"}}
    ]

  defp events(_pid, title, :waiting),
    do: [
      {:title_changed, title},
      {:status_changed, :thinking},
      {:stop_target_changed, {"fake", "request-1"}},
      {:retry_scheduled, 40_000, "HTTP 429"}
    ]

  defp events(_pid, title, :failed) do
    [
      {:title_changed, title},
      {:status_changed, :tool_executing},
      {:tool_started, %MingaAgent.Event.ToolStart{tool_call_id: "test-1", name: "shell"}},
      {:tool_ended,
       %ToolEnd{
         tool_call_id: "test-1",
         name: "shell",
         outcome: :error,
         is_error: true,
         result:
           "1) test resume keeps the queued inputs\n   test/minga_agent/session_test.exs:142\n** (MatchError) no match of right hand side value"
       }},
      {:error, "Test run crashed"}
    ]
  end

  defp events(_pid, title, :failed_output) do
    [
      {:title_changed, title},
      {:status_changed, :tool_executing},
      {:tool_started,
       %MingaAgent.Event.ToolStart{
         tool_call_id: "test-1",
         name: "shell",
         args: %{"command" => "mix test test/ledger/search/project_search_test.exs"}
       }},
      {:tool_ended,
       %ToolEnd{
         tool_call_id: "test-1",
         name: "shell",
         outcome: :error,
         is_error: true,
         result:
           "1) test parses search results\n   test/ledger/search/project_search_test.exs:3\n** (MatchError) no match of right hand side value\n   lib/ledger/search/project_search.ex:294\n1 test, 1 failure"
       }},
      {:error, "Test run crashed"}
    ]
  end

  defp events(_pid, title, :done) do
    [
      {:title_changed, title},
      {:status_changed, :tool_executing},
      {:tool_started, %MingaAgent.Event.ToolStart{tool_call_id: "edit-1", name: "edit_file"}},
      {:tool_ended, %ToolEnd{tool_call_id: "edit-1", name: "edit_file", outcome: :complete}},
      {:status_changed, :idle}
    ]
  end

  @impl true
  def init({editor, opts}) do
    {:ok,
     %{
       editor: editor,
       observer: Keyword.get(opts, :observer),
       stop_result: Keyword.get(opts, :stop_result, :ok)
     }}
  end

  @impl true
  def handle_call({:respond_to_approval, target, decision}, _from, state) do
    send(state.editor, {:agent_event, self(), {:approval_resolved, target, decision}})
    if state.observer, do: send(state.observer, {:fake_task_answered, self(), target, decision})
    {:reply, :ok, state}
  end

  def handle_call(:abort, _from, state) do
    send(state.editor, {:agent_event, self(), {:status_changed, :idle}})
    {:reply, :ok, state}
  end

  def handle_call(:continue, _from, state) do
    send(state.editor, {:agent_event, self(), {:status_changed, :thinking}})
    if state.observer, do: send(state.observer, {:fake_task_continued, self()})
    {:reply, :ok, state}
  end

  def handle_call({:continue_stopped, target}, _from, state) do
    send(state.editor, {:agent_event, self(), {:continue_target_changed, nil}})
    send(state.editor, {:agent_event, self(), {:status_changed, :thinking}})
    if state.observer, do: send(state.observer, {:fake_task_continued, self(), target})
    {:reply, :ok, state}
  end

  def handle_call({:stop_turn, target}, _from, state) do
    send(state.editor, {:agent_event, self(), {:stop_target_changed, nil}})

    case state.stop_result do
      :ok ->
        send(state.editor, {:agent_event, self(), {:status_changed, :stopped}})
        send(state.editor, {:agent_event, self(), {:continue_target_changed, target}})

      {:error, :effect_reconciliation_failed} ->
        send(state.editor, {:agent_event, self(), {:status_changed, :error}})
    end

    if state.observer, do: send(state.observer, {:fake_task_stopped, self(), target})
    {:reply, state.stop_result, state}
  end

  # The editor subscribes to an announced child before following it; the fake sends its events directly.
  def handle_call({:subscribe, _subscriber, _opts}, _from, state), do: {:reply, :ok, state}

  def handle_call({:cancel_job, job_id}, _from, state) do
    send(state.editor, {:agent_event, self(), {:jobs_changed, []}})
    if state.observer, do: send(state.observer, {:fake_job_cancelled, self(), job_id})
    {:reply, :ok, state}
  end

  def handle_call({:stop_child, child_id}, _from, state) do
    if state.observer, do: send(state.observer, {:fake_child_stopped, self(), child_id})
    {:reply, :ok, state}
  end

  def handle_call({:editor_transcript, :snapshot}, _from, state) do
    {:snapshot, snapshot} =
      []
      |> MingaAgent.Session.Transcript.new(DateTime.utc_now(), make_ref())
      |> MingaAgent.Session.Transcript.since(:snapshot)

    {:reply, {nil, {:replace, :changed, snapshot, nil}}, state}
  end

  def handle_call({:editor_transcript, cursor}, _from, state),
    do: {:reply, {nil, {:unchanged, cursor}}, state}

  def handle_call(_request, _from, state), do: {:reply, {:error, :unsupported}, state}
end
