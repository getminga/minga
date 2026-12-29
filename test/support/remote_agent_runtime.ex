defmodule Minga.Test.RemoteAgentRuntime do
  @moduledoc false

  use GenServer

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start(__MODULE__, opts, name: __MODULE__)
  end

  @impl GenServer
  def init(opts) do
    db_dir =
      Keyword.get(opts, :db_dir, Path.join(System.tmp_dir!(), "minga-remote-agent-runtime"))

    File.mkdir_p!(db_dir)
    {:ok, events} = Registry.start_link(keys: :duplicate, name: Minga.Events.default_registry())
    {:ok, ets_table_registry} = Registry.start_link(keys: :unique, name: Minga.EtsTableRegistry)
    {:ok, buffer_registry} = Registry.start_link(keys: :unique, name: Minga.Buffer.Registry)

    {:ok, cancellation_registry} =
      Registry.start_link(keys: :duplicate, name: Minga.Buffer.CancellationGate.Registry)

    {:ok, options} = Minga.Config.Options.start_link([])
    {:ok, cleanup} = Minga.Extension.ContributionCleanup.start_link([])
    {:ok, provider_registry} = MingaAgent.ProviderRegistry.start_link([])
    {:ok, native_pack} = MingaAgent.ProviderPacks.Native.start_link([])
    {:ok, supervisor} = MingaAgent.Supervisor.start_link([])
    {:ok, manager} = MingaAgent.SessionManager.start_link([])
    {:ok, event_log} = MingaAgent.EventLog.start_link(db_dir: db_dir)

    {:ok,
     %{
       events: events,
       ets_table_registry: ets_table_registry,
       buffer_registry: buffer_registry,
       cancellation_registry: cancellation_registry,
       options: options,
       cleanup: cleanup,
       provider_registry: provider_registry,
       native_pack: native_pack,
       supervisor: supervisor,
       manager: manager,
       event_log: event_log
     }}
  end
end
