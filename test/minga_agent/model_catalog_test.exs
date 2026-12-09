defmodule MingaAgent.ModelCatalogTest do
  # async: false — uses capture_log, which captures global Logger output.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Minga.Test.Call
  alias MingaAgent.ModelCatalog

  defp start_catalog(loader) do
    supervisor = start_supervised!(Task.Supervisor)

    start_supervised!(
      {ModelCatalog,
       name: nil, task_supervisor: supervisor, loader: loader, loaded?: fn -> false end}
    )
  end

  defp request_load(catalog), do: ModelCatalog.load(catalog)

  test "a catalog load error keeps the public result and logs its cause" do
    catalog = start_catalog(fn -> raise LLMDB.LoadError, reason: :probe_disk_full end)

    log =
      capture_log(fn ->
        assert request_load(catalog) == {:error, :model_catalog_unavailable}
      end)

    assert log =~ "Model catalog load failed"
    assert log =~ ":probe_disk_full"
  end

  test "a crashed load task keeps the public result and logs its exit reason" do
    catalog = start_catalog(fn -> exit(:probe_loader_crashed) end)

    log =
      capture_log(fn ->
        assert request_load(catalog) == {:error, :model_catalog_unavailable}
      end)

    assert log =~ "Model catalog load crashed"
    assert log =~ ":probe_loader_crashed"
  end

  test "a load joins preparation even after the underlying catalog reports ready" do
    parent = self()
    epoch = :atomics.new(1, [])
    supervisor = start_supervised!(Task.Supervisor)

    loader = fn ->
      :atomics.put(epoch, 1, 1)
      send(parent, {:catalog_preparing, self()})

      receive do
        :prepared -> {:ok, :ready}
      end
    end

    catalog =
      start_supervised!(
        {ModelCatalog,
         name: nil,
         task_supervisor: supervisor,
         loader: loader,
         loaded?: fn -> :atomics.get(epoch, 1) != 0 end}
      )

    ModelCatalog.preload(catalog)
    assert_receive {:catalog_preparing, task}
    request = :gen_server.send_request(catalog, :load)
    Call.state(catalog)
    assert :gen_server.wait_response(request, 0) == :timeout
    send(task, :prepared)
    assert :gen_server.wait_response(request, 1_000) == {:reply, {:ok, :ready}}
  end
end
