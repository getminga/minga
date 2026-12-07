defmodule MingaAgent.Subagent.ReviewResult do
  @moduledoc """
  The result a `reviewer` child must return, and its validation.

  The reviewer's final answer is one JSON object, bare or in a fenced `json` block:

  - `overall_correctness`: `"correct"` (no bugs or blockers) or `"incorrect"`.
  - `explanation`: a plain-text verdict of one to three sentences.
  - `confidence`: a number from 0 to 1.
  - `findings` (optional): a list of `{title, body, priority}`, where `priority` is `"P0"` to `"P3"`.

  A valid result is returned as canonical JSON with only these fields. Every function is pure.
  """

  @priorities ~w(P0 P1 P2 P3)

  @doc "Returns the instructions that tell a reviewer how to answer."
  @spec instructions() :: String.t()
  def instructions do
    """
    ## Result

    Your final answer must be only this JSON object, with no other text:

    {"overall_correctness": "correct" or "incorrect", "explanation": "one to three sentences", "confidence": 0.0 to 1.0, "findings": [{"title": "imperative, at most 80 characters", "body": "one paragraph: the bug, its trigger and its impact", "priority": "P0" to "P3"}]}

    `correct` means the change has no bugs or blockers. `findings` is optional. P0 blocks release, P1 should be fixed next, P2 eventually, P3 is nice to have.
    """
    |> String.trim()
  end

  @doc "Parses and validates a reviewer's final answer."
  @spec parse(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def parse(text) when is_binary(text) do
    with {:ok, decoded} <- decode(text),
         {:ok, verdict} <- field(decoded, "overall_correctness", &verdict/1),
         {:ok, explanation} <- field(decoded, "explanation", &explanation/1),
         {:ok, confidence} <- field(decoded, "confidence", &confidence/1),
         {:ok, findings} <- findings(Map.get(decoded, "findings")) do
      result =
        %{
          "overall_correctness" => verdict,
          "explanation" => explanation,
          "confidence" => confidence
        }
        |> put_findings(findings)

      {:ok, JSON.encode!(result)}
    end
  end

  @spec decode(String.t()) :: {:ok, map()} | {:error, String.t()}
  defp decode(text) do
    candidate =
      case Regex.scan(~r/```(?:json)?\s*\n(.*?)```/s, text) do
        [] -> String.trim(text)
        blocks -> blocks |> List.last() |> Enum.at(1) |> String.trim()
      end

    case JSON.decode(candidate) do
      {:ok, %{} = decoded} -> {:ok, decoded}
      {:ok, _other} -> {:error, "the answer is JSON but not an object"}
      {:error, _reason} -> {:error, "the answer is not a JSON object"}
    end
  end

  @spec field(map(), String.t(), (term() -> {:ok, term()} | :error)) ::
          {:ok, term()} | {:error, String.t()}
  defp field(decoded, name, check) do
    with {:ok, value} <- Map.fetch(decoded, name),
         {:ok, valid} <- check.(value) do
      {:ok, valid}
    else
      :error -> {:error, "`#{name}` is missing or invalid"}
    end
  end

  @spec verdict(term()) :: {:ok, String.t()} | :error
  defp verdict(value) when value in ["correct", "incorrect"], do: {:ok, value}
  defp verdict(_value), do: :error

  @spec explanation(term()) :: {:ok, String.t()} | :error
  defp explanation(value) when is_binary(value) do
    trimmed = String.trim(value)
    sentences = trimmed |> String.split(~r/(?<=[.!?])\s+/, trim: true) |> length()
    if trimmed != "" and sentences <= 3, do: {:ok, trimmed}, else: :error
  end

  defp explanation(_value), do: :error

  @spec confidence(term()) :: {:ok, number()} | :error
  defp confidence(value) when is_number(value) and value >= 0 and value <= 1, do: {:ok, value}
  defp confidence(_value), do: :error

  @spec findings(term()) :: {:ok, [map()] | nil} | {:error, String.t()}
  defp findings(nil), do: {:ok, nil}

  defp findings(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {finding, index}, {:ok, acc} ->
      case finding(finding) do
        {:ok, valid} ->
          {:cont, {:ok, [valid | acc]}}

        :error ->
          {:halt,
           {:error, "finding #{index + 1} needs a title, a body and a priority from P0 to P3"}}
      end
    end)
    |> case do
      {:ok, valid} -> {:ok, Enum.reverse(valid)}
      error -> error
    end
  end

  defp findings(_other), do: {:error, "`findings` must be a list"}

  @spec finding(term()) :: {:ok, map()} | :error
  defp finding(%{"title" => title, "body" => body, "priority" => priority})
       when is_binary(title) and is_binary(body) do
    case {String.trim(title), String.trim(body), priority(priority)} do
      {"", _body, _priority} ->
        :error

      {_title, "", _priority} ->
        :error

      {_title, _body, :error} ->
        :error

      {title, body, {:ok, priority}} ->
        {:ok, %{"title" => title, "body" => body, "priority" => priority}}
    end
  end

  defp finding(_other), do: :error

  @spec priority(term()) :: {:ok, String.t()} | :error
  defp priority(value) when value in @priorities, do: {:ok, value}
  defp priority(value) when value in [0, 1, 2, 3], do: {:ok, "P#{value}"}
  defp priority(_value), do: :error

  @spec put_findings(map(), [map()] | nil) :: map()
  defp put_findings(result, nil), do: result
  defp put_findings(result, findings), do: Map.put(result, "findings", findings)
end
