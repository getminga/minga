defmodule MingaAgent.Session.AsyncAdmissionTest do
  @moduledoc """
  A composer send is admitted when the provider has counted its prefix, however long that takes (#4296).

  The Apple tokenizer is replaced by a counter. A prefix that contains the uncounted rule is counted only when the test lets it, and the counter reports each such count. Nothing here waits on a clock: a count is held for as long as the test needs.
  """

  use ExUnit.Case, async: true

  alias Minga.Project.Consent
  alias Minga.Test.Call
  alias MingaAgent.Credentials
  alias MingaAgent.Session
  alias MingaAgent.Session.TurnExecution
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Test.PrefixSessionCase

  @moduletag :tmp_dir
  @uncounted_rule "A rule nobody has counted"

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    store = Path.join(dir, "trusted-projects.json")
    File.mkdir_p!(Path.join(root, ".git"))
    File.write!(Path.join(root, "AGENTS.md"), "A first rule.\n")
    {:ok, _canon, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

    counter = cold_counter(self(), @uncounted_rule)

    # The model never answers, so an admitted turn stays working.
    silent_model = fn _model, _messages, _opts ->
      receive do
        :never -> {:error, :unreachable}
      end
    end

    session = start_admission_session(dir, root, counter, silent_model)
    %{session: session, root: root, store: store}
  end

  defp cold_counter(owner, rule) do
    fn texts, candidates, _tools, _reserve ->
      held? = Enum.any?(texts, &(&1 =~ rule))
      if held?, do: send(owner, {:counting, self()})

      counts =
        for candidate <- candidates do
          candidate |> Enum.map_join("\n\n", &Enum.at(texts, &1)) |> byte_size() |> div(4)
        end

      receive do
        :count -> {:ok, %{counts: counts, context: 4_096}}
        {:fail, reason} -> {:error, reason}
      after
        if(held?, do: :infinity, else: 0) -> {:ok, %{counts: counts, context: 4_096}}
      end
    end
  end

  defp start_admission_session(dir, root, counter, llm_client, oauth_name \\ "oauth.json") do
    store = Path.join(dir, "trusted-projects.json")
    env = Map.new(Credentials.known_providers(), &{Credentials.env_var_for(&1), nil})

    credential_opts = [
      config_dir: dir,
      oauth_path: Path.join(dir, oauth_name),
      env: env
    ]

    session =
      start_supervised!(
        {Session,
         provider: MingaAgent.Providers.Native,
         consent_store: store,
         provider_opts: [
           credential_opts: credential_opts,
           project_root: root,
           consent_store: store,
           apple_counter: counter,
           llm_client: llm_client,
           model_resolver_opts:
             ModelSelectionFixture.resolver_opts()
             |> Keyword.delete(:credential_snapshot)
             |> Keyword.put(:apple_availability_fn, fn -> {:ok, 4_096} end)
         ],
         persist?: false,
         hooks_enabled?: false,
         session_start_hook_enabled?: false,
         recover_interrupted_work?: false},
        id: make_ref()
      )

    assert :ok = Session.set_model(session, "apple:system", Call.timeout())
    # Keep the default budget for `set_model` above under CI load, then shorten it so held
    # counts enter async admission immediately instead of waiting 3,000ms.
    Call.replace_state(session, &%{&1 | prefix_count_wait: 10})
    session
  end

  # A changed instructions file is a prefix the provider has not counted yet.
  defp cold(root) do
    store = Path.join(Path.dirname(root), "trusted-projects.json")

    File.write!(
      Path.join(root, "AGENTS.md"),
      "#{@uncounted_rule}, #{System.unique_integer()}.\n"
    )

    {:ok, _canon, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)
    :ok
  end

  defp composer_send(session, send, content),
    do: Session.request_composer_send(session, send, content)

  # `wait_response/2` leaves an unanswered request open, so it can be asked again.
  defp answer(request), do: :gen_server.wait_response(request, 10_000)
  defp unanswered?(request), do: :gen_server.wait_response(request, 0) == :timeout

  defp shown_stop_target(session) do
    assert_receive {:agent_event, ^session, {:stop_target_changed, {_record, _turn} = target}}
    target
  end

  defp finished(counting) do
    monitor = Process.monitor(counting)
    assert_receive {:DOWN, ^monitor, :process, ^counting, _reason}
  end

  defp system_messages(session) do
    for {:system, text, _level} <- Session.messages(session), do: text
  end

  test "a send on a cold count is admitted when the count ends, with one stable turn target", %{
    session: session,
    root: root
  } do
    assert :ok = Session.subscribe(session, self())
    cold(root)
    record = Session.session_id(session)
    request = composer_send(session, {:idle, record}, "hi")
    assert_receive {:counting, counting}

    # The count is held: the Session is admitting, shown as working with a turn to stop, and
    # has not answered.
    assert Session.status(session) == :thinking
    assert {^record, turn} = shown_stop_target(session)
    assert unanswered?(request)
    refute {:user, "hi"} in Session.messages(session)

    send(counting, :count)
    assert {:reply, {:sent, _queue_target}} = answer(request)
    assert {:user, "hi"} in Session.messages(session)

    # The turn that started is the one the admission showed.
    assert {:error, :stale_turn} = Session.stop_turn(session, {record, "another-turn"})
    assert :ok = Session.stop_turn(session, {record, turn})
  end

  test "a first message admitted after its count announces its goal once the turn starts, so its task is named",
       %{
         session: session,
         root: root
       } do
    assert :ok = Session.subscribe(session, self())
    cold(root)

    request =
      composer_send(session, {:idle, Session.session_id(session)}, "Add tests for the classifier")

    assert_receive {:counting, counting}

    # Still admitting: nothing has named the task yet.
    refute_received {:agent_event, ^session, {:title_changed, _goal}}

    send(counting, :count)
    assert {:reply, {:sent, _queue_target}} = answer(request)
    assert_receive {:agent_event, ^session, {:title_changed, "Add tests for the classifier"}}
  end

  test "a prompt during admission queues like a prompt during a working turn", %{
    session: session,
    root: root
  } do
    cold(root)
    request = composer_send(session, :prompt, "first")
    assert_receive {:counting, counting}

    assert {:queued, :steering} = Session.send_prompt(session, "second")
    assert unanswered?(request)

    send(counting, :count)
    assert {:reply, {:sent, _queue_target}} = answer(request)
    assert {:user, "first"} in Session.messages(session)
    refute {:user, "second"} in Session.messages(session)
    refute Enum.any?(system_messages(session), &(&1 =~ "not sent"))
  end

  test "a Stop during admission keeps the draft, and the count still serves the next send", %{
    session: session,
    root: root
  } do
    assert :ok = Session.subscribe(session, self())
    cold(root)
    record = Session.session_id(session)
    request = composer_send(session, {:idle, record}, "hi")
    assert_receive {:counting, counting}
    assert {^record, turn} = shown_stop_target(session)

    assert :ok = Session.stop_turn(session, {record, turn})
    assert {:reply, {:error, reason}} = answer(request)
    assert reason =~ "Stopped before the message was sent. Your draft is preserved."
    assert Session.status(session) == :stopped
    refute {:user, "hi"} in Session.messages(session)

    # The count was not stopped with its waiter. Its result admits the next send at once.
    send(counting, :count)
    finished(counting)
    assert {:reply, {:sent, _target}} = answer(composer_send(session, {:idle, record}, "hi"))
    refute_received {:counting, _again}
  end

  test "a new conversation during admission answers the send, and the late count starts nothing",
       %{session: session, root: root} do
    cold(root)
    request = composer_send(session, :prompt, "hi")
    assert_receive {:counting, counting}

    assert :ok = Session.new_session(session)
    assert {:reply, {:error, reason}} = answer(request)
    assert reason =~ "the conversation changed before the message was sent"

    # The count ends after its conversation was replaced: the Session keeps running and the
    # new conversation has no message from the old one.
    send(counting, :count)
    finished(counting)
    assert Session.status(session) == :idle
    refute {:user, "hi"} in Session.messages(session)
    assert {:reply, {:sent, _target}} = answer(composer_send(session, :prompt, "again"))
  end

  test "a count whose helper exits is refused in plain words, without the raw reason", %{
    session: session,
    root: root
  } do
    cold(root)
    request = composer_send(session, :prompt, "hi")
    assert_receive {:counting, counting}

    # The Session answers this only after it has taken the send, so the send is waiting for the
    # count before the count fails.
    assert Session.status(session) == :thinking
    send(counting, {:fail, {:apple_helper_exit, 137}})
    assert {:reply, {:error, reason}} = answer(request)
    assert reason =~ "could not count its fixed instructions and tools. Try again"
    refute reason =~ "apple_helper_exit"
    refute Enum.any?(system_messages(session), &(&1 =~ "apple_helper_exit"))
    assert Session.status(session) == :error
  end

  test "a count that fails ends in a failed state that keeps the draft and says what to do", %{
    session: session,
    root: root
  } do
    cold(root)
    request = composer_send(session, :prompt, "hi")
    assert_receive {:counting, counting}

    # The Session answers this only after it has taken the send, so the send is waiting for the
    # count before the count fails.
    assert Session.status(session) == :thinking
    send(counting, {:fail, :apple_count_timeout})
    assert {:reply, {:error, reason}} = answer(request)
    assert reason =~ "did not finish counting its fixed instructions and tools. Try again"
    assert Session.status(session) == :error
    refute {:user, "hi"} in Session.messages(session)

    assert Enum.any?(
             system_messages(session),
             &(&1 =~ "Prompt not sent:" and &1 =~ "Your draft is preserved.")
           )
  end

  test "the count is warmed when a driver attaches, so the first send needs no wait", %{
    session: session,
    root: root
  } do
    cold(root)
    assert :ok = Session.subscribe(session, self())

    # No send has been made: the count below is the warm one.
    assert_receive {:counting, counting}
    send(counting, :count)
    finished(counting)

    assert {:reply, {:sent, _target}} = answer(composer_send(session, :prompt, "hi"))
    refute_received {:counting, _again}
  end

  test "branch_at and switch_branch are rejected while a send is admitting", %{tmp_dir: dir} do
    root = Path.join(dir, "admit-branch-project")
    store = Path.join(dir, "trusted-projects.json")
    File.mkdir_p!(Path.join(root, ".git"))
    File.write!(Path.join(root, "AGENTS.md"), "Initial rule.\n")
    {:ok, _canon, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

    answering_model = fn model, _messages, _opts ->
      PrefixSessionCase.stream_response(model, [ReqLLM.StreamChunk.text("ok")])
    end

    session =
      start_admission_session(
        dir,
        root,
        cold_counter(self(), @uncounted_rule),
        answering_model,
        "oauth2.json"
      )

    assert :ok = Session.subscribe(session, self())

    for prompt <- ["first", "second"] do
      assert {:reply, {:sent, _}} = answer(composer_send(session, :prompt, prompt))
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    end

    turn_one_end =
      Enum.find_index(Session.messages(session), &match?({:assistant, "ok"}, &1))

    assert is_integer(turn_one_end)
    assert {:ok, _notice} = Session.branch_at(session, turn_one_end)
    branches_before = Call.state(session).continuation.branch_messages
    messages_before = Session.messages(session)
    assert map_size(branches_before) == 1

    cold(root)
    record = Session.session_id(session)
    request = composer_send(session, {:idle, record}, "third during admission")
    assert_receive {:counting, counting}

    admitting = Call.state(session)
    assert TurnExecution.phase(admitting.turn_execution) == :admitting
    assert admitting.admission != nil
    assert admitting.continuation.active_request == nil

    assert {:error, :request_active} = Session.branch_at(session, turn_one_end)
    assert {:error, :request_active} = Session.switch_branch(session, 1)
    assert unanswered?(request)
    assert Session.messages(session) == messages_before
    assert Call.state(session).continuation.branch_messages == branches_before

    %{stop_target: stop_target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target)
    assert {:reply, {:error, _reason}} = answer(request)
    send(counting, :count)
    finished(counting)
    assert Session.status(session) == :stopped
    assert :ok = Session.switch_branch(session, 1)
    assert Session.status(session) == :idle
  end
end
