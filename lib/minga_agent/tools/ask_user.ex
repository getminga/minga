defmodule MingaAgent.Tools.AskUser do
  @moduledoc "Pauses a native turn for a clarification without granting tool permissions."

  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Invocation
  alias MingaAgent.Tool.Spec

  @doc "Declares the clarification tool. Only an admitted Session invocation can ask."
  @spec spec() :: Spec.t()
  def spec do
    Spec.new!(
      name: "ask_user",
      description:
        "Ask the user one or more clarification questions. Use questions with short headers, " <>
          "full prompts, and two to eight options with optional descriptions (the ninth numbered row " <>
          "is reserved for a typed answer). For single-choice questions mark at most one option " <>
          "recommended; for multi-select questions mark any recommended options. " <>
          "Use either questions or the legacy prompt and optional choices, never both. " <>
          "The user can also type an answer, leave a step unanswered, or decline.",
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "prompt" => %{
            "type" => "string",
            "description" => "Legacy single question; omit when using questions.",
            "minLength" => 1,
            "maxLength" => 4_096
          },
          "choices" => %{
            "type" => "array",
            "description" => "Optional legacy choice labels; omit when using questions.",
            "maxItems" => 8,
            "uniqueItems" => true,
            "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 256}
          },
          "questions" => %{
            "type" => "array",
            "description" => "Structured questions; omit prompt and choices when using these.",
            "minItems" => 1,
            "maxItems" => 4,
            "items" => %{
              "type" => "object",
              "properties" => %{
                "header" => %{"type" => "string", "minLength" => 1, "maxLength" => 64},
                "prompt" => %{"type" => "string", "minLength" => 1, "maxLength" => 4_096},
                "multi_select" => %{"type" => "boolean"},
                "options" => %{
                  "type" => "array",
                  "minItems" => 2,
                  "maxItems" => 8,
                  "items" => %{
                    "type" => "object",
                    "properties" => %{
                      "label" => %{"type" => "string", "minLength" => 1, "maxLength" => 256},
                      "description" => %{"type" => "string", "maxLength" => 4_096},
                      "recommended" => %{"type" => "boolean"}
                    },
                    "required" => ["label"],
                    "additionalProperties" => false
                  }
                }
              },
              "required" => ["header", "prompt", "options"],
              "additionalProperties" => false
            }
          }
        },
        "additionalProperties" => false
      },
      source: :builtin,
      category: :agent,
      approval_level: :auto,
      capabilities: [],
      context_requirements: [:tool_context],
      build: fn context -> fn _arguments -> request(context) end end
    )
  end

  @spec request(Context.t()) :: {:ok, String.t()} | {:error, term()}
  defp request(%Context{session_invocation: {session, invocation}, metadata: metadata}) do
    case await_question(session, invocation, Map.get(metadata, :tool_wait_signal)) do
      {:ok, {:answered, answers}} when is_list(answers) ->
        {:ok, JSON.encode!(%{status: "answered", answers: answers})}

      {:ok, {:answered, answer}} ->
        {:ok, JSON.encode!(%{status: "answered", answer: answer})}

      {:ok, :declined} ->
        {:ok, JSON.encode!(%{status: "declined"})}

      {:ok, :cancelled} ->
        {:ok, JSON.encode!(%{status: "cancelled"})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp request(_context), do: {:error, :session_invocation_required}

  @typep wait_signal :: (:paused | :resumed -> term()) | nil

  @spec await_question(GenServer.server(), Invocation.t(), wait_signal()) :: term()
  defp await_question(session, invocation, signal) do
    token = make_ref()
    request = :gen_server.send_request(session, {:question_invocation, invocation, token})

    receive do
      {:question_parked, ^token} ->
        signal_wait(signal, :paused)

        try do
          question_reply(:gen_server.receive_response(request, :infinity))
        after
          signal_wait(signal, :resumed)
        end

      # Before park the only other messages we accept belong to this OTP request.
      {[:alias | ^request], _reply} = message ->
        question_reply(:gen_server.check_response(message, request))

      {:DOWN, ^request, :process, _session, _reason} = message ->
        question_reply(:gen_server.check_response(message, request))
    end
  end

  @spec question_reply({:reply, term()} | {:error, {term(), term()}}) :: term()
  defp question_reply({:reply, reply}), do: reply
  defp question_reply({:error, {reason, _session}}), do: exit(reason)

  @spec signal_wait(wait_signal(), :paused | :resumed) :: term()
  defp signal_wait(nil, _phase), do: :ok
  defp signal_wait(signal, phase), do: signal.(phase)
end
