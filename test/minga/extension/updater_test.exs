defmodule Minga.Extension.UpdaterTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.Registry, as: ExtRegistry

  setup do
    suffix = System.unique_integer([:positive])
    name = :"updater_test_registry_#{suffix}"
    event_bus = :"updater_test_events_#{suffix}"

    start_supervised!({ExtRegistry, name: name})
    start_supervised!({Minga.Events, name: event_bus})

    {:ok, registry: name, event_bus: event_bus}
  end

  describe "check_all/1 and apply_accepted/2 for Hex extensions" do
    test "check_all/1 broadcasts available Hex update with old and new versions", %{
      registry: r,
      event_bus: bus
    } do
      Minga.Events.subscribe(:extension_updates_available, registry: bus)
      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", version: "~> 0.3")

      hex_checker = fn "minga_snippets", _installed, "~> 0.3", _opts ->
        {:ok, %{installed_version: "0.3.0", latest_version: "0.3.2"}}
      end

      assert :ok =
               Minga.Extension.Updater.check_all(
                 registry: r,
                 event_bus: bus,
                 hex_checker: hex_checker
               )

      assert_receive {:minga_event, :extension_updates_available,
                      %Minga.Extension.UpdatesAvailableEvent{
                        updates: [
                          %{
                            name: :minga_snippets,
                            source_type: :hex,
                            new_ref: "0.3.2",
                            pinned: false
                          }
                        ]
                      }}
    end

    test "check_all/1 does not report up to date when Hex check fails", %{
      registry: r,
      event_bus: bus
    } do
      Minga.Events.subscribe(:log_message, registry: bus)
      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", [])

      hex_checker = fn _pkg, _installed, _req, _opts -> {:error, "timeout"} end

      assert :ok =
               Minga.Extension.Updater.check_all(
                 registry: r,
                 event_bus: bus,
                 hex_checker: hex_checker
               )

      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{
                        text: "Extension update check failed: minga_snippets: timeout",
                        level: :warning
                      }}
    end

    test "apply_accepted/2 stages accepted Hex updates and broadcasts restart required", %{
      registry: r,
      event_bus: bus
    } do
      Minga.Events.subscribe(:extension_restart_required, registry: bus)
      Minga.Events.subscribe(:log_message, registry: bus)

      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", version: "~> 0.3")

      ms = %Minga.Mode.ExtensionConfirmState{
        updates: [
          %{
            name: :minga_snippets,
            source_type: :hex,
            old_ref: "0.3.0",
            new_ref: "0.3.2",
            commit_count: 0,
            branch: nil,
            pinned: false
          }
        ],
        accepted: [0]
      }

      reinstaller = fn _reg, _opts -> :ok end

      assert :ok =
               Minga.Extension.Updater.apply_accepted(ms,
                 registry: r,
                 event_bus: bus,
                 hex_reinstaller: reinstaller
               )

      assert_receive {:minga_event, :extension_restart_required,
                      %Minga.Events.ExtensionRestartRequiredEvent{
                        extension: :minga_snippets,
                        reason: :updated,
                        old_ref: "0.3.0",
                        new_ref: "0.3.2"
                      }}

      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{
                        text: msg,
                        level: :info
                      }}

      assert msg =~ "minga_snippets: staged 0.3.0 -> 0.3.2; restart Minga to activate"
    end
  end
end
