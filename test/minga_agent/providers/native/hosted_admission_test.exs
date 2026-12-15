defmodule MingaAgent.Providers.Native.HostedAdmissionTest do
  # Each request is built by ReqLLM's own provider encoder and captured from the on_finch_request hook.
  use ExUnit.Case, async: true

  alias MingaAgent.ModelSelection.Policy.Limits
  alias MingaAgent.ModelSelection.Policy.RequestCapacity
  alias MingaAgent.Providers.Native.HostedAdmission
  alias MingaAgent.Providers.Native.HostedAdmission.RefusedError
  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart

  @specs %{
    anthropic: "anthropic:claude-sonnet-4-5",
    openai: "openai:gpt-4o",
    openai_codex: "openai_codex:gpt-5.1-codex"
  }

  setup_all do
    assert [_ | _] = LLMDB.models()
    :ok
  end

  # Port 9 (discard) is never contacted: every test either stops the build or refuses it.
  @base_opts [
    api_key: "sk-test",
    max_tokens: 4_096,
    max_retries: 0,
    base_url: "http://127.0.0.1:9"
  ]

  defp limits(attrs) do
    {:ok, limits} = Limits.new(Map.new(attrs))
    limits
  end

  defp permissive_limits,
    do: limits(context: 1_000_000, input: 500_000, output: 100_000, request_output: 4_096)

  # Builds the request through ReqLLM, then hands the hook the exact Finch request it would send.
  defp outbound(provider, messages, opts \\ []) do
    test = self()

    capture = fn %Finch.Request{} = request ->
      send(test, {:outbound, request})
      raise RefusedError, reason: :captured
    end

    opts =
      @base_opts
      |> Keyword.merge(route_opts(provider))
      |> Keyword.merge(opts)
      |> Keyword.put(:on_finch_request, capture)

    assert {:error,
            {:http_streaming_failed, {:build_request_failed, %RefusedError{reason: :captured}}}} =
             ReqLLM.stream_text(Map.fetch!(@specs, provider), messages, opts)

    assert_received {:outbound, request}
    request
  end

  # Codex accepts only OAuth credentials; these are synthetic and never sent.
  defp route_opts(:openai_codex),
    do: [provider_options: [access_token: "test-token", chatgpt_account_id: "test-account"]]

  defp route_opts(_provider), do: []

  defp assessed(provider, messages, opts \\ [], limits \\ permissive_limits()) do
    request = outbound(provider, messages, opts)
    test = self()

    authorize = fn digest, evidence ->
      send(test, {:assessed, digest, evidence})
      if evidence.decision == :ok, do: :ok, else: evidence.decision
    end

    result = HostedAdmission.assess(limits, request.body, provider, authorize)
    assert_receive {:assessed, digest, evidence}
    {result, digest, evidence, request}
  end

  defp tokens(provider, messages, opts \\ []) do
    {:ok, _digest, %RequestCapacity{input: {:upper_bound, tokens, _smallest}}, _request} =
      assessed(provider, messages, opts)

    tokens
  end

  defp user(text), do: [Context.user(text)]

  defp screenshot(fill), do: ContentPart.image(:binary.copy(<<fill>>, 600_000), "image/png")

  defp with_image(image),
    do: [%ReqLLM.Message{role: :user, content: [ContentPart.text("what is this?"), image]}]

  defp tool(description) do
    ReqLLM.Tool.new!(
      name: "read_file",
      description: description,
      parameter_schema: [path: [type: :string, required: true, doc: "Path to read"]],
      callback: fn _ -> {:ok, ""} end
    )
  end

  describe "the measured request" do
    test "is the exact body ReqLLM sends: its digest and size match the outbound bytes" do
      {:ok, digest, evidence, request} = assessed(:anthropic, user("Hello"))
      body = IO.iodata_to_binary(request.body)

      assert digest == :crypto.hash(:sha256, body)
      assert {:upper_bound, total, smallest} = evidence.input
      assert total == HostedAdmission.upper_bound_tokens(body)
      assert smallest == HostedAdmission.smallest_request(JSON.decode!(body), :anthropic)
    end

    test "includes advertised tool schemas" do
      without = tokens(:anthropic, user("Hello"))

      with_tool =
        tokens(:anthropic, user("Hello"), tools: [tool(String.duplicate("Reads. ", 600))])

      assert with_tool - without > 2_000
    end

    test "grows with large tool-call arguments and results, escaped JSON and Unicode" do
      small = tokens(:openai, tool_round(%{"path" => "a"}, "ok"))

      large =
        tokens(
          :openai,
          tool_round(
            %{"path" => String.duplicate("x", 20_000)},
            String.duplicate("\"é\\n", 5_000)
          )
        )

      assert large - small > 15_000
    end

    test "includes the system instructions" do
      plain = tokens(:anthropic, user("Hello"))

      instructed =
        tokens(
          :anthropic,
          [Context.system(String.duplicate("Be careful. ", 1_000))] ++ user("Hello")
        )

      assert instructed - plain > 5_000
    end
  end

  defp tool_round(arguments, result) do
    call = ReqLLM.ToolCall.new("call_1", "read_file", JSON.encode!(arguments))

    [
      Context.user("read it"),
      Context.assistant("", tool_calls: [call]),
      Context.tool_result("call_1", "read_file", result)
    ]
  end

  describe "the admission decision" do
    test "a long conversation is admitted when no single item exceeds the window, so it is compacted instead of refused" do
      long = for n <- 1..40, do: Context.user("turn #{n} " <> String.duplicate("history ", 400))
      limits = limits(context: 20_000, input: 20_000, output: 4_096, request_output: 1_024)

      {result, _digest, evidence, _request} =
        assessed(:anthropic, long, [max_tokens: 1_024], limits)

      assert {:upper_bound, total, smallest} = evidence.input
      assert total > 20_000
      assert smallest < 2_000
      assert result == :ok
    end

    test "one item that cannot fit even after compaction is refused up front, without compaction recovery" do
      huge = [Context.user(String.duplicate("payload ", 20_000))]
      limits = limits(context: 20_000, input: 20_000, output: 4_096, request_output: 1_024)

      assert {{:error, {:request_admission_refused, {:item_exceeded, overflow} = reason}}, _, _,
              _} =
               assessed(:anthropic, huge, [max_tokens: 1_024], limits)

      assert overflow.item > 20_000
      assert overflow.context == 20_000
      refute MingaAgent.Compaction.overflow?({:request_admission_refused, reason})
    end

    test "the smallest request keeps the instructions and the largest item, on every wire format" do
      system = String.duplicate("rules ", 2_000)
      big = String.duplicate("big ", 4_000)

      chat = %{
        "messages" => [
          %{"role" => "system", "content" => system},
          %{"role" => "user", "content" => "small"},
          %{"role" => "user", "content" => big}
        ]
      }

      responses = %{"instructions" => system, "input" => [%{"role" => "user", "content" => big}]}
      gemini = %{"systemInstruction" => system, "contents" => [%{"parts" => [%{"text" => big}]}]}

      for body <- [chat, responses, gemini] do
        smallest = HostedAdmission.smallest_request(body, :openai)
        assert smallest > div(byte_size(system) + byte_size(big), 4)
        assert smallest < div(byte_size(system) + byte_size(big), 4) + 100
      end
    end
  end

  describe "images" do
    test "count the documented per-image maximum on Anthropic and OpenAI routes, not their bytes" do
      text_only = [%ReqLLM.Message{role: :user, content: [ContentPart.text("what is this?")]}]

      for {provider, bound} <- [anthropic: 4_784, openai: 48_169] do
        base = tokens(provider, text_only)
        with_image = tokens(provider, with_image(screenshot(1)))
        assert (with_image - base) in bound..(bound + 128)
      end
    end

    test "keep the byte measure on routes without a documented maximum" do
      assert tokens(:openai_codex, with_image(screenshot(1))) > 400_000
    end

    test "still change the digest when only the image bytes differ" do
      {:ok, first, _, _} = assessed(:anthropic, with_image(screenshot(1)))
      {:ok, second, _, _} = assessed(:anthropic, with_image(screenshot(2)))
      refute first == second
    end

    test "a 600 KB screenshot is admitted within a 200k context on Anthropic" do
      limits = limits(context: 200_000, input: 200_000, output: 64_000, request_output: 4_096)

      assert {:ok, _, %{decision: :ok}, _} =
               assessed(:anthropic, with_image(screenshot(1)), [], limits)
    end
  end

  describe "output cap" do
    test "is the cap the encoded body carries on Anthropic and OpenAI" do
      for provider <- [:anthropic, :openai] do
        {:ok, _, evidence, _} = assessed(provider, user("Hello"), max_tokens: 2_048)
        assert evidence.output_cap == {:encoded, 2_048}
      end
    end

    test "is recorded as unenforced on Codex, whose encoder strips it" do
      {:ok, _, evidence, request} = assessed(:openai_codex, user("Hello"), max_tokens: 2_048)

      refute IO.iodata_to_binary(request.body) =~ "max_output_tokens"
      assert evidence.output_cap == :unenforced
    end

    test "refuses a capless body on a route that should carry one" do
      body = JSON.encode!(%{messages: [%{role: "user", content: "Hello"}]})

      assert {:error, {:request_admission_refused, :missing_output_cap}} =
               HostedAdmission.assess(permissive_limits(), body, :anthropic, &decision/2)
    end
  end

  describe "unmeasurable bodies" do
    test "a non-JSON body is a failed acquisition, not a fit" do
      assert {:error,
              {:request_admission_refused, {:count_acquisition_failed, :invalid_request_body}}} =
               HostedAdmission.assess(permissive_limits(), "not json", :openai, &decision/2)
    end

    test "a streamed body is unknown, not a fit, with a digest Session accepts as evidence" do
      test = self()

      authorize = fn digest, evidence ->
        send(test, {:digest, digest})
        decision(digest, evidence)
      end

      assert {:error, {:request_admission_refused, {:unknown_input_size, :streamed_body}}} =
               HostedAdmission.assess(permissive_limits(), {:stream, []}, :openai, authorize)

      assert_received {:digest, digest}
      assert byte_size(digest) == 32
    end
  end

  describe "check_transport/2" do
    test "admits the Finch transport that runs the hook" do
      for spec <- Map.values(@specs) do
        {:ok, model} = ReqLLM.model(spec)
        assert :ok = HostedAdmission.check_transport(model, @base_opts)
      end
    end

    test "refuses a WebSocket transport, which would send the request without admission" do
      {:ok, model} = ReqLLM.model(@specs.openai_codex)
      opts = Keyword.put(@base_opts, :provider_options, openai_stream_transport: :websocket)

      assert {:error,
              {:request_admission_refused, {:unknown_input_size, :transport_skips_admission}}} =
               HostedAdmission.check_transport(model, opts)

      assert {:error, {:request_admission_refused, _reason}} =
               HostedAdmission.check_transport(
                 model,
                 Keyword.put(@base_opts, :stream_transport, :websocket)
               )
    end
  end

  describe "finch_hook/3 in ReqLLM's build" do
    test "a refusal stops the build before transport and normalizes to Minga's refusal" do
      hook =
        HostedAdmission.finch_hook(
          limits(context: 10, input: 5, output: 10, request_output: 4_096),
          :anthropic,
          &decision/2
        )

      opts = Keyword.put(@base_opts, :on_finch_request, hook)
      assert {:error, reason} = ReqLLM.stream_text(@specs.anthropic, user("Hello"), opts)

      assert {:request_admission_refused, {:item_exceeded, %{context: 10, input: 5}}} =
               HostedAdmission.normalize_error(reason)
    end

    test "an admitted request is returned unchanged" do
      request = outbound(:anthropic, user("Hello"))
      hook = HostedAdmission.finch_hook(permissive_limits(), :anthropic, &decision/2)
      assert hook.(request) === request
    end
  end

  test "normalize_error/1 leaves other failures alone" do
    assert HostedAdmission.normalize_error(:timeout) == :timeout

    assert {:http_streaming_failed, {:build_request_failed, %RuntimeError{}}} =
             HostedAdmission.normalize_error(
               {:http_streaming_failed, {:build_request_failed, %RuntimeError{}}}
             )
  end

  defp decision(_digest, %RequestCapacity{decision: :ok}), do: :ok
  defp decision(_digest, %RequestCapacity{decision: refusal}), do: refusal
end
