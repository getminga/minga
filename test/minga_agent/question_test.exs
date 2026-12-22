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
    for {arguments, reason} <- [
          {%{}, "Provide either questions or legacy prompt"},
          {%{"questions" => []}, "questions must contain 1 to 4 entries"},
          {%{"questions" => List.duplicate(item(), 5)}, "questions must contain 1 to 4 entries"},
          {%{"questions" => [item()], "prompt" => "Mixed"}, "not both"},
          {%{"questions" => [item()], "choices" => []}, "not both"},
          {%{"prompt" => "Extra", "extra" => true}, "without extra fields"},
          {%{"questions" => [Map.delete(item(), "header")]},
           "requires header, prompt and options"},
          {%{"questions" => [item(%{"header" => "line\nbreak"})]},
           "header must not contain newlines or tabs"},
          {%{"questions" => [item(%{"header" => "line\tbreak"})]},
           "header must not contain newlines or tabs"},
          {%{"questions" => [item(%{"prompt" => "\0"})]},
           "prompt must not contain control characters"},
          {%{"questions" => [item(%{"multi_select" => "true"})]},
           "multi_select must be a boolean"},
          {%{"questions" => [item(%{"extra" => true})]}, "Unknown field in question"},
          {%{"questions" => [Map.delete(item(), "options")]},
           "requires header, prompt and options"},
          {%{"questions" => [item(%{"options" => []})]}, "options must contain 2 to 8 entries"},
          {%{"questions" => [item(%{"options" => [%{"label" => "Only"}]})]},
           "options must contain 2 to 8 entries"},
          {with_option(%{"label" => "A", "description" => <<255>>}),
           "description must be valid UTF-8"},
          {with_option(%{"label" => "A", "description" => " \t\n"}),
           "description must not be empty or whitespace-only"},
          {with_option(%{"label" => "A", "description" => "\0"}),
           "description must not contain control characters"},
          {with_option(%{"label" => "A", "recommended" => "yes"}),
           "recommended must be a boolean"},
          {with_option(%{"label" => "A\nB"}), "label must not contain newlines or tabs"},
          {with_option(%{"label" => "A\tB"}), "label must not contain newlines or tabs"},
          {with_option(%{"label" => String.duplicate("á", 129)}),
           "label must be at most 256 bytes"},
          {%{
             "questions" => [
               item(%{"options" => Enum.map(1..9, &%{"label" => Integer.to_string(&1)})})
             ]
           }, "options must contain 2 to 8 entries"},
          {with_option(%{"label" => "B"}), "duplicate labels"},
          {%{
             "questions" => [
               item(%{
                 "options" => [
                   %{"label" => "A", "recommended" => true},
                   %{"label" => "B", "recommended" => true}
                 ]
               })
             ]
           }, "at most one recommended option"},
          {%{"prompt" => "Legacy", "choices" => ["A", "A"]}, "duplicate labels"},
          {%{"prompt" => "Legacy", "choices" => ["A\tB"]},
           "choice label must not contain newlines or tabs"},
          {%{"prompt" => "Legacy", "choices" => Enum.map(1..9, &Integer.to_string/1)},
           "choices must contain 0 to 8 entries"}
        ] do
      assert {:error, message} = Question.from_arguments(arguments)
      assert message =~ reason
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
      assert {:error, reason} = Question.from_arguments(arguments)
      assert is_binary(reason)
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

  test "validate/1 validates both Question structs and raw argument maps" do
    assert {:ok, legacy} =
             Question.validate(%Question{prompt: "Legacy?", choices: ["A", "B"]})

    assert legacy == %Question{prompt: "Legacy?", choices: ["A", "B"], steps: nil}

    valid_step = %{
      header: "Mode",
      prompt: "Pick mode",
      multi_select: false,
      options: [
        %{label: "Slow", description: "", recommended: false},
        %{label: "Fast", description: "Recommended", recommended: true}
      ]
    }

    assert {:ok, structured} =
             Question.validate(%Question{
               prompt: "Pick mode",
               choices: ["Slow", "Fast"],
               steps: [valid_step]
             })

    assert structured.choices == ["Fast", "Slow"]
    assert Enum.map(hd(structured.steps).options, & &1.label) == ["Fast", "Slow"]

    assert {:ok, _from_map} =
             Question.validate(%{"prompt" => "From map?", "choices" => ["One", "Two"]})

    for {bad, expected} <- [
          {%Question{prompt: "", choices: []}, "prompt must not be empty"},
          {%Question{prompt: "Bad choices", choices: ["A" | :bad]},
           "choices must contain 0 to 8 entries"},
          {%Question{prompt: "Bad steps", choices: [], steps: [valid_step | :bad]},
           "questions must contain 1 to 4 entries"},
          {%Question{
             prompt: "Pick mode",
             choices: ["Fast", "Slow"],
             steps: [%{valid_step | options: [hd(valid_step.options) | :bad]}]
           }, "options must contain 2 to 8 entries"},
          {%Question{prompt: "Dup", choices: ["A", "A"]}, "duplicate labels"},
          {%Question{prompt: "Ctrl\0", choices: []}, "control characters"},
          {%Question{prompt: "NL", choices: ["A\nB"]}, "newlines or tabs"},
          {%Question{prompt: "Many", choices: Enum.map(1..9, &Integer.to_string/1)},
           "choices must contain 0 to 8 entries"},
          {%Question{prompt: "Empty", choices: [], steps: []},
           "questions must contain 1 to 4 entries"},
          {%Question{prompt: "Too many", choices: [], steps: List.duplicate(valid_step, 5)},
           "questions must contain 1 to 4 entries"},
          {%Question{prompt: "Miss", choices: [], steps: [Map.delete(valid_step, :header)]},
           "requires header, prompt, multi_select and options"},
          {%Question{prompt: "Extra", choices: [], steps: [Map.put(valid_step, :extra, true)]},
           "Unknown field in question"},
          {%Question{
             prompt: "Pick mode",
             choices: ["Only"],
             steps: [%{valid_step | options: [hd(valid_step.options)]}]
           }, "options must contain 2 to 8 entries"},
          {%Question{
             prompt: "Pick mode",
             choices: Enum.map(1..9, &Integer.to_string/1),
             steps: [
               %{
                 valid_step
                 | options:
                     Enum.map(
                       1..9,
                       &%{label: Integer.to_string(&1), description: "", recommended: false}
                     )
               }
             ]
           }, "options must contain 2 to 8 entries"},
          {%Question{
             prompt: "Pick mode",
             choices: ["A", "A"],
             steps: [
               %{
                 valid_step
                 | options: [
                     %{label: "A", description: "", recommended: false},
                     %{label: "A", description: "", recommended: false}
                   ]
               }
             ]
           }, "duplicate labels"},
          {%Question{
             prompt: "Pick mode",
             choices: ["A", "B"],
             steps: [
               %{
                 valid_step
                 | options: [
                     %{label: "A", description: "", recommended: true},
                     %{label: "B", description: "", recommended: true}
                   ]
               }
             ]
           }, "at most one recommended option"},
          {%Question{
             prompt: "Pick mode",
             choices: ["A", "B"],
             steps: [
               %{
                 valid_step
                 | options: [
                     %{label: "A", description: " \n ", recommended: false},
                     %{label: "B", description: "", recommended: false}
                   ]
               }
             ]
           }, "description must not be empty"},
          {%Question{
             prompt: "Wrong prompt",
             choices: ["Fast", "Slow"],
             steps: [valid_step]
           }, "prompt must match"},
          {%Question{
             prompt: "Pick mode",
             choices: ["Other", "Slow"],
             steps: [valid_step]
           }, "choices must match"},
          {URI.parse("https://example.com"), "MingaAgent.Question struct or argument map"}
        ] do
      assert {:error, reason} = Question.validate(bad)
      assert reason =~ expected
    end

    for bad_map <- [
          %{"prompt" => "Bad map choices", "choices" => ["A" | :bad]},
          %{"questions" => [item() | :bad]},
          %{"questions" => [item(%{"options" => [%{"label" => "A"} | :bad]})]}
        ] do
      assert {:error, reason} = Question.validate(bad_map)
      assert reason =~ "entries"
    end

    {:ok, structured_q} = Question.from_arguments(%{"questions" => [item()]})

    assert {:error, :invalid_answer} =
             Question.resolve(structured_q, {:answers, [%{choices: [0 | :bad], text: ""}]})

    assert {:error, :invalid_answer} =
             Question.resolve(structured_q, {:answers, [%{choices: [0], text: ""} | :bad]})
  end

  defp with_option(option),
    do: %{"questions" => [item(%{"options" => [option, %{"label" => "B"}]})]}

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
