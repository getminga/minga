defmodule MingaAgent.Session.JobNotice do
  @moduledoc """
  The host-origin model message that tells the owning agent which background jobs and child agents ended.

  A notice is not a user instruction and not a tool result. It is one model message per delivery boundary that batches every shell job and every child agent whose notice was pending. A child's entry carries its final answer, cut to 500,000 bytes and 5,000 lines; the full answer stays retrievable with `task_inspect`. The message uses the `:user` role because providers accept host content after the leading instructions only in that role, and it carries `minga_origin: :job_notice` metadata so `MingaAgent.Session.Continuation` can tell it apart from user steering. Its text says it comes from the host, not from the user.

  The Session shows a delivered notice in the display transcript as a system entry built by `display_text/1`, never as a user message.

  Every function is pure.
  """

  alias MingaAgent.Session.ChildLedger.Record, as: ChildRecord
  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Tool.Output.Codec, as: OutputCodec
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.Tools.OutputLimit
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart

  @origin :job_notice
  @command_bytes 240
  @header "Host notice (not from the user): background work you started has ended."
  @max_output_bytes 500_000
  @max_output_lines 5_000

  @typedoc "An ended shell job or child agent that owes the agent a notice."
  @type entry :: Record.t() | ChildRecord.t()

  @doc "Returns the largest child answer, in bytes, a notice carries whole."
  @spec max_output_bytes() :: pos_integer()
  def max_output_bytes, do: @max_output_bytes

  @doc "Returns the largest child answer, in lines, a notice carries whole."
  @spec max_output_lines() :: pos_integer()
  def max_output_lines, do: @max_output_lines

  @doc "Renders one host-origin model message for the given ended background jobs and child agents."
  @spec message([entry(), ...]) :: Message.t()
  def message([_ | _] = records) do
    %Message{
      role: :user,
      content: [ContentPart.text(Enum.join([@header | Enum.map(records, &line/1)], "\n"))],
      metadata: %{minga_origin: @origin, job_ids: Enum.map(records, & &1.id)}
    }
  end

  @doc "Renders the display transcript text for the given ended background jobs and child agents."
  @spec display_text([entry(), ...]) :: String.t()
  def display_text([_ | _] = records), do: Enum.map_join(records, "\n", &display_line/1)

  @doc "Returns true when the message carries job-notice origin metadata, valid or not."
  @spec notice?(term()) :: boolean()
  def notice?(%Message{metadata: %{minga_origin: @origin}}), do: true
  def notice?(_message), do: false

  @doc """
  Validates a job-notice message.

  A valid notice is a `:user` message with one text part, `minga_origin: :job_notice` metadata, and a non-empty list of unique job ids.
  """
  @spec validate(term()) :: :ok | {:error, :invalid_job_notice}
  def validate(%Message{
        role: :user,
        content: [%ContentPart{type: :text, text: text}],
        tool_calls: nil,
        tool_call_id: nil,
        metadata: %{minga_origin: @origin, job_ids: [_ | _] = ids}
      })
      when is_binary(text) do
    if Enum.all?(ids, &(is_binary(&1) and &1 != "")) and Enum.uniq(ids) == ids,
      do: :ok,
      else: {:error, :invalid_job_notice}
  end

  def validate(_message), do: {:error, :invalid_job_notice}

  @spec display_line(entry()) :: String.t()
  defp display_line(%ChildRecord{} = record),
    do:
      "Agent #{record.id} (#{record.agent}#{remote_tag(record)}: #{ChildRecord.title(record)}) #{child_outcome(record)}"

  defp display_line(%Record{} = record), do: line(record)

  @spec line(entry()) :: String.t()
  defp line(%ChildRecord{} = record) do
    "Agent #{record.id} (#{record.agent}#{remote_tag(record)}: #{ChildRecord.title(record)}) #{child_outcome(record)}#{worktree_note(record)} Its final answer:\n#{child_answer(record)}"
  end

  defp line(%Record{name: name} = record) when is_binary(name) do
    "Service #{name} (#{record.id}, `#{command(record.command)}`) #{outcome(record)}#{output(record)}"
  end

  defp line(%Record{} = record) do
    "Background job #{record.id} (`#{command(record.command)}`) #{outcome(record)}#{output(record)}"
  end

  @spec child_outcome(ChildRecord.t()) :: String.t()
  defp child_outcome(%ChildRecord{status: {:ended, :completed}}), do: "finished."
  defp child_outcome(%ChildRecord{status: {:ended, :failed}}), do: "failed."

  defp child_outcome(%ChildRecord{status: {:ended, :cancelled}}),
    do: "was stopped. Its session remains, so task_message can give it a follow-up."

  @doc "Returns a child's latest answer cut to the first 5,000 lines and 500,000 bytes, saying where the rest is when it was cut."
  @spec child_answer(ChildRecord.t()) :: String.t()
  def child_answer(%ChildRecord{output: output, id: id}) do
    text = output || ""
    lines = String.split(text, "\n")

    by_lines =
      if length(lines) > @max_output_lines,
        do: lines |> Enum.take(@max_output_lines) |> Enum.join("\n"),
        else: text

    cut = OutputLimit.utf8_prefix(by_lines, @max_output_bytes)

    if cut == text,
      do: text,
      else:
        cut <>
          "\n[Answer truncated at #{@max_output_lines} lines or #{@max_output_bytes} bytes. task_inspect(\"#{id}\") returns all of it.]"
  end

  @spec outcome(Record.t()) :: String.t()
  defp outcome(%Record{status: {:terminal, outcome, nil}}), do: "finished: #{outcome}."

  defp outcome(%Record{status: {:terminal, outcome, code}}),
    do: "finished: #{outcome}, exit #{code}."

  defp outcome(%Record{status: {:interrupted, reason}}),
    do: "was interrupted (#{reason}). Its outcome is unknown and it was not rerun."

  @spec output(Record.t()) :: String.t()
  defp output(%Record{output_ref: %Reference{} = reference}) do
    " Output reference for fetch_output: " <>
      JSON.encode!(OutputCodec.encode_reference(reference))
  end

  defp output(%Record{id: id}), do: " Use job_output(\"#{id}\") to read its output."

  @spec command(String.t()) :: String.t()
  defp command(command) when byte_size(command) <= @command_bytes, do: command
  defp command(command), do: OutputLimit.utf8_prefix(command, @command_bytes) <> "..."

  @spec remote_tag(ChildRecord.t()) :: String.t()
  defp remote_tag(%ChildRecord{remote_host: host}) when is_binary(host), do: " on #{host}"
  defp remote_tag(%ChildRecord{}), do: ""

  @spec worktree_note(ChildRecord.t()) :: String.t()
  defp worktree_note(%ChildRecord{remote_host: host, branch: branch, worktree_path: worktree})
       when is_binary(host) and is_binary(branch) do
    if is_binary(worktree),
      do: " (remote worktree #{worktree}, branch #{branch}).",
      else: " (remote branch #{branch})."
  end

  defp worktree_note(%ChildRecord{}), do: ""
end
