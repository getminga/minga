defmodule MingaAgent.Tools.FetchUrlTest do
  use ExUnit.Case, async: true

  alias MingaAgent.ArtifactQuota
  alias MingaAgent.ArtifactStore
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Tools
  alias MingaAgent.Tools.FetchUrl

  @url "https://93.184.216.34"

  describe "registered fetch_url" do
    @describetag :tmp_dir

    setup %{tmp_dir: root} = ctx do
      quota = start_supervised!({ArtifactQuota, root: root})

      store =
        start_supervised!(
          {ArtifactStore,
           root: root,
           quota: quota,
           session_id: "fetch-url",
           fault_injector: Map.get(ctx, :fault_injector)}
        )

      %{store: store}
    end

    test "returns a successful prefix and retains only the requested response bytes", ctx do
      fetch = registered_fetch(ctx, streamed_response(200, ["hello world"]))

      assert {:ok, output} = fetch.(%{"url" => @url, "max_bytes" => 5})
      assert output.view =~ "Response truncated at max_bytes"
      assert output.view =~ "prefix"
      assert String.ends_with?(output.view, "\n\nhello")
      assert output.capture == :complete

      assert %Range{kind: :requested, unit: :bytes, start: 0, count: 5, total: :unknown} =
               output.selection

      assert {:ok, %{bytes: "hello"}} =
               ArtifactStore.fetch(ctx.store, output.reference, output.selection)
    end

    test "a response that fits exactly is complete even when it contains truncation-like text",
         ctx do
      body = "[truncated at 3KB]"
      fetch = registered_fetch(ctx, streamed_response(200, [body]))

      assert {:ok, output} = fetch.(%{"url" => @url, "max_bytes" => byte_size(body)})
      assert output.view == body
      assert output.selection.kind == :full
    end

    test "reports a prefix if the lookahead cuts a UTF-8 character", ctx do
      fetch = registered_fetch(ctx, streamed_response(200, ["caf", <<195>>, <<169>>, " 🌿"]))

      assert {:ok, output} = fetch.(%{"url" => @url, "max_bytes" => 3})
      assert String.ends_with?(output.view, "\n\ncaf")
      assert output.selection.kind == :requested
    end

    test "labels text extracted from a bounded HTML response even if the cap cuts a tag", ctx do
      fetch =
        registered_fetch(ctx, streamed_response(200, ["<p>Hello</p><p>world</p>"], "text/html"))

      assert {:ok, output} = fetch.(%{"url" => @url, "max_bytes" => 13})
      assert output.view =~ "extracted from a prefix of the HTML response"
      assert output.selection.kind == :requested
      assert output.selection.count <= 13
    end

    @tag fault_injector: %{before_blob_write: {:error, :enospc}}
    test "a failed write does not display bytes that were never retained", ctx do
      fetch = registered_fetch(ctx, streamed_response(200, ["hello world"]))

      assert {:error, output} = fetch.(%{"url" => @url, "max_bytes" => 5})
      assert output.capture == {:incomplete, :disk_full}
      assert output.selection.count == 0
      refute output.view =~ "hello"
      refute output.view =~ "Response truncated at max_bytes"
    end

    test "HTTP, transport, and retention failures still return errors", ctx do
      http = registered_fetch(ctx, streamed_response(404, ["not found"]))

      transport =
        registered_fetch(ctx, fn _, _ -> {:error, %Req.TransportError{reason: :timeout}} end)

      no_store = registered_fetch(%{ctx | store: nil}, streamed_response(200, ["hello world"]))
      args = %{"url" => @url, "max_bytes" => 5}

      assert {:error, "fetch failed with HTTP 404:" <> _} = http.(args)
      assert {:error, "failed to fetch " <> _ = message} = transport.(args)
      assert message =~ "request timed out"
      assert {:error, :retention_unavailable} = no_store.(args)
    end
  end

  test "fetches HTML, pins the request host, and keeps the original host for SNI and Host header" do
    html = """
    <!doctype html>
    <html>
      <head><style>.hidden { display: none; }</style><script>alert('no')</script></head>
      <body>
        <nav>Skip this</nav>
        <h1>API Docs</h1>
        <p>Use <code>fetch_url</code> to read docs &amp; examples.</p>
        <ul><li>First item</li><li>Second item</li></ul>
        <pre><code>mix test
    mix format</code></pre>
      </body>
    </html>
    """

    parent = self()

    fetcher = fn url, opts ->
      send(parent, {:fetch_args, url, opts})
      {:ok, %{status: 200, headers: %{"content-type" => "text/html; charset=utf-8"}, body: html}}
    end

    resolver = fn "docs.example" -> {:ok, [{93, 184, 216, 34}]} end

    assert {:ok, text} =
             FetchUrl.execute(
               %{"url" => "https://docs.example:8443/docs?token=secret"},
               fetcher,
               resolver
             )

    assert_receive {:fetch_args, "https://93.184.216.34:8443/docs?token=secret", opts}
    assert opts[:receive_timeout] == 10_000
    assert opts[:pool_timeout] == 10_000
    assert opts[:retry] == false
    assert opts[:max_retries] == 0
    assert opts[:decode_body] == false
    assert opts[:redirect] == false
    assert opts[:connect_options][:hostname] == "docs.example"
    assert opts[:connect_options][:timeout] == 10_000
    assert {"host", "docs.example:8443"} in opts[:headers]
    assert text =~ "# API Docs"
    assert text =~ "Use `fetch_url` to read docs & examples."
    assert text =~ "- First item"
    assert text =~ "- Second item"
    assert text =~ "```\nmix test\nmix format\n```"
    refute text =~ "Skip this"
    refute text =~ "alert"
    refute text =~ ".hidden"
  end

  test "returns non-HTML text as-is" do
    fetcher = fn _url, _opts ->
      {:ok,
       %{status: 200, headers: %{"content-type" => ["application/json"]}, body: ~s({"ok":true})}}
    end

    resolver = fn _host -> {:ok, [{93, 184, 216, 34}]} end

    assert FetchUrl.execute(%{"url" => "https://example.test/data.json"}, fetcher, resolver) ==
             {:ok, ~s({"ok":true})}
  end

  test "enforces a wall-clock timeout when the fetcher blocks" do
    # The fetcher blocks forever: it waits for a message that is never sent.
    # There is deliberately no start/release coordination with the test process,
    # so nothing races the deadline kill — the spawned fetcher is always still
    # blocked when the timeout fires. The only thing observed is the public
    # contract: the timeout error tuple. (If execute failed to enforce the
    # timeout, this test would hang and ExUnit's own per-test timeout would fail
    # it, so no separate wall-clock bound is needed.)
    fetcher = fn _url, _opts ->
      receive do
        :never_sent ->
          {:ok, %{status: 200, headers: %{"content-type" => "text/plain"}, body: "ok"}}
      end
    end

    resolver = fn _host -> {:ok, [{93, 184, 216, 34}]} end
    timeout_ms = 50

    result =
      FetchUrl.execute(
        %{"url" => "https://example.test", "timeout_ms" => timeout_ms},
        fetcher,
        resolver
      )

    expected = "failed to fetch https://example.test: request timed out after #{timeout_ms}ms"
    assert result == {:error, expected}
  end

  test "resolver exceptions are contained and redacted" do
    fetcher = fn _url, _opts -> raise "should not fetch" end
    resolver = fn _host -> raise "resolver boom" end

    assert FetchUrl.execute(
             %{"url" => "https://user:secret@example.test/path?token=abc"},
             fetcher,
             resolver
           ) == {:error, "failed to fetch https://example.test/path: resolver boom"}
  end

  test "caps extracted text output without breaking UTF-8" do
    fetcher = fn _url, _opts ->
      {:ok, %{status: 200, headers: %{"content-type" => "text/plain"}, body: <<97, 255, 98>>}}
    end

    resolver = fn _host -> {:ok, [{93, 184, 216, 34}]} end

    assert {:ok, text} =
             FetchUrl.execute(
               %{"url" => "https://example.test", "max_bytes" => 5},
               fetcher,
               resolver
             )

    assert text == "a"
    assert String.valid?(text)
  end

  test "rejects timeout and max_bytes values above the hard caps" do
    fetcher = fn _url, _opts -> raise "should not fetch" end
    resolver = fn _host -> {:ok, [{93, 184, 216, 34}]} end

    assert FetchUrl.execute(
             %{"url" => "https://example.test", "timeout_ms" => 30_001},
             fetcher,
             resolver
           ) == {:error, "timeout_ms must be at most 30000"}

    assert FetchUrl.execute(
             %{"url" => "https://example.test", "max_bytes" => 51_201},
             fetcher,
             resolver
           ) == {:error, "max_bytes must be at most 51200"}
  end

  test "rejects DNS-resolved private hosts before fetching" do
    fetcher = fn _url, _opts -> raise "should not fetch" end
    resolver = fn "docs.example" -> {:ok, [{10, 0, 0, 1}]} end

    assert FetchUrl.execute(
             %{"url" => "https://docs.example/guide?token=secret"},
             fetcher,
             resolver
           ) == {:error, "blocked resolved URL host: docs.example -> 10.0.0.1"}
  end

  test "rejects DNS-resolved private IPv6 hosts before fetching" do
    fetcher = fn _url, _opts -> raise "should not fetch" end
    resolver = fn "docs.example" -> {:ok, [{0xFC00, 0, 0, 0, 0, 0, 0, 1}]} end

    assert FetchUrl.execute(
             %{"url" => "https://docs.example/guide"},
             fetcher,
             resolver
           ) == {:error, "blocked resolved URL host: docs.example -> fc00::1"}
  end

  test "rejects empty and nxdomain DNS results" do
    fetcher = fn _url, _opts -> raise "should not fetch" end
    empty_resolver = fn _host -> {:ok, []} end
    nxdomain_resolver = fn _host -> {:error, :nxdomain} end

    assert FetchUrl.execute(%{"url" => "https://docs.example/guide"}, fetcher, empty_resolver) ==
             {:error, "DNS lookup failed for docs.example: no DNS records found"}

    assert FetchUrl.execute(%{"url" => "https://docs.example/guide"}, fetcher, nxdomain_resolver) ==
             {:error, "DNS lookup failed for docs.example: no DNS records found"}
  end

  test "rejects local and private network URL hosts" do
    fetcher = fn _url, _opts -> raise "should not fetch" end

    assert FetchUrl.execute(%{"url" => "http://localhost"}, fetcher) ==
             {:error, "blocked URL host: localhost"}

    assert FetchUrl.execute(%{"url" => "http://127.0.0.1"}, fetcher) ==
             {:error, "blocked URL host: 127.0.0.1"}

    assert FetchUrl.execute(%{"url" => "http://10.0.0.4"}, fetcher) ==
             {:error, "blocked URL host: 10.0.0.4"}

    assert FetchUrl.execute(%{"url" => "http://169.254.169.254"}, fetcher) ==
             {:error, "blocked URL host: 169.254.169.254"}

    assert FetchUrl.execute(%{"url" => "http://[::1]"}, fetcher) ==
             {:error, "blocked URL host: ::1"}

    assert FetchUrl.execute(%{"url" => "http://[fc00::1]"}, fetcher) ==
             {:error, "blocked URL host: fc00::1"}

    assert FetchUrl.execute(%{"url" => "http://[fe80::1]"}, fetcher) ==
             {:error, "blocked URL host: fe80::1"}

    assert FetchUrl.execute(%{"url" => "http://[ff00::1]"}, fetcher) ==
             {:error, "blocked URL host: ff00::1"}

    assert FetchUrl.execute(%{"url" => "http://[::ffff:127.0.0.1]"}, fetcher) ==
             {:error, "blocked URL host: ::ffff:127.0.0.1"}

    assert FetchUrl.execute(%{"url" => "http://[::ffff:10.0.0.1]"}, fetcher) ==
             {:error, "blocked URL host: ::ffff:10.0.0.1"}

    assert FetchUrl.execute(%{"url" => "http://[::ffff:169.254.169.254]"}, fetcher) ==
             {:error, "blocked URL host: ::ffff:169.254.169.254"}
  end

  test "redacts userinfo and query strings in fetch errors" do
    fetcher = fn _url, _opts -> {:error, %{reason: :timeout}} end
    resolver = fn _host -> {:ok, [{93, 184, 216, 34}]} end

    assert FetchUrl.execute(
             %{"url" => "https://user:secret@example.test/path?token=abc"},
             fetcher,
             resolver
           ) == {:error, "failed to fetch https://example.test/path: request timed out"}

    refute FetchUrl.redacted_url("https://user:secret@") =~ "user:secret"

    assert FetchUrl.redacted_url("user:secret@example.test/path?token=abc") ==
             "example.test/path"

    assert FetchUrl.redacted_url("https://example.test/ghp_1234567890abcdef") ==
             "https://example.test/[REDACTED]"
  end

  test "reports HTTP failures clearly" do
    fetcher = fn _url, _opts ->
      {:ok, %{status: 404, headers: %{"content-type" => "text/plain"}, body: "not found"}}
    end

    resolver = fn _host -> {:ok, [{93, 184, 216, 34}]} end

    assert FetchUrl.execute(%{"url" => "https://example.test/missing"}, fetcher, resolver) ==
             {:error, "fetch failed with HTTP 404: not found"}
  end

  test "summarizes HTTP, timeout, DNS, validation, and transport failures concisely" do
    assert FetchUrl.failure_summary("fetch failed with HTTP 404: not found") == "404 Not Found"

    assert FetchUrl.failure_summary("fetch failed with HTTP 500: internal error") ==
             "500 Internal Server Error"

    assert FetchUrl.failure_summary("fetch failed with HTTP 418: teapot") == "HTTP 418"

    assert FetchUrl.failure_summary(
             "failed to fetch https://example.test/page: request timed out after 10000ms"
           ) == "Timed out"

    assert FetchUrl.failure_summary(
             "failed to fetch https://example.test/page: request timed out"
           ) ==
             "Timed out"

    assert FetchUrl.failure_summary("DNS lookup failed for example.test: no DNS records found") ==
             "DNS lookup failed"

    assert FetchUrl.failure_summary("failed to fetch https://example.test/page: :econnrefused") ==
             "Connection refused"

    assert FetchUrl.failure_summary("blocked URL host: localhost") == "Blocked host"
    assert FetchUrl.failure_summary("unsupported URL scheme: ftp") == "Unsupported URL scheme"
    assert FetchUrl.failure_summary("url must include http:// or https://") == "Invalid URL"

    assert FetchUrl.failure_summary("fetch failed: invalid HTTP response") ==
             "Invalid HTTP response"

    assert FetchUrl.failure_summary(
             "failed to fetch https://example.test/page: bearer ghp_1234567890abcdef"
           ) == "bearer [REDACTED]"

    assert FetchUrl.failure_summary("") == nil
    assert FetchUrl.truncation_summary(%{"max_bytes" => 1000}) == "Truncated at 1,000 bytes"
    assert FetchUrl.truncation_summary(%{}) == "Truncated at 51,200 bytes"
    assert FetchUrl.format_bytes(1) == "1 byte"
  end

  test "validates URLs" do
    fetcher = fn _url, _opts -> raise "should not fetch" end

    assert FetchUrl.execute(%{}, fetcher) == {:error, "url is required"}

    assert FetchUrl.execute(%{"url" => "example.test"}, fetcher) ==
             {:error, "url must include http:// or https://"}

    assert FetchUrl.execute(%{"url" => "ftp://example.test"}, fetcher) ==
             {:error, "unsupported URL scheme: ftp"}
  end

  defp registered_fetch(%{tmp_dir: root, store: store}, fetcher) do
    context =
      Context.new(
        project_root: root,
        artifact_store: store,
        capture_key: {:delivery, "checkpoint", "fetch-url"},
        metadata: %{fetch_url_fetcher: fetcher}
      )

    Tools.all()
    |> Enum.find(&(&1.name == "fetch_url"))
    |> Spec.build_callback(context)
  end

  defp streamed_response(status, chunks, content_type \\ "text/plain") do
    fn _url, opts ->
      into = Keyword.fetch!(opts, :into)
      response = Req.Response.new(status: status, headers: [{"content-type", content_type}])

      {_, response} =
        Enum.reduce_while(chunks, {Req.new(), response}, fn chunk, acc ->
          into.({:data, chunk}, acc)
        end)

      {:ok, response}
    end
  end
end
