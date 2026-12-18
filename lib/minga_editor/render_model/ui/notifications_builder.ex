defmodule MingaEditor.RenderModel.UI.NotificationsBuilder do
  @moduledoc false

  alias Minga.RenderModel.UI.Notifications
  alias MingaEditor.UI.Notification.Action
  alias MingaEditor.UI.NotificationCenter

  @spec build(NotificationCenter.t()) :: Notifications.t()
  def build(%NotificationCenter{items: items}) do
    %Notifications{
      items: Enum.map(items, &convert_notification/1)
    }
  end

  @spec convert_notification(MingaEditor.UI.Notification.t()) :: Notifications.notification_item()
  defp convert_notification(n) do
    %{
      id: n.id,
      level: n.level,
      title: n.title,
      body: n.body || "",
      source: n.source || "",
      repeat_count: n.repeat_count,
      actions:
        n.actions
        |> visible_actions(n.style)
        |> Enum.map(&%{id: &1.id, label: &1.label, key: &1.key}),
      dismissable: n.dismissable,
      auto_dismiss_ms: n.auto_dismiss_ms,
      created_at: n.created_at,
      updated_at: n.updated_at || n.created_at,
      style: n.style
    }
  end

  # A chip card has no Messages button: a click on the card sends the `messages` action, which the BEAM still holds.
  @spec visible_actions([Action.t()], MingaEditor.UI.Notification.style()) :: [Action.t()]
  defp visible_actions(actions, :chips),
    do: Enum.reject(actions, &(&1.id == Action.messages_id()))

  defp visible_actions(actions, :standard), do: actions
end
