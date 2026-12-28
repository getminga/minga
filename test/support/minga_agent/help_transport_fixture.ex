defmodule MingaAgent.Test.HelpTransportFixture do
  @moduledoc false

  alias MingaAgent.Providers.Native
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Test.PrefixSessionCase
  alias ReqLLM.StreamChunk

  @doc "Runs the native request and admission path with a deterministic response on the executing node."
  @spec session_options(pid(), Path.t()) :: keyword()
  def session_options(owner, root) do
    model = ModelSelectionFixture.model_intent()

    [
      provider: Native,
      model_name: model,
      persist?: false,
      start_job_owner?: false,
      hooks_enabled?: false,
      provider_opts: [
        project_root: root,
        model: model,
        model_resolver_opts: ModelSelectionFixture.resolver_opts(),
        credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-key"}],
        config: %MingaAgent.Config{tool_approval: :none},
        llm_client: client(owner)
      ]
    ]
  end

  @spec client(pid()) :: function()
  defp client(owner) do
    fn model, messages, options ->
      current_turn = messages |> Enum.reverse() |> Enum.take_while(&(&1.role != :user))

      case Enum.find(current_turn, &(&1.role == :tool and &1.tool_call_id == "child-help")) do
        nil ->
          send(owner, {:child_help_schema, node(), Enum.map(options[:tools], & &1.name)})
          :ok = Minga.Test.SessionCase.admit_mock_request!(messages, options)

          chunks = [
            StreamChunk.tool_call("minga_help", %{"query" => "Minga.Config.command/3"}, %{
              id: "child-help"
            }),
            StreamChunk.meta(%{finish_reason: :tool_use})
          ]

          PrefixSessionCase.stream_response(model, chunks)

        message ->
          text = Enum.map_join(message.content, "", & &1.text)
          send(owner, {:child_help_answer, node(), text})
          :ok = Minga.Test.SessionCase.admit_mock_request!(messages, options)

          chunks = [
            StreamChunk.text(~s({"summary":"Read installed Help","findings":[]})),
            StreamChunk.meta(%{finish_reason: :stop})
          ]

          PrefixSessionCase.stream_response(model, chunks)
      end
    end
  end
end
