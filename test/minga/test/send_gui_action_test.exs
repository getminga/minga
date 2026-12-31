defmodule Minga.Test.SendGuiActionTest do
  @moduledoc """
  `send_gui_action/2` returns a frame that was rendered after the editor handled the action (#4312).

  Each test builds, without timing, the mailbox order that used to make the helper return the screen from before the action: a render that reaches the editor at the wrong moment. The editor and the headless frontend are suspended while messages are queued in a known order, and resumed afterwards.
  """

  use Minga.Test.EditorCase, async: true

  @delete_first_line {:execute_command, "delete_line"}

  # Reports each message `pid` receives to the test, as soon as it is queued; the trace ends with the test process.
  # The helper under test is blocked inside a call while the test waits, so it cannot report the order itself.
  defp trace_received(pid) do
    1 = :erlang.trace(pid, true, [:receive])
    :ok
  end

  # Waits until `pid` has received a message of each kind, in any order, through its receive trace.
  defp await_received(_pid, []), do: :ok

  defp await_received(pid, kinds) do
    assert_receive {:trace, ^pid, :receive, message}
    await_received(pid, List.delete(kinds, kind(message)))
  end

  defp queued(pid) do
    {:messages, messages} = Process.info(pid, :messages)
    messages |> Enum.map(&kind/1) |> Enum.reject(&is_nil/1)
  end

  defp kind({:"$gen_call", _from, :api_mode}), do: :barrier
  defp kind({:"$gen_cast", :render}), do: :render
  defp kind({:minga_input, {:gui_action, _action}}), do: :action
  defp kind({:"$gen_call", _from, {:wait_for_frame, _pid, _ref, _seq}}), do: :waiter

  defp kind(
         {:"$gen_call", _from,
          {:send_render_commands, _commands, _sent_at, _panel_binding, _drawer_binding}}
       ),
       do: :frame

  defp kind(_other), do: nil

  # Runs the helper in a task, because it blocks while the editor is suspended.
  # The frame it stored is read in that same process, and the buffer is read right after it returns.
  defp act_in_task(ctx) do
    Task.async(fn ->
      :ok = send_gui_action(ctx, @delete_first_line)
      %{screen: screen_text(ctx), buffer: buffer_content(ctx)}
    end)
  end

  defp assert_after_the_action(%{screen: screen, buffer: buffer}) do
    assert buffer == "second line"
    refute Enum.any?(screen, &(&1 =~ "first line"))
    assert Enum.any?(screen, &(&1 =~ "second line"))
  end

  setup do
    ctx = start_editor("first line\nsecond line")
    assert Enum.any?(screen_text(ctx), &(&1 =~ "first line"))
    %{ctx: ctx}
  end

  test "a render queued ahead of the action does not stand in for the action's frame", %{ctx: ctx} do
    :ok = :sys.suspend(ctx.editor)
    trace_received(ctx.editor)
    :ok = MingaEditor.render(ctx.editor)
    task = act_in_task(ctx)
    await_received(ctx.editor, [:render, :action, :barrier])
    assert queued(ctx.editor) == [:render, :action, :barrier]
    :ok = :sys.resume(ctx.editor)

    assert_after_the_action(Task.await(task, wait_timeout()))
  end

  test "a render that reaches the editor right behind the helper's call does not stand in for the action's frame",
       %{ctx: ctx} do
    # This is the order that was lost. The helper used to call the editor first and send the action afterwards.
    # A render that arrived between the two (here: right behind the call) came from before the action.
    # It was committed while the helper was already waiting for a frame, and it was taken for the action's.
    # The frontend is suspended so that the frame cannot be committed before the helper's next step is queued.
    :ok = :sys.suspend(ctx.editor)
    trace_received(ctx.editor)
    task = act_in_task(ctx)
    await_received(ctx.editor, [:barrier])
    :ok = MingaEditor.render(ctx.editor)
    :ok = :sys.suspend(ctx.port)
    trace_received(ctx.port)
    :ok = :sys.resume(ctx.editor)
    await_received(ctx.port, [:frame])
    :ok = :sys.resume(ctx.port)

    assert_after_the_action(Task.await(task, wait_timeout()))
  end

  test "the frame waiter is registered only after every frame from before the action is committed",
       %{
         ctx: ctx
       } do
    # The frontend is suspended too, so the order in which it receives things can be read off its mailbox.
    :ok = :sys.suspend(ctx.editor)
    trace_received(ctx.editor)
    :ok = MingaEditor.render(ctx.editor)
    task = act_in_task(ctx)
    await_received(ctx.editor, [:render, :action, :barrier])
    assert queued(ctx.editor) == [:render, :action, :barrier]
    :ok = :sys.suspend(ctx.port)
    trace_received(ctx.port)
    :ok = :sys.resume(ctx.editor)

    # The editor is now inside the call that commits the frame from before the action.
    # The helper is still waiting for its own call to the editor, so it has not asked for a frame yet.
    await_received(ctx.port, [:frame])
    assert queued(ctx.port) == [:frame]
    :ok = :sys.resume(ctx.port)

    assert_after_the_action(Task.await(task, wait_timeout()))
  end

  test "an action that changes nothing on screen still returns, with the screen as it is", %{
    ctx: ctx
  } do
    :ok = send_gui_action(ctx, {:execute_command, "no_such_command_for_this_test"})

    assert Enum.any?(screen_text(ctx), &(&1 =~ "first line"))
    assert buffer_content(ctx) == "first line\nsecond line"
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
