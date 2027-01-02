defmodule MingaAgent.OAuth.FlowTest do
  # Uses global registered flow processes, so tests must serialize.
  use ExUnit.Case, async: false

  alias MingaAgent.OAuth.Flow
  alias MingaAgent.OAuth.PendingFlow

  describe "manual paste-back flow" do
    test "complete_manual succeeds with a full redirect URL and reuses the authorize port" do
      {:ok, url, ref} = Flow.begin_manual(timeout_ms: 60_000)

      state =
        url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("state")

      pasted = "http://localhost:1455/auth/callback?code=full_code&state=#{state}"
      parent = self()

      exchange_fun = fn code, verifier, port ->
        send(parent, {:exchange, code, verifier, port})
        {:ok, %{access: "access", refresh: nil, expires: nil, account_id: nil}}
      end

      write_fun = fn tokens ->
        send(parent, {:write, tokens})
        :ok
      end

      assert {:ok, :openai} =
               Flow.complete_manual(ref, pasted, exchange_fun: exchange_fun, write_fun: write_fun)

      assert_receive {:exchange, "full_code", verifier, 1455}
      assert is_binary(verifier)
      assert_receive {:write, %{access: "access"}}
    end

    test "complete_manual accepts a bare authorization code" do
      {:ok, _url, ref} = Flow.begin_manual(timeout_ms: 60_000)

      assert {:ok, :openai} =
               Flow.complete_manual(ref, "bare_code",
                 exchange_fun: token_exchange(self()),
                 write_fun: token_writer(self())
               )

      assert_receive {:exchange_code, "bare_code"}
    end

    test "complete_manual accepts code#state and code&state blobs" do
      assert_manual_blob_complete("hash_code#")
      assert_manual_blob_complete("amp_code&")
    end

    test "complete_manual rejects a state mismatch" do
      {:ok, _url, ref} = Flow.begin_manual(timeout_ms: 60_000)

      assert {:error, message} = Flow.complete_manual(ref, "code#wrong-state")
      assert message =~ "state mismatch"
      assert message =~ "possible CSRF"
    end

    test "only the owning remote client and session can consume a manual flow" do
      owner = self()
      other = start_supervised!({Agent, fn -> nil end})

      {:ok, _url, ref} =
        Flow.begin_manual(session_id: "session-a", client_pid: owner, timeout_ms: 60_000)

      opts = [exchange_fun: token_exchange(owner), write_fun: token_writer(owner)]

      for identity <- [
            [],
            [session_id: "session-a", client_pid: other],
            [session_id: "session-b", client_pid: owner]
          ] do
        assert {:error, message} = Flow.complete_manual(ref, "code", identity ++ opts)
        assert message =~ "different remote session"
      end

      refute_received {:exchange_code, _}
      refute_received {:write_tokens, _}

      owner_opts = [session_id: "session-a", client_pid: owner] ++ opts
      assert {:ok, :openai} = Flow.complete_manual(ref, "code", owner_opts)
      assert_received {:exchange_code, "code"}
      assert_received {:write_tokens, %{access: "access"}}

      assert {:error, message} = Flow.complete_manual(ref, "code", owner_opts)
      assert message =~ "Unknown OAuth flow"
      refute_received {:exchange_code, _}
      refute_received {:write_tokens, _}
    end

    test "complete_manual rejects expired and unknown flow refs clearly" do
      {:ok, _url, ref} = Flow.begin_manual(timeout_ms: 60_000)
      assert :ok = PendingFlow.expire(ref)

      assert {:error, expired} = Flow.complete_manual(ref, "code")
      assert expired =~ "expired"

      assert {:error, unknown} = Flow.complete_manual("missing-ref", "code")
      assert unknown =~ "Unknown OAuth flow"
    end

    test "pending flow entries remain typed structs through put and take" do
      entry = PendingFlow.Entry.new("verifier", "state", 1455, "session-a", self())

      assert {:ok, ref} = PendingFlow.put(entry, 60_000)

      assert {:ok, {stored, nil, nil}} =
               PendingFlow.take(ref, session_id: "session-a", client_pid: self())

      assert %PendingFlow.Entry{} = stored
      assert stored.verifier == "verifier"
      assert stored.state == "state"
      assert stored.port == 1455
      assert stored.owner_session_id == "session-a"
      assert stored.owner_client_pid == self()
    end

    test "a mismatched operation cannot consume the bound fallback writer" do
      entry = PendingFlow.Entry.new("verifier", "state", 1455, "session-a", self())
      operation_ref = make_ref()
      writer = fn _tokens -> :ok end
      owner = [session_id: "session-a", client_pid: self()]

      assert {:ok, ref} =
               PendingFlow.put(entry, 60_000, operation_ref: operation_ref, write_fun: writer)

      assert {:error, :wrong_operation} = PendingFlow.take(ref, owner)

      assert {:error, :wrong_operation} =
               PendingFlow.take(ref, Keyword.put(owner, :operation_ref, make_ref()))

      assert {:ok, {^entry, ^writer, ^operation_ref}} =
               PendingFlow.take(ref, Keyword.put(owner, :operation_ref, operation_ref))

      assert {:error, :unknown_flow} =
               PendingFlow.take(ref, Keyword.put(owner, :operation_ref, operation_ref))
    end

    test "complete_manual reports denied authorization" do
      {:ok, _url, ref} = Flow.begin_manual(timeout_ms: 60_000)
      pasted = "http://localhost:1455/auth/callback?error=access_denied&error_description=Nope"

      assert {:error, message} = Flow.complete_manual(ref, pasted)
      assert message =~ "Authorization failed"
      assert message =~ "Nope"
    end
  end

  describe "callback server" do
    test "cancelling while the browser launcher blocks releases the listener and registration" do
      port = reserved_port()
      fallback_port = reserved_port()

      ports = [
        port: port,
        fallback_port: fallback_port,
        start_server_fun: reserved_server(self())
      ]

      launch = blocking_launcher(self())
      operation = make_ref()

      first =
        Task.async(fn -> Flow.run([operation_ref: operation, launch_fun: launch] ++ ports) end)

      assert_receive {:listener_started, socket}
      assert {:ok, {{127, 0, 0, 1}, ^port}} = :inet.sockname(socket)
      assert_receive {:launching, helper, ^port}
      monitor = Process.monitor(helper)
      send(first.pid, {:connection_cancelled, operation})
      assert {:error, :cancelled} = Task.await(first, wait_timeout())

      # The test's reservation keeps the port bound, so verify the actual flow socket closed.
      assert {:error, :einval} = :inet.sockname(socket)

      # The launcher can exit before it processes the monitor signal from this test process.
      assert_receive {:DOWN, ^monitor, :process, ^helper, reason}
      assert reason in [:killed, :noproc]
      refute Process.whereis(:minga_oauth_flow)

      replacement = make_ref()
      # A new flow must bind the same callback port, not silently fall back to the other port.
      second =
        Task.async(fn -> Flow.run([operation_ref: replacement, launch_fun: launch] ++ ports) end)

      assert_receive {:listener_started, replacement_socket}
      assert {:ok, {{127, 0, 0, 1}, ^port}} = :inet.sockname(replacement_socket)
      assert_receive {:launching, _helper, ^port}
      send(second.pid, {:connection_cancelled, replacement})
      assert {:error, :cancelled} = Task.await(second, wait_timeout())
      assert {:error, :einval} = :inet.sockname(replacement_socket)
    end

    test "a busy callback port falls back to the second port" do
      {_socket, busy_port} = busy_port()
      fallback_port = reserved_port()
      start_server = reserved_server(self())
      launch = blocking_launcher(self())
      operation = make_ref()

      flow =
        Task.async(fn ->
          Flow.run(
            operation_ref: operation,
            start_server_fun: start_server,
            launch_fun: launch,
            port: busy_port,
            fallback_port: fallback_port
          )
        end)

      assert_receive {:listener_started, socket}
      assert {:ok, {{127, 0, 0, 1}, ^fallback_port}} = :inet.sockname(socket)
      assert_receive {:launching, _helper, ^fallback_port}
      send(flow.pid, {:connection_cancelled, operation})
      assert {:error, :cancelled} = Task.await(flow, wait_timeout())
      assert {:error, :einval} = :inet.sockname(socket)
    end

    test "busy callback and fallback ports return an error without exiting the flow process" do
      {_first, port} = busy_port()
      {_second, fallback_port} = busy_port()
      parent = self()

      assert {:error, message} =
               Flow.run(
                 port: port,
                 fallback_port: fallback_port,
                 launch_fun: fn url -> send(parent, {:launched, url}) end
               )

      assert message ==
               "Ports #{port} and #{fallback_port} are already in use. Free one of those ports or use /auth with an API key instead."

      refute_received {:launched, _url}
      assert Process.info(self(), :trap_exit) == {:trap_exit, false}
      refute Process.whereis(:minga_oauth_flow)
    end
  end

  describe "run_external_browser_flow/3" do
    test "binds local callback port first, completes via localhost HTTP callback, and rebinds sequentially on the same port with production Bandit" do
      port = free_port()
      fallback_port = free_port()
      parent = self()

      for iteration <- [1, 2] do
        state_token = "remote-state-#{iteration}"
        ref_token = "remote-ref-#{iteration}"
        code_token = "remote-code-#{iteration}"

        begin_fun = fn bound_port ->
          send(parent, {:begin_port, iteration, bound_port})

          url =
            MingaAgent.OAuth.openai_authorize_url(
              "challenge-#{iteration}",
              state_token,
              bound_port
            )

          {:ok, url, ref_token}
        end

        complete_fun = fn ref, pasted ->
          send(parent, {:completed, iteration, ref, pasted})
          {:ok, :openai}
        end

        launch_fun = fn url ->
          send(parent, {:launched, iteration, url})
          http_get_callback(port, "/auth/callback?code=#{code_token}&state=#{state_token}")
          :ok
        end

        assert {:ok, :openai} =
                 Flow.run_external_browser_flow(begin_fun, complete_fun,
                   port: port,
                   fallback_port: fallback_port,
                   launch_fun: launch_fun,
                   timeout_ms: 5_000
                 )

        assert_receive {:begin_port, ^iteration, ^port}
        assert_receive {:launched, ^iteration, launched_url}
        assert launched_url =~ "redirect_uri=http%3A%2F%2Flocalhost%3A#{port}%2Fauth%2Fcallback"
        assert_receive {:completed, ^iteration, ^ref_token, pasted}
        assert pasted == "#{code_token}##{state_token}"
        refute Process.whereis(:minga_oauth_flow)
      end
    end

    test "falls back to fallback_port and passes the fallback port to begin_fun when primary port is busy" do
      {_busy, busy_port} = busy_port()
      fallback_port = free_port()
      parent = self()

      begin_fun = fn bound_port ->
        send(parent, {:begin_port, bound_port})
        url = MingaAgent.OAuth.openai_authorize_url("challenge", "fallback-state", bound_port)
        {:ok, url, "fallback-ref"}
      end

      complete_fun = fn ref, pasted ->
        send(parent, {:completed, ref, pasted})
        {:ok, :openai}
      end

      launch_fun = fn _url ->
        http_get_callback(fallback_port, "/auth/callback?code=fb_code&state=fallback-state")
        :ok
      end

      assert {:ok, :openai} =
               Flow.run_external_browser_flow(begin_fun, complete_fun,
                 port: busy_port,
                 fallback_port: fallback_port,
                 launch_fun: launch_fun,
                 timeout_ms: 5_000
               )

      assert_receive {:begin_port, ^fallback_port}
      assert_receive {:completed, "fallback-ref", "fb_code#fallback-state"}
      refute Process.whereis(:minga_oauth_flow)
    end

    test "returns :ports_unavailable when both ports are busy without calling begin_fun" do
      {_first, port} = busy_port()
      {_second, fallback_port} = busy_port()
      parent = self()

      assert {:error, :ports_unavailable} =
               Flow.run_external_browser_flow(
                 fn p ->
                   send(parent, {:unexpected_begin, p})
                   {:ok, "https://auth.openai.com/oauth/authorize?state=x", "ref"}
                 end,
                 fn _ref, _pasted -> {:ok, :openai} end,
                 port: port,
                 fallback_port: fallback_port
               )

      refute_received {:unexpected_begin, _}
      refute Process.whereis(:minga_oauth_flow)
    end

    test "rejects invalid authorize URLs without opening a browser" do
      port = free_port()
      fallback_port = free_port()
      parent = self()

      bad_urls = [
        "https://evil.example.com/oauth/authorize?state=s&redirect_uri=http://localhost:#{port}/auth/callback",
        MingaAgent.OAuth.openai_authorize_url("challenge", "state", port + 1),
        "https://auth.openai.com/oauth/authorize?redirect_uri=#{URI.encode_www_form("http://localhost:#{port}/auth/callback")}"
      ]

      for bad_url <- bad_urls do
        assert {:error, :invalid_authorize_url} =
                 Flow.run_external_browser_flow(
                   fn _bound -> {:ok, bad_url, "ref"} end,
                   fn _ref, _pasted -> {:ok, :openai} end,
                   port: port,
                   fallback_port: fallback_port,
                   launch_fun: fn url ->
                     send(parent, {:unexpected_launch, url})
                     :ok
                   end
                 )
      end

      refute_received {:unexpected_launch, _}
      refute Process.whereis(:minga_oauth_flow)
    end

    test "ignores stale callbacks from abandoned sign-in tabs and settles on the current flow's matching state" do
      port = free_port()
      fallback_port = free_port()
      parent = self()

      begin_fun = fn bound_port ->
        {:ok, MingaAgent.OAuth.openai_authorize_url("challenge", "expected-state", bound_port),
         "current-ref"}
      end

      complete_fun = fn ref, pasted ->
        send(parent, {:completed, ref, pasted})
        {:ok, :openai}
      end

      # 1. Stale success, stale denial, and missing-state callbacks are ignored, then matching state succeeds.
      assert {:ok, :openai} =
               Flow.run_external_browser_flow(begin_fun, complete_fun,
                 port: port,
                 fallback_port: fallback_port,
                 launch_fun: fn _url ->
                   http_get_callback(port, "/auth/callback?code=stale_code&state=abandoned-state")

                   http_get_callback(
                     port,
                     "/auth/callback?error=access_denied&error_description=stale-tab&state=abandoned-state"
                   )

                   http_get_callback(port, "/auth/callback?code=no_state")

                   http_get_callback(
                     port,
                     "/auth/callback?code=fresh_code&state=expected-state"
                   )

                   :ok
                 end,
                 timeout_ms: 5_000
               )

      assert_receive {:completed, "current-ref", "fresh_code#expected-state"}

      # 2. Matching-state provider denial settles as :authorization_denied without leaking error_description.
      assert {:error, :authorization_denied} =
               Flow.run_external_browser_flow(
                 begin_fun,
                 fn ref, pasted ->
                   send(parent, {:unexpected_complete, ref, pasted})
                   {:ok, :openai}
                 end,
                 port: port,
                 fallback_port: fallback_port,
                 launch_fun: fn _url ->
                   http_get_callback(
                     port,
                     "/auth/callback?error=access_denied&error_description=secret-sentinel&state=expected-state"
                   )

                   :ok
                 end,
                 timeout_ms: 5_000
               )

      refute_received {:unexpected_complete, _, _}
      refute Process.whereis(:minga_oauth_flow)
    end

    test "returns typed :timeout and :browser_launch_failed without retaining launcher diagnostics or authorize URLs" do
      port = free_port()
      fallback_port = free_port()

      begin_fun = fn bound_port ->
        {:ok, MingaAgent.OAuth.openai_authorize_url("challenge", "state-1", bound_port), "ref"}
      end

      assert {:error, :timeout} =
               Flow.run_external_browser_flow(begin_fun, fn _, _ -> {:ok, :openai} end,
                 port: port,
                 fallback_port: fallback_port,
                 launch_fun: fn _url -> :ok end,
                 timeout_ms: 25
               )

      refute Process.whereis(:minga_oauth_flow)

      assert {:error, :browser_launch_failed} =
               Flow.run_external_browser_flow(begin_fun, fn _, _ -> {:ok, :openai} end,
                 port: port,
                 fallback_port: fallback_port,
                 launch_fun: fn url -> {:error, "open exited with 1: #{url}"} end,
                 timeout_ms: 5_000
               )

      refute Process.whereis(:minga_oauth_flow)
    end

    test "begin_remote_manual/4 and complete_remote_manual/5 return typed atom errors for host and session flows without raw provider exchange text" do
      # Host-scoped flow (session_id: nil).
      {:ok, host_url, host_ref} = Flow.begin_remote_manual(nil, self(), 1455, timeout_ms: 60_000)

      host_state =
        host_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("state")

      assert {:error, :exchange_failed} =
               Flow.complete_remote_manual(nil, self(), host_ref, "code##{host_state}",
                 exchange_fun: fn _code, _verifier, _port ->
                   {:error, "HTTP 401 raw-provider-secret-body"}
                 end
               )

      # Session-scoped flow enforces {session_id, client_pid} ownership and returns typed atoms.
      {:ok, session_url, session_ref} =
        Flow.begin_remote_manual("session-a", self(), 1457, timeout_ms: 60_000)

      session_state =
        session_url
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.decode_query()
        |> Map.fetch!("state")

      assert {:error, :wrong_owner} =
               Flow.complete_remote_manual(
                 "session-b",
                 self(),
                 session_ref,
                 "code##{session_state}"
               )

      assert {:error, :exchange_failed} =
               Flow.complete_remote_manual(
                 "session-a",
                 self(),
                 session_ref,
                 "code##{session_state}",
                 exchange_fun: fn _code, _verifier, _port ->
                   {:error, "HTTP 401 raw-session-secret-body"}
                 end
               )
    end

    test "releases :minga_oauth_flow lock when start_server_fun raises and reports fallback port on non-eaddrinuse failure" do
      assert_raise RuntimeError, "boom", fn ->
        Flow.run_external_browser_flow(
          fn _ -> {:ok, "u", "r"} end,
          fn _, _ -> {:ok, :openai} end,
          start_server_fun: fn _opts -> raise "boom" end
        )
      end

      refute Process.whereis(:minga_oauth_flow)

      start_fun = fn opts ->
        case Keyword.fetch!(opts, :port) do
          19_455 -> {:error, {:shutdown, {:failed_to_start_child, :listener, :eaddrinuse}}}
          19_457 -> {:error, :eacces}
        end
      end

      assert {:error, {:server_start_failed, 19_457}} =
               Flow.run_external_browser_flow(
                 fn _ -> {:ok, "u", "r"} end,
                 fn _, _ -> {:ok, :openai} end,
                 port: 19_455,
                 fallback_port: 19_457,
                 start_server_fun: start_fun
               )

      refute Process.whereis(:minga_oauth_flow)

      assert {:error, local_msg} =
               Flow.run(
                 port: 19_455,
                 fallback_port: 19_457,
                 start_server_fun: start_fun
               )

      assert local_msg =~ "19457"
      refute Process.whereis(:minga_oauth_flow)
    end
  end

  describe "registration" do
    test "only one flow can register at a time" do
      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Process.register(self(), :minga_oauth_flow)

      task =
        Task.async(fn ->
          case Process.whereis(:minga_oauth_flow) do
            nil -> :available
            _pid -> :already_running
          end
        end)

      assert Task.await(task, wait_timeout()) == :already_running
    after
      try do
        Process.unregister(:minga_oauth_flow)
      rescue
        ArgumentError -> :ok
      end
    end
  end

  # Reports the callback port and blocks until the flow kills the launcher.
  # A test can then cancel the flow while the callback server is listening.
  @spec blocking_launcher(pid()) :: (String.t() -> :ok)
  defp blocking_launcher(parent) do
    fn url ->
      query = URI.decode_query(URI.parse(url).query)
      send(parent, {:launching, self(), URI.parse(query["redirect_uri"]).port})

      receive do
        :release -> :ok
      end
    end
  end

  # Hold the port for the test's lifetime so other tests or CI partitions cannot receive it as an ephemeral port.
  # The flow binds its own listener with SO_REUSEPORT while this reservation stays open.
  @spec reserved_port() :: :inet.port_number()
  defp reserved_port do
    {_socket, port} = busy_port(reuseaddr: true, reuseport: true)
    port
  end

  @spec reserved_server(pid()) :: (keyword() -> Supervisor.on_start())
  defp reserved_server(parent) do
    fn opts ->
      opts =
        Keyword.update!(opts, :thousand_island_options, fn options ->
          Keyword.put(options, :transport_options, reuseport: true)
        end)

      case Bandit.start_link(opts) do
        {:ok, pid} = result ->
          listener = ThousandIsland.Server.listener_pid(pid)
          {socket, _span} = ThousandIsland.Listener.acceptor_info(listener, 1)
          send(parent, {:listener_started, socket})
          result

        error ->
          error
      end
    end
  end

  # Holds an ephemeral loopback port open for the rest of the test process.
  @spec busy_port([:gen_tcp.listen_option()]) :: {:gen_tcp.socket(), :inet.port_number()}
  defp busy_port(opts \\ []) do
    {:ok, socket} = :gen_tcp.listen(0, [ip: {127, 0, 0, 1}] ++ opts)
    {:ok, port} = :inet.port(socket)
    {socket, port}
  end

  @spec assert_manual_blob_complete(String.t()) :: :ok
  defp assert_manual_blob_complete(blob_prefix) do
    {:ok, url, ref} = Flow.begin_manual(timeout_ms: 60_000)
    state = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("state")
    blob = blob_prefix <> state

    assert {:ok, :openai} =
             Flow.complete_manual(ref, blob,
               exchange_fun: token_exchange(self()),
               write_fun: token_writer(self())
             )

    :ok
  end

  @spec token_exchange(pid()) ::
          (String.t(), String.t(), pos_integer() -> {:ok, MingaAgent.OAuth.token_response()})
  defp token_exchange(parent) do
    fn code, _verifier, _port ->
      send(parent, {:exchange_code, code})
      {:ok, %{access: "access", refresh: nil, expires: nil, account_id: nil}}
    end
  end

  @spec token_writer(pid()) :: (MingaAgent.OAuth.token_response() -> :ok)
  defp token_writer(parent) do
    fn tokens ->
      send(parent, {:write_tokens, tokens})
      :ok
    end
  end

  @spec free_port() :: :inet.port_number()
  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  @spec http_get_callback(:inet.port_number(), String.t()) :: :ok
  defp http_get_callback(port, path) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2_000)

    try do
      request = "GET #{path} HTTP/1.1\r\nHost: localhost:#{port}\r\nConnection: close\r\n\r\n"
      :ok = :gen_tcp.send(sock, request)
      {:ok, _response} = :gen_tcp.recv(sock, 0, 2_000)
      :ok
    after
      :gen_tcp.close(sock)
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
