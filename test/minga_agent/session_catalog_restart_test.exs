defmodule MingaAgent.SessionCatalogRestartTest do
  use ExUnit.Case, async: false

  alias Minga.Events
  alias MingaAgent.Session.Continuation
  alias MingaAgent.SessionCatalog
  alias MingaAgent.SessionCatalog.ChangedEvent
  alias MingaAgent.SessionStore
  alias MingaAgent.TurnUsage
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder

  test "restarting SessionCatalog under Services.Independent reconciles the active directory without manual reconcile" do
    id = "restart-active-#{System.unique_integer([:positive])}"
    normalized = SessionCatalog.normalize_dir(nil)

    data = %{
      id: id,
      timestamp: "2026-12-27T12:00:00Z",
      last_message_at: "2026-12-27T12:00:00Z",
      title: "Survives catalog restart",
      model_name: "claude-sonnet-4",
      provider_name: "native",
      messages: [{:user, "Survives catalog restart"}, {:assistant, "ok"}],
      usage: TurnUsage.new(),
      continuation: Continuation.new()
    }

    on_exit(fn -> SessionStore.delete(id) end)

    assert :ok = SessionStore.save(data)
    assert Enum.any?(SessionsSidebarBuilder.load_saved_sessions(), &(&1.id == id))
    {old_epoch, _old_rev} = SessionCatalog.version()

    Events.subscribe(:session_catalog_changed)
    on_exit(fn -> Events.unsubscribe(:session_catalog_changed) end)

    assert :ok = Supervisor.terminate_child(Minga.Services.Independent, SessionCatalog)
    assert {:ok, _pid} = Supervisor.restart_child(Minga.Services.Independent, SessionCatalog)

    assert_receive {:minga_event, :session_catalog_changed,
                    %ChangedEvent{dir: ^normalized, epoch: new_epoch, revision: 1}},
                   5_000

    assert new_epoch != old_epoch

    assert Enum.any?(SessionsSidebarBuilder.load_saved_sessions(), fn meta ->
             meta.id == id and meta.title == "Survives catalog restart"
           end)
  end
end
