defmodule MingaAgent.SessionBlockedSaveTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Test.Call
  alias MingaAgent.Session
  alias MingaAgent.Session.Persistence
  alias MingaAgent.SessionStore
  alias ReqLLM.Context

  for callback <- [:tokened, :bare] do
    @tag callback: callback
    test "#{callback} save due at a failed checkpoint preserves the next durable write",
         %{callback: callback} = context do
      owner = self()
      timeout = Call.timeout()

      install_write_tool(context, "written\n", fn ->
        send(owner, {:tool_running, self()})

        receive do
          :finish_tool -> :ok
        after
          timeout -> raise "test did not release the tool"
        end
      end)

      session = start_session(context)
      record_id = Session.session_id(session)
      prompt = "Run the checkpointed tool"
      assert :ok = Session.send_prompt(session, prompt)
      assert_receive {:tool_running, worker}

      {prompt_id, {:user, ^prompt}} =
        Enum.find(Session.messages_with_ids(session), &match?({_, {:user, ^prompt}}, &1))

      checkpoint = Call.state(session).continuation.tool_checkpoint
      {token, timer_ref} = arm_save(session)
      opts = [artifact_runtime: context.runtime]
      assert {:ok, before} = SessionStore.load(record_id, context.store_dir, opts)
      assert [%{status: :admitted}] = before.continuation.tool_checkpoint.calls
      directory = SessionStore.sessions_dir(context.store_dir)
      backup = directory <> ".saved"
      File.rename!(directory, backup)
      File.write!(directory, "blocked fixture directory")

      try do
        result =
          Context.tool_result_message("prefix_write", "prefix-call", "Not saved", %{
            tool_outcome: :error,
            is_error: true
          })

        assert {:error, {:tool_outcome_persistence_failed, :enotdir}} =
                 Call.call(
                   session,
                   {:complete_tool_effect, checkpoint.request_id, checkpoint.checkpoint_id,
                    "prefix-call", result, nil, nil}
                 )
      after
        File.rm!(directory)
        File.rename!(backup, directory)
      end

      send(session, {:save_session, make_ref()})
      Call.state(session)
      assert is_integer(Process.read_timer(timer_ref))

      Process.cancel_timer(timer_ref)
      send(session, if(callback == :tokened, do: {:save_session, token}, else: :save_session))
      assert :ok = Session.toggle_pin(session, prompt_id)
      assert {:ok, ^before} = SessionStore.load(record_id, context.store_dir, opts)
      refute MapSet.member?(before.pinned_ids, prompt_id)

      send(worker, :finish_tool)
      await_done(session)

      assert {:ok, saved} = SessionStore.load(record_id, context.store_dir, opts)
      assert saved.continuation.tool_checkpoint == nil
      assert MapSet.member?(saved.pinned_ids, prompt_id)

      assert Enum.any?(saved.continuation.messages, fn
               %{role: :tool, tool_call_id: "prefix-call", metadata: %{is_error: false}} -> true
               _other -> false
             end)
    end
  end

  # Let the test deliver the callback only after the storage failure is recorded.
  defp arm_save(session) do
    token = make_ref()
    timer_ref = Process.send_after(session, {:save_session, token}, :timer.hours(1))

    Call.replace_state(session, fn state ->
      {dirty, previous} = Persistence.changed(state.persistence)

      case previous do
        nil -> :ok
        {_token, ref} -> Process.cancel_timer(ref)
      end

      {:ok, persistence} = Persistence.scheduled(dirty, token, timer_ref)
      %{state | persistence: persistence}
    end)

    {token, timer_ref}
  end
end
