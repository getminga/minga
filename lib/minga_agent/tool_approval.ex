defmodule MingaAgent.ToolApproval do
  @moduledoc """
  Pending tool approval data.

  When a tool requires user confirmation before execution, this struct
  captures the tool call identity and the reply-to PID for the blocked
  Task process. Flows from `Agent.Session` through editor state, input
  handling, chat decorations, and GUI protocol encoding.
  """

  alias Minga.Core.Diff
  alias Minga.RenderModel.UI.AgentChat.ToolArgSummary
  alias MingaAgent.ProjectView
  alias MingaAgent.Redaction
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.FileDiff
  alias MingaAgent.ToolApproval.MoveBinding
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.Tools
  alias MingaAgent.Tools.FetchUrl
  alias MingaAgent.Tools.MoveToProject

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
  @approval_context_lines 3
  @sample_diff_lines 20
  @transcript_diff_max_bytes 65_536
  @transcript_diff_max_edits 256
  @transcript_diff_max_entries 256

  @typedoc "A pending tool approval."
  @type t :: %__MODULE__{
          tool_call_id: String.t(),
          name: String.t(),
          args: map(),
          preview: preview(),
          offer: Offer.t(),
          policy_generation: binary() | nil,
          move_binding: MoveBinding.t() | {:error, term()} | nil,
          reply_to: pid() | nil
        }

  @enforce_keys [:tool_call_id, :name, :preview]
  defstruct tool_call_id: nil,
            name: nil,
            args: %{},
            preview: %Preview{kind: :args, summary: "", lines: []},
            offer: %Offer{},
            policy_generation: nil,
            move_binding: nil,
            reply_to: nil

  @doc """
  Creates a pending approval with a structured preview card.

  `:preview` is calculated by the provider when it has the invocation's file route. Without it, no file is read.
  `:offer` is what the card offers (`MingaAgent.ToolApproval.Offer`); it defaults to the standard four decisions, or `Offer.single_request/0` for `move_to_project`. `:policy_generation` is the sandbox policy generation a shell card was shown under (`MingaAgent.Tools.SandboxPolicy.generation/1`): an answer given after the sandbox settings changed is refused, and so is any trust it would grant. `:move_binding` pins the resolved destination and creation status for `move_to_project`.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    name = Keyword.fetch!(opts, :name)
    args = Keyword.get(opts, :args, %{})
    {preview, move_binding} = resolve_preview_and_move(name, args, opts)

    %__MODULE__{
      tool_call_id: Keyword.fetch!(opts, :tool_call_id),
      name: name,
      args: args,
      preview: preview,
      offer: Keyword.get_lazy(opts, :offer, fn -> default_offer(name, move_binding, args) end),
      policy_generation: Keyword.get(opts, :policy_generation),
      move_binding: move_binding,
      reply_to: Keyword.get(opts, :reply_to)
    }
  end

  @doc "Builds the approval offer for a `move_to_project` call, showing canonical destination and creation status."
  @spec move_offer(MoveBinding.t() | {:error, term()} | nil, map()) :: Offer.t()
  def move_offer(%MoveBinding{target: target}, _args), do: MoveToProject.offer_for_target(target)

  def move_offer({:error, reason}, args) when is_map(args) do
    path = args |> stringify_keys() |> Map.get("path")
    MoveToProject.offer_for_error(path, reason)
  end

  def move_offer(nil, args) when is_map(args) do
    case prepare_move(args) do
      {_preview, {:ok, %MoveBinding{target: target}}} ->
        MoveToProject.offer_for_target(target)

      {_preview, {:error, reason}} ->
        path = args |> stringify_keys() |> Map.get("path")
        MoveToProject.offer_for_error(path, reason)
    end
  end

  @spec default_offer(String.t(), MoveBinding.t() | {:error, term()} | nil, map()) :: Offer.t()
  defp default_offer("move_to_project", move_binding, args), do: move_offer(move_binding, args)
  defp default_offer(_name, _move_binding, _args), do: Offer.standard()

  @spec resolve_preview_and_move(String.t(), map(), keyword()) ::
          {preview(), MoveBinding.t() | {:error, term()} | nil}
  defp resolve_preview_and_move("move_to_project", args, opts) do
    case {Keyword.get(opts, :preview), Keyword.fetch(opts, :move_binding)} do
      {%Preview{} = preview, {:ok, binding}} when binding != nil ->
        {with_move_status(preview, binding), binding}

      {supplied_preview, _missing_binding} ->
        {prepared_preview, result} = prepare_move(args)
        binding = normalize_move_result(result)
        {with_move_status(supplied_preview || prepared_preview, binding), binding}
    end
  end

  defp resolve_preview_and_move(name, args, opts) do
    preview = Keyword.get(opts, :preview) || build_preview(name, args, opts[:working_directory])
    {preview, Keyword.get(opts, :move_binding)}
  end

  @spec with_move_status(preview(), MoveBinding.t() | {:error, term()} | nil) :: preview()
  defp with_move_status(%Preview{kind: :target, move_status: nil} = preview, %MoveBinding{
         create?: true
       }),
       do: %{preview | move_status: :create}

  defp with_move_status(%Preview{kind: :target, move_status: nil} = preview, %MoveBinding{
         create?: false
       }),
       do: %{preview | move_status: :existing}

  defp with_move_status(%Preview{kind: :target, move_status: nil} = preview, {:error, _reason}),
    do: %{preview | move_status: :refused}

  defp with_move_status(preview, _binding), do: preview

  @spec normalize_move_result({:ok, MoveBinding.t()} | {:error, term()}) ::
          MoveBinding.t() | {:error, term()}
  defp normalize_move_result({:ok, binding}), do: binding
  defp normalize_move_result({:error, _reason} = error), do: error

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

  @typedoc "The bound target or refusal captured while preparing any approval card."
  @type approval_binding ::
          :not_file
          | {:file, ProjectView.approved_target()}
          | {:move, MoveBinding.t()}
          | {:error, term()}

  @doc "Prepares a preview and the private write-route proof for executing that same approval."
  @spec prepare_preview(String.t(), map(), Context.t() | String.t() | nil) ::
          {preview(), file_approval()}
  def prepare_preview(name, args, scope) when is_binary(name) and is_map(args) do
    {preview, route} = approval_preview(name, stringify_keys(args), scope)
    {with_working_directory(preview, name, scope), route}
  end

  @doc "Prepares a preview and bound execution proof (file route or move destination) for an approval card."
  @spec prepare_approval(String.t(), map(), Context.t() | String.t() | nil) ::
          {preview(), approval_binding()}
  def prepare_approval("move_to_project", args, _scope) when is_map(args) do
    case prepare_move(args) do
      {preview, {:ok, binding}} -> {preview, {:move, binding}}
      {preview, {:error, reason}} -> {preview, {:error, reason}}
    end
  end

  def prepare_approval(name, args, scope) when is_binary(name) and is_map(args) do
    case prepare_preview(name, args, scope) do
      {preview, {:ok, target}} -> {preview, {:file, target}}
      {preview, {:error, reason}} -> {preview, {:error, reason}}
      {preview, :not_file} -> {preview, :not_file}
    end
  end

  @doc "Resolves `move_to_project` arguments into a matching preview and pinned move binding."
  @spec prepare_move(map()) :: {preview(), {:ok, MoveBinding.t()} | {:error, term()}}
  def prepare_move(args) when is_map(args) do
    path = args |> stringify_keys() |> Map.get("path")

    if is_binary(path) do
      case MoveBinding.pin(path) do
        {:ok, %MoveBinding{target: target} = binding} ->
          {MoveToProject.preview_for_target(target), {:ok, binding}}

        {:error, reason} ->
          {MoveToProject.preview_for_error(path, reason), {:error, reason}}
      end
    else
      {MoveToProject.preview(path), {:error, :invalid_path}}
    end
  end

  @spec with_working_directory(preview(), String.t(), Context.t() | String.t() | nil) ::
          preview()
  defp with_working_directory(preview, name, %Context{project_root: directory}),
    do: with_working_directory(preview, name, directory)

  defp with_working_directory(%Preview{kind: :command} = preview, "shell", directory)
       when is_binary(directory),
       do:
         Preview.new(:command, preview.summary, Enum.concat(preview.lines, ["cwd: #{directory}"]))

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

  It is IO-free: unified-diff hunks (up to 3 context lines around each change, merging gaps of 6 or fewer unchanged lines), numbered in the file, up to a bound, with the exact added and removed counts.
  """
  @spec build_write_preview(String.t(), String.t() | :absent, String.t()) :: preview()
  def build_write_preview(path, before, content)
      when is_binary(path) and is_binary(content) do
    before_text = if is_binary(before), do: before, else: ""

    diff_preview(
      path,
      file_diff(before_text, content, @approval_context_lines),
      @approval_diff_lines,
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
  defp simple_preview("move_to_project", args) do
    MoveToProject.preview(Map.get(args, "path"))
  end

  defp simple_preview(name, args), do: pure_simple_preview(name, args)

  @spec pure_simple_preview(String.t(), map()) :: preview()
  defp pure_simple_preview("shell", %{"command" => command}) do
    command = stringify_value(command)
    Preview.new(:command, command, command_preview_lines(command))
  end

  defp pure_simple_preview("fetch_url", args), do: fetch_url_preview(args)

  defp pure_simple_preview(name, args)
       when name in ["read_file", "grep", "find", "list_directory"] do
    read_only_preview(name, args)
  end

  defp pure_simple_preview(name, %{"paths" => paths})
       when is_list(paths) and name in ["git_stage"] do
    joined = Enum.map_join(paths, ", ", &stringify_value/1)

    Preview.new(:target, joined, preview_lines(["paths: #{joined}"]))
  end

  defp pure_simple_preview("git_commit", %{"message" => message}) do
    message = stringify_value(message)

    Preview.new(:target, message, preview_lines(["commit message: #{message}"]))
  end

  defp pure_simple_preview(_name, args) when map_size(args) == 0 do
    Preview.new(:args, "", [])
  end

  defp pure_simple_preview(_name, args) do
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

  defp do_build_transcript_preview("move_to_project", args) do
    path =
      case Map.get(args, "path") do
        value when is_binary(value) -> value
        other -> inspect(other)
      end

    Preview.new(:target, path, preview_lines(["target: #{path}"]))
  end

  defp do_build_transcript_preview("fetch_url", args), do: fetch_url_preview(args)

  defp do_build_transcript_preview(name, args)
       when name in ["read_file", "grep", "find", "list_directory"] do
    read_only_preview(name, args)
  end

  # A finished edit's card samples its batch without reading the file, so its lines carry no file line numbers.
  defp do_build_transcript_preview("edit_file", args) do
    case edit_path(args) do
      nil ->
        "edit_file"
        |> pure_simple_preview(args)
        |> transcript_safe_preview()

      path ->
        edit_transcript_preview(stringify_value(path), extract_edit_pairs(args))
    end
  end

  defp do_build_transcript_preview(name, args) do
    name
    |> pure_simple_preview(args)
    |> transcript_safe_preview()
  end

  @spec edit_transcript_preview(String.t(), {:ok, [{String.t(), String.t()}]} | :over_budget) ::
          preview()
  defp edit_transcript_preview(path, :over_budget), do: transcript_diff_too_large(path)
  defp edit_transcript_preview(path, {:ok, []}), do: Preview.new(:target, path, [])

  defp edit_transcript_preview(path, {:ok, pairs}) do
    case diff_edit_batch(pairs, @transcript_diff_max_edits, []) do
      {:ok, changes} ->
        path |> diff_preview(changes, @sample_diff_lines) |> sample_preview()

      :over_budget ->
        transcript_diff_too_large(path)
    end
  end

  @spec transcript_diff_too_large(String.t()) :: preview()
  defp transcript_diff_too_large(path) do
    Preview.new(
      :target,
      path,
      preview_lines(["file: #{path}", "Change is too large to preview."])
    )
  end

  @spec read_only_preview(String.t(), map()) :: preview()
  defp read_only_preview(name, args) do
    summary = name |> ToolArgSummary.summarize(args) |> stringify_value()
    Preview.new(:args, summary, [])
  end

  @spec fetch_url_preview(map()) :: preview()
  defp fetch_url_preview(args) do
    summary =
      "fetch_url"
      |> ToolArgSummary.summarize(args)
      |> Redaction.redact_string()

    limit_line = "Output limit: #{FetchUrl.format_bytes(FetchUrl.output_limit_bytes(args))}"

    lines =
      case Map.get(args, "url", Map.get(args, :url)) do
        url when is_binary(url) ->
          case String.trim(url) do
            "" ->
              [limit_line]

            trimmed ->
              url_lines = prefixed_wire_lines("URL: ", FetchUrl.redacted_url(trimmed))
              Enum.reverse([limit_line | Enum.reverse(url_lines)])
          end

        _other ->
          [limit_line]
      end

    Preview.new(:target, summary, lines)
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
    omitted_changed = Enum.count(rest, &changed_line?/1)

    {numbers, lines} =
      Enum.unzip([{0, "file: #{path}"} | shown ++ left_out(shown, omitted_changed)])

    Preview.new(
      :diff,
      path,
      preview_lines(lines),
      Keyword.merge(opts, numbers: numbers, added: added, removed: removed)
    )
  end

  @spec changed_line?(numbered()) :: boolean()
  defp changed_line?({_, "+" <> _}), do: true
  defp changed_line?({_, "-" <> _}), do: true
  defp changed_line?(_), do: false

  # What follows the shown lines: a note when nothing changed, or how many changed lines the bound leaves out.
  @spec left_out([numbered()], non_neg_integer()) :: [numbered()]
  defp left_out([], 0), do: [{0, "No textual changes detected"}]
  defp left_out(_shown, 0), do: []
  defp left_out(_shown, count), do: [{0, "… #{count} more changed lines are not shown"}]

  # A final newline ends a line; it never creates another one. If only the terminator
  # changed, show that fact without counting a line that neither version has.
  @spec file_diff(String.t(), String.t(), non_neg_integer()) :: [numbered()]
  defp file_diff(before, after_text, context_lines \\ 0)
  defp file_diff(same, same, _context_lines), do: []

  defp file_diff(before, after_text, context_lines) do
    case numbered_hunks(FileDiff.lines(before), FileDiff.lines(after_text), context_lines) do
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

  @typep diff_chunk ::
           {:eq | :del | :ins, [String.t()], pos_integer(), pos_integer(), non_neg_integer()}

  @spec numbered_hunks([String.t()], [String.t()], non_neg_integer()) :: [numbered()]
  defp numbered_hunks([], after_lines, _context_lines),
    do: numbered_changes([], after_lines, 1)

  defp numbered_hunks(before_lines, [], _context_lines),
    do: numbered_changes(before_lines, [], 1)

  defp numbered_hunks(before_lines, after_lines, 0),
    do: numbered_changes(before_lines, after_lines, 1)

  defp numbered_hunks(before_lines, after_lines, context_lines) do
    chunks = List.myers_difference(before_lines, after_lines)

    if Enum.any?(chunks, &match?({tag, _} when tag in [:del, :ins], &1)) do
      chunks |> annotate_chunks() |> emit_hunks(false, context_lines, [])
    else
      []
    end
  end

  @spec annotate_chunks([{:eq | :del | :ins, [String.t()]}]) :: [diff_chunk()]
  defp annotate_chunks(chunks) do
    {annotated, _} =
      Enum.map_reduce(chunks, {1, 1}, fn
        {:eq, lines}, {old, new} ->
          len = length(lines)
          {{:eq, lines, old, new, len}, {old + len, new + len}}

        {:del, lines}, {old, new} ->
          len = length(lines)
          {{:del, lines, old, new, len}, {old + len, new}}

        {:ins, lines}, {old, new} ->
          len = length(lines)
          {{:ins, lines, old, new, len}, {old, new + len}}
      end)

    annotated
  end

  @spec emit_hunks([diff_chunk()], boolean(), non_neg_integer(), [numbered()]) :: [numbered()]
  defp emit_hunks([], _seen_change?, _context_lines, acc), do: Enum.reverse(acc)

  defp emit_hunks([{:eq, lines, _old, new, len} | rest], false, context_lines, acc) do
    skip = max(len - context_lines, 0)
    leading = lines |> Enum.drop(skip) |> format_lines(new + skip, " ")
    emit_hunks(rest, false, context_lines, prepend_reversed(leading, acc))
  end

  defp emit_hunks([{:eq, lines, _old, new, _len}], true, context_lines, acc) do
    trailing = lines |> Enum.take(context_lines) |> format_lines(new, " ")
    Enum.reverse(prepend_reversed(trailing, acc))
  end

  defp emit_hunks([{:eq, lines, _old, new, len} | rest], true, context_lines, acc)
       when len <= 2 * context_lines do
    merged = format_lines(lines, new, " ")
    emit_hunks(rest, true, context_lines, prepend_reversed(merged, acc))
  end

  defp emit_hunks([{:eq, lines, _old, new, len} | rest], true, context_lines, acc) do
    trailing = lines |> Enum.take(context_lines) |> format_lines(new, " ")
    skip = len - context_lines
    leading = lines |> Enum.drop(skip) |> format_lines(new + skip, " ")
    next_acc = prepend_reversed(leading, [{0, "…"} | prepend_reversed(trailing, acc)])
    emit_hunks(rest, true, context_lines, next_acc)
  end

  defp emit_hunks([{:del, lines, old, _new, _len} | rest], _seen_change?, context_lines, acc) do
    deleted = format_lines(lines, old, "-")
    emit_hunks(rest, true, context_lines, prepend_reversed(deleted, acc))
  end

  defp emit_hunks([{:ins, lines, _old, new, _len} | rest], _seen_change?, context_lines, acc) do
    inserted = format_lines(lines, new, "+")
    emit_hunks(rest, true, context_lines, prepend_reversed(inserted, acc))
  end

  @spec format_lines([String.t()], pos_integer(), String.t()) :: [numbered()]
  defp format_lines(lines, start, prefix) do
    lines
    |> Enum.with_index(start)
    |> Enum.map(fn {line, n} -> {n, prefix <> line} end)
  end

  @spec prepend_reversed([numbered()], [numbered()]) :: [numbered()]
  defp prepend_reversed(items, acc), do: Enum.reduce(items, acc, fn item, a -> [item | a] end)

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

  @spec extract_edit_pairs(map()) :: {:ok, [{String.t(), String.t()}]} | :over_budget
  defp extract_edit_pairs(args) do
    case Map.get(args, "edits") || Map.get(args, "Edits") do
      edits when is_list(edits) ->
        extract_list_pairs(edits, 0, 0, [])

      _other ->
        extract_single_pair(args)
    end
  end

  @spec extract_single_pair(map()) :: {:ok, [{String.t(), String.t()}]} | :over_budget
  defp extract_single_pair(args) do
    case edit_pair(args) do
      {:ok, {old_text, new_text} = pair} ->
        if byte_size(old_text) + byte_size(new_text) > @transcript_diff_max_bytes,
          do: :over_budget,
          else: {:ok, [pair]}

      :error ->
        {:ok, []}
    end
  end

  # Counts every inspected entry and cumulative pair bytes while extracting, so a large external
  # batch halts before walking or allocating the whole list.
  @spec extract_list_pairs(
          [term()],
          non_neg_integer(),
          non_neg_integer(),
          [{String.t(), String.t()}]
        ) :: {:ok, [{String.t(), String.t()}]} | :over_budget
  defp extract_list_pairs([], _inspected, _bytes, acc), do: {:ok, Enum.reverse(acc)}

  defp extract_list_pairs(_edits, inspected, _bytes, _acc)
       when inspected >= @transcript_diff_max_entries,
       do: :over_budget

  defp extract_list_pairs([edit | rest], inspected, bytes, acc) when is_map(edit) do
    case edit_pair(edit) do
      {:ok, {old_text, new_text} = pair} ->
        total_bytes = bytes + byte_size(old_text) + byte_size(new_text)

        if total_bytes > @transcript_diff_max_bytes do
          :over_budget
        else
          extract_list_pairs(rest, inspected + 1, total_bytes, [pair | acc])
        end

      :error ->
        extract_list_pairs(rest, inspected + 1, bytes, acc)
    end
  end

  defp extract_list_pairs([_non_map | rest], inspected, bytes, acc) do
    extract_list_pairs(rest, inspected + 1, bytes, acc)
  end

  @spec edit_pair(map()) :: {:ok, {String.t(), String.t()}} | :error
  defp edit_pair(map) do
    with :error <- fetch_pair(map, "old_text", :old_text, "new_text", :new_text),
         :error <- fetch_pair(map, "Target", :Target, "Replacement", :Replacement) do
      fetch_pair(map, "old_string", :old_string, "new_string", :new_string)
    end
  end

  @spec fetch_pair(map(), String.t(), atom(), String.t(), atom()) ::
          {:ok, {String.t(), String.t()}} | :error
  defp fetch_pair(map, old_str, old_atom, new_str, new_atom) do
    old_val = fetch_binary(map, old_str, old_atom)
    new_val = fetch_binary(map, new_str, new_atom)

    if is_binary(old_val) and is_binary(new_val) do
      {:ok, {old_val, new_val}}
    else
      :error
    end
  end

  @spec fetch_binary(map(), String.t(), atom()) :: String.t() | nil
  defp fetch_binary(map, str_key, atom_key) do
    case Map.fetch(map, str_key) do
      {:ok, val} when is_binary(val) -> val
      {:ok, _other} -> nil
      :error -> fetch_atom_binary(map, atom_key)
    end
  end

  @spec fetch_atom_binary(map(), atom()) :: String.t() | nil
  defp fetch_atom_binary(map, atom_key) do
    case Map.fetch(map, atom_key) do
      {:ok, val} when is_binary(val) -> val
      _other -> nil
    end
  end

  # Historical cards can sample requested replacements without claiming placement or exact counts.
  # Entry count, total batch bytes, and total edit distance are all bounded so large external edits
  # never stall transcript building (even when the card is collapsed).

  @spec diff_edit_batch([{String.t(), String.t()}], non_neg_integer(), [[numbered()]]) ::
          {:ok, [numbered()]} | :over_budget
  defp diff_edit_batch([], _remaining, chunks) do
    {:ok, chunks |> Enum.reverse() |> List.flatten()}
  end

  defp diff_edit_batch([{same, same} | rest], remaining, chunks) do
    diff_edit_batch(rest, remaining, chunks)
  end

  defp diff_edit_batch([{old_text, new_text} | rest], remaining, chunks) do
    case diff_edit_pair_within(old_text, new_text, remaining) do
      {:ok, pair_changes, cost} ->
        diff_edit_batch(rest, remaining - cost, [pair_changes | chunks])

      :over_budget ->
        :over_budget
    end
  end

  @spec diff_edit_pair_within(String.t(), String.t(), non_neg_integer()) ::
          {:ok, [numbered()], non_neg_integer()} | :over_budget
  defp diff_edit_pair_within(old_text, new_text, remaining) do
    case {FileDiff.lines(old_text), FileDiff.lines(new_text)} do
      {[], added} ->
        cost = length(added)

        if cost <= remaining do
          {:ok, numbered_changes([], added, 0), cost}
        else
          :over_budget
        end

      {removed, []} ->
        cost = length(removed)

        if cost <= remaining do
          {:ok, numbered_changes(removed, [], 0), cost}
        else
          :over_budget
        end

      {before_lines, after_lines} ->
        diff_nonempty_pair_within(before_lines, after_lines, new_text, remaining)
    end
  end

  @spec diff_nonempty_pair_within([String.t()], [String.t()], String.t(), non_neg_integer()) ::
          {:ok, [numbered()], non_neg_integer()} | :over_budget
  defp diff_nonempty_pair_within(before_lines, after_lines, new_text, remaining) do
    case Diff.edit_counts_within(before_lines, after_lines, remaining) do
      :over_budget ->
        :over_budget

      {0, 0} ->
        {:ok, [{0, final_newline_note(new_text)}], 0}

      {added, removed} ->
        {:ok, numbered_changes(before_lines, after_lines, 0), added + removed}
    end
  end

  @spec final_newline_note(String.t()) :: String.t()
  defp final_newline_note(new_text) do
    if :binary.last(new_text) == ?\n,
      do: "Final newline added",
      else: "Final newline removed"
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
  # The bound keeps one preview line inside the wire's 16-bit string; a value over it says how much it leaves out.
  @spec command_preview_lines(String.t()) :: [String.t()]
  defp command_preview_lines(command), do: prefixed_wire_lines("$ ", command)

  @spec prefixed_wire_lines(String.t(), String.t()) :: [String.t()]
  defp prefixed_wire_lines(prefix, value) when byte_size(value) <= @command_preview_bytes,
    do: [prefix <> value]

  defp prefixed_wire_lines(prefix, value) do
    shown = value |> binary_part(0, @command_preview_bytes) |> valid_prefix()
    rest = binary_part(value, byte_size(shown), byte_size(value) - byte_size(shown))
    [prefix <> shown, "… #{String.length(rest)} more characters are not shown"]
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
