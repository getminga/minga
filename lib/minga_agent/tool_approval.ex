defmodule MingaAgent.ToolApproval do
  @moduledoc """
  Pending tool approval data.

  When a tool requires user confirmation before execution, this struct
  captures the tool call identity and the reply-to PID for the blocked
  Task process. Flows from `Agent.Session` through editor state, input
  handling, chat decorations, and GUI protocol encoding.
  """

  alias Minga.RenderModel.UI.AgentChat.ToolArgSummary
  alias MingaAgent.ProjectView
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.FileDiff
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.Tools

  @typedoc "Structured preview kind for an approval card."
  @type preview_kind :: Preview.kind()

  @typedoc "A public, editor-safe approval preview."
  @type preview :: Preview.t()

  # The most bytes of a command one preview line carries.
  @command_preview_bytes 16_000

  # A request's diff is the decision itself, so its approval preview carries every changed line up to this bound, then
  # says how many more there are; a finished step's card keeps a short sample. The bound and its note together fill the
  # Tasks drawer's 5,000 view lines exactly, so the drawer shows the note rather than cutting it.
  @approval_diff_lines 4_999
  @sample_diff_lines 20

  @typedoc "A pending tool approval."
  @type t :: %__MODULE__{
          tool_call_id: String.t(),
          name: String.t(),
          args: map(),
          preview: preview(),
          offer: Offer.t(),
          policy_generation: binary() | nil,
          reply_to: pid() | nil
        }

  @enforce_keys [:tool_call_id, :name, :preview]
  defstruct tool_call_id: nil,
            name: nil,
            args: %{},
            preview: %Preview{kind: :args, summary: "", lines: []},
            offer: %Offer{},
            policy_generation: nil,
            reply_to: nil

  @doc """
  Creates a pending approval with a structured preview card.

  `:preview` is calculated by the provider when it has the invocation's file route. Without it, no file is read.
  `:offer` is what the card offers (`MingaAgent.ToolApproval.Offer`); it defaults to the standard four decisions. `:policy_generation` is the sandbox policy generation a shell card was shown under (`MingaAgent.Tools.SandboxPolicy.generation/1`): an answer given after the sandbox settings changed is refused, and so is any trust it would grant.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    name = Keyword.fetch!(opts, :name)
    args = Keyword.get(opts, :args, %{})

    %__MODULE__{
      tool_call_id: Keyword.fetch!(opts, :tool_call_id),
      name: name,
      args: args,
      preview: Keyword.get(opts, :preview) || build_preview(name, args, opts[:working_directory]),
      offer: Keyword.get_lazy(opts, :offer, &Offer.standard/0),
      policy_generation: Keyword.get(opts, :policy_generation),
      reply_to: Keyword.get(opts, :reply_to)
    }
  end

  @doc "Builds a complete editor-safe approval bound to the displayed target."
  @spec public(t(), Target.t()) :: Public.t()
  def public(
        %__MODULE__{tool_call_id: tool_call_id} = approval,
        %Target{tool_call_id: tool_call_id} = target
      ) do
    Public.new(target, approval.name, approval.args, approval.preview, approval.offer)
  end

  @doc """
  Builds the structured preview shown in inline approval cards.

  A tool context supplies the same project and worktree route the invocation will use.
  A directory alone supplies the shell command's working directory, never a file route.
  The tool's arguments cannot override either.
  """
  @spec build_preview(String.t(), map(), Context.t() | String.t() | nil) :: preview()
  def build_preview(name, args, scope \\ nil) do
    {preview, _route} = prepare_preview(name, args, scope)
    preview
  end

  @typedoc "The private decision that accompanies an offered approval."
  @type file_approval :: :not_file | {:ok, ProjectView.approved_target()} | {:error, String.t()}

  @doc "Prepares a preview and the private write-route proof for executing that same approval."
  @spec prepare_preview(String.t(), map(), Context.t() | String.t() | nil) ::
          {preview(), file_approval()}
  def prepare_preview(name, args, scope) when is_binary(name) and is_map(args) do
    {preview, route} = approval_preview(name, stringify_keys(args), scope)
    {with_working_directory(preview, name, scope), route}
  end

  @spec with_working_directory(preview(), String.t(), Context.t() | String.t() | nil) ::
          preview()
  defp with_working_directory(preview, name, %Context{project_root: directory}),
    do: with_working_directory(preview, name, directory)

  defp with_working_directory(%Preview{kind: :command} = preview, "shell", directory)
       when is_binary(directory),
       do: Preview.new(:command, preview.summary, preview.lines ++ ["cwd: #{directory}"])

  defp with_working_directory(preview, _name, _directory), do: preview

  @doc "Builds an IO-free structured preview for completed transcript tool-call cards."
  @spec build_transcript_preview(String.t(), map()) :: preview()
  def build_transcript_preview(name, args) when is_binary(name) and is_map(args) do
    do_build_transcript_preview(name, stringify_keys(args))
  end

  @doc "Samples a file change without exceeding the committed line-count budget."
  @spec build_file_diff_preview(String.t(), binary() | :absent, binary() | :absent) :: preview()
  def build_file_diff_preview(path, before_content, after_content) do
    build_file_diff_preview(
      path,
      before_content,
      after_content,
      FileDiff.counts(before_content, after_content)
    )
  end

  @doc "Samples a committed change after its exact counts, or their absence, have been saved."
  @spec build_file_diff_preview(
          String.t(),
          binary() | :absent,
          binary() | :absent,
          FileDiff.counts() | nil
        ) :: preview()
  def build_file_diff_preview(path, _before_content, _after_content, nil) do
    Preview.new(
      :target,
      path,
      preview_lines(["file: #{path}", "Change is too large to preview."])
    )
  end

  def build_file_diff_preview(path, before_content, after_content, {added, removed}) do
    shown = file_diff_sample(empty_if_absent(before_content), empty_if_absent(after_content))
    omitted = max(0, added + removed - @sample_diff_lines)
    changes = Enum.map(shown ++ left_out(shown, omitted), &elem(&1, 1))

    Preview.new(:diff, path, preview_lines(["file: #{path}" | changes]),
      added: added,
      removed: removed
    )
  end

  @spec empty_if_absent(binary() | :absent) :: binary()
  defp empty_if_absent(:absent), do: ""
  defp empty_if_absent(content), do: content

  @spec file_diff_sample(binary(), binary()) :: [numbered()]
  defp file_diff_sample("", after_text) do
    lines = after_text |> FileDiff.lines() |> Enum.take(@sample_diff_lines)
    numbered_changes([], lines, 1)
  end

  defp file_diff_sample(before, "") do
    lines = before |> FileDiff.lines() |> Enum.take(@sample_diff_lines)
    numbered_changes(lines, [], 1)
  end

  defp file_diff_sample(before, after_text),
    do: before |> file_diff(after_text) |> Enum.take(@sample_diff_lines)

  @doc """
  Builds the approval preview of a write that puts `content` at `path`, from the file as the request found it: its content, or `:absent` when the write creates it.

  It is IO-free: every changed line, numbered in its file, up to a bound, with the exact added and removed counts.
  """
  @spec build_write_preview(String.t(), String.t() | :absent, String.t()) :: preview()
  def build_write_preview(path, before, content)
      when is_binary(path) and is_binary(content) do
    before_text = if is_binary(before), do: before, else: ""

    diff_preview(path, file_diff(before_text, content), @approval_diff_lines,
      creates_file?: before == :absent
    )
  end

  @spec approval_preview(String.t(), map(), Context.t() | String.t() | nil) ::
          {preview(), file_approval()}
  defp approval_preview(name, %{"path" => path} = args, %Context{} = context)
       when name in ["write_file", "edit_file"] and is_binary(path) do
    case Tools.preview_file_mutation(context, name, args) do
      {:ok, {:ok, before}, after_text, binding} when is_binary(after_text) ->
        {build_write_preview(path, before, after_text), {:ok, binding}}

      {:ok, {:error, :enoent}, after_text, binding} when is_binary(after_text) ->
        {build_write_preview(path, :absent, after_text), {:ok, binding}}

      {:error, reason} ->
        diff_unavailable(path, reason)
    end
  end

  defp approval_preview(name, args, _scope) when name in ["write_file", "edit_file"] do
    case Map.get(args, "path") do
      path when is_binary(path) -> diff_unavailable(path, :approval_scope_unavailable)
      _invalid -> diff_unavailable("unknown file", :invalid_arguments)
    end
  end

  defp approval_preview(name, args, _scope), do: {simple_preview(name, args), :not_file}

  @spec simple_preview(String.t(), map()) :: preview()
  defp simple_preview("shell", %{"command" => command}) do
    command = stringify_value(command)
    Preview.new(:command, command, command_preview_lines(command))
  end

  defp simple_preview(name, args)
       when name in ["read_file", "grep", "find", "list_directory"] do
    read_only_preview(name, args)
  end

  defp simple_preview(name, %{"paths" => paths})
       when is_list(paths) and name in ["git_stage"] do
    joined = Enum.map_join(paths, ", ", &stringify_value/1)

    Preview.new(:target, joined, preview_lines(["paths: #{joined}"]))
  end

  defp simple_preview("git_commit", %{"message" => message}) do
    message = stringify_value(message)

    Preview.new(:target, message, preview_lines(["commit message: #{message}"]))
  end

  defp simple_preview(_name, args) when map_size(args) == 0 do
    Preview.new(:args, "", [])
  end

  defp simple_preview(_name, args) do
    summary = inspect(args, limit: 20, printable_limit: 120)
    Preview.new(:args, summary, [summary])
  end

  @spec do_build_transcript_preview(String.t(), map()) :: preview()
  # A finished step is context, not a decision: it keeps a bounded sample of its command.
  # Every shell row of a resident transcript carries this line, so it stays short.
  defp do_build_transcript_preview("shell", %{"command" => command}) do
    command = stringify_value(command)
    Preview.new(:command, command, preview_lines(["$ #{command}"]))
  end

  defp do_build_transcript_preview("write_file", %{"path" => path}) do
    path = stringify_value(path)
    Preview.new(:target, path, [])
  end

  defp do_build_transcript_preview(name, args)
       when name in ["read_file", "grep", "find", "list_directory"] do
    read_only_preview(name, args)
  end

  # A finished edit's card samples its batch without reading the file, so its lines carry no file line numbers.
  defp do_build_transcript_preview("edit_file", args) do
    case edit_path(args) do
      nil ->
        "edit_file"
        |> simple_preview(args)
        |> transcript_safe_preview()

      path ->
        path = stringify_value(path)

        case extract_edit_pairs(args) do
          [] ->
            Preview.new(:target, path, [])

          pairs ->
            changes = requested_edit_diff(pairs)
            path |> diff_preview(changes, @sample_diff_lines) |> sample_preview()
        end
    end
  end

  defp do_build_transcript_preview(name, args) do
    name
    |> simple_preview(args)
    |> transcript_safe_preview()
  end

  @spec read_only_preview(String.t(), map()) :: preview()
  defp read_only_preview(name, args) do
    summary = name |> ToolArgSummary.summarize(args) |> stringify_value()
    Preview.new(:args, summary, [])
  end

  @spec transcript_safe_preview(preview()) :: preview()
  defp transcript_safe_preview(%Preview{kind: :args, summary: summary}),
    do: Preview.new(:args, summary, [])

  defp transcript_safe_preview(%Preview{} = preview), do: preview

  # A transcript sample omits numbering but carries the whole-change counts.
  @spec sample_preview(preview()) :: preview()
  defp sample_preview(%Preview{} = preview) do
    Preview.new(:diff, preview.summary, preview.lines,
      added: preview.added,
      removed: preview.removed
    )
  end

  @spec diff_unavailable(String.t(), term()) :: {preview(), {:error, String.t()}}
  defp diff_unavailable(path, reason) do
    reason = diff_refusal(reason)

    preview =
      Preview.new(
        :target,
        path,
        preview_lines(["file: #{path}", "No diff is available: #{reason}"])
      )

    {preview, {:error, "File mutation refused for #{path}: #{reason}"}}
  end

  @spec diff_refusal(term()) :: String.t()
  defp diff_refusal(:stale_revision), do: "stale revision; read the file again"

  defp diff_refusal(:invalid_arguments),
    do: "a path, expected revision and valid file operation are required"

  defp diff_refusal(:approval_scope_unavailable), do: "no writable file route is available"
  defp diff_refusal({:target_path, reason}), do: reason
  defp diff_refusal({:edit_failed, index, reason}), do: "edit #{index} failed: #{reason}"

  defp diff_refusal(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ")

  defp diff_refusal(_reason), do: "the file could not be prepared"

  # A changed line and its file line number, 0 when the line's place in the file is not known.
  @typep numbered :: {non_neg_integer(), String.t()}

  @spec diff_preview(String.t(), [numbered()], pos_integer(), keyword()) :: preview()
  defp diff_preview(path, changes, bound, opts \\ []) do
    added = Enum.count(changes, &match?({_, "+" <> _}, &1))
    removed = Enum.count(changes, &match?({_, "-" <> _}, &1))
    {shown, rest} = Enum.split(changes, bound)
    {numbers, lines} = Enum.unzip([{0, "file: #{path}"} | shown ++ left_out(shown, length(rest))])

    Preview.new(
      :diff,
      path,
      preview_lines(lines),
      Keyword.merge(opts, numbers: numbers, added: added, removed: removed)
    )
  end

  # What follows the shown lines: a note when nothing changed, or how many changed lines the bound leaves out.
  @spec left_out([numbered()], non_neg_integer()) :: [numbered()]
  defp left_out([], 0), do: [{0, "No textual changes detected"}]
  defp left_out(_shown, 0), do: []
  defp left_out(_shown, count), do: [{0, "… #{count} more changed lines are not shown"}]

  # A final newline ends a line; it never creates another one. If only the terminator
  # changed, show that fact without counting a line that neither version has.
  @spec file_diff(String.t(), String.t(), non_neg_integer()) :: [numbered()]
  defp file_diff(before, after_text, first \\ 1)
  defp file_diff(same, same, _first), do: []

  defp file_diff(before, after_text, first) do
    case numbered_changes(FileDiff.lines(before), FileDiff.lines(after_text), first) do
      [] ->
        note =
          if :binary.last(after_text) == ?\n,
            do: "Final newline added",
            else: "Final newline removed"

        [{0, note}]

      changes ->
        changes
    end
  end

  # A removed line keeps the number it had, an added line takes the number it will have; both start at `first`.
  @spec numbered_changes([String.t()], [String.t()], non_neg_integer()) :: [numbered()]
  defp numbered_changes([], after_lines, first) do
    number = fn line -> if first > 0, do: line, else: 0 end
    after_lines |> Enum.with_index(first) |> Enum.map(fn {l, n} -> {number.(n), "+" <> l} end)
  end

  defp numbered_changes(before_lines, [], first) do
    number = fn line -> if first > 0, do: line, else: 0 end
    before_lines |> Enum.with_index(first) |> Enum.map(fn {l, n} -> {number.(n), "-" <> l} end)
  end

  defp numbered_changes(before_lines, after_lines, first) do
    number = fn line -> if first > 0, do: line, else: 0 end

    before_lines
    |> List.myers_difference(after_lines)
    |> Enum.flat_map_reduce({first, first}, fn
      {:eq, lines}, {old, new} ->
        {[], {old + length(lines), new + length(lines)}}

      {:del, lines}, {old, new} ->
        {lines |> Enum.with_index(old) |> Enum.map(fn {l, n} -> {number.(n), "-" <> l} end),
         {old + length(lines), new}}

      {:ins, lines}, {old, new} ->
        {lines |> Enum.with_index(new) |> Enum.map(fn {l, n} -> {number.(n), "+" <> l} end),
         {old, new + length(lines)}}
    end)
    |> elem(0)
  end

  @spec edit_path(map()) :: term()
  defp edit_path(args) do
    Enum.find_value(["path", "Path", "TargetFile"], fn key ->
      case Map.get(args, key) do
        nil -> nil
        "" -> nil
        value -> value
      end
    end)
  end

  @spec extract_edit_pairs(map()) :: [{String.t(), String.t()}]
  defp extract_edit_pairs(args) do
    case Map.get(args, "edits") || Map.get(args, "Edits") do
      edits when is_list(edits) ->
        edit_pairs(edits)

      _other ->
        case edit_pair(args) do
          {:ok, pair} -> [pair]
          :error -> []
        end
    end
  end

  @spec edit_pairs([term()]) :: [{String.t(), String.t()}]
  defp edit_pairs(edits) when is_list(edits) do
    Enum.flat_map(edits, fn
      edit when is_map(edit) ->
        case edit |> stringify_keys() |> edit_pair() do
          {:ok, pair} -> [pair]
          :error -> []
        end

      _other ->
        []
    end)
  end

  @spec edit_pair(map()) :: {:ok, {String.t(), String.t()}} | :error
  defp edit_pair(map) do
    cond do
      Map.has_key?(map, "old_text") or Map.has_key?(map, "new_text") ->
        {:ok, {edit_text(map, "old_text"), edit_text(map, "new_text")}}

      Map.has_key?(map, "Target") or Map.has_key?(map, "Replacement") ->
        {:ok, {edit_text(map, "Target"), edit_text(map, "Replacement")}}

      Map.has_key?(map, "old_string") or Map.has_key?(map, "new_string") ->
        {:ok, {edit_text(map, "old_string"), edit_text(map, "new_string")}}

      true ->
        :error
    end
  end

  @spec edit_text(map(), String.t()) :: String.t()
  defp edit_text(map, key) do
    case Map.get(map, key) do
      nil -> ""
      value -> stringify_value(value)
    end
  end

  # Historical cards can sample requested replacements without claiming placement or exact counts.
  @spec requested_edit_diff([{String.t(), String.t()}]) :: [numbered()]
  defp requested_edit_diff(edits) do
    Enum.flat_map(edits, fn {old_text, new_text} -> file_diff(old_text, new_text, 0) end)
  end

  @spec stringify_keys(map()) :: map()
  defp stringify_keys(map) do
    Map.new(map, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      {key, value} -> {key, value}
    end)
  end

  @spec stringify_value(term()) :: String.t()
  defp stringify_value(value) when is_binary(value), do: value
  defp stringify_value(value), do: inspect(value, printable_limit: 120)

  # A command is the decision itself, so its preview is the whole command, never a sample.
  # The bound keeps one preview line inside the wire's 16-bit string; a command over it says how much it leaves out.
  @spec command_preview_lines(String.t()) :: [String.t()]
  defp command_preview_lines(command) when byte_size(command) <= @command_preview_bytes,
    do: ["$ " <> command]

  defp command_preview_lines(command) do
    shown = command |> binary_part(0, @command_preview_bytes) |> valid_prefix()
    rest = binary_part(command, byte_size(shown), byte_size(command) - byte_size(shown))
    ["$ " <> shown, "… #{String.length(rest)} more characters are not shown"]
  end

  # The longest prefix that is whole characters: a cut at a byte count can land inside one.
  @spec valid_prefix(binary()) :: String.t()
  defp valid_prefix(bytes) do
    case :unicode.characters_to_binary(bytes) do
      valid when is_binary(valid) -> valid
      {_incomplete_or_error, valid, _rest} -> valid
    end
  end

  @spec preview_lines([String.t()]) :: [String.t()]
  defp preview_lines(lines), do: Enum.map(lines, &truncate(&1, 300))

  @spec truncate(String.t(), non_neg_integer()) :: String.t()
  defp truncate(text, max_len) when is_binary(text) do
    if String.length(text) > max_len do
      String.slice(text, 0, max_len - 3) <> "..."
    else
      text
    end
  end
end
