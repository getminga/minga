defmodule MingaEditor.Agent.ToolGroup do
  @moduledoc """
  A run of finished reads and searches shown as one tool row (`docs/design/surfaces.md`, Conversation and composer).

  The transcript keeps every call. Once a turn ends, the conversation's projection shows a run of two or more adjacent calls that only read or search, each finished without error, as the first call's row: one sentence that counts what Minga did ("Read 3 files and searched for 2 patterns"), with each call's own sentence as the row's output. Opening and folding the row opens and folds the first call, so the row keeps the first call's identity.

  The row is an ordinary finished tool call on the wire, so no frontend learns what a group is.
  """

  alias Minga.RenderModel.UI.AgentChat.ToolStep
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolCall

  # The tool name the grouped row carries. It is never a tool's name, so the row's sentence comes from `sentence/1`.
  @name "minga_tool_group"

  # What each groupable tool counts as in the row's sentence.
  @kinds %{
    "read_file" => :read,
    "grep" => :search,
    "find" => :search,
    "list_directory" => :list
  }

  @doc "The tool name a grouped row carries."
  @spec name() :: String.t()
  def name, do: @name

  @doc "Whether a transcript message can join a group: a finished read or search that did not fail and links no file."
  @spec groupable?(term()) :: boolean()
  def groupable?(
        {:tool_call, %ToolCall{status: :complete, is_error: false, source: nil, name: name}}
      ),
      do: Map.has_key?(@kinds, name)

  def groupable?(_message), do: false

  @doc "The grouped row's message for the calls of one run, oldest first."
  @spec message([ToolCall.t(), ...]) :: {:tool_call, ToolCall.t()}
  def message([%ToolCall{} = first | _] = calls) do
    sentence = sentence(calls)

    # The row's output is each call's own sentence; it has no arguments to preview.
    {:tool_call,
     ToolCall.restore(
       id: first.id,
       name: @name,
       args: %{"sentence" => sentence},
       preview: Preview.new(:args, sentence, []),
       status: :complete,
       result: Enum.map_join(calls, "\n", &ToolStep.sentence(&1.name, &1.args, :complete)),
       collapsed: first.collapsed,
       duration_ms: total_duration(calls)
     )}
  end

  @doc "The grouped row's sentence, such as \"Read 3 files and searched for 2 patterns\"."
  @spec sentence([ToolCall.t()]) :: String.t()
  def sentence(calls) do
    counts = Enum.frequencies_by(calls, &Map.fetch!(@kinds, &1.name))

    [
      read: &phrase(&1, "Read", "file"),
      search: &phrase(&1, "searched for", "pattern"),
      list: &phrase(&1, "listed", "folder")
    ]
    |> Enum.flat_map(fn {kind, words} ->
      case Map.get(counts, kind, 0) do
        0 -> []
        count -> [words.(count)]
      end
    end)
    |> join()
    |> capitalize()
  end

  defp phrase(count, verb, noun),
    do: "#{verb} #{count} #{noun}#{if count == 1, do: "", else: "s"}"

  defp join([one]), do: one
  defp join([first, second]), do: "#{first} and #{second}"
  defp join([first, second, third]), do: "#{first}, #{second} and #{third}"

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp total_duration(calls) do
    Enum.reduce(calls, 0, fn
      %ToolCall{duration_ms: ms}, total when is_integer(ms) -> total + ms
      _call, total -> total
    end)
  end
end
