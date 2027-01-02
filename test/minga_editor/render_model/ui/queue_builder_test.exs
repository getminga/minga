defmodule MingaEditor.RenderModel.UI.QueueBuilderTest do
  @moduledoc "The queue header teaches put back only when the newest removal can go back beside the selection (#5230)."
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.Queue
  alias MingaAgent.Session.QueuedInputSummary
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderModel.UI.QueueBuilder
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.UI.FontRegistry

  @origin {"saved", :c.pid(0, 0, 0), "saved"}
  @remove {"dd", "remove", :remove}
  @edit {"↩", "edit", :edit}
  @close {"q", "close", :close}
  @send_now {"s", "send now", :send_now}
  @send_idle {"s", "send", :send_now}
  @put_after {"p", "put back after", :paste_after}
  @put_before {"P", "put back before", :paste_before}

  test "each selection and removal gets exactly the actions that can run" do
    steer = row(1, :steering)
    later = row(2, :follow_up)
    removed_later = row(3, :follow_up)

    for {pending, removed, summary, hints} <- [
          {[later], [], "1 queued", [@send_now, @remove, @edit, @close]},
          {[later], [removed_later], "1 queued",
           [@send_now, @remove, @put_after, @put_before, @edit, @close]},
          {[steer], [removed_later], "1 queued",
           [@send_now, @remove, @put_after, @put_before, @edit, @close]},
          {[steer, later], [removed_later], "2 queued", [@send_now, @remove, @edit, @close]},
          {[], [removed_later], "Nothing queued", [{"p", "put back", :paste_after}, @close]}
        ] do
      model = build(pending, removed)

      assert %Queue{
               visible?: true,
               focused?: true,
               title: "Queued",
               summary: ^summary,
               hints: ^hints
             } = model

      assert model.removed_note ==
               if(removed == [],
                 do: "",
                 else: "Removed, not sent. Up to eight, until you close Minga."
               )
    end
  end

  test "every pending row keeps its line breaks, counts the rest, lists its attachments and offers send now" do
    waiting = %{
      row(1, :follow_up)
      | preview: "first\n\tindented\u0007 \nthird   ",
        more_lines: 12,
        attachments: ["lib/retry.ex", "Image"],
        attachment_count: 2
    }

    model = build([waiting, row(2, :steering)], [row(3, :follow_up)])

    assert [first, steering] = model.pending
    assert first.preview == "first\n    indented\nthird"
    assert first.more_lines == 12
    assert first.attachments == ["lib/retry.ex", "Image"]
    assert first.send_now?

    # Both follow-up and steering pending items offer send now while Minga works; removed items do not.
    assert steering.send_now?
    assert [%{send_now?: false}] = model.removed
  end

  test "send_now is enabled for pending rows when active, stopped, or idle with matching hint label" do
    pending = [row(1, :follow_up), row(2, :steering)]

    for {status, stop_target, expected_send_now, expected_hints} <- [
          {:thinking, {self(), {"conv", "req-1"}}, true, [@send_now, @remove, @edit, @close]},
          {:plan, {self(), {"conv", "req-1"}}, true, [@send_now, @remove, @edit, @close]},
          {:stopped, nil, true, [@send_idle, @remove, @edit, @close]},
          {:idle, nil, true, [@send_idle, @remove, @edit, @close]}
        ] do
      model = build_with_shell(pending, [], status, stop_target)
      assert Enum.all?(model.pending, &(&1.send_now? == expected_send_now))
      assert model.hints == expected_hints
    end
  end

  test "an unfocused queue teaches no keys" do
    queue =
      %QueueSurface{}
      |> QueueSurface.bind(@origin)
      |> QueueSurface.refresh(@origin, %{
        pending: [row(1, :follow_up)],
        removed: [row(2, :follow_up)]
      })

    assert %Queue{visible?: true, focused?: false, title: "Queued", hints: []} =
             QueueBuilder.build(context(queue), true)
  end

  test "empty queue uses the human visual title and slim empty note without redundant composer button" do
    model = build([], [])

    assert %Queue{
             visible?: true,
             focused?: true,
             title: "Queued",
             summary: "0 queued",
             hints: [@close],
             empty: %Minga.RenderModel.UI.EmptyList{title: "Nothing queued", why: "", actions: []}
           } = model

    assert QueueSurface.buffer_name() == "*minga-queue*"
  end

  defp build(pending, removed) do
    queue =
      %QueueSurface{}
      |> QueueSurface.bind(@origin)
      |> QueueSurface.open(:composer)
      |> QueueSurface.refresh(@origin, %{pending: pending, removed: removed})

    QueueBuilder.build(context(queue), true)
  end

  defp build_with_shell(pending, removed, status, stop_target) do
    queue =
      %QueueSurface{}
      |> QueueSurface.bind(@origin)
      |> QueueSurface.open(:composer)
      |> QueueSurface.refresh(@origin, %{pending: pending, removed: removed})

    state = TestHelpers.base_state()
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

    updated_agent = %{
      agent
      | runtime: MingaAgent.RuntimeState.set_status(agent.runtime, status),
        stop_target: stop_target
    }

    state = MingaEditor.Shell.Traditional.Workflow.install_agent_state(state, updated_agent)
    intent = Intent.from_editor_state(state)
    workspace = %{intent.workspace | agent_ui: %{intent.workspace.agent_ui | queue: queue}}

    ctx = %Context{
      intent: intent,
      workspace: workspace,
      windows: state.workspace.windows,
      layout: MingaEditor.Layout.compute(state),
      font_registry: FontRegistry.new(),
      title: "Minga"
    }

    QueueBuilder.build(ctx, true)
  end

  defp context(queue) do
    state = TestHelpers.base_state()
    intent = Intent.from_editor_state(state)
    workspace = %{intent.workspace | agent_ui: %{intent.workspace.agent_ui | queue: queue}}

    %Context{
      intent: %{intent | frame: %{intent.frame | shell_state: :not_traditional}},
      workspace: workspace,
      windows: state.workspace.windows,
      layout: MingaEditor.Layout.compute(state),
      font_registry: FontRegistry.new(),
      title: "Minga"
    }
  end

  defp row(id, kind),
    do: %QueuedInputSummary{
      identity: {id, 1},
      kind: kind,
      preview: "message #{id}",
      attachment_count: 0
    }
end
