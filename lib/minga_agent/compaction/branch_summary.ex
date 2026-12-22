defmodule MingaAgent.Compaction.BranchSummary do
  @moduledoc """
  Pure branch summarization, following pi's design (earendil-works/pi `packages/coding-agent/src/core/compaction/branch-summarization.ts`).

  When the user leaves a branch of a conversation, the work on it can be carried into the branch they go to as one summary:

  1. `prepare/2` takes the model messages between the common ancestor and the position being left, and walks them from newest to oldest until the token budget (the context window minus 16,384 reserved tokens) is spent, so the most recent work is kept when the branch is long. Tool results are skipped, since the assistant's tool calls carry their context, and an earlier summary is kept at the budget's edge while less than 90% of the budget is used. The read and modified file lists accumulate across earlier branch summaries in the branch.
  2. `summarize/3` asks the model for a summary in pi's format and returns it with pi's preamble and the file lists.
  3. `message/3` is the branch-summary entry Session appends at the navigation point: a user message in pi's wording that carries the entry in its metadata.

  Nothing here touches Session state or the network.
  """

  alias MingaAgent.Compaction
  alias MingaAgent.Session.PortableHistory
  alias ReqLLM.Context
  alias ReqLLM.Message

  defmodule Preparation do
    @moduledoc "What one branch summary covers, computed before any model call."

    @enforce_keys [:messages, :tokens, :read_files, :modified_files]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            messages: [ReqLLM.Message.t()],
            tokens: non_neg_integer(),
            read_files: [String.t()],
            modified_files: [String.t()]
          }
  end

  @typedoc "The branch-summary entry recorded on its message."
  @type entry :: %{String.t() => term()}

  @entry_key "minga_branch_summary"
  @default_context_window 128_000
  @reserve_tokens 16_384
  @summary_max_tokens 8_192

  # pi's wording (MIT), so a branch summary reads the same in both tools.
  @preamble "The user explored a different conversation branch before returning here.\nSummary of that exploration:\n\n"
  @message_prefix "The following is a summary of a branch that this conversation came back from:\n\n<summary>\n"
  @message_suffix "\n</summary>"

  @prompt """
  Create a structured summary of this conversation branch for context when returning later.

  Use this EXACT format:

  ## Goal
  [What was the user trying to accomplish in this branch?]

  ## Constraints & Preferences
  - [Any constraints, preferences, or requirements mentioned]
  - [Or "(none)" if none were mentioned]

  ## Progress
  ### Done
  - [x] [Completed tasks/changes]

  ### In Progress
  - [ ] [Work that was started but not finished]

  ### Blocked
  - [Issues preventing progress, if any]

  ## Key Decisions
  - **[Decision]**: [Brief rationale]

  ## Next Steps
  1. [What should happen next to continue this work]

  Keep each section concise. Preserve exact file paths, function names, and error messages.\
  """

  @doc """
  Chooses the messages to summarize from the branch being left, or reports that it holds nothing to summarize.

  `abandoned` are the model messages after the common ancestor, oldest first. `context_window` is the summarizing model's window, or `nil` for pi's 128,000-token default.
  """
  @spec prepare([Message.t()], pos_integer() | nil) ::
          {:ok, Preparation.t()} | {:error, :nothing_to_summarize}
  def prepare(abandoned, context_window) when is_list(abandoned) do
    budget = max((context_window || @default_context_window) - @reserve_tokens, 1)
    candidates = Enum.reject(abandoned, &(&1.role in [:system, :tool]))
    {messages, tokens} = within_budget(Enum.reverse(candidates), budget, [], 0)

    if messages == [] do
      {:error, :nothing_to_summarize}
    else
      seeds =
        for message <- abandoned,
            %{"from_hook" => from_hook} = entry <- [entry(message)],
            from_hook != true,
            do: {entry["read_files"] || [], entry["modified_files"] || []}

      {read, modified} = Compaction.file_lists(seeds, messages)

      {:ok,
       %Preparation{
         messages: messages,
         tokens: tokens,
         read_files: read,
         modified_files: modified
       }}
    end
  end

  # Newest first: stop at the first message that does not fit, keeping an earlier summary at
  # the edge while less than 90% of the budget is used.
  @spec within_budget([Message.t()], pos_integer(), [Message.t()], non_neg_integer()) ::
          {[Message.t()], non_neg_integer()}
  defp within_budget([], _budget, kept, total), do: {kept, total}

  defp within_budget([message | older], budget, kept, total) do
    tokens = Compaction.estimate_tokens(message)

    cond do
      total + tokens <= budget ->
        within_budget(older, budget, [message | kept], total + tokens)

      summary?(message) and total < budget * 0.9 ->
        {[message | kept], total + tokens}

      true ->
        {kept, total}
    end
  end

  @spec summary?(Message.t()) :: boolean()
  defp summary?(message), do: Compaction.entry(message) != nil or entry(message) != nil

  @doc """
  Produces the branch summary with one summary request.

  `instructions` is optional text appended as pi's "Additional focus". The returned text starts with pi's preamble and ends with the cumulative read and modified file lists.
  """
  @spec summarize(Preparation.t(), Compaction.summarize_fn(), String.t() | nil) ::
          {:ok, String.t(), Compaction.usage()} | {:error, term()}
  def summarize(%Preparation{} = prep, summarize, instructions \\ nil)
      when is_function(summarize, 2) do
    prompt =
      "<conversation>\n#{Compaction.serialize(prep.messages)}\n</conversation>\n\n#{with_focus(instructions)}"

    with {:ok, text, usage} <- Compaction.request(prompt, summarize, @summary_max_tokens) do
      {:ok, @preamble <> text <> Compaction.format_files(prep.read_files, prep.modified_files),
       usage}
    end
  end

  @spec with_focus(String.t() | nil) :: String.t()
  defp with_focus(instructions) when is_binary(instructions) do
    case String.trim(instructions) do
      "" -> @prompt
      focus -> "#{@prompt}\n\nAdditional focus: #{focus}"
    end
  end

  defp with_focus(nil), do: @prompt

  @doc """
  The branch-summary entry Session appends at the navigation point.

  It is a user message in pi's wording, so every model reads it, and it records the summary, the file lists, the summary request's usage and whether a hook supplied it.
  """
  @spec message(String.t(), Preparation.t() | nil, keyword()) :: Message.t()
  def message(summary, prep, opts \\ []) when is_binary(summary) do
    entry = %{
      "summary" => summary,
      "read_files" => if(prep, do: prep.read_files, else: []),
      "modified_files" => if(prep, do: prep.modified_files, else: []),
      "usage" => Keyword.get(opts, :usage, %{}),
      "from_hook" => Keyword.get(opts, :from_hook, false)
    }

    message = Context.user(@message_prefix <> summary <> @message_suffix, %{@entry_key => entry})

    case prep do
      %Preparation{messages: summarized} ->
        PortableHistory.stamp_summary_gateway_origins(
          message,
          summarized,
          Keyword.get(opts, :gateway_producer)
        )

      nil ->
        message
    end
  end

  @doc "The branch-summary entry a message carries, or `nil` for any other message."
  @spec entry(Message.t()) :: entry() | nil
  def entry(%Message{role: :user, metadata: %{@entry_key => %{"summary" => _} = entry}}),
    do: entry

  def entry(%Message{}), do: nil
end
