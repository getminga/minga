defmodule MingaAgent.Compaction do
  @moduledoc """
  Pure compaction of a long agent conversation, following pi's design (earendil-works/pi `packages/coding-agent/src/core/compaction/compaction.ts`).

  A compaction keeps the most recent history verbatim and replaces everything older with one structured summary:

  1. `prepare/2` walks backward from the newest message, accumulating estimated tokens until `keep_recent_tokens` is reached, and cuts there. It cuts only at a user or assistant message, never at a tool result, so a tool call and its results always stay on the same side. When the cut lands inside one user message's span, the earlier part of that span is summarized separately (a split turn).
  2. `summarize/3` asks the model for a summary in pi's format, from the conversation serialized as labeled text. A repeated compaction passes the previous summary in, so the summary is updated rather than rebuilt.
  3. `install/4` returns the compacted history: the leading system messages, then the summary message, then the kept messages unchanged. The summary message carries the compaction entry in its metadata (`entry/1`).

  Nothing here touches Session state, persistence or the network: Session owns the transition and the summarizer function is supplied by the provider.
  """

  alias MingaAgent.Compaction.Settings
  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart

  @typedoc "Token usage reported for the summary request."
  @type usage :: %{optional(String.t()) => non_neg_integer()}

  @typedoc "Runs one summary request and returns its text and usage."
  @type summarize_fn :: ([Message.t()], keyword() ->
                           {:ok, String.t(), usage()} | {:error, term()})

  @typedoc "The compaction entry recorded on a summary message."
  @type entry :: %{String.t() => term()}

  defmodule Preparation do
    @moduledoc "What one compaction summarizes and keeps, computed before any model call."

    @enforce_keys [
      :system,
      :previous,
      :to_summarize,
      :turn_prefix,
      :kept,
      :tokens_before,
      :read_files,
      :modified_files
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            system: [ReqLLM.Message.t()],
            previous: MingaAgent.Compaction.entry() | nil,
            to_summarize: [ReqLLM.Message.t()],
            turn_prefix: [ReqLLM.Message.t()],
            kept: [ReqLLM.Message.t()],
            tokens_before: non_neg_integer(),
            read_files: [String.t()],
            modified_files: [String.t()]
          }
  end

  @entry_key "minga_compaction"
  @tool_result_max_chars 2_000
  @summary_max_tokens 8_192

  @native_summary "The provider compacted the conversation history before this point. Its compacted context is replayed to models on the same provider."

  @summary_prefix "The conversation history before this point was compacted into the following summary:\n\n<summary>\n"
  @summary_suffix "\n</summary>"

  # The prompts below are pi's (MIT), so a summary has the same structure in both tools.
  @system_prompt """
  You are a context summarization assistant. Your task is to read a conversation between a user and an AI assistant, then produce a structured summary following the exact format specified.

  Do NOT continue the conversation. Do NOT respond to any questions in the conversation. ONLY output the structured summary.\
  """

  @format """
  ## Goal
  [What is the user trying to accomplish? Can be multiple items if the session covers different tasks.]

  ## Constraints & Preferences
  - [Any constraints, preferences, or requirements mentioned by user]
  - [Or "(none)" if none were mentioned]

  ## Progress
  ### Done
  - [x] [Completed tasks/changes]

  ### In Progress
  - [ ] [Current work]

  ### Blocked
  - [Issues preventing progress, if any]

  ## Key Decisions
  - **[Decision]**: [Brief rationale]

  ## Next Steps
  1. [Ordered list of what should happen next]

  ## Critical Context
  - [Any data, examples, or references needed to continue]
  - [Or "(none)" if not applicable]

  Keep each section concise. Preserve exact file paths, function names, and error messages.\
  """

  @summary_prompt "The messages above are a conversation to summarize. Create a structured context checkpoint summary that another LLM will use to continue the work.\n\nUse this EXACT format:\n\n" <>
                    @format

  @update_prompt """
                 The messages above are NEW conversation messages to incorporate into the existing summary provided in <previous-summary> tags.

                 Update the existing structured summary with new information. RULES:
                 - PRESERVE all existing information from the previous summary
                 - ADD new progress, decisions, and context from the new messages
                 - UPDATE the Progress section: move items from "In Progress" to "Done" when completed
                 - UPDATE "Next Steps" based on what was accomplished
                 - PRESERVE exact file paths, function names, and error messages
                 - If something is no longer relevant, you may remove it

                 Use this EXACT format:

                 """ <> @format

  @turn_prefix_prompt """
  The messages above are earlier context from an ongoing conversation. Later messages are stored separately and do not need to be reconstructed.

  Create a concise checkpoint of the user's request and the progress shown above. This checkpoint will be placed before the later messages so the conversation can continue with the necessary context.

  ## Original Request
  [What did the user ask for?]

  ## Progress So Far
  - [Key decisions and work completed in these messages]

  ## Context Needed to Continue
  - [Information from these messages needed to understand the later work]

  Only summarize information explicitly present above. Do not infer or recreate later messages.\
  """

  @read_tools ["read_file"]
  @modify_tools ["write_file", "edit_file", "delete_file"]

  # ── Context estimate ────────────────────────────────────────────────────────

  defmodule ContextEstimate do
    @moduledoc """
    How many tokens a conversation's context uses, split the way pi's `ContextUsageEstimate` splits it.

    `usage_tokens` is the total the provider reported for the last valid assistant response (input, output and cache tokens), and `trailing_tokens` is the character estimate for every message after it. Without trusted usage, `usage_tokens` is 0, `last_usage_index` is `nil` and the whole context is estimated.
    """

    @enforce_keys [:tokens, :usage_tokens, :trailing_tokens, :last_usage_index]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            tokens: non_neg_integer(),
            usage_tokens: non_neg_integer(),
            trailing_tokens: non_neg_integer(),
            last_usage_index: non_neg_integer() | nil
          }
  end

  defmodule BudgetBreakdown do
    @moduledoc """
    Pre-send context token budget breakdown across system instructions, tool
    declarations, conversation history, unsent draft text/attachments, and
    reserved answer headroom.
    """

    @enforce_keys [
      :instructions_tokens,
      :tool_schemas_tokens,
      :history_tokens,
      :draft_tokens,
      :reserve_tokens,
      :total_tokens,
      :context_window,
      :headroom_tokens
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            instructions_tokens: non_neg_integer(),
            tool_schemas_tokens: non_neg_integer(),
            history_tokens: non_neg_integer(),
            draft_tokens: non_neg_integer(),
            reserve_tokens: non_neg_integer(),
            total_tokens: non_neg_integer(),
            context_window: pos_integer() | nil,
            headroom_tokens: non_neg_integer() | nil
          }
  end

  @usage_key "minga_usage"

  # pi's ESTIMATED_IMAGE_CHARS: an image counts as 4,800 characters, about 1,200 tokens.
  @image_chars 4_800
  @media_part_types [:image, :image_url, :video_url, :file]

  @doc """
  Records the provider-reported context total on an assistant response.

  `tokens` is pi's `calculateContextTokens`: input, output and cache tokens of the response. `epoch` is the prompt prefix the request ran with, so usage from before a model or instruction change is not trusted later. A total that is not positive is not recorded, as pi skips all-zero usage.
  """
  @spec put_usage(Message.t(), non_neg_integer(), String.t() | :unknown) :: Message.t()
  def put_usage(%Message{role: :assistant, metadata: metadata} = message, tokens, epoch)
      when is_integer(tokens) and tokens > 0 do
    usage = %{"tokens" => tokens, "epoch" => epoch_value(epoch)}
    %{message | metadata: Map.put(metadata || %{}, @usage_key, usage)}
  end

  def put_usage(%Message{} = message, _tokens, _epoch), do: message

  @spec epoch_value(String.t() | :unknown) :: String.t() | nil
  defp epoch_value(epoch) when is_binary(epoch), do: epoch
  defp epoch_value(_unknown), do: nil

  @doc """
  Estimates the context tokens of a conversation, following pi's `estimateContextTokens` and `estimateProjectedContextTokens`.

  The last assistant response with reported usage supplies its total, and every message after it adds `estimate_tokens/1`. Usage is not trusted, and the whole context is estimated instead (messages plus `:instructions`), when it was reported before the latest compaction (it then sits in that compaction's kept history) or under a different prompt prefix than `:epoch`.

  Options:

    * `:instructions` - the system instructions sent with the messages, counted only when the whole context is estimated.
    * `:epoch` - the prompt prefix now selected; usage recorded under another prefix is not trusted. Omit it to trust any prefix.
  """
  @spec estimate_context([Message.t()], keyword()) :: ContextEstimate.t()
  def estimate_context(messages, opts \\ []) when is_list(messages) and is_list(opts) do
    case trusted_usage(messages, Keyword.get(opts, :epoch, :any)) do
      {index, usage_tokens} ->
        trailing = messages |> Enum.drop(index + 1) |> sum_tokens()

        %ContextEstimate{
          tokens: usage_tokens + trailing,
          usage_tokens: usage_tokens,
          trailing_tokens: trailing,
          last_usage_index: index
        }

      nil ->
        instructions = opts |> Keyword.get(:instructions, []) |> List.wrap()

        tokens =
          sum_tokens(messages) +
            Enum.reduce(instructions, 0, &(chars_tokens(String.length(&1)) + &2))

        %ContextEstimate{
          tokens: tokens,
          usage_tokens: 0,
          trailing_tokens: tokens,
          last_usage_index: nil
        }
    end
  end

  @doc "The estimated context tokens, as `estimate_context/2` computes them."
  @spec estimate_context_tokens([Message.t()], keyword()) :: non_neg_integer()
  def estimate_context_tokens(messages, opts \\ []), do: estimate_context(messages, opts).tokens

  @doc """
  Computes a pre-send estimated token breakdown across system instructions,
  tool declarations, conversation history, unsent draft attachments, and
  reserved output headroom.

  Options:

    * `:instructions` - list of system instruction strings (default `[]`).
    * `:tool_schemas` - list of tool declaration maps or strings (default `[]`).
    * `:draft` - optional map/keyword with `:text` (string), `:image_count`
      (non_neg_integer), `:attachment_chars` (non_neg_integer), and
      `:attachments` (list of byte sizes or strings).
    * `:reserve_tokens` - output headroom tokens reserved for the answer (default `0`).
    * `:context_window` - model context window in tokens, or `nil` when unknown.
  """
  @spec budget_breakdown([Message.t()], keyword()) :: BudgetBreakdown.t()
  def budget_breakdown(messages, opts \\ []) when is_list(messages) and is_list(opts) do
    instructions = opts |> Keyword.get(:instructions, []) |> List.wrap()
    tool_schemas = opts |> Keyword.get(:tool_schemas, []) |> List.wrap()
    draft = Keyword.get(opts, :draft, %{})
    reserve = Keyword.get(opts, :reserve_tokens, 0)
    window = Keyword.get(opts, :context_window)

    instructions_tokens =
      Enum.reduce(instructions, 0, fn text, acc ->
        if is_binary(text), do: chars_tokens(String.length(text)) + acc, else: acc
      end)

    tool_schemas_tokens =
      Enum.reduce(tool_schemas, 0, fn schema, acc ->
        chars_tokens(schema_chars(schema)) + acc
      end)

    # Conversation history excludes :system messages because instructions are counted separately.
    history_messages = Enum.reject(messages, &(&1.role == :system))
    history_tokens = sum_tokens(history_messages)

    draft_tokens = estimate_draft_tokens(draft)
    total_tokens = instructions_tokens + tool_schemas_tokens + history_tokens + draft_tokens

    headroom_tokens =
      if is_integer(window) and window > 0 do
        max(window - total_tokens - reserve, 0)
      else
        nil
      end

    %BudgetBreakdown{
      instructions_tokens: instructions_tokens,
      tool_schemas_tokens: tool_schemas_tokens,
      history_tokens: history_tokens,
      draft_tokens: draft_tokens,
      reserve_tokens: reserve,
      total_tokens: total_tokens,
      context_window: if(is_integer(window) and window > 0, do: window, else: nil),
      headroom_tokens: headroom_tokens
    }
  end

  @spec schema_chars(term()) :: non_neg_integer()
  defp schema_chars(schema) when is_binary(schema), do: String.length(schema)

  defp schema_chars(schema) when is_map(schema) do
    schema
    |> sanitize_for_json()
    |> JSON.encode!()
    |> String.length()
  end

  defp schema_chars(_other), do: 0

  @spec sanitize_for_json(term()) :: term()
  defp sanitize_for_json(value) when is_struct(value), do: inspect(value)

  defp sanitize_for_json(value) when is_map(value) do
    Map.new(value, fn {key, entry} -> {to_string(key), sanitize_for_json(entry)} end)
  end

  defp sanitize_for_json(value) when is_list(value), do: Enum.map(value, &sanitize_for_json/1)

  defp sanitize_for_json(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: value

  defp sanitize_for_json(value) when is_atom(value), do: Atom.to_string(value)
  defp sanitize_for_json(value), do: inspect(value)

  @spec estimate_draft_tokens(map() | keyword()) :: non_neg_integer()
  defp estimate_draft_tokens(draft) when is_list(draft),
    do: draft |> Map.new() |> estimate_draft_tokens()

  defp estimate_draft_tokens(draft) when is_map(draft) do
    normalized = normalize_draft_keys(draft)
    text_tokens = draft_text_tokens(normalized)
    image_tokens = draft_image_tokens(Map.get(normalized, :image_count))
    attachment_tokens = draft_attachment_tokens(normalized)

    text_tokens + image_tokens + attachment_tokens
  end

  defp estimate_draft_tokens(_other), do: 0

  @spec normalize_draft_keys(map()) :: map()
  defp normalize_draft_keys(draft) do
    Map.new(draft, fn
      {"text", v} -> {:text, v}
      {"text_chars", v} -> {:text_chars, v}
      {"image_count", v} -> {:image_count, v}
      {"attachment_chars", v} -> {:attachment_chars, v}
      {"attachments", v} -> {:attachments, v}
      pair -> pair
    end)
  end

  @spec draft_text_tokens(map()) :: non_neg_integer()
  defp draft_text_tokens(%{text_chars: chars}) when is_integer(chars) and chars >= 0,
    do: chars_tokens(chars)

  defp draft_text_tokens(%{text: text}) when is_binary(text),
    do: chars_tokens(String.length(text))

  defp draft_text_tokens(_other), do: 0

  @spec draft_image_tokens(term()) :: non_neg_integer()
  defp draft_image_tokens(count) when is_integer(count) and count > 0,
    do: count * chars_tokens(@image_chars)

  defp draft_image_tokens(_other), do: 0

  @spec draft_attachment_tokens(map()) :: non_neg_integer()
  defp draft_attachment_tokens(normalized) do
    base =
      case Map.get(normalized, :attachment_chars) do
        chars when is_integer(chars) and chars > 0 -> chars
        _other -> 0
      end

    items =
      case Map.get(normalized, :attachments) do
        list when is_list(list) -> list
        _other -> []
      end

    chars_tokens(base + sum_attachment_chars(items))
  end

  @spec sum_attachment_chars([term()]) :: non_neg_integer()
  defp sum_attachment_chars(attachments) do
    Enum.reduce(attachments, 0, fn
      item, acc when is_integer(item) and item > 0 -> acc + item
      item, acc when is_binary(item) -> acc + String.length(item)
      %{bytes: bytes}, acc when is_integer(bytes) and bytes > 0 -> acc + bytes
      _other, acc -> acc
    end)
  end

  # The last assistant response with usage, unless a later compaction or a prefix change makes it stale.
  @spec trusted_usage([Message.t()], String.t() | :unknown | :any) ::
          {non_neg_integer(), pos_integer()} | nil
  defp trusted_usage(messages, epoch) do
    indexed = Enum.with_index(messages)

    case indexed |> Enum.reverse() |> Enum.find(fn {message, _index} -> usage(message) end) do
      {%Message{metadata: %{@usage_key => usage}}, index} ->
        # Usage reported before a later compaction, or under another prefix, is stale.
        if index > compaction_boundary(indexed) and
             (epoch == :any or usage["epoch"] == epoch_value(epoch)),
           do: {index, usage["tokens"]}

      nil ->
        nil
    end
  end

  @spec usage(Message.t()) :: map() | nil
  defp usage(%Message{role: :assistant, metadata: %{@usage_key => %{"tokens" => tokens} = usage}})
       when is_integer(tokens) and tokens > 0,
       do: usage

  defp usage(%Message{}), do: nil

  # The index of the last message whose usage predates the latest compaction: the summary and
  # the history it kept as it was. -1 when the conversation was never compacted.
  @spec compaction_boundary([{Message.t(), non_neg_integer()}]) :: integer()
  defp compaction_boundary(indexed) do
    Enum.reduce(indexed, -1, fn {message, index}, boundary ->
      case entry(message) do
        %{"kept_messages" => kept} when is_integer(kept) -> index + kept
        %{} -> index
        nil -> boundary
      end
    end)
  end

  @doc """
  Estimates one message's tokens as pi's `estimateTokens` does: characters divided by 4, rounded up.

  Text, thinking, tool call names and arguments count their characters, and each image or other media part counts #{@image_chars} characters.
  """
  @spec estimate_tokens(Message.t()) :: non_neg_integer()
  def estimate_tokens(%Message{} = message) do
    # A provider compaction counts the visible history it replays, not its encrypted state.
    case entry(message) do
      %{"native" => true, "tokens_after" => tokens} when is_integer(tokens) -> tokens
      _other -> chars_tokens(message_chars(message))
    end
  end

  @spec sum_tokens([Message.t()]) :: non_neg_integer()
  defp sum_tokens(messages), do: Enum.reduce(messages, 0, &(estimate_tokens(&1) + &2))

  @spec chars_tokens(non_neg_integer()) :: non_neg_integer()
  defp chars_tokens(chars), do: div(chars + 3, 4)

  @spec message_chars(Message.t()) :: non_neg_integer()
  defp message_chars(%Message{content: content, tool_calls: calls}) do
    content_chars(content) +
      Enum.reduce(List.wrap(calls), 0, fn call, acc -> acc + call_chars(call) end)
  end

  @spec content_chars([term()]) :: non_neg_integer()
  defp content_chars(parts) when is_list(parts),
    do: Enum.reduce(parts, 0, &(part_chars(&1) + &2))

  @spec part_chars(term()) :: non_neg_integer()
  defp part_chars(%ContentPart{type: type, text: text})
       when type in [:text, :thinking] and is_binary(text),
       do: String.length(text)

  defp part_chars(%ContentPart{type: type}) when type in @media_part_types, do: @image_chars
  defp part_chars(_other), do: 0

  @spec call_chars(term()) :: non_neg_integer()
  defp call_chars(call) do
    function = Map.get(call, :function, %{})
    name = Map.get(function, :name) || ""

    args =
      case Map.get(function, :arguments) do
        json when is_binary(json) -> json
        nil -> ""
        args -> JSON.encode!(args)
      end

    String.length(name) + String.length(args)
  end

  # ── Trigger ──────────────────────────────────────────────────────────────────

  @doc "Whether automatic compaction should run: the estimate exceeds the window minus the reserve."
  @spec should_compact?(non_neg_integer(), pos_integer() | nil, Settings.t()) :: boolean()
  def should_compact?(tokens, context_window, %Settings{enabled: true, reserve_tokens: reserve})
      when is_integer(tokens) and is_integer(context_window) and context_window > 0,
      do: tokens > context_window - reserve

  def should_compact?(_tokens, _context_window, %Settings{}), do: false

  @overflow_patterns [
    ~r/prompt is too long/i,
    ~r/input is too long/i,
    ~r/maximum context length/i,
    ~r/context[ _]length[ _]exceeded/i,
    ~r/exceeds? (the )?(model'?s? )?context (window|length|limit)/i,
    ~r/too many (input )?tokens(?! per)/i,
    ~r/reduce the length of the messages/i
  ]

  @doc """
  Whether a failed request's reason means the conversation did not fit the model's context window.

  It covers Minga's own admission refusals for retained history, a response cut off by its length limit, and provider errors whose message reports a context overflow. A matching failure is recovered with one compaction and one retry.
  """
  @spec overflow?(term()) :: boolean()
  def overflow?({:request_admission_refused, {:history_exceeded, _detail}}), do: true

  def overflow?({:request_admission_refused, reason})
      when reason in [:input_limit_exceeded, :context_reservation_exceeded],
      do: true

  def overflow?({:incomplete_response, :length}), do: true

  def overflow?({wrapper, reason}) when wrapper in [:http_streaming_failed, :exit],
    do: overflow?(reason)

  def overflow?(%{cause: cause} = reason),
    do: overflow?(cause) or overflow?(Map.delete(reason, :cause))

  def overflow?(%{status: 413}), do: true

  def overflow?(%{} = reason) do
    reason
    |> Map.take([:message, :reason, :response_body, "message", "error", "response_body"])
    |> Map.values()
    |> Enum.any?(&overflow?/1)
  end

  def overflow?(text) when is_binary(text),
    do: Enum.any?(@overflow_patterns, &Regex.match?(&1, text))

  def overflow?(_reason), do: false

  # ── Preparation ──────────────────────────────────────────────────────────────

  @doc """
  Chooses the cut and the messages to summarize, or reports that there is nothing older than the kept history.

  The history after the leading system messages and any previous summary is walked backward; the first valid cut at or after the point where `keep_recent_tokens` is reached starts the kept history.
  """
  @spec prepare([Message.t()], Settings.t()) ::
          {:ok, Preparation.t()} | {:error, :nothing_to_compact}
  def prepare(messages, %Settings{keep_recent_tokens: keep}) when is_list(messages) do
    {system, rest} = Enum.split_while(messages, &(&1.role == :system))
    {previous, entries} = split_previous(rest)
    entries = List.to_tuple(entries)
    cut = find_cut(entries, keep)
    turn_start = turn_start(entries, cut)
    history_end = if turn_start >= 0, do: turn_start, else: cut
    to_summarize = slice(entries, 0, history_end)
    turn_prefix = if turn_start >= 0, do: slice(entries, turn_start, cut), else: []

    if to_summarize == [] and turn_prefix == [] do
      {:error, :nothing_to_compact}
    else
      {read, modified} = previous_file_lists(previous, to_summarize ++ turn_prefix)

      {:ok,
       %Preparation{
         system: system,
         previous: previous,
         to_summarize: to_summarize,
         turn_prefix: turn_prefix,
         kept: slice(entries, cut, tuple_size(entries)),
         tokens_before: estimate_context_tokens(messages),
         read_files: read,
         modified_files: modified
       }}
    end
  end

  @spec split_previous([Message.t()]) :: {entry() | nil, [Message.t()]}
  defp split_previous([first | rest] = messages) do
    case entry(first) do
      nil -> {nil, messages}
      entry -> {entry, rest}
    end
  end

  defp split_previous([]), do: {nil, []}

  # pi's findCutPoint: walk backward to the keep-recent budget, then cut at the closest valid
  # cut point at or after that message; with no budget overrun, keep from the first cut point.
  @spec find_cut(tuple(), non_neg_integer()) :: non_neg_integer()
  defp find_cut(entries, keep) do
    size = tuple_size(entries)
    cut_points = for index <- 0..(size - 1)//1, cut_point?(elem(entries, index)), do: index

    case cut_points do
      [] -> 0
      [first | _] -> budget_cut(entries, size - 1, 0, keep, cut_points, first)
    end
  end

  @spec budget_cut(
          tuple(),
          integer(),
          non_neg_integer(),
          non_neg_integer(),
          [non_neg_integer()],
          non_neg_integer()
        ) ::
          non_neg_integer()
  defp budget_cut(_entries, index, _total, _keep, _cut_points, default) when index < 0,
    do: default

  defp budget_cut(entries, index, total, keep, cut_points, default) do
    total = total + estimate_tokens(elem(entries, index))

    if total >= keep,
      do: first_cut_at_or_after(cut_points, index),
      else: budget_cut(entries, index - 1, total, keep, cut_points, default)
  end

  # The closest cut point at or after `index`, or the last one when every cut point is earlier.
  @spec first_cut_at_or_after([non_neg_integer()], non_neg_integer()) :: non_neg_integer()
  defp first_cut_at_or_after(cut_points, index) do
    [last | earlier] = Enum.reverse(cut_points)

    Enum.reduce_while(earlier, last, fn
      cut, _closest when cut >= index -> {:cont, cut}
      _cut, closest -> {:halt, closest}
    end)
  end

  @spec cut_point?(Message.t()) :: boolean()
  defp cut_point?(%Message{role: role}), do: role in [:user, :assistant]

  # A cut at an assistant message splits the user-message span it belongs to.
  @spec turn_start(tuple(), non_neg_integer()) :: integer()
  defp turn_start(entries, cut) when cut < tuple_size(entries) do
    case elem(entries, cut) do
      %Message{role: :user} -> -1
      _assistant -> Enum.find(cut..0//-1, -1, &match?(%Message{role: :user}, elem(entries, &1)))
    end
  end

  defp turn_start(_entries, _cut), do: -1

  @spec slice(tuple(), non_neg_integer(), non_neg_integer()) :: [Message.t()]
  defp slice(entries, from, to) when from < to,
    do: for(index <- from..(to - 1), do: elem(entries, index))

  defp slice(_entries, _from, _to), do: []

  # ── Summary ──────────────────────────────────────────────────────────────────

  @doc """
  Produces the summary for a preparation with one summary request, or two for a split turn.

  `focus` is the optional `/compact` instruction. The returned text already ends with the cumulative read and modified file lists.
  """
  @spec summarize(Preparation.t(), summarize_fn(), String.t() | nil) ::
          {:ok, String.t(), usage()} | {:error, term()}
  def summarize(%Preparation{} = prep, summarize, focus \\ nil) when is_function(summarize, 2) do
    previous = prep.previous && prep.previous["summary"]

    with {:ok, text, usage} <- summarize_parts(prep, previous, summarize, focus) do
      {:ok, text <> format_files(prep.read_files, prep.modified_files), usage}
    end
  end

  @spec summarize_parts(Preparation.t(), String.t() | nil, summarize_fn(), String.t() | nil) ::
          {:ok, String.t(), usage()} | {:error, term()}
  defp summarize_parts(%Preparation{turn_prefix: []} = prep, previous, summarize, focus),
    do: history_summary(prep.to_summarize, previous, summarize, focus)

  defp summarize_parts(%Preparation{} = prep, previous, summarize, focus) do
    with {:ok, history, history_usage} <- split_history(prep, previous, summarize, focus),
         {:ok, prefix, prefix_usage} <-
           request(turn_prefix_prompt(prep.turn_prefix, focus), summarize) do
      {:ok, "#{history}\n\n---\n\n**Turn Context (split turn):**\n\n#{prefix}",
       add_usage(history_usage, prefix_usage)}
    end
  end

  @spec split_history(Preparation.t(), String.t() | nil, summarize_fn(), String.t() | nil) ::
          {:ok, String.t(), usage()} | {:error, term()}
  defp split_history(%Preparation{to_summarize: []}, previous, _summarize, _focus),
    do: {:ok, previous || "No prior history.", %{}}

  defp split_history(%Preparation{to_summarize: messages}, previous, summarize, focus),
    do: history_summary(messages, previous, summarize, focus)

  @spec history_summary([Message.t()], String.t() | nil, summarize_fn(), String.t() | nil) ::
          {:ok, String.t(), usage()} | {:error, term()}
  defp history_summary(messages, previous, summarize, focus) do
    base = if previous, do: @update_prompt, else: @summary_prompt

    previous_block =
      if previous, do: "<previous-summary>\n#{previous}\n</previous-summary>\n\n", else: ""

    "<conversation>\n#{serialize(messages)}\n</conversation>\n\n#{previous_block}#{with_focus(base, focus)}"
    |> request(summarize)
  end

  @spec turn_prefix_prompt([Message.t()], String.t() | nil) :: String.t()
  defp turn_prefix_prompt(messages, focus),
    do:
      "# Conversation\n#{serialize(messages)}\n\n# Instructions\n#{with_focus(@turn_prefix_prompt, focus)}"

  @spec with_focus(String.t(), String.t() | nil) :: String.t()
  defp with_focus(prompt, focus) when is_binary(focus) do
    case String.trim(focus) do
      "" -> prompt
      focus -> "#{prompt}\n\nAdditional focus: #{focus}"
    end
  end

  defp with_focus(prompt, nil), do: prompt

  @doc """
  Sends one summary request: pi's summarization system prompt and `prompt` as the user message.

  The trimmed text comes back, and an empty answer is an error.
  """
  @spec request(String.t(), summarize_fn(), pos_integer()) ::
          {:ok, String.t(), usage()} | {:error, term()}
  def request(prompt, summarize, max_tokens \\ @summary_max_tokens) do
    case summarize.([Context.system(@system_prompt), Context.user(prompt)],
           max_tokens: max_tokens
         ) do
      {:ok, text, usage} when is_binary(text) ->
        if String.trim(text) == "",
          do: {:error, :empty_summary},
          else: {:ok, String.trim(text), usage}

      {:error, _reason} = error ->
        error
    end
  end

  @spec add_usage(usage(), usage()) :: usage()
  defp add_usage(left, right), do: Map.merge(left, right, fn _key, a, b -> a + b end)

  # ── Installation ─────────────────────────────────────────────────────────────

  @doc """
  Returns the compacted history: system messages, the summary message, then the kept messages unchanged.

  The summary message records the compaction entry: summary, tokens before, the summary request's usage, the file lists, the number of kept messages that follow it, and whether a hook supplied the summary.
  """
  @spec install(Preparation.t(), String.t(), usage(), keyword()) :: [Message.t()]
  def install(%Preparation{} = prep, summary, usage, opts \\ [])
      when is_binary(summary) and is_map(usage) do
    entry = %{
      "summary" => summary,
      "tokens_before" => prep.tokens_before,
      "usage" => usage,
      "read_files" => prep.read_files,
      "modified_files" => prep.modified_files,
      "kept_messages" => length(prep.kept),
      "from_hook" => Keyword.get(opts, :from_hook, false)
    }

    message = Context.user(@summary_prefix <> summary <> @summary_suffix, %{@entry_key => entry})
    Enum.concat(prep.system, [message | prep.kept])
  end

  @doc """
  Records the compaction entry on a provider compaction (omp's server-side compaction).

  `message` is the provider's replacement history as one assistant response, and `retained_tokens` estimates the visible history it replays. The provider's payload is opaque, so the entry's summary is a lead-in plus the cumulative file lists, as omp stores it. The message is appended after the history it replaced: a model that cannot read it reads that history instead (`MingaAgent.Session.PortableHistory.view/2`).
  """
  @spec install_native(Preparation.t(), Message.t(), usage(), non_neg_integer()) :: Message.t()
  def install_native(
        %Preparation{} = prep,
        %Message{role: :assistant, metadata: metadata} = message,
        usage,
        retained_tokens
      )
      when is_map(usage) and is_integer(retained_tokens) do
    entry = %{
      "summary" => @native_summary <> format_files(prep.read_files, prep.modified_files),
      "native" => true,
      "tokens_before" => prep.tokens_before,
      "tokens_after" => retained_tokens,
      "usage" => usage,
      "read_files" => prep.read_files,
      "modified_files" => prep.modified_files,
      "kept_messages" => 0,
      "from_hook" => false
    }

    %{message | metadata: Map.put(metadata || %{}, @entry_key, entry)}
  end

  @doc "The compaction entry a summary message or a provider compaction carries, or `nil` for any other message."
  @spec entry(Message.t()) :: entry() | nil
  def entry(%Message{role: :user, metadata: %{@entry_key => %{"summary" => _} = entry}}),
    do: entry

  def entry(%Message{
        role: :assistant,
        metadata: %{@entry_key => %{"summary" => _, "native" => true} = entry}
      }),
      do: entry

  def entry(%Message{}), do: nil

  # ── Serialization ────────────────────────────────────────────────────────────

  @doc """
  Serializes messages as labeled text for a summary request, as pi's `serializeConversation` does.

  Thinking is omitted, and each tool result is cut to #{@tool_result_max_chars} characters with a marker naming how many were dropped.
  """
  @spec serialize([Message.t()]) :: String.t()
  def serialize(messages) when is_list(messages) do
    messages
    |> Enum.flat_map(&serialize_message/1)
    |> Enum.join("\n\n")
  end

  @spec serialize_message(Message.t()) :: [String.t()]
  defp serialize_message(%Message{role: :user} = message) do
    case text(message) do
      "" -> []
      text -> ["[User]: #{text}"]
    end
  end

  defp serialize_message(%Message{role: :assistant} = message) do
    text =
      if Enum.any?(List.wrap(message.content), &match?(%ContentPart{type: :text}, &1)),
        do: ["[Assistant]: #{text(message)}"],
        else: []

    calls =
      case message.tool_calls do
        [_ | _] = calls ->
          ["[Assistant tool calls]: " <> Enum.map_join(calls, "; ", &format_call/1)]

        _none ->
          []
      end

    text ++ calls
  end

  defp serialize_message(%Message{role: :tool} = message) do
    case text(message) do
      "" -> []
      text -> ["[Tool result]: #{truncate(text)}"]
    end
  end

  defp serialize_message(%Message{}), do: []

  @spec format_call(term()) :: String.t()
  defp format_call(call) do
    function = Map.get(call, :function, %{})
    name = Map.get(function, :name, "unknown")

    args =
      case call_arguments(call) do
        %{} = args when map_size(args) > 0 ->
          args
          |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
          |> Enum.map_join(", ", fn {key, value} -> "#{key}=#{JSON.encode!(value)}" end)

        _other ->
          ""
      end

    "#{name}(#{args})"
  end

  @spec call_arguments(term()) :: map()
  defp call_arguments(call) do
    case call |> Map.get(:function, %{}) |> Map.get(:arguments) do
      %{} = args ->
        args

      json when is_binary(json) ->
        case JSON.decode(json) do
          {:ok, %{} = args} -> args
          _invalid -> %{}
        end

      _other ->
        %{}
    end
  end

  @spec truncate(String.t()) :: String.t()
  defp truncate(text) do
    length = String.length(text)

    if length <= @tool_result_max_chars,
      do: text,
      else:
        "#{String.slice(text, 0, @tool_result_max_chars)}\n\n[... #{length - @tool_result_max_chars} more characters truncated]"
  end

  @spec text(Message.t()) :: String.t()
  defp text(%Message{content: content}) when is_binary(content), do: content

  defp text(%Message{content: parts}) when is_list(parts) do
    parts
    |> Enum.flat_map(fn
      %ContentPart{type: :text, text: text} when is_binary(text) -> [text]
      _other -> []
    end)
    |> Enum.join("\n")
  end

  defp text(%Message{}), do: ""

  # ── File tracking ────────────────────────────────────────────────────────────

  @spec previous_file_lists(entry() | nil, [Message.t()]) :: {[String.t()], [String.t()]}
  defp previous_file_lists(previous, messages) do
    seeds =
      if previous && previous["from_hook"] != true,
        do: [{previous["read_files"] || [], previous["modified_files"] || []}],
        else: []

    file_lists(seeds, messages)
  end

  @doc """
  The cumulative read and modified file lists, as pi's `computeFileLists` builds them.

  `seeds` are the lists recorded by earlier summaries, and the file tool calls in `messages` are added to them. A file that was modified is listed only as modified.
  """
  @spec file_lists([{[String.t()], [String.t()]}], [Message.t()]) :: {[String.t()], [String.t()]}
  def file_lists(seeds, messages) when is_list(seeds) and is_list(messages) do
    initial =
      Enum.reduce(seeds, {MapSet.new(), MapSet.new()}, fn {read, modified}, {r, m} ->
        {MapSet.union(r, MapSet.new(read)), MapSet.union(m, MapSet.new(modified))}
      end)

    {read, modified} =
      for %Message{role: :assistant, tool_calls: [_ | _] = calls} <- messages,
          call <- calls,
          reduce: initial do
        acc -> add_file_op(acc, call)
      end

    {read |> MapSet.difference(modified) |> Enum.sort(), Enum.sort(modified)}
  end

  @spec add_file_op({MapSet.t(), MapSet.t()}, term()) :: {MapSet.t(), MapSet.t()}
  defp add_file_op({read, modified}, call) do
    name = call |> Map.get(:function, %{}) |> Map.get(:name)

    case call_arguments(call) do
      %{"path" => path} when is_binary(path) and name in @read_tools ->
        {MapSet.put(read, path), modified}

      %{"path" => path} when is_binary(path) and name in @modify_tools ->
        {read, MapSet.put(modified, path)}

      _other ->
        {read, modified}
    end
  end

  @doc "Formats the file lists that end a summary, as pi's `formatFileOperations` does."
  @spec format_files([String.t()], [String.t()]) :: String.t()
  def format_files(read, modified) do
    sections =
      [{"read-files", read}, {"modified-files", modified}]
      |> Enum.reject(fn {_tag, files} -> files == [] end)
      |> Enum.map(fn {tag, files} -> "<#{tag}>\n#{Enum.join(files, "\n")}\n</#{tag}>" end)

    case sections do
      [] -> ""
      sections -> "\n\n" <> Enum.join(sections, "\n\n")
    end
  end
end
