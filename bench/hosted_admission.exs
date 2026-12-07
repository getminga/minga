# Hosted request admission cost (#3555).
#
# Run: MIX_ENV=test mix run bench/hosted_admission.exs
#
# Each case builds the real outbound request through ReqLLM's provider encoder, captured from the
# on_finch_request hook (the build is stopped there, so no connection is ever opened), then times
# `HostedAdmission.assess/4` on that exact body. That is the work the gate adds to every model call:
# one SHA-256 digest, one JSON decode, and on Anthropic and OpenAI a walk that replaces image parts.
#
# Matrix: 10 / 1,000 / 10,000 conversation entries, small / large tool schemas, Anthropic / OpenAI /
# Codex routes, plus an Anthropic case with screenshots. Reports body bytes, the cold first call,
# warm p50/p95 over the samples, and assess calls and network connections per dispatch (always 1 and 0).

defmodule Minga.Bench.HostedAdmission do
  alias MingaAgent.ModelSelection.Policy.Limits
  alias MingaAgent.Providers.Native.HostedAdmission
  alias MingaAgent.Providers.Native.HostedAdmission.Refused
  alias ReqLLM.Message.ContentPart

  @samples 30
  @specs %{
    anthropic: "anthropic:claude-sonnet-4-5",
    openai: "openai:gpt-4o",
    openai_codex: "openai_codex:gpt-5.1-codex"
  }

  def run do
    {:ok, limits} = Limits.new(%{context: 100_000_000, input: 100_000_000, output: 100_000, request_output: 4_096})

    IO.puts(
      "route         entries schemas images   body_bytes  cold_ms  p50_ms  p95_ms  calls  network"
    )

    for provider <- [:anthropic, :openai, :openai_codex],
        entries <- [10, 1_000, 10_000],
        schemas <- [:small, :large] do
      measure(limits, provider, entries, schemas, 0)
    end

    for images <- [1, 10], do: measure(limits, :anthropic, 1_000, :small, images)
  end

  defp measure(limits, provider, entries, schemas, images) do
    body = outbound_body(provider, conversation(entries, images), tools(schemas))
    authorize = fn _digest, _evidence -> :ok end

    {cold, :ok} = :timer.tc(fn -> HostedAdmission.assess(limits, body, provider, authorize) end)

    warm =
      for _ <- 1..@samples do
        {us, :ok} = :timer.tc(fn -> HostedAdmission.assess(limits, body, provider, authorize) end)
        us
      end

    sorted = Enum.sort(warm)

    IO.puts(
      [
        String.pad_trailing(to_string(provider), 14),
        String.pad_leading(to_string(entries), 7),
        String.pad_leading(to_string(schemas), 8),
        String.pad_leading(to_string(images), 7),
        String.pad_leading(to_string(byte_size(body)), 13),
        ms(cold, 9),
        ms(percentile(sorted, 0.50), 8),
        ms(percentile(sorted, 0.95), 8),
        String.pad_leading("1", 7),
        String.pad_leading("0", 9)
      ]
      |> Enum.join()
    )
  end

  defp outbound_body(provider, messages, tools) do
    me = self()

    capture = fn %Finch.Request{body: body} ->
      send(me, {:body, IO.iodata_to_binary(body)})
      raise Refused, reason: :captured
    end

    opts =
      [
        api_key: "sk-bench",
        max_tokens: 4_096,
        max_retries: 0,
        base_url: "http://127.0.0.1:9",
        tools: tools,
        on_finch_request: capture
      ] ++ route_opts(provider)

    {:error, _stopped} = ReqLLM.stream_text(Map.fetch!(@specs, provider), messages, opts)

    receive do
      {:body, body} -> body
    after
      5_000 -> raise "ReqLLM did not build a request for #{provider}"
    end
  end

  defp route_opts(:openai_codex),
    do: [provider_options: [access_token: "bench-token", chatgpt_account_id: "bench-account"]]

  defp route_opts(_provider), do: []

  # Alternating user and assistant turns with escaped JSON and Unicode, so encoding does real work.
  defp conversation(entries, images) do
    turns =
      for i <- 1..entries do
        text = ~s(entry #{i}: {"path": "lib/é/#{i}.ex", "line": #{i}} — "quoted" \\n tail)
        if rem(i, 2) == 1, do: ReqLLM.Context.user(text), else: ReqLLM.Context.assistant(text)
      end

    screenshots =
      for i <- 1..images//1 do
        image = ContentPart.image(:binary.copy(<<i>>, 600_000), "image/png")
        %ReqLLM.Message{role: :user, content: [ContentPart.text("screenshot #{i}"), image]}
      end

    turns ++ screenshots ++ [ReqLLM.Context.user("continue")]
  end

  defp tools(:small), do: [tool("read_file", "Reads a file.")]

  defp tools(:large) do
    for i <- 1..40, do: tool("tool_#{i}", String.duplicate("A detailed tool description. ", 40))
  end

  defp tool(name, description) do
    ReqLLM.Tool.new!(
      name: name,
      description: description,
      parameter_schema: [
        path: [type: :string, required: true, doc: "Path"],
        options: [type: :map, doc: "Options"]
      ],
      callback: fn _ -> {:ok, ""} end
    )
  end

  defp percentile(sorted, p),
    do: Enum.at(sorted, min(length(sorted) - 1, floor(p * length(sorted))))

  defp ms(us, width),
    do: String.pad_leading(:erlang.float_to_binary(us / 1_000, decimals: 2), width)
end

Minga.Bench.HostedAdmission.run()
