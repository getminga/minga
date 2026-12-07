defmodule MingaAgent.QuestionTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Question
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Tools.AskUser

  test "legacy answers keep the original scalar result with either response form" do
    assert {:ok, question} =
             Question.from_arguments(%{"prompt" => "Which output?", "choices" => ["A", "B"]})

    assert [%{header: "Question", prompt: "Which output?", multi_select: false, options: options}] =
             Question.items(question)

    assert Enum.map(options, & &1.label) == ["A", "B"]
    assert {:ok, {:answered, "B"}} = Question.resolve(question, {:choice, 1})

    assert {:ok, {:answered, "B"}} =
             Question.resolve(question, {:answers, [%{choices: [1], text: ""}]})

    assert {:ok, {:answered, "Café\noutput"}} =
             Question.resolve(question, {:text, "Café\noutput"})

    assert {:ok, {:answered, "Café\noutput"}} =
             Question.resolve(question, {:answers, [%{choices: [], text: "Café\noutput"}]})

    assert {:ok, :cancelled} = Question.resolve(question, :cancel)
    assert {:error, :invalid_answer} = Question.resolve(question, {:answers, [nil]})

    assert {:error, :invalid_answer} =
             Question.resolve(question, {:answers, [%{choices: [1], text: "Other"}]})
  end

  test "recommendations move first without reordering either group, and submitted indices resolve in displayed order" do
    arguments = %{
      "questions" => [
        item(%{
          "multi_select" => true,
          "options" => [
            %{"label" => "A", "description" => "A long explanation.\nSecond line."},
            %{"label" => "B", "recommended" => true},
            %{"label" => "C"},
            %{"label" => "D", "recommended" => true}
          ]
        })
      ]
    }

    assert {:ok, question} = Question.from_arguments(arguments)
    assert [%{multi_select: true, options: options}] = Question.items(question)

    assert Enum.map(options, &{&1.label, &1.recommended, &1.description}) == [
             {"B", true, ""},
             {"D", true, ""},
             {"A", false, "A long explanation.\nSecond line."},
             {"C", false, ""}
           ]

    assert {:ok,
            {:answered,
             [%{header: "Output", status: :answered, choices: ["B", "A"], text: "And logs"}]}} =
             Question.resolve(question, {:answers, [%{choices: [2, 0], text: "And logs"}]})
  end

  test "multiple steps preserve unanswered entries, including an entirely unanswered submission" do
    assert {:ok, question} =
             Question.from_arguments(%{
               "questions" => [
                 item(%{
                   "options" => [%{"label" => "A"}, %{"label" => "B", "recommended" => true}]
                 }),
                 item(%{"header" => "Format"}),
                 item(%{"header" => "Notes"})
               ]
             })

    assert {:ok,
            {:answered,
             [
               %{header: "Output", status: :answered, choices: ["B"], text: ""},
               %{header: "Format", status: :not_answered},
               %{header: "Notes", status: :answered, choices: [], text: "No changes"}
             ]}} =
             Question.resolve(
               question,
               {:answers, [%{choices: [0], text: ""}, nil, %{choices: [], text: "No changes"}]}
             )

    assert {:ok,
            {:answered,
             [
               %{header: "Output", status: :not_answered},
               %{header: "Format", status: :not_answered},
               %{header: "Notes", status: :not_answered}
             ]}} = Question.resolve(question, {:answers, [nil, nil, nil]})

    assert {:ok, :declined} = Question.resolve(question, :cancel)
    assert {:error, :invalid_answer} = Question.resolve(question, {:answers, [nil, nil]})
    assert {:error, :invalid_answer} = Question.resolve(question, {:choice, 0})
    assert {:error, :invalid_answer} = Question.resolve(question, {:text, "Other"})
  end

  test "invalid answers cannot silently claim a displayed option or skip a single question" do
    assert {:ok, multi} =
             Question.from_arguments(%{
               "questions" => [
                 item(%{
                   "multi_select" => true,
                   "options" => [%{"label" => "A"}, %{"label" => "B"}]
                 })
               ]
             })

    assert {:ok, single} =
             Question.from_arguments(%{
               "questions" => [item(%{"options" => [%{"label" => "A"}, %{"label" => "B"}]})]
             })

    for answer <- [
          nil,
          %{choices: [], text: ""},
          %{choices: [], text: "  "},
          %{choices: [0, 0], text: ""},
          %{choices: [-1], text: ""},
          %{choices: [2], text: ""},
          %{choices: [0.0], text: ""},
          %{choices: [0], text: <<255>>},
          %{choices: [], text: "\0"},
          %{choices: [], text: String.duplicate("á", 2049)},
          %{choices: [0], text: "", extra: true}
        ] do
      assert {:error, :invalid_answer} = Question.resolve(multi, {:answers, [answer]})
      assert {:error, :invalid_answer} = Question.resolve(single, {:answers, [answer]})
    end

    assert {:error, :invalid_answer} =
             Question.resolve(single, {:answers, [%{choices: [0, 1], text: ""}]})

    assert {:error, :invalid_answer} =
             Question.resolve(single, {:answers, [%{choices: [0], text: "Other"}]})
  end

  test "malformed or oversized questions are refused before display" do
    for arguments <- [
          %{},
          %{"questions" => []},
          %{"questions" => List.duplicate(item(), 5)},
          %{"questions" => [item()], "prompt" => "Mixed"},
          %{"questions" => [item()], "choices" => []},
          %{"prompt" => "Extra", "extra" => true},
          %{"questions" => [Map.delete(item(), "header")]},
          %{"questions" => [item(%{"header" => "line\nbreak"})]},
          %{"questions" => [item(%{"prompt" => "\0"})]},
          %{"questions" => [item(%{"multi_select" => "true"})]},
          %{"questions" => [item(%{"extra" => true})]},
          %{"questions" => [Map.delete(item(), "options")]},
          %{"questions" => [item(%{"options" => []})]},
          %{"questions" => [item(%{"options" => [%{"label" => "Only"}]})]},
          %{"questions" => [item(%{"options" => [%{"label" => "A", "description" => <<255>>}]})]},
          %{"questions" => [item(%{"options" => [%{"label" => "A", "recommended" => "yes"}]})]},
          %{"questions" => [item(%{"options" => [%{"label" => "A\nB"}]})]},
          %{"questions" => [item(%{"options" => [%{"label" => String.duplicate("á", 129)}]})]},
          %{
            "questions" => [
              item(%{"options" => Enum.map(1..9, &%{"label" => Integer.to_string(&1)})})
            ]
          },
          %{
            "questions" => [
              item(%{
                "options" => [%{"label" => "A"}, %{"label" => "A", "description" => "Different"}]
              })
            ]
          },
          %{
            "questions" => [
              item(%{
                "options" => [
                  %{"label" => "A", "recommended" => true},
                  %{"label" => "B", "recommended" => true}
                ]
              })
            ]
          }
        ] do
      assert {:error, :invalid_question} = Question.from_arguments(arguments), inspect(arguments)
    end
  end

  test "structured questions accept two through eight options, reserving the last digit for typing" do
    for count <- 2..8 do
      options = Enum.map(1..count, &%{"label" => Integer.to_string(&1)})
      arguments = %{"questions" => [item(%{"options" => options})]}
      assert {:ok, ^arguments} = Spec.validate_arguments(AskUser.spec(), arguments)
      assert {:ok, question} = Question.from_arguments(arguments)
      assert [%{options: displayed}] = Question.items(question)
      assert length(displayed) == count
    end
  end

  test "the advertised tool accepts both argument shapes; the domain rejects ambiguous requests" do
    spec = AskUser.spec()

    for arguments <- [
          %{"prompt" => "Which output?"},
          %{"prompt" => "Which output?", "choices" => ["A"]},
          %{"questions" => [item()]},
          %{
            "questions" => [
              item(%{
                "multi_select" => true,
                "options" => [
                  %{"label" => "A", "description" => "", "recommended" => true},
                  %{"label" => "B"}
                ]
              })
            ]
          }
        ] do
      assert {:ok, ^arguments} = Spec.validate_arguments(spec, arguments)
      assert {:ok, _question} = Question.from_arguments(arguments)
    end

    for arguments <- [
          %{"choices" => ["A", "B"]},
          %{"questions" => [item()], "prompt" => "Mixed"},
          %{"questions" => [item()], "choices" => []},
          %{}
        ] do
      assert {:ok, ^arguments} = Spec.validate_arguments(spec, arguments)
      assert {:error, :invalid_question} = Question.from_arguments(arguments)
    end

    for arguments <- [
          %{"questions" => []},
          %{"questions" => [Map.delete(item(), "options")]},
          %{"questions" => [item(%{"options" => []})]},
          %{"questions" => [item(%{"options" => [%{"label" => "Only"}]})]},
          %{"questions" => [%{"prompt" => "No header"}]},
          %{"questions" => [item(%{"options" => ["A"]})]}
        ] do
      assert {:error, _reason} = Spec.validate_arguments(spec, arguments)
    end
  end

  defp item(overrides \\ %{}),
    do:
      Map.merge(
        %{
          "header" => "Output",
          "prompt" => "Which output?",
          "options" => [%{"label" => "A"}, %{"label" => "B"}]
        },
        overrides
      )
end
