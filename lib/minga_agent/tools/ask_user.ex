defmodule MingaAgent.Tools.AskUser do
  @moduledoc "Pauses a native turn for a clarification without granting tool permissions."

  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Spec

  @doc "Declares the clarification tool. Only an admitted Session invocation can ask."
  @spec spec() :: Spec.t()
  def spec do
    Spec.new!(
      name: "ask_user",
      description:
        "Ask the user one or more clarification questions. Prefer questions with short headers, " <>
          "full prompts, and optional options with descriptions. For single-choice questions mark " <>
          "at most one option recommended; for multi-select questions mark any recommended options. " <>
          "The user can also type an answer, leave a step unanswered, or decline. " <>
          "Use either questions or the legacy prompt and choices, never both.",
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "prompt" => %{"type" => "string", "minLength" => 1, "maxLength" => 4_096},
          "choices" => %{
            "type" => "array",
            "maxItems" => 8,
            "uniqueItems" => true,
            "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 256}
          },
          "questions" => %{
            "type" => "array",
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
              "required" => ["header", "prompt"],
              "additionalProperties" => false
            }
          }
        },
        "oneOf" => [
          %{"required" => ["prompt"], "not" => %{"required" => ["questions"]}},
          %{
            "required" => ["questions"],
            "not" => %{"anyOf" => [%{"required" => ["prompt"]}, %{"required" => ["choices"]}]}
          }
        ],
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
  defp request(%Context{session_invocation: {session, invocation}}) do
    case GenServer.call(session, {:question_invocation, invocation}, :infinity) do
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
end
