defmodule MingaAgent.Test.AppleHelpFixture do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [stop_supervised!: 1]

  alias Minga.Help.Lookup
  alias MingaAgent.Session
  alias MingaAgent.Test.PrefixSessionCase

  @project_rules Path.expand("../../fixtures/agent/apple_help_project/AGENTS.md", __DIR__)
  @original_tools ~w(edit_file find grep read_file write_file)
  @compact_tools ~w(edit_file find grep minga_help read_file write_file)

  @spec project_rules() :: String.t()
  def project_rules, do: File.read!(@project_rules) |> String.trim()

  @spec capture(map(), function(), function(), boolean(), String.t()) ::
          {map(), map() | nil}
  def capture(context, counter, measure, help?, instructions \\ project_rules()) do
    assert :ok = MingaAgent.ToolPacks.ReadOnly.register(context.registry)
    File.write!(Path.join(context.project, "AGENTS.md"), instructions)
    owner = self()
    turns = :atomics.new(1, [])

    client = fn model, messages, opts ->
      turn = :atomics.add_get(turns, 1, 1)
      tools = Keyword.fetch!(opts, :tools)
      reserve = Keyword.fetch!(opts, :max_tokens)
      digest = :crypto.hash(:sha256, :erlang.term_to_binary({turn, messages}))

      with {:ok, counts} <- measure.(messages, tools, reserve),
           :ok <-
             opts[:apple_admission].(
               digest,
               counts.transcript,
               counts.instructions,
               reserve,
               counts.context
             ) do
        send(owner, {:apple_transport, turn, messages, tools, reserve, counts})

        chunks =
          PrefixSessionCase.response_chunks(help? and turn == 1, turn,
            tool_calls: [{"minga_help", %{"query" => "Minga.Config.command/3"}, "apple-help"}]
          )

        PrefixSessionCase.stream_response(model, chunks)
      else
        {:error, reason} = error ->
          send(owner, {:apple_transport_error, reason})
          error
      end
    end

    opts = [
      model: "apple:system",
      provider_opts: [
        model_resolver_opts: [
          require_apple_ready: true,
          apple_selection_readiness: {:ok, 4_096}
        ],
        llm_client: client,
        apple_counter: counter,
        tool_allowlist: if(help?, do: :all, else: @original_tools)
      ]
    ]

    session = PrefixSessionCase.start_live_session(context, opts)
    assert :ok = Session.send_prompt(session, "How can I define my own command?")
    names = if help?, do: @compact_tools, else: @original_tools
    first = capture_request(1, names)

    follow_up =
      if help? do
        second = capture_request(2, names)
        assert first.instructions == second.instructions
        assert first.tools == second.tools
        {:ok, %{"text" => expected}} = Lookup.call(%{"query" => "Minga.Config.command/3"}, :host)

        assert message =
                 Enum.find(
                   second.messages,
                   &(&1.role == :tool and &1.tool_call_id == "apple-help")
                 )

        assert expected == Enum.map_join(message.content, "", & &1.text)
        assert expected =~ "```elixir\nuse Minga.Config"
        assert expected =~ "Minga.API.message(\"No active buffer\")\n  end\nend\n```"
        assert byte_size(expected) <= 2_048
        second
      end

    PrefixSessionCase.await_live_turn(session)
    stop_supervised!({:session, context.suffix})
    {first, follow_up}
  end

  @spec capture_request(pos_integer(), [String.t()]) :: map()
  defp capture_request(number, names) do
    receive do
      {:apple_transport_error, reason} ->
        flunk("Apple could not count or admit the Native transcript: #{inspect(reason)}")

      {:apple_transport, ^number, [system | _] = messages, tools, reserve, counts} ->
        assert reserve == 512
        assert Enum.map(tools, & &1.name) == names
        instructions = Enum.map_join(system.content, "", & &1.text)
        %{messages: messages, tools: tools, instructions: instructions, counts: counts}
    after
      Application.fetch_env!(:ex_unit, :assert_receive_timeout) ->
        flunk("Native did not send Apple request #{number}")
    end
  end
end
