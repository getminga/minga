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
  @spec new(term(), term()) :: {:ok, t()} | {:error, String.t()}
  def new(prompt, choices) do
    with :ok <- validate_text(prompt, "prompt", @prompt_limit),
         :ok <- validate_count(choices, "choices", 0, @choice_count),
         {:ok, choices} <- collect(choices, &validate_label/1),
         :ok <- unique_labels(choices) do
      {:ok, %__MODULE__{prompt: prompt, choices: choices}}
    end
  end

  @doc "Validates the exact legacy or structured argument shape of an admitted model request."
  @spec from_arguments(term()) :: {:ok, t()} | {:error, String.t()}
  def from_arguments(%{"questions" => questions} = arguments) when map_size(arguments) == 1 do
    with :ok <- validate_count(questions, "questions", 1, @question_count),
         {:ok, [first | _] = steps} <- collect(questions, &validate_item/1) do
      {:ok,
       %__MODULE__{
         prompt: first.prompt,
         choices: Enum.map(first.options, & &1.label),
         steps: steps
       }}
    end
  end

  def from_arguments(%{"prompt" => prompt} = arguments)
      when map_size(arguments) == 1 or
             (map_size(arguments) == 2 and is_map_key(arguments, "choices")),
      do: new(prompt, Map.get(arguments, "choices", []))

  def from_arguments(%{"questions" => _} = arguments)
      when is_map_key(arguments, "prompt") or is_map_key(arguments, "choices"),
      do: {:error, "Use either questions or legacy prompt and choices, not both"}

  def from_arguments(_arguments),
    do:
      {:error,
       "Provide either questions or legacy prompt with optional choices, without extra fields"}

  @doc "Validates either a `MingaAgent.Question` struct or a raw argument map, returning canonical ordering."
  @spec validate(term()) :: {:ok, t()} | {:error, String.t()}
  def validate(%__MODULE__{prompt: prompt, choices: choices, steps: nil}),
    do: new(prompt, choices)

  def validate(%__MODULE__{prompt: prompt, choices: choices, steps: steps}) do
    with :ok <- validate_count(steps, "questions", 1, @question_count),
         {:ok, [first | _] = validated_steps} <- collect(steps, &validate_struct_item/1),
         [raw_first | _] <- steps,
         :ok <- validate_struct_summary(prompt, choices, first, raw_first) do
      {:ok,
       %__MODULE__{
         prompt: first.prompt,
         choices: Enum.map(first.options, & &1.label),
         steps: validated_steps
       }}
    end
  end

  def validate(arguments) when is_map(arguments) and not is_struct(arguments),
    do: from_arguments(arguments)

  def validate(_other),
    do: {:error, "Question must be a MingaAgent.Question struct or argument map"}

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

  def resolve(%__MODULE__{steps: [_ | _] = steps}, {:answers, answers}) when is_list(answers) do
    if same_length?(steps, answers),
      do: resolve_steps(steps, answers),
      else: {:error, :invalid_answer}
  end

  def resolve(%__MODULE__{}, _response), do: {:error, :invalid_answer}

  @spec resolve_steps([item()], [selection() | nil]) ::
          {:ok, outcome()} | {:error, :invalid_answer}
  defp resolve_steps(steps, answers) do
    unanswered? = match?([_, _ | _], steps)

    case collect(
           Enum.zip(steps, answers),
           fn {step, answer} -> resolve_step(step, answer, unanswered?) end
         ) do
      {:ok, resolved} -> {:ok, {:answered, resolved}}
      {:error, :invalid_answer} = error -> error
    end
  end

  @spec validate_item(term()) :: {:ok, item()} | {:error, String.t()}
  defp validate_item(%{"header" => header, "prompt" => prompt, "options" => options} = item) do
    multi_select = Map.get(item, "multi_select", false)

    with :ok <- validate_fields(item, ~w(header prompt multi_select options), "question"),
         :ok <- validate_text(header, "header", @header_limit, :line),
         :ok <- validate_text(prompt, "prompt", @prompt_limit),
         :ok <- validate_boolean(multi_select, "multi_select"),
         :ok <- validate_count(options, "options", 2, @choice_count),
         {:ok, options} <- collect(options, &validate_option/1),
         :ok <- unique_labels(Enum.map(options, & &1.label)) do
      ordered_item(header, prompt, multi_select, options)
    end
  end

  defp validate_item(_item), do: {:error, "Each question requires header, prompt and options"}

  @spec validate_option(term()) :: {:ok, option()} | {:error, String.t()}
  defp validate_option(%{"label" => label} = option) do
    description = Map.get(option, "description", "")
    recommended = Map.get(option, "recommended", false)

    with :ok <- validate_fields(option, ~w(label description recommended), "option"),
         :ok <- validate_text(label, "label", @choice_limit, :line),
         :ok <- validate_description(description),
         :ok <- validate_boolean(recommended, "recommended") do
      {:ok, %{label: label, description: description, recommended: recommended}}
    end
  end

  defp validate_option(_option), do: {:error, "Each option requires a label"}

  @spec validate_struct_item(term()) :: {:ok, item()} | {:error, String.t()}
  defp validate_struct_item(
         %{header: header, prompt: prompt, multi_select: multi_select, options: options} = item
       ) do
    with :ok <- validate_fields(item, [:header, :prompt, :multi_select, :options], "question"),
         :ok <- validate_text(header, "header", @header_limit, :line),
         :ok <- validate_text(prompt, "prompt", @prompt_limit),
         :ok <- validate_boolean(multi_select, "multi_select"),
         :ok <- validate_count(options, "options", 2, @choice_count),
         {:ok, options} <- collect(options, &validate_struct_option/1),
         :ok <- unique_labels(Enum.map(options, & &1.label)) do
      ordered_item(header, prompt, multi_select, options)
    end
  end

  defp validate_struct_item(_item),
    do: {:error, "Each question requires header, prompt, multi_select and options"}

  @spec validate_struct_option(term()) :: {:ok, option()} | {:error, String.t()}
  defp validate_struct_option(
         %{label: label, description: description, recommended: recommended} = option
       ) do
    with :ok <- validate_fields(option, [:label, :description, :recommended], "option"),
         :ok <- validate_text(label, "label", @choice_limit, :line),
         :ok <- validate_description(description),
         :ok <- validate_boolean(recommended, "recommended") do
      {:ok, %{label: label, description: description, recommended: recommended}}
    end
  end

  defp validate_struct_option(_option),
    do: {:error, "Each option requires label, description and recommended"}

  @spec validate_struct_summary(term(), term(), item(), map()) :: :ok | {:error, String.t()}
  defp validate_struct_summary(prompt, choices, first, raw_first) do
    canonical_choices = Enum.map(first.options, & &1.label)
    raw_choices = Enum.map(raw_first.options, & &1.label)

    cond do
      prompt != first.prompt ->
        {:error, "Question prompt must match the first step prompt"}

      choices != canonical_choices and choices != raw_choices ->
        {:error, "Question choices must match the first step option labels"}

      true ->
        :ok
    end
  end

  @spec ordered_item(String.t(), String.t(), boolean(), [option()]) ::
          {:ok, item()} | {:error, String.t()}
  defp ordered_item(header, prompt, multi_select, options) do
    {recommended, others} = Enum.split_with(options, & &1.recommended)

    if multi_select or match?([], recommended) or match?([_], recommended) do
      {:ok,
       %{
         header: header,
         prompt: prompt,
         multi_select: multi_select,
         options: recommended ++ others
       }}
    else
      {:error, "A single-choice question may have at most one recommended option"}
    end
  end

  @spec validate_count(term(), String.t(), non_neg_integer(), non_neg_integer()) ::
          :ok | {:error, String.t()}
  defp validate_count(values, field, minimum, maximum) do
    case count_bounded(values, 0, maximum) do
      {:ok, count} when count >= minimum ->
        :ok

      _out_of_bounds_or_improper ->
        {:error, "#{field} must contain #{minimum} to #{maximum} entries"}
    end
  end

  @spec count_bounded(term(), non_neg_integer(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | :error
  defp count_bounded([], count, _limit), do: {:ok, count}

  defp count_bounded([_ | rest], count, limit) when count < limit,
    do: count_bounded(rest, count + 1, limit)

  defp count_bounded(_improper_or_over_limit, _count, _limit), do: :error

  defp validate_fields(value, allowed, field) do
    if map_size(Map.drop(value, allowed)) == 0,
      do: :ok,
      else: {:error, "Unknown field in #{field}"}
  end

  defp validate_boolean(value, _field) when is_boolean(value), do: :ok
  defp validate_boolean(_value, field), do: {:error, "#{field} must be a boolean"}

  defp unique_labels(labels) do
    if Enum.uniq(labels) == labels,
      do: :ok,
      else: {:error, "Option labels must be unique; remove duplicate labels"}
  end

  defp validate_label(label) do
    with :ok <- validate_text(label, "choice label", @choice_limit, :line), do: {:ok, label}
  end

  defp validate_description(""), do: :ok

  defp validate_description(description),
    do: validate_text(description, "description", @prompt_limit)

  @spec resolve_step(item(), term(), boolean()) ::
          {:ok, resolved_answer()} | {:error, :invalid_answer}
  defp resolve_step(%{header: header}, nil, true),
    do: {:ok, %{header: header, status: :not_answered}}

  defp resolve_step(step, %{choices: choices, text: text} = answer, _unanswered?)
       when map_size(answer) == 2 and is_list(choices) do
    if match?({:ok, _}, count_bounded(choices, 0, @choice_count)) and
         valid_optional_text?(text, @answer_limit) and (choices != [] or text != "") and
         (step.multi_select or single_selection?(choices, text)) and
         valid_indices?(choices, length(step.options)) do
      options = step.options
      labels = Enum.map(Enum.sort(choices), fn index -> Enum.at(options, index).label end)
      {:ok, %{header: step.header, status: :answered, choices: labels, text: text}}
    else
      {:error, :invalid_answer}
    end
  end

  defp resolve_step(_step, _answer, _unanswered?), do: {:error, :invalid_answer}

  @spec same_length?([term()], [term()]) :: boolean()
  defp same_length?([], []), do: true
  defp same_length?([_ | left], [_ | right]), do: same_length?(left, right)
  defp same_length?(_left, _right), do: false

  @spec single_selection?([non_neg_integer()], String.t()) :: boolean()
  defp single_selection?([_index], ""), do: true
  defp single_selection?([], text), do: text != ""
  defp single_selection?(_choices, _text), do: false

  @spec valid_indices?([term()], non_neg_integer()) :: boolean()
  defp valid_indices?(indices, count) do
    Enum.all?(indices, &(is_integer(&1) and &1 >= 0 and &1 < count)) and
      Enum.uniq(indices) == indices
  end

  @spec collect([term()], (term() -> {:ok, term()} | {:error, reason})) ::
          {:ok, [term()]} | {:error, reason}
        when reason: term()
  defp collect(values, validate), do: collect(values, validate, [])

  @spec collect([term()], (term() -> {:ok, term()} | {:error, reason}), [term()]) ::
          {:ok, [term()]} | {:error, reason}
        when reason: term()
  defp collect([], _validate, acc), do: {:ok, Enum.reverse(acc)}

  defp collect([value | rest], validate, acc) do
    case validate.(value) do
      {:ok, validated} -> collect(rest, validate, [validated | acc])
      {:error, _reason} = error -> error
    end
  end

  @spec valid_optional_text?(term(), pos_integer()) :: boolean()
  defp valid_optional_text?("", _limit), do: true
  defp valid_optional_text?(text, limit), do: valid_text?(text, limit)

  @spec valid_text?(term(), pos_integer()) :: boolean()
  defp valid_text?(text, limit), do: validate_text(text, "answer", limit) == :ok

  defp validate_text(text, field, limit, kind \\ :multiline)

  defp validate_text(text, field, limit, kind) when is_binary(text) do
    cond do
      not String.valid?(text) ->
        {:error, "#{field} must be valid UTF-8"}

      byte_size(text) > limit ->
        {:error, "#{field} must be at most #{limit} bytes"}

      String.match?(text, ~r/[\x{0}-\x{8}\x{B}-\x{1F}\x{7F}-\x{9F}]/u) ->
        {:error, "#{field} must not contain control characters"}

      kind == :line and String.match?(text, ~r/[\t\n\p{Zl}\p{Zp}]/u) ->
        {:error, "#{field} must not contain newlines or tabs"}

      String.trim(text) == "" ->
        {:error, "#{field} must not be empty or whitespace-only"}

      true ->
        :ok
    end
  end

  defp validate_text(_text, field, _limit, _kind), do: {:error, "#{field} must be a string"}
end
