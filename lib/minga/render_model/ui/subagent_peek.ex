defmodule Minga.RenderModel.UI.SubagentPeek do
  @moduledoc "A parent conversation's subagent activations and optional right-hand peek."

  alias Minga.RenderModel.UI.AgentChat
  alias Minga.RenderModel.UI.AgentChat.MarkdownBlock

  @type pane_state :: :working | :done | :failed | :stopped
  @type setting_source :: :unavailable | :unsupported | :inherited | :explicit
  @type rect :: {row :: non_neg_integer(), col :: non_neg_integer(), pos_integer(), pos_integer()}
  @typedoc "A task summary (or batch count) and a report that leads with the canonical child state word, followed by any progress."
  @type step ::
          {entry_id :: pos_integer(), token :: String.t(), label :: String.t(),
           report :: String.t()}
  @type sibling :: {token :: String.t(), title :: String.t(), pane_state()}
  @type details :: %{
          window_id: pos_integer(),
          token: String.t(),
          assignment: String.t(),
          model: String.t(),
          model_source: setting_source(),
          thinking_level: String.t(),
          thinking_source: setting_source(),
          brief_blocks: [MarkdownBlock.t()]
        }
  @type pane :: %{
          window_id: pos_integer(),
          token: String.t(),
          parent: String.t(),
          title: String.t(),
          state: pane_state(),
          elapsed: String.t(),
          siblings: [sibling()],
          index: pos_integer(),
          brief: String.t(),
          brief_open?: boolean(),
          result: String.t() | nil,
          prompt: String.t(),
          cursor: {non_neg_integer(), non_neg_integer()},
          focused?: boolean(),
          editing?: boolean(),
          sending?: boolean(),
          notice: String.t() | nil
        }

  @type transcript :: {non_neg_integer(), [AgentChat.message()], boolean()} | nil

  @type t :: %__MODULE__{
          parent_window_id: pos_integer() | nil,
          steps: [step()],
          pane: pane() | nil,
          details: details() | nil,
          parent_rect: rect() | nil,
          peek_rect: rect() | nil,
          transcript: transcript()
        }

  defstruct parent_window_id: nil,
            steps: [],
            pane: nil,
            details: nil,
            parent_rect: nil,
            peek_rect: nil,
            transcript: nil

  @assignment_heading ~r/^[ \t]*([#]{1,6})[ \t]+(?:task|objective|goal)(?:[ \t]*:[ \t]*(.*)|[ \t]*$)/i
  @any_heading ~r/^[ \t]*([#]{1,6})[ \t]+\S/
  @fence_open ~r/^[ \t]*(`{3,}|~{3,})/

  @doc "The first useful assignment line, without role setup or shared context."
  @spec task_summary(String.t()) :: String.t()
  def task_summary(brief) when is_binary(brief) do
    assignment =
      case split_assignment_section(brief) do
        {_before, _heading_line, task, _after} -> task
        nil -> brief
      end

    summary =
      assignment
      |> String.splitter(["\r\n", "\n", "\r"], trim: true)
      |> Enum.find_value("Delegated task", &summary_sentence/1)

    if String.length(summary) > 160, do: String.slice(summary, 0, 159) <> "…", else: summary
  end

  @doc "Extracts the full assignment text without generic role setup or trailing context sections."
  @spec extract_assignment(String.t()) :: String.t()
  def extract_assignment(brief) when is_binary(brief) do
    case split_assignment_section(brief) do
      {_before, _heading_line, body, _after} ->
        trimmed = String.trim(body)
        if trimmed == "", do: String.trim(brief), else: trimmed

      nil ->
        String.trim(brief)
    end
  end

  @doc "Reorders a brief so its Task/Objective/Goal section appears before role setup or shared context while preserving all content and the original heading."
  @spec order_brief_assignment_first(String.t()) :: String.t()
  @spec order_brief_assignment_first(String.t(), String.t() | nil) :: String.t()
  def order_brief_assignment_first(brief, known_task \\ nil) when is_binary(brief) do
    case split_known_task(brief, known_task) || split_assignment_section(brief) do
      {before_text, heading_line, task_body, after_text} ->
        reorder_brief_sections(brief, before_text, heading_line, task_body, after_text)

      nil ->
        String.trim(brief)
    end
  end

  @spec split_known_task(String.t(), String.t() | nil) ::
          {String.t(), String.t(), String.t(), String.t()} | nil
  defp split_known_task(brief, known_task) when is_binary(known_task) do
    trimmed_task = String.trim(known_task)
    marker = "## Task\n\n" <> trimmed_task

    if trimmed_task != "" do
      case :binary.match(brief, marker) do
        {start, len} ->
          before_text = binary_part(brief, 0, start)
          after_start = start + len
          after_text = binary_part(brief, after_start, byte_size(brief) - after_start)
          {before_text, "## Task", trimmed_task, after_text}

        :nomatch ->
          nil
      end
    end
  end

  defp split_known_task(_brief, _known_task), do: nil

  @spec reorder_brief_sections(String.t(), String.t(), String.t(), String.t(), String.t()) ::
          String.t()
  defp reorder_brief_sections(brief, before_text, heading_line, task_body, after_text) do
    before_trimmed = String.trim(before_text)

    if before_trimmed == "" do
      String.trim(brief)
    else
      task_trimmed = String.trim(task_body)
      after_trimmed = String.trim(after_text)
      heading_trimmed = String.trim_trailing(heading_line)

      task_section =
        if task_trimmed == "",
          do: heading_trimmed,
          else: heading_trimmed <> "\n\n" <> task_trimmed

      [task_section, before_trimmed, if(after_trimmed != "", do: after_trimmed)]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n\n")
    end
  end

  @spec split_assignment_section(String.t()) ::
          {String.t(), String.t(), String.t(), String.t()} | nil
  defp split_assignment_section(brief) do
    lines = String.split(brief, ~r/\r\n|\n|\r/)

    case find_assignment_heading(lines, nil, []) do
      nil ->
        nil

      {before_lines, heading_line, inline_task, level, rest_lines} ->
        {task_lines, after_lines} = take_until_next_heading(rest_lines, level, nil, [])
        body_lines = if inline_task == "", do: task_lines, else: [inline_task | task_lines]

        {Enum.join(before_lines, "\n"), heading_line, Enum.join(body_lines, "\n"),
         Enum.join(after_lines, "\n")}
    end
  end

  @spec find_assignment_heading([String.t()], {String.t(), pos_integer()} | nil, [String.t()]) ::
          {[String.t()], String.t(), String.t(), pos_integer(), [String.t()]} | nil
  defp find_assignment_heading([], _fence, _before), do: nil

  defp find_assignment_heading([line | rest], fence, before) do
    case next_fence(line, fence) do
      {:changed, new_fence} ->
        find_assignment_heading(rest, new_fence, [line | before])

      :unchanged when fence != nil ->
        find_assignment_heading(rest, fence, [line | before])

      :unchanged ->
        case Regex.run(@assignment_heading, line) do
          [_whole, hashes, inline] ->
            {Enum.reverse(before), line, String.trim(inline), byte_size(hashes), rest}

          [_whole, hashes] ->
            {Enum.reverse(before), line, "", byte_size(hashes), rest}

          nil ->
            find_assignment_heading(rest, nil, [line | before])
        end
    end
  end

  @spec take_until_next_heading(
          [String.t()],
          pos_integer(),
          {String.t(), pos_integer()} | nil,
          [String.t()]
        ) :: {[String.t()], [String.t()]}
  defp take_until_next_heading([], _level, _fence, acc), do: {Enum.reverse(acc), []}

  defp take_until_next_heading([line | rest] = remaining, level, fence, acc) do
    case next_fence(line, fence) do
      {:changed, new_fence} ->
        take_until_next_heading(rest, level, new_fence, [line | acc])

      :unchanged when fence != nil ->
        take_until_next_heading(rest, level, fence, [line | acc])

      :unchanged ->
        case Regex.run(@any_heading, line) do
          [_whole, hashes] when byte_size(hashes) <= level ->
            {Enum.reverse(acc), remaining}

          _not_boundary ->
            take_until_next_heading(rest, level, nil, [line | acc])
        end
    end
  end

  @spec next_fence(String.t(), {String.t(), pos_integer()} | nil) ::
          :unchanged | {:changed, {String.t(), pos_integer()} | nil}
  defp next_fence(line, nil) do
    case Regex.run(@fence_open, line) do
      [_whole, marker] -> {:changed, {String.first(marker), byte_size(marker)}}
      nil -> :unchanged
    end
  end

  defp next_fence(line, {char, min_len}) do
    pattern = ~r/^[ \t]*#{Regex.escape(char)}{#{min_len},}[ \t]*$/
    if Regex.match?(pattern, line), do: {:changed, nil}, else: :unchanged
  end

  @spec summary_sentence(String.t()) :: String.t() | nil
  defp summary_sentence(line) do
    line = line |> String.trim() |> String.trim_leading("- ") |> String.trim_leading("* ")

    unless String.starts_with?(line, "#") do
      line
      |> String.split(~r/(?<=[.!?])[ \t]+/, trim: true)
      |> Enum.find(&(not boilerplate?(String.downcase(&1))))
    end
  end

  @spec boilerplate?(String.t()) :: boolean()
  defp boilerplate?(line) do
    String.starts_with?(line, [
      "you are ",
      "act as ",
      "your role ",
      "work only on ",
      "read only",
      "do not edit"
    ])
  end
end
