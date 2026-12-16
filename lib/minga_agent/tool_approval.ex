defmodule MingaAgent.ToolApproval do
  @moduledoc """
  Pending tool approval data.

  When a tool requires user confirmation before execution, this struct
  captures the tool call identity and the reply-to PID for the blocked
  Task process. Flows from `Agent.Session` through editor state, input
  handling, chat decorations, and GUI protocol encoding.
  """

  alias Minga.RenderModel.UI.AgentChat.ToolArgSummary
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.ToolRouter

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
      preview: build_preview(name, args, Keyword.get(opts, :working_directory)),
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

  `working_directory` is the session's folder, where a shell command runs. The command's arguments never name it: an argument the tool ignores must not decide what the person is shown.
  """
  @spec build_preview(String.t(), map(), String.t() | nil) :: preview()
  def build_preview(name, args, working_directory \\ nil) when is_binary(name) and is_map(args) do
    name
    |> do_build_preview(stringify_keys(args))
    |> with_working_directory(name, working_directory)
  end

  @spec with_working_directory(preview(), String.t(), String.t() | nil) :: preview()
  defp with_working_directory(%Preview{kind: :command} = preview, "shell", directory)
       when is_binary(directory),
       do: Preview.new(:command, preview.summary, preview.lines ++ ["cwd: #{directory}"])

  defp with_working_directory(preview, _name, _directory), do: preview

  @doc "Builds an IO-free structured preview for completed transcript tool-call cards."
  @spec build_transcript_preview(String.t(), map()) :: preview()
  def build_transcript_preview(name, args) when is_binary(name) and is_map(args) do
    do_build_transcript_preview(name, stringify_keys(args))
  end

  @doc "Builds an IO-free diff preview from explicit before/after file content."
  @spec build_file_diff_preview(String.t(), String.t(), String.t()) :: preview()
  def build_file_diff_preview(path, before_content, after_content)
      when is_binary(path) and is_binary(before_content) and is_binary(after_content) do
    path
    |> diff_preview(file_diff(before_content, after_content), @sample_diff_lines)
    |> sample_preview()
  end

  @doc """
  Builds the approval preview of a write that puts `content` at `path`, from the file as the request found it: its content, `:absent` when it does not exist (the write creates it), or `:unreadable`.

  It is IO-free: every changed line, numbered in its file, up to a bound, with the exact added and removed counts.
  """
  @spec build_write_preview(String.t(), String.t() | :absent | :unreadable, String.t()) ::
          preview()
  def build_write_preview(path, before, content)
      when is_binary(path) and is_binary(content) do
    before_text = if is_binary(before), do: before, else: ""

    diff_preview(path, file_diff(before_text, content), @approval_diff_lines,
      creates_file?: before == :absent
    )
  end

  @spec do_build_preview(String.t(), map()) :: preview()
  defp do_build_preview("shell", %{"command" => command}) do
    command = stringify_value(command)
    Preview.new(:command, command, command_preview_lines(command))
  end

  defp do_build_preview("write_file", %{"path" => path} = args) when is_binary(path) do
    build_write_preview(path, read_target(path), stringify_value(Map.get(args, "content", "")))
  end

  defp do_build_preview(name, args)
       when name in ["read_file", "grep", "find", "list_directory"] do
    read_only_preview(name, args)
  end

  defp do_build_preview("edit_file", %{"path" => path} = args) do
    path = stringify_value(path)
    content = read_existing(path)
    diff_preview(path, edit_diff(Map.get(args, "edits", []), content), @approval_diff_lines)
  end

  defp do_build_preview(name, %{"paths" => paths})
       when is_list(paths) and name in ["git_stage"] do
    joined = Enum.map_join(paths, ", ", &stringify_value/1)

    Preview.new(:target, joined, preview_lines(["paths: #{joined}"]))
  end

  defp do_build_preview("git_commit", %{"message" => message}) do
    message = stringify_value(message)

    Preview.new(:target, message, preview_lines(["commit message: #{message}"]))
  end

  defp do_build_preview(_name, args) when map_size(args) == 0 do
    Preview.new(:args, "", [])
  end

  defp do_build_preview(_name, args) do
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
  defp do_build_transcript_preview("edit_file", %{"path" => path} = args) do
    path = stringify_value(path)

    path
    |> diff_preview(edit_diff(Map.get(args, "edits", []), nil), @sample_diff_lines)
    |> sample_preview()
  end

  defp do_build_transcript_preview(name, args) do
    name
    |> do_build_preview(args)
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

  # Whether the request creates its file is decided once, from the file as it is when the request is presented.
  @spec read_target(String.t()) :: String.t() | :absent | :unreadable
  defp read_target(path) do
    case ToolRouter.read_file(ToolRouter.context(), path) do
      {:ok, content} -> content
      {:error, :enoent} -> :absent
      _other -> :unreadable
    end
  end

  # An edit names its lines by where its text is in the file the request found; an unreadable file numbers nothing.
  @spec read_existing(String.t()) :: String.t() | nil
  defp read_existing(path) do
    case ToolRouter.read_file(ToolRouter.context(), path) do
      {:ok, content} -> content
      _missing -> nil
    end
  end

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

  # The added and removed lines of a whole-file change, each numbered in the file it belongs to.
  @spec file_diff(String.t(), String.t()) :: [numbered()]
  defp file_diff(same, same), do: []

  defp file_diff(before, after_text) do
    {before_lines, after_lines} = diff_lines(before, after_text)
    numbered_changes(before_lines, after_lines, 1)
  end

  # A final newline ends the last line rather than starting another, when both sides end with one or a side is empty.
  # A change that only adds or removes the final newline still shows as a changed line.
  @spec diff_lines(String.t(), String.t()) :: {[String.t()], [String.t()]}
  defp diff_lines(before, after_text) do
    terminated? =
      (before == "" or String.ends_with?(before, "\n")) and
        (after_text == "" or String.ends_with?(after_text, "\n"))

    {text_lines(before, terminated?), text_lines(after_text, terminated?)}
  end

  @spec text_lines(String.t(), boolean()) :: [String.t()]
  defp text_lines("", _terminated?), do: []

  defp text_lines(text, true),
    do: text |> String.split("\n") |> Enum.drop(-1)

  defp text_lines(text, false), do: String.split(text, "\n")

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

  # The edits apply in order, each to the content the earlier ones left, as edit_file applies them. When every edit
  # lands on exactly one place in the current file, the preview is the diff of the whole file before and after them,
  # so a removed line keeps its number in the current file and an added line takes its number in the edited one. When
  # any edit cannot be placed (no current file, an empty, missing or ambiguous old text), edit_file would reject the
  # batch, so each edit shows its own lines, unnumbered.
  @spec edit_diff(term(), String.t() | nil) :: [numbered()]
  defp edit_diff(edits, content) when is_list(edits) do
    edits =
      edits
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn edit ->
        edit = stringify_keys(edit)

        {stringify_value(Map.get(edit, "old_text", "")),
         stringify_value(Map.get(edit, "new_text", ""))}
      end)

    case apply_edits(edits, content) do
      {:ok, edited} ->
        file_diff(content, edited)

      :error ->
        Enum.flat_map(edits, fn {old_text, new_text} ->
          {before_lines, after_lines} = diff_lines(old_text, new_text)
          numbered_changes(before_lines, after_lines, 0)
        end)
    end
  end

  defp edit_diff(_edits, _content), do: []

  @spec apply_edits([{String.t(), String.t()}], String.t() | nil) :: {:ok, String.t()} | :error
  defp apply_edits(_edits, nil), do: :error

  defp apply_edits(edits, content) do
    Enum.reduce_while(edits, {:ok, content}, fn {old_text, new_text}, {:ok, content} ->
      case apply_edit(content, old_text, new_text) do
        {:ok, next} -> {:cont, {:ok, next}}
        :error -> {:halt, :error}
      end
    end)
  end

  # Replaces the one place `old_text` occurs; an empty, missing or ambiguous old text has no place.
  @spec apply_edit(String.t(), String.t(), String.t()) :: {:ok, String.t()} | :error
  defp apply_edit(_content, "", _new_text), do: :error

  defp apply_edit(content, old_text, new_text) do
    case :binary.matches(content, old_text) do
      [{at, length}] ->
        prefix = binary_part(content, 0, at)
        suffix = binary_part(content, at + length, byte_size(content) - at - length)
        {:ok, prefix <> new_text <> suffix}

      _missing_or_ambiguous ->
        :error
    end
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
