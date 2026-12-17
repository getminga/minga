defmodule MingaAgent.Tools.ChildAgents do
  @moduledoc """
  The model-facing tools that start and control child agents.

  `task` starts one background child per task and returns their ids at once; each child's final answer reaches the agent as a host notice when it ends, without anyone relaying it. `task_wait` blocks until children end and returns their results, consuming those notices. `task_inspect` shows a child's status and full latest answer without consuming its notice. `task_message` sends a child a follow-up, and `task_stop` stops its current request while keeping its session.

  Every tool acts through the owning `MingaAgent.Session`, which records the children. A child session cannot start children, so these tools refuse there and are hidden from children.
  """

  alias MingaAgent.Session
  alias MingaAgent.Session.ChildLedger
  alias MingaAgent.Session.ChildLedger.Record
  alias MingaAgent.Session.JobNotice
  alias MingaAgent.Subagent.AgentType
  alias MingaAgent.Subagent.Router
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Invocation
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Tools.OutputCapture

  @no_session "Child agents are unavailable: this tool call has no owning agent session."
  @default_wait_seconds 300
  @max_wait_seconds 1_800

  @typep authority :: {pid(), Invocation.t()} | nil

  @doc "Returns the child-agent tool declarations."
  @spec specs() :: [Spec.t()]
  def specs, do: [task(), task_wait(), task_inspect(), task_message(), task_stop()]

  @doc "Returns the names of the child-agent tools."
  @spec names() :: [String.t()]
  def names, do: ~w(task task_wait task_inspect task_message task_stop)

  @spec task() :: Spec.t()
  defp task do
    Spec.new!(
      name: "task",
      description: """
      Hand work to child agents that run in the background while you keep working. One call starts one child per item in `tasks`, all sharing `context`, and returns each child's id at once. Each child's final answer is delivered to you automatically as a host notice when it finishes, fails or is stopped; do not poll for it. Use task_wait only when you cannot continue without results, task_inspect to look at a child without consuming its delivery, task_message to send a child a follow-up, and task_stop to stop one.

      Children work in your working directory with your approvals, and cannot start children of their own. At most #{ChildLedger.max_running()} run at once; extra children wait for a slot. Agent types: `task` (general purpose, the default), `scout` (reads and searches only, for fast exploration), `reviewer` (reads, searches and git reads; no edits; returns a JSON verdict with overall_correctness, explanation, confidence and findings).

      When remote Linux workers are connected, `host: "auto"` (the default) automatically offloads Linux-capable Git worktree tasks to a matching online Linux worker, while macOS-only tasks or edits against uncommitted local editor files stay local. Set `host` to `"local"` or a named worker, `platform` to `"linux"` or `"macos"`, and `worktree` as needed.

      Give each child complete, self-contained instructions: it does not see your conversation, only `context` and its own task.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "context" => %{
            "type" => "string",
            "description" =>
              "Shared background every child receives before its own task: the goal, constraints and relevant facts."
          },
          "tasks" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => ChildLedger.max_retained(),
            "description" => "One child per item.",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "task" => %{
                  "type" => "string",
                  "minLength" => 1,
                  "description" => "Complete instructions for this child."
                },
                "agent" => %{
                  "type" => "string",
                  "enum" => AgentType.names(),
                  "description" => "Agent type for this child. Defaults to task."
                },
                "host" => %{
                  "type" => "string",
                  "description" =>
                    "Where to run this child: \"auto\" (default), \"local\", or a connected remote server name."
                },
                "platform" => %{
                  "type" => "string",
                  "enum" => ["any", "linux", "macos"],
                  "description" => "Required OS platform constraint. Defaults to \"any\"."
                },
                "worktree" => %{
                  "type" => "boolean",
                  "description" =>
                    "Whether this task should run in an isolated Git worktree. Omit for automatic detection."
                }
              },
              "required" => ["task"]
            }
          }
        },
        "required" => ["context", "tasks"]
      },
      source: :builtin,
      category: :agent,
      approval_level: :auto,
      capabilities: [:spawn_agent],
      context_requirements: [:tool_context],
      build: fn context ->
        authority = authority(context)
        fn args -> spawn_children(authority, args) end
      end
    )
  end

  @spec task_wait() :: Spec.t()
  defp task_wait do
    Spec.new!(
      name: "task_wait",
      description: """
      Wait until child agents end and return their results. With no `ids`, waits for every child still queued or running. Returns early with each child's current status when `timeout_seconds` (default #{@default_wait_seconds}) passes. Results returned here are not delivered again as a notice.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "ids" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" =>
              "Child ids returned by task. Omit to wait for every unfinished child."
          },
          "timeout_seconds" => %{
            "type" => "integer",
            "minimum" => 1,
            "maximum" => @max_wait_seconds,
            "description" => "How long to wait at most. Defaults to #{@default_wait_seconds}."
          }
        }
      },
      source: :builtin,
      category: :agent,
      approval_level: :auto,
      capabilities: [],
      context_requirements: [:tool_context],
      build: fn context ->
        authority = authority(context)
        fn args -> wait(authority, args) end
      end
    )
  end

  @spec task_inspect() :: Spec.t()
  defp task_inspect do
    Spec.new!(
      name: "task_inspect",
      description: """
      Show one child agent's status, model and full latest answer, without consuming its delivery: its result still arrives as a notice. With no `id`, lists every child and its status.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "id" => %{"type" => "string", "description" => "The child id returned by task."}
        }
      },
      source: :builtin,
      category: :agent,
      approval_level: :auto,
      effect: :read_only,
      capabilities: [],
      context_requirements: [:tool_context],
      build: fn context ->
        authority = authority(context)
        fn args -> inspect_child(authority, args["id"], context) end
      end
    )
  end

  @spec task_message() :: Spec.t()
  defp task_message do
    Spec.new!(
      name: "task_message",
      description: """
      Send a child agent a message. A working child receives it within its current request. A child that finished, failed or was stopped keeps its session and starts a new request with it; its answer is delivered to you like the first one.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "id" => %{"type" => "string", "description" => "The child id returned by task."},
          "message" => %{
            "type" => "string",
            "minLength" => 1,
            "description" => "What to tell the child."
          }
        },
        "required" => ["id", "message"]
      },
      source: :builtin,
      category: :agent,
      approval_level: :auto,
      capabilities: [:spawn_agent],
      context_requirements: [:tool_context],
      build: fn context ->
        authority = authority(context)
        fn args -> message(authority, args["id"], args["message"]) end
      end
    )
  end

  @spec task_stop() :: Spec.t()
  defp task_stop do
    Spec.new!(
      name: "task_stop",
      description: """
      Stop a child agent's current request. A queued child never starts. A stopped child keeps its session, so task_message can give it a follow-up. Its partial answer is delivered to you as a notice.
      """,
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "id" => %{"type" => "string", "description" => "The child id returned by task."}
        },
        "required" => ["id"]
      },
      source: :builtin,
      category: :agent,
      approval_level: :auto,
      capabilities: [],
      context_requirements: [:tool_context],
      build: fn context ->
        authority = authority(context)
        fn args -> stop(authority, args["id"]) end
      end
    )
  end

  # ── Calls ──────────────────────────────────────────────────────────────────

  @spec spawn_children(authority(), map()) :: {:ok, String.t()} | {:error, String.t()}
  defp spawn_children(authority, %{"context" => context, "tasks" => [_ | _] = items})
       when is_binary(context) do
    with {:ok, tasks} <- parse_tasks(items) do
      case call(authority, {:spawn, context, tasks}) do
        {:ok, records} ->
          {:ok, spawned_text(records)}

        {:error, :child_cannot_spawn} ->
          {:error, "A child agent cannot start children of its own."}

        {:error, {:child_limit, :retained, max}} ->
          {:error,
           "This session already holds #{max} child agents; wait for some to finish before starting more."}

        {:error, message} when is_binary(message) ->
          {:error, message}
      end
    end
  end

  defp spawn_children(_authority, _args),
    do: {:error, "task needs `context` and a non-empty `tasks` list."}

  @spec parse_tasks([term()]) ::
          {:ok, [map()]} | {:error, String.t()}
  defp parse_tasks(items) do
    items
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {item, index}, {:ok, acc} ->
      case parse_task(item) do
        {:ok, task} -> {:cont, {:ok, [task | acc]}}
        {:error, message} -> {:halt, {:error, "Task #{index}: #{message}"}}
      end
    end)
    |> case do
      {:ok, tasks} -> {:ok, Enum.reverse(tasks)}
      error -> error
    end
  end

  @spec parse_task(term()) :: {:ok, map()} | {:error, String.t()}
  defp parse_task(%{"task" => text} = item) when is_binary(text) do
    if String.trim(text) == "" do
      {:error, "the task is empty."}
    else
      with {:ok, agent} <- AgentType.parse(Map.get(item, "agent")),
           {:ok, host} <- Router.parse_host(Map.get(item, "host")),
           {:ok, platform} <- Router.parse_platform(Map.get(item, "platform")),
           {:ok, worktree} <- parse_worktree(Map.get(item, "worktree")) do
        {:ok, %{agent: agent, task: text, host: host, platform: platform, worktree: worktree}}
      end
    end
  end

  defp parse_task(_item), do: {:error, "needs a `task` string."}

  @spec parse_worktree(term()) :: {:ok, boolean() | nil} | {:error, String.t()}
  defp parse_worktree(nil), do: {:ok, nil}
  defp parse_worktree(value) when is_boolean(value), do: {:ok, value}
  defp parse_worktree(other), do: {:error, "worktree must be a boolean; got #{inspect(other)}."}

  @spec spawned_text([Record.t()]) :: String.t()
  defp spawned_text(records) do
    lines =
      Enum.map(records, fn record ->
        "- #{record.id} (#{record.agent}, #{Record.status_name(record)}): #{Record.title(record)}"
      end)

    Enum.join(
      [
        "Started #{length(records)} background child agent(s):"
        | lines
      ] ++
        [
          "",
          "Keep working. Each child's final answer is delivered to you automatically when it ends."
        ],
      "\n"
    )
  end

  @spec wait(authority(), map()) :: {:ok, String.t()} | {:error, String.t()}
  defp wait(authority, args) do
    ids = Map.get(args, "ids") || []
    seconds = Map.get(args, "timeout_seconds") || @default_wait_seconds

    case call(authority, {:wait, ids, seconds * 1_000}) do
      {:ok, %{records: [], timed_out?: false}} ->
        {:ok, "No child agents are running."}

      {:ok, %{records: records, timed_out?: timed_out?}} ->
        header =
          if timed_out?,
            do:
              "Stopped waiting after #{seconds} s. Children still working report when they end.",
            else: "Every child you waited for has ended."

        {:ok, Enum.join([header | Enum.map(records, &wait_entry/1)], "\n\n")}

      {:error, {:child_not_found, id}} ->
        {:error, "Child agent not found: #{id}"}

      {:error, :conversation_replaced} ->
        {:error, "Stopped waiting for child agents because the conversation was replaced."}

      {:error, message} when is_binary(message) ->
        {:error, message}
    end
  end

  @spec wait_entry(Record.t()) :: String.t()
  defp wait_entry(%Record{status: {:ended, outcome}} = record) do
    "#{record.id} (#{record.agent}) #{outcome_word(outcome)}. Its final answer:\n#{JobNotice.child_answer(record)}"
  end

  defp wait_entry(%Record{} = record),
    do: "#{record.id} (#{record.agent}) is still #{Record.status_name(record)}."

  @spec inspect_child(authority(), term(), Context.t()) ::
          {:ok, String.t() | Output.t()} | {:error, String.t()}
  defp inspect_child(authority, id, context) when is_nil(id) or is_binary(id) do
    case call(authority, {:inspect, id}) do
      [] -> {:ok, "No child agents."}
      [_ | _] = records -> {:ok, Enum.map_join(records, "\n", &summary_line/1)}
      {:ok, record} -> retained(detail(record), context)
      {:error, :child_not_found} -> {:error, "Child agent not found: #{id}"}
      {:error, message} when is_binary(message) -> {:error, message}
    end
  end

  defp inspect_child(_authority, id, _context),
    do: {:error, "Child agent not found: #{inspect(id)}"}

  @spec message(authority(), term(), term()) :: {:ok, String.t()} | {:error, String.t()}
  defp message(authority, id, text) when is_binary(id) and is_binary(text) do
    case call(authority, {:message, id, text}) do
      :ok ->
        {:ok, "Message sent to #{id}. Its answer is delivered to you when it ends."}

      {:error, :child_not_found} ->
        {:error, "Child agent not found: #{id}"}

      {:error, :child_starting} ->
        {:error, "#{id} has not started yet; try again once it is running."}

      {:error, :child_busy} ->
        {:error, "#{id} is busy; try again once it ends."}

      {:error, :child_session_gone} ->
        {:error,
         "#{id}'s session has ended, so it cannot take a follow-up. Start a new child instead."}

      {:error, message} when is_binary(message) ->
        {:error, message}
    end
  end

  defp message(_authority, _id, _text),
    do: {:error, "task_message needs an `id` and a `message`."}

  @spec stop(authority(), term()) :: {:ok, String.t()} | {:error, String.t()}
  defp stop(authority, id) when is_binary(id) do
    case call(authority, {:stop, id}) do
      :ok ->
        {:ok,
         "Stopping #{id}. Its partial answer is delivered to you when it stops; task_message can give it a follow-up."}

      {:error, :child_not_found} ->
        {:error, "Child agent not found: #{id}"}

      {:error, :already_ended} ->
        {:error, "#{id} has already ended."}

      {:error, message} when is_binary(message) ->
        {:error, message}
    end
  end

  defp stop(_authority, id), do: {:error, "Child agent not found: #{inspect(id)}"}

  # ── Formatting ─────────────────────────────────────────────────────────────

  @spec summary_line(Record.t()) :: String.t()
  defp summary_line(record) do
    host_suffix = if is_binary(record.remote_host), do: ", on #{record.remote_host}", else: ""

    "#{record.id} (#{record.agent}, #{Record.status_name(record)}#{host_suffix}): #{Record.title(record)}"
  end

  @spec detail(Record.t()) :: String.t()
  defp detail(record) do
    [
      "Child: #{record.id}",
      "Agent: #{record.agent}",
      "Status: #{Record.status_name(record)}",
      if(is_binary(record.remote_host), do: "Host: #{record.remote_host}", else: "Host: local"),
      if(is_binary(record.branch), do: "Branch: #{record.branch}"),
      if(is_binary(record.worktree_path), do: "Worktree: #{record.worktree_path}"),
      "Model: #{record.model || "unknown"}",
      "Started: #{DateTime.to_iso8601(record.started_at)}",
      if(record.finished_at, do: "Ended: #{DateTime.to_iso8601(record.finished_at)}"),
      "Result delivered: #{record.notice == :delivered}",
      "Task: #{record.task}",
      "",
      "Latest answer:",
      record.output || "(none yet)"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  # Inspect returns everything; a long answer is retained whole and pages through fetch_output.
  @spec retained(String.t(), Context.t()) :: {:ok, String.t() | Output.t()}
  defp retained(text, %Context{} = context) do
    case OutputCapture.bytes(context.artifact_store, context.capture_key, text,
           capture_status: :complete
         ) do
      {:ok, %Output{} = output} -> {:ok, output}
      _unavailable -> {:ok, text}
    end
  end

  @spec outcome_word(Record.outcome()) :: String.t()
  defp outcome_word(:completed), do: "finished"
  defp outcome_word(:failed), do: "failed"
  defp outcome_word(:cancelled), do: "was stopped"

  @spec authority(Context.t()) :: authority()
  defp authority(%Context{
         metadata: %{session_jobs?: true, parent_session: session},
         session_invocation: {session, %Invocation{}} = authority
       })
       when is_pid(session),
       do: authority

  defp authority(%Context{}), do: nil

  @spec call(authority(), Session.child_tool_operation()) :: term()
  defp call(nil, _operation), do: {:error, @no_session}

  defp call({session, invocation}, operation) do
    case Session.child_tool(session, invocation, operation) do
      {:error, :stale_invocation} ->
        {:error, "This child-agent tool call no longer belongs to the active conversation turn."}

      result ->
        result
    end
  catch
    :exit, _reason -> {:error, @no_session}
  end
end
