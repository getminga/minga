defmodule Minga.RenderModel.UI.SubagentPeek do
  @moduledoc "A parent conversation's subagent activations and optional right-hand peek."

  alias Minga.RenderModel.UI.AgentChat

  @type pane_state :: :working | :done | :failed | :stopped
  @type rect :: {row :: non_neg_integer(), col :: non_neg_integer(), pos_integer(), pos_integer()}
  @typedoc "A task summary (or batch count) and a report that leads with the canonical child state word, followed by any progress."
  @type step ::
          {entry_id :: pos_integer(), token :: String.t(), label :: String.t(),
           report :: String.t()}
  @type sibling :: {token :: String.t(), title :: String.t(), pane_state()}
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
          parent_rect: rect() | nil,
          peek_rect: rect() | nil,
          transcript: transcript()
        }

  defstruct parent_window_id: nil,
            steps: [],
            pane: nil,
            parent_rect: nil,
            peek_rect: nil,
            transcript: nil

  @doc "The first useful assignment line, without role setup or shared context."
  @spec task_summary(String.t()) :: String.t()
  def task_summary(brief) when is_binary(brief) do
    assignment =
      case Regex.split(
             ~r/^[ \t]*[#]{1,6}[ \t]+(?:task|objective|goal)(?:[ \t]*:[ \t]*|[ \t]*(?=\r?$))/im,
             brief,
             parts: 2
           ) do
        [_setup, task] -> task
        [task] -> task
      end

    summary =
      assignment
      |> String.splitter(["\r\n", "\n", "\r"], trim: true)
      |> Enum.find_value("Delegated task", &summary_sentence/1)

    if String.length(summary) > 160, do: String.slice(summary, 0, 159) <> "…", else: summary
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
