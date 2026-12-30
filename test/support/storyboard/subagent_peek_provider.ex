defmodule Minga.Test.Storyboard.SubagentPeekProvider do
  @moduledoc false

  alias MingaAgent.Test.ModelSelectionFixture
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamResponse.MetadataHandle

  @subagents [
    "Editorial and Jargon Roaster",
    "Fact-Check Auditor",
    "Competitive Fairness Critic",
    "Technical Change Skeptic"
  ]
  @sources ["index.html", "guide.html", "compare.html"]
  @brief """
  Review the site as a skeptical reader. Find unclear jargon and comparisons without evidence.

  ### Checklist

  - Verify every headline against **measured** output (`mix test.debug`).
  - Flag *unproven* claims in `compare.html`.

  | File | Focus | Status |
  | :--- | :---: | ---: |
  | `index.html` | Opening claim | Pending |
  | `compare.html` | Benchmarks | Flagged |

  ```elixir
  # Keep claims grounded in committed numbers
  assert startup_ms <= budget_ms
  ```
  """
  @scout_task "You are a scout. Read only and report your findings.\n\n## Task\n\nReview the remote-host indicator at a narrow chat width."
  @report "Lead with what the editor does for the reader. Replace unsupported comparisons with measured startup numbers."

  @spec task_clock(integer(), non_neg_integer()) :: MingaEditor.State.AgentConnection.task_clock()
  def task_clock(started_at \\ System.os_time(:millisecond), elapsed_ms \\ 250) do
    ended_at = started_at + elapsed_ms

    fn
      {:subagent_started, _handle} -> started_at
      _sample -> ended_at
    end
  end

  @spec opts() :: keyword()
  def opts do
    [
      model_resolver_opts: ModelSelectionFixture.resolver_opts(display_name: "Offline review"),
      credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
      config: %MingaAgent.Config{tool_approval: :none},
      skip_api_key_env: true,
      max_retries: 0,
      llm_client: &respond/3
    ]
  end

  @spec prepare_files(Path.t()) :: :ok
  def prepare_files(root) do
    for path <- @sources do
      File.write!(Path.join(root, path), "<p>Start fast on your first edit.</p>\n")
    end

    :ok
  end

  @spec respond(LLMDB.Model.t(), [ReqLLM.Message.t()], keyword()) ::
          {:ok, ReqLLM.StreamResponse.t()} | {:error, term()}
  defp respond(model, messages, opts) do
    case Minga.Test.SessionCase.admit_mock_request!(messages, opts) do
      :ok ->
        user = Enum.find(Enum.reverse(messages), &(&1.role == :user))

        prompt =
          if user,
            do: for(%{type: :text, text: text} <- user.content, into: "", do: text),
            else: ""

        last = List.last(messages)

        cond do
          String.starts_with?(prompt, "Review the marketing site") ->
            respond_as_parent(model, last)

          String.starts_with?(prompt, "Host notice") ->
            stream(model, [StreamChunk.text("Noted.")], :stop)

          briefed?(prompt, hd(@subagents)) ->
            respond_as_reviewer(model, last.role)

          briefed?(prompt, @scout_task) or Enum.any?(tl(@subagents), &briefed?(prompt, &1)) ->
            hold_next_report()

          true ->
            stream(model, [StreamChunk.text("Follow-up received by this subagent.")], :stop)
        end

      {:error, _reason} = error ->
        error
    end
  end

  # A child's first prompt carries its task under the Task heading.
  @spec briefed?(String.t(), String.t()) :: boolean()
  defp briefed?(prompt, title), do: String.contains?(prompt, "## Task\n\n" <> title)

  @spec respond_as_parent(LLMDB.Model.t(), ReqLLM.Message.t()) ::
          {:ok, ReqLLM.StreamResponse.t()} | {:error, term()}
  defp respond_as_parent(model, %{role: :user}) do
    opening = StreamChunk.text("I will check facts, fairness and jargon.")

    call =
      StreamChunk.tool_call(
        "task",
        %{"context" => @brief, "tasks" => [%{"task" => @scout_task, "agent" => "scout"}]},
        %{id: "scout-host"}
      )

    stream(model, [opening, call], :tool_use)
  end

  defp respond_as_parent(model, %{role: :tool, tool_call_id: "scout-host"}) do
    read = StreamChunk.tool_call("read_file", %{"path" => "index.html"}, %{id: "parent-read"})
    stream(model, [read], :tool_use)
  end

  defp respond_as_parent(model, %{role: :tool, tool_call_id: "parent-read"}) do
    tasks = for title <- @subagents, do: %{"task" => title}

    call =
      StreamChunk.tool_call("task", %{"context" => @brief, "tasks" => tasks}, %{id: "site-review"})

    stream(model, [call], :tool_use)
  end

  # The parent keeps working while its children run, so the scenario's turn stays the seeded working one.
  defp respond_as_parent(_model, _role), do: hold_next_report()

  @spec respond_as_reviewer(LLMDB.Model.t(), atom()) :: {:ok, ReqLLM.StreamResponse.t()}
  defp respond_as_reviewer(model, :user) do
    calls =
      for {path, index} <- Enum.with_index(@sources, 1) do
        StreamChunk.tool_call("read_file", %{"path" => path}, %{id: "site-source-#{index}"})
      end

    stream(model, calls, :tool_use)
  end

  defp respond_as_reviewer(model, _role), do: stream(model, [StreamChunk.text(@report)], :stop)

  # The Native provider owns and cancels this fetch when the fixture stops its session. Keeping the parent's next step and the other reports pending makes the first real report observable.
  # It holds until then, with no deadline of its own: an expiry let a slow run settle the other children and change the scene.
  @spec hold_next_report() :: {:error, term()}
  defp hold_next_report do
    receive do
      :fixture_closed -> {:error, :fixture_closed}
    end
  end

  @spec stream(LLMDB.Model.t(), [StreamChunk.t()], atom()) :: {:ok, ReqLLM.StreamResponse.t()}
  defp stream(model, chunks, reason) do
    {:ok, handle} = MetadataHandle.start_link(fn -> %{usage: %{}, finish_reason: :stop} end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: chunks ++ [StreamChunk.meta(%{finish_reason: reason})],
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new()
     }}
  end
end
