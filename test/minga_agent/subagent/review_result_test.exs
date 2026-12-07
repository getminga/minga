defmodule MingaAgent.Subagent.ReviewResultTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Subagent.ReviewResult

  test "a bare or fenced JSON verdict is returned as canonical JSON" do
    bare =
      ~s({"overall_correctness": "correct", "explanation": "No bugs found.", "confidence": 0.9, "extra": 1})

    assert {:ok, json} = ReviewResult.parse(bare)

    assert JSON.decode!(json) == %{
             "overall_correctness" => "correct",
             "explanation" => "No bugs found.",
             "confidence" => 0.9
           }

    fenced = """
    Here is my verdict.

    ```json
    {"overall_correctness": "incorrect", "explanation": "It crashes. It loses data.", "confidence": 1, "findings": [{"title": "Guard nil", "body": "A nil input crashes.", "priority": "P0"}, {"title": "Fix count", "body": "Off by one.", "priority": 3}]}
    ```
    """

    assert {:ok, json} = ReviewResult.parse(fenced)

    assert %{"findings" => [%{"priority" => "P0"}, %{"priority" => "P3"}]} = JSON.decode!(json)
  end

  test "an answer that does not match the schema says what is wrong" do
    assert {:error, "the answer is not a JSON object"} = ReviewResult.parse("Looks good.")

    assert {:error, "`overall_correctness` is missing or invalid"} =
             ReviewResult.parse(
               ~s({"overall_correctness": "maybe", "explanation": "Hm.", "confidence": 0.5})
             )

    assert {:error, "`explanation` is missing or invalid"} =
             ReviewResult.parse(
               ~s({"overall_correctness": "correct", "explanation": "One. Two. Three. Four.", "confidence": 0.5})
             )

    assert {:error, "`confidence` is missing or invalid"} =
             ReviewResult.parse(
               ~s({"overall_correctness": "correct", "explanation": "Fine.", "confidence": 2})
             )

    assert {:error, "finding 1 needs a title, a body and a priority from P0 to P3"} =
             ReviewResult.parse(
               ~s({"overall_correctness": "incorrect", "explanation": "Bad.", "confidence": 0.5, "findings": [{"title": "x", "body": "y", "priority": "P4"}]})
             )
  end
end
