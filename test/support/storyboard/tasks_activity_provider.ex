defmodule Minga.Test.Storyboard.TasksActivityProvider do
  @moduledoc false

  alias MingaAgent.Hooks.{Hook, PreToolUsePayload, Result}
  alias MingaAgent.Test.ModelSelectionFixture
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamResponse.MetadataHandle

  @path "lib/native/usage_limit/provider_retry_and_reset_times/retry_classifier.ex"
  @old "def retry?(_reason), do: true"
  @new "def retry?(reason), do: reason != :usage_limit_reached"

  @spec opts() :: keyword()
  def opts do
    hook = %Hook{event: :pre_tool_use, tool_pattern: "edit_file", command: "hold fixture edit"}

    [
      model_resolver_opts: ModelSelectionFixture.resolver_opts(display_name: "Offline edit"),
      credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
      config: %MingaAgent.Config{
        tool_approval: :none,
        tool_permissions: %{"edit_file" => :ask},
        agent_hooks: [hook]
      },
      skip_api_key_env: true,
      max_retries: 0,
      llm_client: &respond/3,
      hook_runner: &hold_edit/2
    ]
  end

  @spec prepare_files(Path.t()) :: :ok
  def prepare_files(root) do
    path = Path.join(root, @path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "defmodule RetryClassifier do\n  #{@old}\nend\n")
  end

  @spec task_clock() :: MingaEditor.State.AgentConnection.task_clock()
  def task_clock, do: fn _sample -> 1_700_000_000_250 end

  # The ordinary approved tool worker is held at its pre-tool hook until the fixture's Session cancels it. No file mutation or provider completion is fabricated.
  @spec hold_edit(Hook.t(), PreToolUsePayload.t()) :: Result.t()
  defp hold_edit(hook, _payload) do
    receive do
      :release_fixture_edit -> Result.allow(hook)
    end
  end

  @spec respond(LLMDB.Model.t(), [ReqLLM.Message.t()], keyword()) ::
          {:ok, ReqLLM.StreamResponse.t()} | {:error, term()}
  defp respond(model, messages, opts) do
    case Minga.Test.SessionCase.admit_mock_request!(messages, opts) do
      :ok ->
        call =
          case List.last(messages) do
            %{role: :user} ->
              StreamChunk.tool_call("read_file", %{"path" => @path}, %{id: "read-retry"})

            %{role: :tool, tool_call_id: "read-retry"} ->
              plan = %{
                "expected_revision" => 0,
                "tasks" => [
                  %{"id" => "read", "description" => "Read the retry rules", "status" => "done"},
                  %{
                    "id" => "edit",
                    "description" => "Edit the classifier",
                    "status" => "in_progress"
                  },
                  %{"id" => "test", "description" => "Run its tests", "status" => "pending"}
                ]
              }

              StreamChunk.tool_call("todo_write", plan, %{id: "plan-retry"})

            %{role: :tool, tool_call_id: "plan-retry"} ->
              %{content: content} =
                Enum.find(messages, &match?(%{role: :tool, tool_call_id: "read-retry"}, &1))

              text = for %{type: :text, text: text} <- content, into: "", do: text
              [_, revision] = Regex.run(~r/\[expected_revision: ([^\]\s]+)\]/, text)

              args = %{
                "path" => @path,
                "expected_revision" => revision,
                "edits" => [%{"old_text" => @old, "new_text" => @new}]
              }

              StreamChunk.tool_call("edit_file", args, %{id: "edit-retry"})
          end

        {:ok, handle} = MetadataHandle.start_link(fn -> %{usage: %{}, finish_reason: :stop} end)

        {:ok,
         %ReqLLM.StreamResponse{
           stream: [call, StreamChunk.meta(%{finish_reason: :tool_use})],
           metadata_handle: handle,
           cancel: fn -> :ok end,
           model: model,
           context: ReqLLM.Context.new()
         }}

      {:error, _reason} = error ->
        error
    end
  end
end
