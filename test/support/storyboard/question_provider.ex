defmodule Minga.Test.Storyboard.QuestionProvider do
  @moduledoc "Offline inference for the real Native ask_user tool, using the question boards' content."

  alias MingaAgent.Test.ModelSelectionFixture
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamResponse.MetadataHandle

  @doc "User prompt shared by every variant of the question card."
  @spec prompt() :: String.t()
  def prompt, do: "Show the plan limit and when it resets instead of “rate limited”."

  @doc "Starts the corresponding real Native turn with the composer focused."
  @spec conversation(:single | :long) :: keyword()
  def conversation(variant),
    do: [open?: true, prompt: prompt(), questions: questions(variant)]

  @single %{
    "header" => "Reset time",
    "prompt" =>
      "When the plan limit is reached, how should the modeline say when it resets? The provider sends both a reset timestamp and a retry-after window, and they can disagree by a few minutes.",
    "multi_select" => false,
    "options" => [
      %{
        "label" => "Countdown",
        "description" =>
          "“Resets in 40 min”. Uses retry-after and updates every minute, so the modeline changes while you work.",
        "recommended" => false
      },
      %{
        "label" => "Clock time",
        "description" =>
          "“Resets 14:30”, from the provider’s reset timestamp in your time zone. It stays right if you leave Minga open, and it is the time the provider enforces.",
        "recommended" => true
      },
      %{
        "label" => "Both, clock first",
        "description" =>
          "“Resets 14:30 · 40 min”. The most precise, but the segment is wider and drops sooner in a narrow window.",
        "recommended" => false
      }
    ]
  }

  @long %{
    "header" => "Reset time",
    "prompt" =>
      "The provider’s 429 response for a plan limit carries three facts that can disagree: a reset timestamp, a retry-after window in seconds, and the plan’s name. Today the modeline only says rate limited, which hides all three. Before I change the segment, the retry code and the tasks drawer row, I need to know which fact you trust when they disagree, and whether the plan’s name belongs in the modeline at all or only in the tooltip and the drawer.",
    "multi_select" => false,
    "options" => [
      %{
        "label" => "Trust the reset timestamp",
        "description" =>
          "Show the clock time from the provider’s reset field in your time zone. If retry-after disagrees by more than five minutes, log it and keep the timestamp.",
        "recommended" => false
      },
      %{
        "label" => "Trust retry-after",
        "description" =>
          "Count down from the retry-after window, which is what the retry code already waits on, so the modeline and the actual retry can never drift apart.",
        "recommended" => false
      },
      %{
        "label" => "Show whichever is later",
        "description" =>
          "Compare both and show the later reset, so Minga never promises a time that turns out too early; the tooltip names which source won and why.",
        "recommended" => false
      },
      %{
        "label" => "Ask me each time",
        "description" =>
          "When the two facts disagree by more than five minutes, Minga stops and asks you, as it does now, and remembers nothing between sessions.",
        "recommended" => false
      }
    ]
  }

  @where %{
    "header" => "Where",
    "prompt" => "Where else should the limit show, besides the modeline? Choose any.",
    "multi_select" => true,
    "options" => [
      %{
        "label" =>
          "Keep the modeline segment short and move the full reset details into its tooltip",
        "description" =>
          "The segment says “Plan limit”; hovering it or SPC h m shows the plan, the reset time and the window.",
        "recommended" => true
      },
      %{
        "label" => "Tasks drawer row",
        "description" => "“Waiting · plan limit, resets 14:30” on the waiting task’s row.",
        "recommended" => false
      },
      %{
        "label" => "Desktop notification",
        "description" =>
          "Only while Minga is in the background and a task was waiting on the limit.",
        "recommended" => false
      }
    ]
  }

  @retry %{
    "header" => "Retry",
    "prompt" => "Should Minga retry on its own once the limit resets?",
    "multi_select" => false,
    "options" => [
      %{
        "label" => "Retry automatically",
        "description" => "The waiting task continues at the reset time without asking.",
        "recommended" => false
      },
      %{
        "label" => "Ask me first",
        "description" =>
          "The task stays Waiting and the row offers r Retry when the limit resets.",
        "recommended" => false
      }
    ]
  }

  @tests %{
    "header" => "Tests",
    "prompt" => "Add a test for the 429 classifier now, or leave it for the test task?",
    "multi_select" => false,
    "options" => [
      %{
        "label" => "Add it now",
        "description" => "One test in usage_limit_test.exs for the usage_limit_reached body.",
        "recommended" => false
      },
      %{
        "label" => "Leave it",
        "description" => "The “Add tests for the usage-limit classifier” task covers it.",
        "recommended" => false
      }
    ]
  }

  @spec questions(:single | :long) :: [map()]
  def questions(:single), do: [@single]
  def questions(:long), do: [@long, @where, @retry, @tests]

  @spec long_answer() :: String.t()
  def long_answer do
    "Clock time, but say “tomorrow 09:00” when the reset falls after midnight, because a bare 09:00 reads like this morning. If the provider sends no reset timestamp, fall back to the countdown rather than showing nothing. Round the countdown to whole minutes and stop updating it under a minute, so the modeline does not flicker. Put the exact timestamp with seconds in the tooltip for anyone who needs it."
  end

  @spec opts([map()]) :: keyword()
  def opts(questions) do
    [
      model_resolver_opts:
        ModelSelectionFixture.resolver_opts(display_name: "Offline clarification"),
      credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
      config: %MingaAgent.Config{tool_approval: :none},
      skip_api_key_env: true,
      max_retries: 0,
      llm_client: fn model, messages, opts -> respond(model, messages, opts, questions) end
    ]
  end

  @spec task_clock() :: MingaEditor.State.AgentConnection.task_clock()
  def task_clock, do: fn _sample -> 1_700_000_000_250 end

  @spec respond(LLMDB.Model.t(), [ReqLLM.Message.t()], keyword(), [map()]) ::
          {:ok, ReqLLM.StreamResponse.t()} | {:error, term()}
  defp respond(model, messages, opts, questions) do
    case Minga.Test.SessionCase.admit_mock_request!(messages, opts) do
      :ok ->
        case List.last(messages) do
          %{role: :user} ->
            stream(
              model,
              [
                StreamChunk.text(
                  "The 429 body carries both a reset time and a retry-after window. Before I change the modeline I need a decision on how to show it."
                ),
                StreamChunk.tool_call("ask_user", %{"questions" => questions}, %{
                  id: "reset-question"
                })
              ],
              :tool_use
            )

          %{role: :tool, tool_call_id: "reset-question"} ->
            stream(model, [StreamChunk.text("Thanks. I’ll continue.")], :stop)
        end

      {:error, _reason} = error ->
        error
    end
  end

  @spec stream(LLMDB.Model.t(), [StreamChunk.t()], atom()) :: {:ok, ReqLLM.StreamResponse.t()}
  defp stream(model, chunks, reason) do
    {:ok, handle} = MetadataHandle.start_link(fn -> %{usage: %{}, finish_reason: :stop} end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: chunks ++ [StreamChunk.meta(%{finish_reason: reason})],
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new()
     }}
  end
end
