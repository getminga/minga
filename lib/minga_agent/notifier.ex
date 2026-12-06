defmodule MingaAgent.Notifier do
  @moduledoc """
  Publishes the "a task needs you" alert and withdraws it under the same identity.

  The editor decides when to alert: an approval or question became pending while Minga is in the background. This module resolves delivery from the current configuration. Native alerts use the native notification kind; terminal alerts carry the selected bell, desktop, or combined delivery kind. The terminal defaults to quiet, and `:agent_notifications` turns all alerts off.

  The frontend owns delivery and uses fixed words, so no project, command or conversation detail leaves Minga.
  """

  alias Minga.Config.Options

  @typedoc "An alert's opaque identity."
  @type id :: <<_::128>>

  @type frontend :: :native | :terminal
  @typep delivery :: :needs_you | :bell | :desktop | :bell_and_desktop

  @type opt ::
          {:frontend, frontend()}
          | {:options, Options.server()}
          | {:registry, Minga.Events.registry()}

  @doc "Publishes an authorized alert for the task, or returns `:off` if configuration disables it."
  @spec needs_you(pid(), id(), [opt()]) :: :posted | :off
  def needs_you(session, <<_::128>> = id, opts) when is_pid(session) and is_list(opts) do
    options = Keyword.get(opts, :options, Options.default_server())

    case delivery(
           Options.get(options, :agent_notifications),
           Keyword.fetch!(opts, :frontend),
           options
         ) do
      :off ->
        :off

      kind ->
        :ok = publish(kind, session, id, opts)
        :posted
    end
  end

  @doc "Withdraws the alert `id` posted for the task of `session`."
  @spec withdraw(pid(), id(), [opt()]) :: :ok
  def withdraw(session, <<_::128>> = id, opts) when is_pid(session) and is_list(opts),
    do: publish(:withdrawn, session, id, opts)

  @spec delivery(boolean(), frontend(), Options.server()) :: delivery() | :off
  defp delivery(false, _frontend, _options), do: :off
  defp delivery(true, :native, _options), do: :needs_you
  defp delivery(true, :terminal, options), do: Options.get(options, :agent_notify_terminal)

  @spec publish(delivery() | :withdrawn, pid(), id(), [opt()]) :: :ok
  defp publish(kind, session, id, opts) do
    Minga.Events.broadcast(
      :agent_desktop_notification,
      %{kind: kind, id: id, owner: session},
      Keyword.get(opts, :registry, Minga.Events.default_registry())
    )
  end
end
