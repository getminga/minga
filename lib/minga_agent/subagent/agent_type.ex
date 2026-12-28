defmodule MingaAgent.Subagent.AgentType do
  @moduledoc """
  The bundled child agent types: what tools each may use, how its first prompt reads, and what result it must return.

  - `task` is the general-purpose default. It has every tool except the ones that start or control children.
  - `scout` explores: it reads and searches, and nothing else.
  - `reviewer` reviews a change: it reads and searches (git reads included), never edits or writes, and must return a result matching `MingaAgent.Subagent.ReviewResult`.

  Every child is one level deep, so no type can start children of its own.
  """

  alias MingaAgent.Subagent.ReviewResult

  @type t :: :task | :scout | :reviewer

  @types [:task, :scout, :reviewer]
  @names Enum.map(@types, &Atom.to_string/1)

  # Tools that start or control children. A child never gets them, so it cannot spawn children.
  @spawn_tools ~w(task task_wait task_inspect task_message task_stop)

  @scout_tools [
    Minga.Help.Lookup.name()
    | ~w(read_file list_directory find grep fetch_output memory_read fetch_url definition references hover document_symbols workspace_symbols diagnostics)
  ]
  @reviewer_tools @scout_tools ++ ~w(git_status git_diff git_log)

  @doc "Returns the bundled type names, default first."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "Returns the tool names a child may never use."
  @spec spawn_tools() :: [String.t()]
  def spawn_tools, do: @spawn_tools

  @doc "Parses a type name. A missing name is the default `task`."
  @spec parse(String.t() | nil) :: {:ok, t()} | {:error, String.t()}
  def parse(nil), do: {:ok, :task}
  def parse("task"), do: {:ok, :task}
  def parse("scout"), do: {:ok, :scout}
  def parse("reviewer"), do: {:ok, :reviewer}

  def parse(other),
    do: {:error, "Unknown agent type #{inspect(other)}. Use one of: #{Enum.join(@names, ", ")}."}

  @doc "Returns the provider tool allowlist for a child of this type."
  @spec tool_allowlist(t()) :: {:except, [String.t()]} | [String.t()]
  def tool_allowlist(:task), do: {:except, @spawn_tools}
  def tool_allowlist(:scout), do: @scout_tools
  def tool_allowlist(:reviewer), do: @reviewer_tools

  @doc "Builds the child's first prompt from the shared context and its own task."
  @spec prompt(t(), String.t(), String.t()) :: String.t()
  def prompt(type, context, task) when is_binary(context) and is_binary(task) do
    [
      "You are a #{role(type)} started by another agent. You run in the background in the same working directory as that agent, and your final answer is delivered to it automatically. #{instructions(type)}",
      section("Context", context),
      section("Task", task),
      result_instructions(type)
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  @doc "Returns the reminder sent when a child's answer is not a valid result, or nil for a type without a result schema."
  @spec reminder(t(), String.t()) :: String.t() | nil
  def reminder(:reviewer, problem) do
    "Your answer is not a valid review result: #{problem}. Reply again with only the JSON object described before, and nothing else."
  end

  def reminder(_type, _problem), do: nil

  @doc """
  Checks a child's final answer against its type's result schema.

  Types without a schema accept any answer. The reviewer's answer must be the JSON object `MingaAgent.Subagent.ReviewResult` describes; a valid one is returned in canonical JSON.
  """
  @spec validate_result(t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_result(:reviewer, text), do: ReviewResult.parse(text)
  def validate_result(_type, text), do: {:ok, text}

  @spec role(t()) :: String.t()
  defp role(:task), do: "general-purpose child agent"
  defp role(:scout), do: "scout child agent"
  defp role(:reviewer), do: "code reviewer child agent"

  @spec instructions(t()) :: String.t()
  defp instructions(:task),
    do:
      "Work only on the task below. Report what you did, what you found and anything left undone in your final answer."

  defp instructions(:scout),
    do:
      "Investigate quickly and read only: you cannot edit files or run commands. Return findings another agent can use without re-reading everything: a brief summary, the relevant files as `path` or `path:start-end` with what each holds, and how the pieces connect."

  defp instructions(:reviewer),
    do:
      "Find bugs the author would want fixed before merging. You can read files and use git reads, but you never edit or write files. Report only issues with a provable impact on specific code paths that the change introduced; ignore style, docs and nits."

  @spec result_instructions(t()) :: String.t()
  defp result_instructions(:reviewer), do: ReviewResult.instructions()
  defp result_instructions(_type), do: ""

  @spec section(String.t(), String.t()) :: String.t()
  defp section(title, text) do
    case String.trim(text) do
      "" -> ""
      trimmed -> "## #{title}\n\n#{trimmed}"
    end
  end
end
