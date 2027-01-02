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
  @max_command_label_graphemes 28
  @package_verbs MapSet.new([
                   "add",
                   "audit",
                   "ci",
                   "create",
                   "dlx",
                   "exec",
                   "init",
                   "install",
                   "outdated",
                   "pack",
                   "publish",
                   "remove",
                   "run",
                   "uninstall",
                   "update",
                   "upgrade"
                 ])
  @system_package_verbs MapSet.new([
                          "autoremove",
                          "info",
                          "install",
                          "remove",
                          "search",
                          "uninstall",
                          "update",
                          "upgrade"
                        ])
  @container_verbs MapSet.new([
                     "build",
                     "compose",
                     "exec",
                     "logs",
                     "ps",
                     "pull",
                     "push",
                     "rm",
                     "run",
                     "stop"
                   ])
  @command_verbs %{
    "apt" => @system_package_verbs,
    "apt-get" => @system_package_verbs,
    "brew" => @system_package_verbs,
    "bun" => @package_verbs,
    "cargo" =>
      MapSet.new([
        "bench",
        "clean",
        "doc",
        "fetch",
        "install",
        "publish",
        "run",
        "tree",
        "update",
        "vendor"
      ]),
    "dnf" => @system_package_verbs,
    "docker" => @container_verbs,
    "dotnet" => MapSet.new(["clean", "pack", "publish", "restore", "run", "watch"]),
    "gh" => MapSet.new(["api", "auth", "issue", "pr", "release", "repo", "run", "workflow"]),
    "git" =>
      MapSet.new([
        "am",
        "apply",
        "bisect",
        "branch",
        "checkout",
        "cherry-pick",
        "clone",
        "commit",
        "diff",
        "fetch",
        "log",
        "merge",
        "pull",
        "push",
        "rebase",
        "reset",
        "stash",
        "status",
        "switch",
        "tag",
        "worktree"
      ]),
    "go" => MapSet.new(["doc", "fmt", "generate", "get", "install", "list", "mod", "run", "vet"]),
    "helm" =>
      MapSet.new([
        "install",
        "lint",
        "package",
        "pull",
        "push",
        "template",
        "uninstall",
        "upgrade"
      ]),
    "kubectl" => MapSet.new(["apply", "delete", "describe", "exec", "get", "logs", "rollout"]),
    "mix" =>
      MapSet.new([
        "archive.install",
        "deps.compile",
        "deps.get",
        "deps.update",
        "ecto.migrate",
        "ecto.reset",
        "ecto.rollback",
        "ecto.setup",
        "escript.build",
        "phx.routes",
        "phx.server",
        "release"
      ]),
    "npm" => @package_verbs,
    "pacman" => @system_package_verbs,
    "pip" => MapSet.new(["download", "freeze", "install", "list", "show", "uninstall"]),
    "pip3" => MapSet.new(["download", "freeze", "install", "list", "show", "uninstall"]),
    "pnpm" => @package_verbs,
    "podman" => @container_verbs,
    "rustup" =>
      MapSet.new([
        "component",
        "default",
        "install",
        "override",
        "show",
        "target",
        "toolchain",
        "update"
      ]),
    "swift" => MapSet.new(["package", "run"]),
    "terraform" => MapSet.new(["apply", "destroy", "fmt", "init", "output", "plan", "validate"]),
    "tofu" => MapSet.new(["apply", "destroy", "fmt", "init", "output", "plan", "validate"]),
    "uv" => MapSet.new(["add", "init", "lock", "pip", "remove", "run", "sync", "tool", "venv"]),
    "yarn" => @package_verbs
  }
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

  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolCall

  @doc "Renders the display transcript text for the given ended background jobs and child agents."
  @spec display_text([entry(), ...]) :: String.t()
  def display_text([_ | _] = records), do: Enum.map_join(records, "\n", &display_line/1)

  @doc "Renders the compact display label and outcome for one ended background job or child agent."
  @spec display_line(entry()) :: String.t()
  def display_line(%ChildRecord{} = record),
    do:
      "Agent #{record.id} (#{record.agent}#{remote_tag(record)}: #{ChildRecord.title(record)}) #{child_outcome(record)}"

  def display_line(%Record{} = record) do
    case record.output_ref do
      nil -> "#{summary(record)} · output unavailable"
      _ref -> summary(record)
    end
  end

  @doc "Returns a short recognizable label and outcome for an ended shell job without exposing the full command or tool metadata."
  @spec summary(Record.t()) :: String.t()
  def summary(%Record{} = record) do
    label = command_label(record)
    outcome_text = compact_outcome(record, label)
    "#{label} #{outcome_text}"
  end

  @doc "Builds or updates a compact transcript tool call entry for an ended background shell job."
  @spec tool_call(Record.t(), ToolCall.t() | nil) :: ToolCall.t()
  def tool_call(%Record{} = record, existing \\ nil) do
    base_summary = summary(record)
    visible_summary = display_line(record)
    {status, is_error} = tool_call_status(record)
    output = tool_call_output(record)
    result = tool_call_result(record)
    preview = Preview.new(:command, base_summary, ["$ #{record.command}"])
    duration_ms = tool_call_duration_ms(record)

    base_args =
      case existing do
        %ToolCall{args: args} when is_map(args) -> args
        _other -> %{}
      end

    args =
      base_args
      |> Map.put("command", record.command)
      |> Map.put("job_id", record.id)
      |> Map.put("summary", visible_summary)
      |> Map.put("label", base_summary)

    case existing do
      %ToolCall{} = tc ->
        %{
          tc
          | name: "background_job",
            args: args,
            status: status,
            is_error: is_error,
            result: result,
            output: output,
            preview: preview,
            collapsed: status == :complete,
            duration_ms: duration_ms
        }

      nil ->
        %ToolCall{
          id: "job:#{record.id}",
          name: "background_job",
          args: args,
          status: status,
          is_error: is_error,
          result: result,
          output: output,
          preview: preview,
          collapsed: status == :complete,
          duration_ms: duration_ms
        }
    end
  end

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

  @spec command_label(Record.t()) :: String.t()
  defp command_label(%Record{name: name}) when is_binary(name) and name != "",
    do: "Service #{name}"

  defp command_label(%Record{command: command}), do: classify_command(command)

  @spec classify_command(String.t()) :: String.t()
  defp classify_command(command) when is_binary(command) do
    stripped =
      command
      |> String.trim()
      |> strip_leading_cd_and_env()

    normalized = String.downcase(stripped)

    cond do
      test_command?(normalized) -> "Tests"
      check_command?(normalized) -> "Checks"
      build_command?(normalized) -> "Build"
      true -> short_command_label(stripped)
    end
  end

  @spec short_command_label(String.t()) :: String.t()
  defp short_command_label(stripped) do
    stripped
    |> String.split(~r/\R/, parts: 2)
    |> hd()
    |> String.split(~r/\s*(?:&&|\|\||[;|><])/, parts: 2)
    |> hd()
    |> String.trim()
    |> String.split(~r/\s+/, trim: true)
    |> format_command_tokens()
  end

  @spec format_command_tokens([String.t()]) :: String.t()
  defp format_command_tokens([]), do: "Command"

  defp format_command_tokens([raw_exe | rest]) do
    exe = raw_exe |> strip_wrapping_quotes() |> Path.basename()

    if exe in ["", ".", ".."] do
      "Command"
    else
      exe
      |> maybe_append_subcommand(rest)
      |> bound_command_label()
    end
  end

  @spec maybe_append_subcommand(String.t(), [String.t()]) :: String.t()
  defp maybe_append_subcommand(exe, []), do: exe

  defp maybe_append_subcommand(exe, [sub | _]) do
    sub_clean = strip_wrapping_quotes(sub)

    case Map.fetch(@command_verbs, String.downcase(exe)) do
      {:ok, verbs} ->
        if MapSet.member?(verbs, String.downcase(sub_clean)),
          do: "#{exe} #{sub_clean}",
          else: exe

      :error ->
        exe
    end
  end

  @spec strip_wrapping_quotes(String.t()) :: String.t()
  defp strip_wrapping_quotes(token),
    do: token |> String.trim("\"") |> String.trim("'")

  @spec bound_command_label(String.t()) :: String.t()
  defp bound_command_label(label) do
    if String.length(label) <= @max_command_label_graphemes do
      label
    else
      String.slice(label, 0, @max_command_label_graphemes - 3) <> "..."
    end
  end

  @spec strip_leading_cd_and_env(String.t()) :: String.t()
  defp strip_leading_cd_and_env(cmd) do
    # Drop common `cd ... && ` or `ENV=val ` prefixes so the real executable is classified.
    cmd =
      case Regex.run(~r/\A(?:cd\s+[^;&|]+&&\s*)+(.+)\z/s, cmd) do
        [_, rest] -> String.trim_leading(rest)
        _other -> cmd
      end

    cmd
    |> String.replace(~r/\A(?:env\s+)?(?:[A-Za-z_][A-Za-z0-9_]*=(?:"[^"]*"|'[^']*'|\S*)\s+)+/, "")
    |> String.trim_leading()
  end

  @spec test_command?(String.t()) :: boolean()
  defp test_command?(cmd) do
    Regex.match?(
      ~r/\A(?:(?:bundle\s+exec\s+)?(?:rspec|pytest|jest|vitest|exunit)|(?:mix\s+test|make\s+test|cargo\s+(?:nextest|test)|go\s+test|swift\s+test|xcodebuild\s+test|(?:npm|pnpm|yarn|bun)\s+(?:run\s+)?test|ctest|python(?:\d+(?:\.\d+)*)?\s+-m\s+(?:pytest|unittest)))\b/,
      cmd
    )
  end

  @spec check_command?(String.t()) :: boolean()
  defp check_command?(cmd) do
    Regex.match?(
      ~r/\A(?:mix\s+(?:credo|dialyzer|format|lint)|cargo\s+(?:clippy|check|fmt)|make\s+(?:lint|pre-pr|check)|(?:\.\/)?scripts\/lint|eslint|ruff|mypy|pyright|prettier|rubocop|golangci-lint)\b/,
      cmd
    )
  end

  @spec build_command?(String.t()) :: boolean()
  defp build_command?(cmd) do
    Regex.match?(
      ~r/\A(?:mix\s+(?:compile|release|native\.build)|cargo\s+build|go\s+build|swift\s+build|xcodebuild\s+build|make\s+build|(?:npm|pnpm|yarn|bun)\s+(?:run\s+)?build|tsc|cmake)\b/,
      cmd
    )
  end

  @spec compact_outcome(Record.t(), String.t()) :: String.t()
  defp compact_outcome(%Record{status: {:terminal, :completed, _exit_code}}, label) do
    case label do
      "Build" -> "succeeded"
      "Tests" -> "passed"
      "Checks" -> "passed"
      _other -> "finished"
    end
  end

  defp compact_outcome(%Record{status: {:terminal, :failed, nil}}, _label), do: "failed"

  defp compact_outcome(%Record{status: {:terminal, :failed, exit_code}}, _label),
    do: "failed · exit #{exit_code}"

  defp compact_outcome(%Record{status: {:terminal, :timeout, _exit_code}}, _label),
    do: "timed out"

  defp compact_outcome(%Record{status: {:terminal, :cancelled, _exit_code}}, _label),
    do: "stopped"

  defp compact_outcome(%Record{status: {:terminal, :crashed, nil}}, _label), do: "crashed"

  defp compact_outcome(%Record{status: {:terminal, :crashed, exit_code}}, _label),
    do: "crashed · exit #{exit_code}"

  defp compact_outcome(%Record{status: {:interrupted, _reason}}, _label), do: "interrupted"
  defp compact_outcome(%Record{status: :running}, _label), do: "running"

  @spec tool_call_status(Record.t()) :: {ToolCall.status(), boolean()}
  defp tool_call_status(%Record{status: {:terminal, :completed, _exit_code}}),
    do: {:complete, false}

  defp tool_call_status(%Record{status: :running}), do: {:running, false}
  defp tool_call_status(%Record{}), do: {:error, true}

  @spec tool_call_output(Record.t()) :: Output.t() | nil
  defp tool_call_output(%Record{output_ref: nil}), do: nil

  defp tool_call_output(%Record{output_ref: ref, preview: preview}) do
    preview_text = preview || ""
    returned = min(byte_size(preview_text), ref.bytes)

    presentation =
      if ref.bytes > returned,
        do: {:truncated, ref.bytes - returned},
        else: :complete

    with {:ok, range} <- Range.new(:requested, :bytes, 0, returned, ref.bytes),
         {:ok, output} <-
           Output.new(preview_text, :complete, range,
             reference: ref,
             presentation: presentation
           ) do
      output
    else
      _invalid -> nil
    end
  end

  @spec tool_call_result(Record.t()) :: String.t()
  defp tool_call_result(%Record{output_ref: nil, preview: preview}) do
    case preview do
      text when is_binary(text) and text != "" -> text <> "\n\nOutput unavailable."
      _other -> "Output unavailable."
    end
  end

  defp tool_call_result(%Record{preview: preview}) do
    case preview do
      text when is_binary(text) and text != "" -> text
      _other -> ""
    end
  end

  @spec tool_call_duration_ms(Record.t()) :: non_neg_integer() | nil
  defp tool_call_duration_ms(%Record{
         started_at: %DateTime{} = started,
         finished_at: %DateTime{} = finished
       }),
       do: max(0, DateTime.diff(finished, started, :millisecond))

  defp tool_call_duration_ms(%Record{}), do: nil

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
