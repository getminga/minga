defmodule Minga.LocalEndpointTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Minga.LocalEndpoint

  setup do
    suffix = System.unique_integer([:positive, :monotonic])
    # AF_UNIX socket paths are capped near 104 bytes.
    runtime_parent = Path.join(System.tmp_dir!(), "mle-#{suffix}")
    runtime_dir = Path.join(runtime_parent, "endpoint")
    File.rm_rf!(runtime_parent)
    File.mkdir!(runtime_parent)
    File.chmod!(runtime_parent, 0o700)
    File.mkdir!(runtime_dir)
    File.chmod!(runtime_dir, 0o700)

    on_exit(fn -> File.rm_rf!(runtime_parent) end)

    euid = File.stat!(runtime_dir).uid

    %{
      euid: euid,
      runtime_parent: runtime_parent,
      runtime_dir: runtime_dir
    }
  end

  test "open publishes 0o600 socket and descriptor and close is generation-matched", ctx do
    assert {:ok, endpoint} =
             LocalEndpoint.open(
               runtime_dir: ctx.runtime_dir,
               euid: ctx.euid,
               descriptor: fn socket_path ->
                 %{version: 1, generation: "gen-1", socket_path: socket_path}
               end,
               generation: {"generation", "gen-1"}
             )

    socket_stat = File.lstat!(endpoint.socket_path)
    descriptor_stat = File.lstat!(endpoint.descriptor_path)
    assert socket_stat.type == :other
    assert (socket_stat.mode &&& 0o777) == 0o600
    assert descriptor_stat.type == :regular
    assert (descriptor_stat.mode &&& 0o777) == 0o600

    # Replace descriptor with a newer generation before closing the old endpoint.
    File.write!(
      endpoint.descriptor_path,
      JSON.encode!(%{version: 1, generation: "gen-2", socket_path: "/tmp/other.sock"}) <> "\n"
    )

    File.chmod!(endpoint.descriptor_path, 0o600)

    assert :ok = LocalEndpoint.close(endpoint)
    assert :ok = LocalEndpoint.close(endpoint)
    refute File.exists?(endpoint.socket_path)
    assert JSON.decode!(File.read!(endpoint.descriptor_path))["generation"] == "gen-2"
  end

  test "rejects symlinked and over-permissive runtime directories and parents", ctx do
    insecure_dir = Path.join(ctx.runtime_parent, "insecure-dir")
    File.mkdir!(insecure_dir)
    File.chmod!(insecure_dir, 0o755)

    assert {:error, {:insecure_runtime_entry, ^insecure_dir, :directory, _, 0o755}} =
             LocalEndpoint.open(
               runtime_dir: insecure_dir,
               euid: ctx.euid,
               descriptor: %{version: 1, generation: "gen-1"},
               generation: {"generation", "gen-1"}
             )

    assert {:error, {:insecure_runtime_parent, ^insecure_dir, :directory, _, 0o755}} =
             LocalEndpoint.validate_private_parent(insecure_dir, ctx.euid)

    symlink_dir = Path.join(ctx.runtime_parent, "symlink-dir")
    File.ln_s!(ctx.runtime_dir, symlink_dir)

    assert {:error, {:insecure_runtime_entry, ^symlink_dir, :symlink, _, _}} =
             LocalEndpoint.open(
               runtime_dir: symlink_dir,
               euid: ctx.euid,
               descriptor: %{version: 1, generation: "gen-1"},
               generation: {"generation", "gen-1"}
             )

    assert {:error, {:insecure_runtime_parent, ^symlink_dir, :symlink, _, _}} =
             LocalEndpoint.validate_private_parent(symlink_dir, ctx.euid)
  end

  test "bounded acceptor does not let slow clients stall concurrent clients and sheds excess load",
       ctx do
    task_supervisor = start_supervised!({Task.Supervisor, name: nil})

    assert {:ok, endpoint} =
             LocalEndpoint.open(
               runtime_dir: ctx.runtime_dir,
               euid: ctx.euid,
               descriptor: fn socket_path ->
                 %{version: 1, generation: "gen-cap", socket_path: socket_path}
               end,
               generation: {"generation", "gen-cap"}
             )

    on_exit(fn -> LocalEndpoint.close(endpoint) end)

    test_pid = self()

    acceptor =
      LocalEndpoint.start_acceptor(
        endpoint,
        task_supervisor,
        fn socket ->
          {:ok, payload} = :gen_tcp.recv(socket, 0, wait_timeout())

          case payload do
            "hold:" <> id ->
              send(test_pid, {:held, id, self()})

              receive do
                :release -> :gen_tcp.send(socket, "released:" <> id)
              end

            "fast:" <> id ->
              send(test_pid, {:serving, id, self()})
              :gen_tcp.send(socket, "ok:" <> id)
          end
        end,
        max_connections: 3
      )

    on_exit(fn ->
      if Process.alive?(acceptor), do: Process.unlink(acceptor)
    end)

    # A slot frees only when the acceptor hears that its handler exited, which is after the client has its reply.
    :erlang.trace(acceptor, true, [:receive])

    # Hold 2 slow connections open inside their handler tasks.
    slow1 = connect_unix(endpoint.socket_path)
    :ok = :gen_tcp.send(slow1, "hold:1")
    assert_receive {:held, "1", handler1}

    slow2 = connect_unix(endpoint.socket_path)
    :ok = :gen_tcp.send(slow2, "hold:2")
    assert_receive {:held, "2", handler2}

    # A 3rd client completes immediately without stalling behind the 2 slow clients.
    fast = connect_unix(endpoint.socket_path)
    :ok = :gen_tcp.send(fast, "fast:3")
    assert {:ok, "ok:3"} = :gen_tcp.recv(fast, 0, wait_timeout())
    :gen_tcp.close(fast)
    assert_receive {:serving, "3", fast_handler}
    assert_receive {:trace, ^acceptor, :receive, {:DOWN, _, :process, ^fast_handler, _}}

    # Fill the 3rd slot with a slow client to reach the max_connections=3 cap.
    slow3 = connect_unix(endpoint.socket_path)
    :ok = :gen_tcp.send(slow3, "hold:3")
    assert_receive {:held, "3", handler3}

    # A 4th concurrent connection above the cap fails cleanly instead of hanging or stalling.
    shed = connect_unix(endpoint.socket_path)
    assert {:error, :closed} = :gen_tcp.recv(shed, 0, wait_timeout())
    :gen_tcp.close(shed)

    # Release one held client; once its task exits, a new client is admitted.
    send(handler1, :release)
    assert {:ok, "released:1"} = :gen_tcp.recv(slow1, 0, wait_timeout())
    :gen_tcp.close(slow1)

    assert_receive {:trace, ^acceptor, :receive, {:DOWN, _, :process, ^handler1, _}}

    recovered = connect_unix(endpoint.socket_path)
    :ok = :gen_tcp.send(recovered, "fast:recovered")
    assert {:ok, "ok:recovered"} = :gen_tcp.recv(recovered, 0, wait_timeout())
    :gen_tcp.close(recovered)

    # Clean up remaining held connections.
    send(handler2, :release)
    assert {:ok, "released:2"} = :gen_tcp.recv(slow2, 0, wait_timeout())
    :gen_tcp.close(slow2)

    send(handler3, :release)
    assert {:ok, "released:3"} = :gen_tcp.recv(slow3, 0, wait_timeout())
    :gen_tcp.close(slow3)
  end

  test "default connection cap is 16", ctx do
    assert LocalEndpoint.default_max_connections() == 16

    task_supervisor = start_supervised!({Task.Supervisor, name: nil})

    assert {:ok, endpoint} =
             LocalEndpoint.open(
               runtime_dir: ctx.runtime_dir,
               euid: ctx.euid,
               descriptor: %{version: 1, generation: "gen-default"},
               generation: {"generation", "gen-default"}
             )

    on_exit(fn -> LocalEndpoint.close(endpoint) end)

    test_pid = self()

    acceptor =
      LocalEndpoint.start_acceptor(endpoint, task_supervisor, fn socket ->
        send(test_pid, {:connected, self()})

        receive do
          :release -> :gen_tcp.send(socket, "done")
        end
      end)

    on_exit(fn ->
      if Process.alive?(acceptor), do: Process.unlink(acceptor)
    end)

    held =
      for _ <- 1..16 do
        sock = connect_unix(endpoint.socket_path)
        assert_receive {:connected, handler}
        {sock, handler}
      end

    # 17th connection exceeds default cap of 16 and is closed immediately.
    overflow = connect_unix(endpoint.socket_path)
    assert {:error, :closed} = :gen_tcp.recv(overflow, 0, wait_timeout())
    :gen_tcp.close(overflow)

    Enum.each(held, fn {sock, handler} ->
      send(handler, :release)
      assert {:ok, "done"} = :gen_tcp.recv(sock, 0, wait_timeout())
      :gen_tcp.close(sock)
    end)
  end

  defp connect_unix(socket_path) do
    {:ok, socket} =
      :gen_tcp.connect({:local, socket_path}, 0, [:binary, {:active, false}, {:packet, 4}])

    socket
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
