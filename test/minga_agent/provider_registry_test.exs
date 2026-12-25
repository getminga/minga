defmodule MingaAgent.ProviderRegistryTest do
  use ExUnit.Case, async: true

  alias MingaAgent.ProviderPacks.Native, as: NativeProviderPack
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Provider.Spec
  alias MingaAgent.Providers.Native

  setup do
    name = Module.concat(__MODULE__, "Registry#{System.unique_integer([:positive])}")

    start_supervised!(%{
      id: name,
      start: {ProviderRegistry, :start_link, [[name: name]]}
    })

    {:ok, registry: name}
  end

  test "registers and looks up source-owned provider specs", %{registry: registry} do
    spec = spec(id: "custom", source: {:extension, :demo})

    assert :ok = ProviderRegistry.register(registry, spec)
    assert {:ok, entry} = ProviderRegistry.lookup(registry, "custom")
    assert entry.spec == spec
    assert entry.enabled?
  end

  test "same-source registration replaces an existing provider", %{registry: registry} do
    first = spec(id: "custom", source: {:extension, :demo}, display_name: "First")
    second = spec(id: "custom", source: {:extension, :demo}, display_name: "Second")

    assert :ok = ProviderRegistry.register(registry, first)
    assert :ok = ProviderRegistry.register(registry, second)
    assert {:ok, entry} = ProviderRegistry.lookup(registry, "custom")
    assert entry.spec.display_name == "Second"
  end

  test "cross-source duplicate ids fail deterministically", %{registry: registry} do
    assert :ok =
             ProviderRegistry.register(registry, spec(id: "custom", source: {:extension, :first}))

    assert {:error,
            {:duplicate_provider_id, "custom", {:extension, :first}, {:extension, :second}}} =
             ProviderRegistry.register(
               registry,
               spec(id: "custom", source: {:extension, :second})
             )
  end

  test "rejects legacy builtin provider sources", %{registry: registry} do
    assert {:error, {:invalid_spec, {:invalid_source, :builtin}}} =
             ProviderRegistry.register(
               registry,
               source: :builtin,
               id: "builtin",
               module: Native,
               display_name: "Builtin"
             )
  end

  test "direct spec structs are validated before registration", %{registry: registry} do
    invalid = %Spec{source: :config, id: "", module: Native, display_name: "Invalid"}

    assert {:error, {:invalid_spec, {:invalid_id, ""}}} =
             ProviderRegistry.register(registry, invalid)

    assert {:error, :not_found} = ProviderRegistry.lookup(registry, "")
  end

  test "disabled providers are rejected by lookup", %{registry: registry} do
    assert :ok = ProviderRegistry.register(registry, spec(id: "custom"))
    assert :ok = ProviderRegistry.disable(registry, "custom")

    assert {:error, :disabled} = ProviderRegistry.lookup(registry, "custom")
    assert {:ok, entry} = ProviderRegistry.get(registry, "custom")
    refute entry.enabled?
  end

  test "unregister_source removes all providers owned by that source", %{registry: registry} do
    source = {:extension, :demo}
    assert :ok = ProviderRegistry.register(registry, spec(id: "one", source: source))
    assert :ok = ProviderRegistry.register(registry, spec(id: "two", source: source))

    assert :ok =
             ProviderRegistry.register(registry, spec(id: "other", source: {:extension, :other}))

    assert :ok = ProviderRegistry.unregister_source(registry, source)

    assert {:error, :not_found} = ProviderRegistry.lookup(registry, "one")
    assert {:error, :not_found} = ProviderRegistry.lookup(registry, "two")
    assert {:ok, _entry} = ProviderRegistry.lookup(registry, "other")
  end

  test "starts empty until the bundled native pack registers" do
    name = Module.concat(__MODULE__, "PackOwned#{System.unique_integer([:positive])}")

    start_supervised!(%{
      id: name,
      start: {ProviderRegistry, :start_link, [[name: name]]}
    })

    assert {:error, :not_found} = ProviderRegistry.lookup(name, "native")
    assert :ok = NativeProviderPack.register(name)
    assert {:ok, entry} = ProviderRegistry.lookup(name, "native")
    assert entry.spec.source == NativeProviderPack.source()
    assert entry.spec.module == Native
  end

  test "register_with_reporter tracks status updates and rejects stale reporters" do
    events = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
    name = Module.concat(__MODULE__, "StatusReg#{System.unique_integer([:positive])}")

    start_supervised!({Registry, keys: :duplicate, name: events})

    start_supervised!(%{
      id: name,
      start: {ProviderRegistry, :start_link, [[name: name, events: events]]}
    })

    Minga.Events.subscribe(:agent_provider_status_changed, events)

    assert {:ok, reporter1} =
             ProviderRegistry.register_with_reporter(name, spec(id: "acp", display_name: "ACP"))

    assert_receive {:minga_event, :agent_provider_status_changed,
                    %MingaAgent.Provider.StatusChangedEvent{
                      provider_id: "acp",
                      display_name: "ACP",
                      status: %MingaAgent.Provider.Status{availability: :unknown}
                    }}

    assert :ok = ProviderRegistry.report_status(name, reporter1, {:ready, "signed in"})
    assert {:ok, entry} = ProviderRegistry.lookup(name, "acp")
    assert entry.status.availability == {:ready, "signed in"}

    assert_receive {:minga_event, :agent_provider_status_changed,
                    %MingaAgent.Provider.StatusChangedEvent{
                      provider_id: "acp",
                      status: %MingaAgent.Provider.Status{availability: {:ready, "signed in"}}
                    }}

    assert {:error, :invalid_status} =
             ProviderRegistry.report_status(name, reporter1, {:ready, ""})

    # Re-registering rotates the reporter so the earlier one becomes stale.
    assert {:ok, reporter2} =
             ProviderRegistry.register_with_reporter(name, spec(id: "acp", display_name: "ACP"))

    assert {:error, :stale_reporter} =
             ProviderRegistry.report_status(name, reporter1, {:ready, "old"})

    assert :ok =
             ProviderRegistry.report_status(
               name,
               reporter2,
               {:unavailable, :not_signed_in, "Run: agy"}
             )

    assert :ok = ProviderRegistry.unregister_source(name, {:extension, :demo})

    assert_receive {:minga_event, :agent_provider_status_changed,
                    %MingaAgent.Provider.StatusChangedEvent{
                      provider_id: "acp",
                      status: %MingaAgent.Provider.Status{
                        availability: {:unavailable, :unregistered, _}
                      }
                    }}

    assert {:error, :unknown_provider} =
             ProviderRegistry.report_status(name, reporter2, {:ready, "after remove"})
  end

  test "a provider that becomes unavailable is reported in Messages once per change" do
    events = Module.concat(__MODULE__, "WarnEvents#{System.unique_integer([:positive])}")
    registry = Module.concat(__MODULE__, "WarnReg#{System.unique_integer([:positive])}")
    start_supervised!({Registry, keys: :duplicate, name: events})
    start_supervised!({ProviderRegistry, name: registry, events: events})

    name = "Agy #{System.unique_integer([:positive])}"
    warning = "Agent provider #{name} (agy) is unavailable: Install the agy CLI."

    assert {:ok, reporter} =
             ProviderRegistry.register_with_reporter(
               registry,
               spec(id: "agy", display_name: name)
             )

    report = fn availability ->
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = ProviderRegistry.report_status(registry, reporter, availability)
      end)
    end

    missing = {:unavailable, :missing_binary, "Install the agy CLI."}

    assert report.(missing) =~ warning
    # A status refresh that repeats the same reason stays quiet.
    refute report.(missing) =~ name
    refute report.({:unavailable, :missing_binary, "Install the agy CLI again."}) =~ name

    assert report.({:unavailable, :not_signed_in, "Run: agy login"}) =~
             "Agent provider #{name} (agy) is unavailable: Run: agy login"

    refute report.({:ready, "signed in"}) =~ name
    assert report.(missing) =~ warning
  end

  test "a registry that publishes no events writes no Messages warning", %{registry: registry} do
    name = "Quiet #{System.unique_integer([:positive])}"

    assert {:ok, reporter} =
             ProviderRegistry.register_with_reporter(registry, spec(id: "q", display_name: name))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok =
                 ProviderRegistry.report_status(registry, reporter, {:unavailable, :gone, "Fix."})
      end)

    refute log =~ name
  end

  test "report_models keeps each model's thinking levels lowest first and checks them" do
    name = Module.concat(__MODULE__, "LevelReporter#{System.unique_integer([:positive])}")
    start_supervised!({ProviderRegistry, name: name, events: nil})

    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(name, spec(id: "acp", display_name: "ACP"))

    assert :ok =
             ProviderRegistry.report_models(name, reporter, [
               %{id: "carbon", name: "Carbon", thinking_levels: ["high", "low", "medium"]},
               %{id: "neon", name: "Neon", thinking_levels: ["low", "xhigh"]},
               %{
                 id: "argon",
                 name: "Argon",
                 thinking_levels: ["low", "high"],
                 default_thinking_level: "high"
               }
             ])

    assert {:ok, %{models: [carbon, neon, argon]}} = ProviderRegistry.lookup(name, "acp")

    assert %{thinking_levels: ["low", "medium", "high"], default_thinking_level: "medium"} =
             carbon

    assert %{thinking_levels: ["low", "xhigh"], default_thinking_level: "low"} = neon
    assert %{default_thinking_level: "high"} = argon

    for bad <- [
          %{id: "a", name: "A", thinking_levels: ["turbo"]},
          %{id: "a", name: "A", thinking_levels: ["low", "low"]},
          %{id: "a", name: "A", thinking_levels: ["low"], default_thinking_level: "high"},
          %{id: "a", name: "A", default_thinking_level: "high"},
          %{id: "a", name: "A", thinking_levels: "low"}
        ] do
      assert {:error, :invalid_models} = ProviderRegistry.report_models(name, reporter, [bad])
    end
  end

  test "report_models stores dynamic models, broadcasts status change, and rejects invalid/stale inputs" do
    events = Module.concat(__MODULE__, "ModelEvents#{System.unique_integer([:positive])}")
    name = Module.concat(__MODULE__, "ModelReporter#{System.unique_integer([:positive])}")

    start_supervised!({Registry, keys: :duplicate, name: events})
    start_supervised!({ProviderRegistry, name: name, events: events})

    Minga.Events.subscribe(:agent_provider_status_changed, events)

    assert {:ok, reporter1} =
             ProviderRegistry.register_with_reporter(name, spec(id: "acp", display_name: "ACP"))

    assert_receive {:minga_event, :agent_provider_status_changed, _event}

    models = [
      %{id: "claude-sonnet-4", name: "Claude Sonnet 4", description: "Fast coding"},
      %{id: "claude-opus-4", name: "Claude Opus 4"}
    ]

    assert :ok = ProviderRegistry.report_models(name, reporter1, models)
    assert {:ok, entry} = ProviderRegistry.lookup(name, "acp")

    assert entry.models == [
             %{
               id: "claude-sonnet-4",
               name: "Claude Sonnet 4",
               description: "Fast coding",
               thinking_levels: [],
               default_thinking_level: nil
             },
             %{
               id: "claude-opus-4",
               name: "Claude Opus 4",
               description: nil,
               thinking_levels: [],
               default_thinking_level: nil
             }
           ]

    assert_receive {:minga_event, :agent_provider_status_changed,
                    %MingaAgent.Provider.StatusChangedEvent{provider_id: "acp"}}

    assert {:error, :invalid_models} =
             ProviderRegistry.report_models(name, reporter1, [%{id: "", name: "Bad"}])

    assert {:error, :invalid_models} =
             ProviderRegistry.report_models(name, reporter1, :not_a_list)

    assert :ok = ProviderRegistry.report_models(name, reporter1, [])
    assert {:ok, cleared} = ProviderRegistry.lookup(name, "acp")
    assert cleared.models == []

    assert {:ok, _reporter2} =
             ProviderRegistry.register_with_reporter(name, spec(id: "acp", display_name: "ACP"))

    assert {:error, :stale_reporter} =
             ProviderRegistry.report_models(name, reporter1, models)
  end

  test "reserves the native provider id for the bundled native pack", %{registry: registry} do
    assert {:error, {:reserved_provider_id, "native"}} =
             ProviderRegistry.register(
               registry,
               spec(id: "native", source: {:extension, :hijacker})
             )

    assert :ok = NativeProviderPack.register(registry)
  end

  test "reads ETS snapshots without waiting on a busy registry and syncs before status broadcast" do
    events = :"provider_registry_ets_events_#{System.unique_integer([:positive])}"
    ets_registry = :"provider_registry_ets_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    start_supervised!({ProviderRegistry, name: ets_registry, events: events})

    test_pid = self()

    subscriber =
      start_supervised!(
        {Task,
         fn ->
           Minga.Events.subscribe(:agent_provider_status_changed, events)
           send(test_pid, :subscribed)

           for _step <- 1..3 do
             receive do
               {:minga_event, :agent_provider_status_changed, event} ->
                 send(
                   test_pid,
                   {:observed_on_event, event.status.availability,
                    ProviderRegistry.cached_lookup(ets_registry, event.provider_id)}
                 )
             end
           end
         end},
        id: :provider_ets_subscriber
      )

    assert_receive :subscribed
    sub_ref = Process.monitor(subscriber)

    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(ets_registry, spec(id: "acp", display_name: "ACP"))

    assert_receive {:observed_on_event, :unknown, {:ok, %ProviderRegistry.Entry{}}}

    :ok = ProviderRegistry.report_status(ets_registry, reporter, {:ready, "ok"})

    assert_receive {:observed_on_event, {:ready, "ok"},
                    {:ok, %{status: %{availability: {:ready, "ok"}}}}}

    reg_pid = GenServer.whereis(ets_registry)
    :sys.suspend(reg_pid)

    try do
      assert {:ok, %{status: %{availability: {:ready, "ok"}}}} =
               ProviderRegistry.cached_lookup(ets_registry, "acp")

      assert [%{spec: %{id: "acp"}}] = ProviderRegistry.cached_all(ets_registry)
    after
      :sys.resume(reg_pid)
    end

    assert :ok = ProviderRegistry.unregister_source(ets_registry, {:extension, :demo})
    assert_receive {:observed_on_event, {:unavailable, :unregistered, _msg}, {:error, :not_found}}
    assert_receive {:DOWN, ^sub_ref, :process, ^subscriber, :normal}
  end

  defp spec(attrs) do
    attrs
    |> Keyword.put_new(:id, "custom")
    |> Keyword.put_new(:source, {:extension, :demo})
    |> Keyword.put_new(:module, Native)
    |> Keyword.put_new(:display_name, "Custom")
    |> Spec.new!()
  end
end
