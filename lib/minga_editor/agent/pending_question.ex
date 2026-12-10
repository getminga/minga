defmodule MingaEditor.Agent.PendingQuestion do
  @moduledoc "The displayed clarification, its in-progress answers and exact Session attachment."

  alias Minga.Editing.LineEdit
  alias Minga.RenderModel.UI.QuestionCard
  alias MingaAgent.Question
  alias MingaAgent.Question.Target

  @guard_ms 300
  @answer_limit 4096
  @ctrl 0x02
  @shift 0x01
  @cmd 0x08
  @up [57_352, 0xF700]
  @down [57_353, 0xF701]
  @left [57_350, 0xF702]
  @right [57_351, 0xF703]

  @type draft :: %{
          choices: [non_neg_integer()],
          text: String.t(),
          cursor: non_neg_integer(),
          highlight: non_neg_integer()
        }
  @type t :: %__MODULE__{
          session: pid(),
          target: Target.t(),
          question: Question.t(),
          offer: pos_integer(),
          opened_at: integer(),
          drafts: [draft()],
          step: non_neg_integer(),
          editing: boolean(),
          submitting: boolean()
        }
  @type transition :: {:stay, t()} | {:later, t()} | {:submit, t(), Question.response()}

  @enforce_keys [:session, :target, :question, :offer, :opened_at, :drafts]
  defstruct @enforce_keys ++ [step: 0, editing: false, submitting: false]

  @doc "Binds a frontend offer to the request and initializes the editable answers."
  @spec new(pid(), Target.t(), Question.t(), integer()) :: t()
  def new(
        session,
        %Target{} = target,
        %Question{} = question,
        now \\ System.monotonic_time(:millisecond)
      )
      when is_pid(session) do
    %__MODULE__{
      session: session,
      target: target,
      question: question,
      offer: System.unique_integer([:positive, :monotonic]),
      opened_at: now,
      drafts: Enum.map(Question.items(question), &new_draft/1)
    }
  end

  defp new_draft(item) do
    choices = if item.multi_select, do: recommended(item), else: []
    %{choices: choices, text: "", cursor: 0, highlight: 0}
  end

  @doc "Projects the current card including all steps' answer status."
  @spec card(t(), boolean()) :: QuestionCard.t()
  def card(%__MODULE__{} = pending, focused?) do
    items = Question.items(pending.question)

    steps =
      Enum.zip_with(items, pending.drafts, fn item, draft -> {item.header, answered?(draft)} end)

    item = Enum.at(items, pending.step)
    draft = Enum.at(pending.drafts, pending.step)

    {prompt, multi_select, options, highlight, typed, cursor} =
      if item do
        options =
          Enum.with_index(item.options, fn option, index ->
            Map.put(option, :checked, index in draft.choices)
          end)

        {item.prompt, item.multi_select, options, draft.highlight, draft.text, draft.cursor}
      else
        {"", false, [], 0, "", 0}
      end

    %QuestionCard{
      offer: pending.offer,
      focused: focused? and not pending.submitting,
      step: pending.step,
      steps: steps,
      prompt: prompt,
      multi_select: multi_select,
      options: options,
      highlight: highlight,
      typed: typed,
      editing: focused? and pending.editing and not pending.submitting,
      cursor: cursor,
      submit_label: submit_label(items, pending.drafts)
    }
  end

  @doc "Applies a key in card focus. The initial guard swallows answer keys, not edits or navigation."
  @spec key(t(), non_neg_integer(), non_neg_integer(), integer()) :: transition() | :passthrough
  def key(pending, cp, mods, now \\ System.monotonic_time(:millisecond))
  def key(%__MODULE__{submitting: true} = pending, _cp, _mods, _now), do: {:stay, pending}

  def key(%__MODULE__{editing: true, opened_at: opened_at} = pending, 13, mods, now)
      when mods in [0, @cmd] and now - opened_at < @guard_ms,
      do: {:stay, pending}

  def key(%__MODULE__{editing: true} = pending, cp, mods, _now),
    do: editing_key(pending, cp, mods)

  def key(pending, digit, 0, now) when digit in ?1..?9,
    do: guarded(pending, now, 0, digit - ?1)

  def key(pending, ?n, 0, now), do: guarded(pending, now, 3, 0)
  def key(pending, 13, 0, now), do: guarded(pending, now, 8, 0)
  def key(pending, 13, @cmd, now), do: guarded(pending, now, 2, 0)

  def key(pending, ?\s, 0, now) do
    if multi_select?(pending),
      do: guarded(pending, now, 0, current(pending).highlight),
      else: :passthrough
  end

  def key(pending, cp, 0, _now) when cp == ?j or cp in @down, do: action(pending, 6, 0)
  def key(pending, cp, 0, _now) when cp == ?k or cp in @up, do: action(pending, 5, 0)
  def key(pending, ?i, 0, _now), do: action(pending, 7, 0)
  def key(pending, 27, 0, _now), do: action(pending, 4, 0)
  def key(pending, 9, 0, _now), do: move_step(pending, 1)
  def key(pending, 9, @shift, _now), do: move_step(pending, -1)

  # Global chords and command line remain available; unbound transcript keys do not.
  def key(_pending, cp, 0, _now) when cp in [?:, ?q], do: :passthrough
  def key(pending, _cp, 0, _now), do: {:stay, pending}
  def key(_pending, _cp, _mods, _now), do: :passthrough

  defp guarded(%__MODULE__{opened_at: opened_at} = pending, now, _action, _index)
       when now - opened_at < @guard_ms,
       do: {:stay, pending}

  defp guarded(pending, _now, code, index), do: action(pending, code, index)

  @doc "Applies a semantic click or an already-admitted key, without an arrival-time guard."
  @spec action(t(), non_neg_integer(), non_neg_integer()) :: transition()
  def action(%__MODULE__{submitting: true} = pending, _code, _index), do: {:stay, pending}
  def action(pending, 0, index), do: choose(pending, index)
  def action(pending, 1, step), do: go_to_step(pending, step)
  def action(pending, 2, _index), do: submit(pending)
  def action(pending, 3, _index), do: {:submit, %{pending | submitting: true}, :cancel}

  def action(%__MODULE__{editing: true} = pending, 4, _index),
    do: {:stay, %{pending | editing: false}}

  def action(pending, 4, _index), do: {:later, pending}
  def action(pending, 5, _index), do: move_highlight(pending, -1)
  def action(pending, 6, _index), do: move_highlight(pending, 1)
  def action(pending, 7, _index), do: type_answer(pending)
  def action(pending, 8, _index), do: confirm(pending)
  def action(pending, _, _), do: {:stay, pending}

  @doc "Makes a failed asynchronous submission answerable again."
  @spec retry(t()) :: t()
  def retry(pending), do: %{pending | submitting: false}

  @doc "Inserts pasted text only into the question's own typed field."
  @spec paste(t(), String.t()) :: t()
  def paste(%__MODULE__{editing: true, submitting: false} = pending, text),
    do: insert(pending, text)

  def paste(pending, _text), do: pending

  @doc "Space edits typed text or toggles a multi-select option instead of opening the leader."
  @spec owns_space?(t()) :: boolean()
  def owns_space?(pending), do: pending.editing or multi_select?(pending)

  @doc "Leaves typed editing without discarding its draft or selected row."
  @spec leave_edit(t()) :: t()
  def leave_edit(pending), do: %{pending | editing: false}

  defp editing_key(pending, 9, 0), do: move_step(pending, 1)
  defp editing_key(pending, 9, @shift), do: move_step(pending, -1)
  defp editing_key(pending, 27, 0), do: action(pending, 4, 0)
  defp editing_key(pending, 13, 0), do: confirm(pending)
  defp editing_key(pending, 13, @cmd), do: submit(pending)
  defp editing_key(pending, 13, @shift), do: {:stay, insert(pending, "\n")}
  defp editing_key(pending, cp, 0) when cp in @left, do: {:stay, move_cursor(pending, -1)}
  defp editing_key(pending, cp, 0) when cp in @right, do: {:stay, move_cursor(pending, 1)}
  defp editing_key(pending, cp, 0) when cp in @up, do: {:stay, move_line(pending, -1)}
  defp editing_key(pending, cp, 0) when cp in @down, do: {:stay, move_line(pending, 1)}

  defp editing_key(pending, cp, 0) when cp in [8, 127],
    do: {:stay, line_edit(pending, :delete_backward)}

  defp editing_key(pending, cp, 0) when cp in [57_348, 57_376, 0xF728],
    do: {:stay, delete_forward(pending)}

  defp editing_key(pending, cp, 0) when cp in [57_360, 0xF729],
    do: {:stay, line_edit(pending, :line_start)}

  defp editing_key(pending, cp, 0) when cp in [57_361, 0xF72B],
    do: {:stay, line_edit(pending, :line_end)}

  defp editing_key(pending, cp, @ctrl) do
    case LineEdit.edit_for_key({cp, @ctrl}) do
      nil -> :passthrough
      edit -> {:stay, line_edit(pending, edit)}
    end
  end

  defp editing_key(pending, cp, mods)
       when mods in [0, @shift] and cp >= 32 and cp <= 0x10FFFF and cp not in 0xD800..0xDFFF and
              cp not in 57_344..57_454 and cp not in 0xF700..0xF8FF,
       do: {:stay, insert(pending, <<cp::utf8>>)}

  defp editing_key(pending, _cp, _mods), do: {:stay, pending}

  defp choose(pending, index) do
    case item(pending) do
      nil -> {:stay, pending}
      item -> choose_option(pending, item, index)
    end
  end

  defp choose_option(pending, item, index) do
    count = length(item.options)

    cond do
      index == count ->
        type_answer(pending)

      index < 0 or index >= count ->
        {:stay, pending}

      item.multi_select ->
        {:stay, update_current(%{pending | editing: false}, &toggle_choice(&1, index))}

      true ->
        pending
        |> update_current(fn draft ->
          %{draft | choices: [index], text: "", cursor: 0, highlight: index}
        end)
        |> advance()
    end
  end

  defp toggle_choice(draft, index) do
    choices =
      if index in draft.choices,
        do: List.delete(draft.choices, index),
        else: Enum.sort([index | draft.choices])

    %{draft | choices: choices, highlight: index}
  end

  defp confirm(pending) do
    cond do
      is_nil(item(pending)) ->
        submit(pending)

      pending.editing or multi_select?(pending) ->
        if answered?(current(pending)), do: advance(pending), else: {:stay, pending}

      true ->
        choose(pending, current(pending).highlight)
    end
  end

  defp advance(%__MODULE__{drafts: [_]} = pending), do: submit(pending)

  defp advance(pending) do
    # Prefer an unanswered later question, wrapping to earlier unanswered ones.
    indexed = Enum.with_index(pending.drafts)
    {before, later} = Enum.split(indexed, pending.step + 1)

    next =
      Enum.find_value(later ++ before, length(indexed), fn {draft, index} ->
        if index != pending.step and not answered?(draft), do: index
      end)

    go_to_step(pending, next)
  end

  defp submit(pending) do
    answers =
      Enum.map(pending.drafts, fn draft ->
        if answered?(draft),
          do: %{
            choices: draft.choices,
            text: if(String.trim(draft.text) == "", do: "", else: draft.text)
          }
      end)

    if answers == [nil] do
      {:stay, pending}
    else
      {:submit, %{pending | editing: false, submitting: true}, {:answers, answers}}
    end
  end

  defp move_step(%__MODULE__{drafts: [_]} = pending, _delta), do: {:stay, pending}

  defp move_step(pending, delta),
    do: go_to_step(pending, Integer.mod(pending.step + delta, length(pending.drafts) + 1))

  defp go_to_step(%__MODULE__{drafts: [_]} = pending, _step), do: {:stay, pending}

  defp go_to_step(pending, step) when step >= 0 do
    if step <= length(pending.drafts),
      do: {:stay, %{pending | step: step, editing: false}},
      else: {:stay, pending}
  end

  defp go_to_step(pending, _step), do: {:stay, pending}

  defp move_highlight(pending, delta) do
    case item(pending) do
      nil ->
        {:stay, pending}

      item ->
        {:stay,
         update_current(%{pending | editing: false}, fn draft ->
           %{draft | highlight: clamp(draft.highlight + delta, length(item.options))}
         end)}
    end
  end

  defp type_answer(pending) do
    case item(pending) do
      nil ->
        {:stay, pending}

      item ->
        {:stay,
         update_current(%{pending | editing: true}, fn draft ->
           %{draft | highlight: length(item.options)}
         end)}
    end
  end

  defp insert(pending, text) do
    text = String.replace(text, "\r\n", "\n")

    update_current(pending, fn draft ->
      {left, right} = String.split_at(draft.text, draft.cursor)
      candidate = left <> text <> right

      if byte_size(candidate) <= @answer_limit and String.valid?(candidate) and
           not String.match?(candidate, ~r/[\x{0}-\x{8}\x{B}-\x{1F}\x{7F}-\x{9F}]/u) do
        replace_text(pending, draft, candidate, String.length(left <> text))
      else
        draft
      end
    end)
  end

  defp line_edit(pending, edit)
       when edit in [:line_start, :line_end, :delete_to_start, :delete_to_end] do
    update_current(pending, fn draft ->
      {left, right} = String.split_at(draft.text, draft.cursor)
      before = left |> String.split("\n") |> List.last()
      after_cursor = right |> String.split("\n", parts: 2) |> hd()
      column = String.length(before)
      line_start = draft.cursor - column
      {prefix, suffix} = String.split_at(draft.text, line_start)
      {_line, suffix} = String.split_at(suffix, column + String.length(after_cursor))
      {text, cursor} = LineEdit.apply(edit, before <> after_cursor, column)
      replace_text(pending, draft, prefix <> text <> suffix, line_start + cursor)
    end)
  end

  defp line_edit(pending, edit) do
    update_current(pending, fn draft ->
      {text, cursor} = LineEdit.apply(edit, draft.text, draft.cursor)
      replace_text(pending, draft, text, cursor)
    end)
  end

  defp delete_forward(pending) do
    update_current(pending, fn draft ->
      {left, right} = String.split_at(draft.text, draft.cursor)
      replace_text(pending, draft, left <> String.slice(right, 1..-1//1), draft.cursor)
    end)
  end

  defp replace_text(pending, draft, text, cursor) do
    choices = if not multi_select?(pending) and text != draft.text, do: [], else: draft.choices
    %{draft | text: text, cursor: min(cursor, String.length(text)), choices: choices}
  end

  defp move_cursor(pending, delta),
    do:
      update_current(pending, fn draft ->
        %{draft | cursor: clamp(draft.cursor + delta, String.length(draft.text))}
      end)

  defp move_line(pending, delta), do: update_current(pending, &move_draft_line(&1, delta))

  defp move_draft_line(draft, delta) do
    {before, _after_cursor} = String.split_at(draft.text, draft.cursor)
    prefix_lines = String.split(before, "\n")
    row = length(prefix_lines) - 1
    col = String.length(Enum.at(prefix_lines, -1))
    lines = String.split(draft.text, "\n")
    target = row + delta

    if target >= 0 and target < length(lines) do
      start =
        lines
        |> Enum.take(target)
        |> Enum.reduce(0, fn line, total -> total + String.length(line) + 1 end)

      %{draft | cursor: start + min(col, String.length(Enum.at(lines, target)))}
    else
      draft
    end
  end

  defp clamp(index, last), do: max(0, min(index, last))

  defp update_current(pending, fun),
    do: %{pending | drafts: List.update_at(pending.drafts, pending.step, fun)}

  defp current(pending), do: Enum.at(pending.drafts, pending.step)
  defp item(pending), do: Enum.at(Question.items(pending.question), pending.step)
  defp multi_select?(pending), do: match?(%{multi_select: true}, item(pending))
  defp answered?(draft), do: draft.choices != [] or String.trim(draft.text) != ""

  defp recommended(item),
    do: for({option, index} <- Enum.with_index(item.options), option.recommended, do: index)

  defp submit_label([%{multi_select: true} = item], [draft]) do
    if draft.choices != [] and draft.choices == recommended(item) and
         String.trim(draft.text) == "",
       do: "Send recommended",
       else: "Send #{length(draft.choices) + if(String.trim(draft.text) == "", do: 0, else: 1)}"
  end

  defp submit_label([_], [_]), do: "Send"

  defp submit_label(items, drafts),
    do: "Submit · #{Enum.count(drafts, &answered?/1)} of #{length(items)} answered"
end
