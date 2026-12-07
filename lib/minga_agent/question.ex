defmodule MingaAgent.Question do
  @moduledoc "A bounded clarification request from a model tool call."

  @prompt_limit 4_096
  @header_limit 64
  @choice_limit 256
  @choice_count 8
  @question_count 4
  @answer_limit 4_096

  @type option :: %{label: String.t(), description: String.t(), recommended: boolean()}
  @type item :: %{
          header: String.t(),
          prompt: String.t(),
          multi_select: boolean(),
          options: [option()]
        }
  @type selection :: %{choices: [non_neg_integer()], text: String.t()}
  @type resolved_answer ::
          %{header: String.t(), status: :answered, choices: [String.t()], text: String.t()}
          | %{header: String.t(), status: :not_answered}
  @type t :: %__MODULE__{prompt: String.t(), choices: [String.t()], steps: [item()] | nil}
  @type response ::
          {:choice, non_neg_integer()}
          | {:text, String.t()}
          | {:answers, [selection() | nil]}
          | :cancel
  @type outcome :: {:answered, String.t() | [resolved_answer()]} | :cancelled | :declined

  @enforce_keys [:prompt, :choices]
  defstruct [:prompt, :choices, :steps]

  @doc "Validates a legacy question and its optional, ordered choice labels."
  @spec new(term(), term()) :: {:ok, t()} | {:error, :invalid_question}
  def new(prompt, choices) do
    if valid_text?(prompt, @prompt_limit) and valid_choices?(choices) do
      {:ok, %__MODULE__{prompt: prompt, choices: choices}}
    else
      {:error, :invalid_question}
    end
  end

  @doc "Validates the exact legacy or structured argument shape of an admitted model request."
  @spec from_arguments(term()) :: {:ok, t()} | {:error, :invalid_question}
  def from_arguments(%{"questions" => questions} = arguments)
      when map_size(arguments) == 1 and is_list(questions) and
             length(questions) in 1..@question_count do
    case collect(questions, &validate_item/1, :invalid_question) do
      {:ok, [first | _] = steps} ->
        {:ok,
         %__MODULE__{
           prompt: first.prompt,
           choices: Enum.map(first.options, & &1.label),
           steps: steps
         }}

      {:error, :invalid_question} = error ->
        error
    end
  end

  def from_arguments(%{"prompt" => prompt} = arguments)
      when map_size(arguments) == 1 or
             (map_size(arguments) == 2 and is_map_key(arguments, "choices")),
      do: new(prompt, Map.get(arguments, "choices", []))

  def from_arguments(_arguments), do: {:error, :invalid_question}

  @doc "Returns the displayed steps and options, with recommended options first."
  @spec items(t()) :: [item()]
  def items(%__MODULE__{steps: [_ | _] = steps}), do: steps

  def items(%__MODULE__{prompt: prompt, choices: choices}) do
    options = Enum.map(choices, &%{label: &1, description: "", recommended: false})
    [%{header: "Question", prompt: prompt, multi_select: false, options: options}]
  end

  @doc "Validates an answer against the exact displayed steps and resolves indices to labels."
  @spec resolve(t(), response()) :: {:ok, outcome()} | {:error, :invalid_answer}
  def resolve(%__MODULE__{steps: nil}, :cancel), do: {:ok, :cancelled}
  def resolve(%__MODULE__{}, :cancel), do: {:ok, :declined}

  def resolve(%__MODULE__{steps: nil}, {:text, answer}) do
    if valid_text?(answer, @answer_limit),
      do: {:ok, {:answered, answer}},
      else: {:error, :invalid_answer}
  end

  def resolve(%__MODULE__{steps: nil, choices: choices}, {:choice, index})
      when is_integer(index) and index >= 0 and index < @choice_count do
    case Enum.fetch(choices, index) do
      {:ok, label} -> {:ok, {:answered, label}}
      :error -> {:error, :invalid_answer}
    end
  end

  def resolve(
        %__MODULE__{steps: nil} = question,
        {:answers, [%{choices: [index], text: ""} = answer]}
      )
      when map_size(answer) == 2,
      do: resolve(question, {:choice, index})

  def resolve(
        %__MODULE__{steps: nil} = question,
        {:answers, [%{choices: [], text: text} = answer]}
      )
      when map_size(answer) == 2,
      do: resolve(question, {:text, text})

  def resolve(%__MODULE__{steps: [_ | _] = steps}, {:answers, answers})
      when is_list(answers) and length(steps) == length(answers) do
    unanswered? = length(steps) > 1

    case collect(
           Enum.zip(steps, answers),
           fn {step, answer} -> resolve_step(step, answer, unanswered?) end,
           :invalid_answer
         ) do
      {:ok, resolved} -> {:ok, {:answered, resolved}}
      {:error, :invalid_answer} = error -> error
    end
  end

  def resolve(%__MODULE__{}, _response), do: {:error, :invalid_answer}

  @spec validate_item(term()) :: {:ok, item()} | :error
  defp validate_item(%{"header" => header, "prompt" => prompt} = item) do
    multi_select = Map.get(item, "multi_select", false)
    options = Map.get(item, "options", [])

    if valid_line?(header, @header_limit) and valid_text?(prompt, @prompt_limit) and
         is_boolean(multi_select) and valid_option_count?(options) and
         map_size(Map.drop(item, ~w(header prompt multi_select options))) == 0 do
      case collect(options, &validate_option/1, :invalid_question) do
        {:ok, options} -> ordered_item(header, prompt, multi_select, options)
        {:error, :invalid_question} -> :error
      end
    else
      :error
    end
  end

  defp validate_item(_item), do: :error

  @spec validate_option(term()) :: {:ok, option()} | :error
  defp validate_option(%{"label" => label} = option) do
    description = Map.get(option, "description", "")
    recommended = Map.get(option, "recommended", false)

    if valid_line?(label, @choice_limit) and valid_optional_text?(description, @prompt_limit) and
         is_boolean(recommended) and
         map_size(Map.drop(option, ~w(label description recommended))) == 0 do
      {:ok, %{label: label, description: description, recommended: recommended}}
    else
      :error
    end
  end

  defp validate_option(_option), do: :error

  @spec valid_option_count?(term()) :: boolean()
  defp valid_option_count?(options) when is_list(options) and length(options) in 2..@choice_count,
    do: true

  defp valid_option_count?(_options), do: false

  @spec ordered_item(String.t(), String.t(), boolean(), [option()]) :: {:ok, item()} | :error
  defp ordered_item(header, prompt, multi_select, options) do
    {recommended, others} = Enum.split_with(options, & &1.recommended)
    labels = Enum.map(options, & &1.label)

    if (multi_select or length(recommended) <= 1) and Enum.uniq(labels) == labels do
      {:ok,
       %{
         header: header,
         prompt: prompt,
         multi_select: multi_select,
         options: recommended ++ others
       }}
    else
      :error
    end
  end

  @spec resolve_step(item(), term(), boolean()) :: {:ok, resolved_answer()} | :error
  defp resolve_step(%{header: header}, nil, true),
    do: {:ok, %{header: header, status: :not_answered}}

  defp resolve_step(step, %{choices: choices, text: text} = answer, _unanswered?)
       when map_size(answer) == 2 and is_list(choices) and length(choices) <= @choice_count do
    if valid_optional_text?(text, @answer_limit) and (choices != [] or text != "") and
         (step.multi_select or single_selection?(choices, text)) and
         valid_indices?(choices, length(step.options)) do
      options = step.options
      labels = Enum.map(Enum.sort(choices), fn index -> Enum.at(options, index).label end)
      {:ok, %{header: step.header, status: :answered, choices: labels, text: text}}
    else
      :error
    end
  end

  defp resolve_step(_step, _answer, _unanswered?), do: :error

  @spec single_selection?([non_neg_integer()], String.t()) :: boolean()
  defp single_selection?([_index], ""), do: true
  defp single_selection?([], text), do: text != ""
  defp single_selection?(_choices, _text), do: false

  @spec valid_indices?([term()], non_neg_integer()) :: boolean()
  defp valid_indices?(indices, count) do
    Enum.all?(indices, &(is_integer(&1) and &1 >= 0 and &1 < count)) and
      Enum.uniq(indices) == indices
  end

  @spec collect([term()], (term() -> {:ok, term()} | :error), atom()) ::
          {:ok, [term()]} | {:error, atom()}
  defp collect(values, validate, reason) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case validate.(value) do
        {:ok, validated} -> {:cont, {:ok, [validated | acc]}}
        :error -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      {:error, _reason} = error -> error
    end
  end

  @spec valid_choices?(term()) :: boolean()
  defp valid_choices?(choices) when is_list(choices) and length(choices) <= @choice_count do
    Enum.all?(choices, &valid_line?(&1, @choice_limit)) and Enum.uniq(choices) == choices
  end

  defp valid_choices?(_choices), do: false

  @spec valid_line?(term(), pos_integer()) :: boolean()
  defp valid_line?(text, limit),
    do: valid_text?(text, limit) and not String.match?(text, ~r/[\t\n\p{Zl}\p{Zp}]/u)

  @spec valid_optional_text?(term(), pos_integer()) :: boolean()
  defp valid_optional_text?("", _limit), do: true
  defp valid_optional_text?(text, limit), do: valid_text?(text, limit)

  @spec valid_text?(term(), pos_integer()) :: boolean()
  defp valid_text?(text, limit) when is_binary(text) and byte_size(text) <= limit do
    String.valid?(text) and String.trim(text) != "" and
      not String.match?(text, ~r/[\x{0}-\x{8}\x{B}-\x{1F}\x{7F}-\x{9F}]/u)
  end

  defp valid_text?(_text, _limit), do: false
end
