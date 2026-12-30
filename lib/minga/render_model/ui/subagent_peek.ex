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

  @assignment_heading ~r/^[ \t]*(?<hashes>[#]{1,6})[ \t]+(?:task|objective|goal)(?:[ \t]*:[ \t]*|[ \t]*(?=\r?$))/im

  @doc "The first useful assignment line, without role setup or shared context."
  @spec task_summary(String.t()) :: String.t()
  def task_summary(brief) when is_binary(brief) do
    assignment =
      case split_assignment_section(brief) do
        {_before, task, _after} -> task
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
      {_before, body, _after} ->
        trimmed = String.trim(body)
        if trimmed == "", do: String.trim(brief), else: trimmed

      nil ->
        String.trim(brief)
    end
  end

  @doc "Reorders a brief so its Task/Objective/Goal section appears before role setup or shared context while preserving all content."
  @spec order_brief_assignment_first(String.t()) :: String.t()
  def order_brief_assignment_first(brief) when is_binary(brief) do
    case split_assignment_section(brief) do
      {before_text, task_body, after_text} ->
        before_trimmed = String.trim(before_text)
        task_trimmed = String.trim(task_body)
        after_trimmed = String.trim(after_text)

        if before_trimmed == "" do
          String.trim(brief)
        else
          sections =
            [
              if(task_trimmed != "", do: "## Task\n\n" <> task_trimmed),
              before_trimmed,
              if(after_trimmed != "", do: after_trimmed)
            ]
            |> Enum.reject(&is_nil/1)

          Enum.join(sections, "\n\n")
        end

      nil ->
        String.trim(brief)
    end
  end

  @spec split_assignment_section(String.t()) :: {String.t(), String.t(), String.t()} | nil
  defp split_assignment_section(brief) do
    case Regex.run(@assignment_heading, brief, return: :index, capture: :all_names) do
      [{hashes_start, hashes_len}] ->
        [{match_start, match_len} | _] = Regex.run(@assignment_heading, brief, return: :index)
        before_text = binary_part(brief, 0, match_start)
        rest_start = match_start + match_len
        rest = binary_part(brief, rest_start, byte_size(brief) - rest_start)

        {task_body, after_text} = split_until_next_heading(rest, hashes_len)
        _ = hashes_start
        {before_text, task_body, after_text}

      _no_heading ->
        nil
    end
  end

  @spec split_until_next_heading(String.t(), pos_integer()) :: {String.t(), String.t()}
  defp split_until_next_heading(text, level) do
    pattern = ~r/^[ \t]*[#]{1,#{level}}[ \t]+\S/m

    case Regex.run(pattern, text, return: :index) do
      [{next_start, _len}] ->
        {binary_part(text, 0, next_start),
         binary_part(text, next_start, byte_size(text) - next_start)}

      _none ->
        {text, ""}
    end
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
