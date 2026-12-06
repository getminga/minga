defmodule MingaAgent.NotifierTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Options
  alias MingaAgent.Notifier

  @id <<9::128>>

  setup do
    id = System.unique_integer([:positive])
    registry = :"notifier_test_events_#{id}"
    start_supervised!({Minga.Events, name: registry}, id: {:events, id})
    Minga.Events.subscribe(:agent_desktop_notification, registry: registry)
    options = start_supervised!({Options, name: nil}, id: {:options, id})
    %{registry: registry, options: options}
  end

  defp opts(ctx, frontend),
    do: [frontend: frontend, options: ctx.options, registry: ctx.registry]

  test "the native app receives its unchanged alert and withdrawal regardless of terminal mode",
       ctx do
    session = self()
    {:ok, _} = Options.set(ctx.options, :agent_notify_terminal, :bell_and_desktop)
    assert Notifier.needs_you(session, @id, opts(ctx, :native)) == :posted

    assert_received {:minga_event, :agent_desktop_notification,
                     %{kind: :needs_you, id: @id, owner: ^session}}

    assert Notifier.withdraw(session, @id, opts(ctx, :native)) == :ok

    assert_received {:minga_event, :agent_desktop_notification,
                     %{kind: :withdrawn, id: @id, owner: ^session}}
  end

  test "each new terminal wait uses the current mode, defaulting to off", ctx do
    session = self()
    assert Options.get(ctx.options, :agent_notify_terminal) == :off
    assert Notifier.needs_you(session, @id, opts(ctx, :terminal)) == :off
    refute_received {:minga_event, :agent_desktop_notification, _}

    for {setting, serial} <- Enum.with_index([:desktop, :bell, :bell_and_desktop], 1) do
      id = <<serial::128>>
      {:ok, _} = Options.set(ctx.options, :agent_notify_terminal, setting)
      assert Notifier.needs_you(session, id, opts(ctx, :terminal)) == :posted

      assert_received {:minga_event, :agent_desktop_notification,
                       %{kind: ^setting, id: ^id, owner: ^session}}

      refute_received {:minga_event, :agent_desktop_notification, _}
      # A changed mode must not change the identity of a withdrawal.
      {:ok, _} = Options.set(ctx.options, :agent_notify_terminal, :off)
      assert Notifier.withdraw(session, id, opts(ctx, :terminal)) == :ok

      assert_received {:minga_event, :agent_desktop_notification,
                       %{kind: :withdrawn, id: ^id, owner: ^session}}
    end

    assert Notifier.needs_you(session, @id, opts(ctx, :terminal)) == :off
    refute_received {:minga_event, :agent_desktop_notification, _}
  end

  test "the master switch turns every alert off", ctx do
    {:ok, _} = Options.set(ctx.options, :agent_notify_terminal, :bell_and_desktop)
    {:ok, _} = Options.set(ctx.options, :agent_notifications, false)

    for frontend <- [:native, :terminal] do
      assert Notifier.needs_you(self(), @id, opts(ctx, frontend)) == :off
    end

    refute_received {:minga_event, :agent_desktop_notification, _alert}
  end

  test "completion and failure alerts are gone, with their options", ctx do
    refute function_exported?(Notifier, :notify, 3)

    for removed <- [:agent_notify_on, :agent_notify_debounce] do
      assert Options.type_for(removed) == nil
      assert {:error, _reason} = Options.set(ctx.options, removed, [:approval])
    end
  end
end
