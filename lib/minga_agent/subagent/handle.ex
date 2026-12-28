defmodule MingaAgent.Subagent.Handle do
  @moduledoc """
  Stable runtime handle for a background sub-agent session.

  The handle is owned by `MingaAgent.SessionManager` and projected by editor shells for status and navigation. The public, stable identifier is `session_id`; `pid` is kept for in-process routing only. A child started by the `task` tool also names that tool call (`call`), so its siblings are the children the same call started, and the id its parent knows it by (`child_id`), which `task_message` takes.
  """

  @derive {Inspect, except: [:token, :kickoff]}

  @enforce_keys [:session_id, :pid, :task, :started_at]
  defstruct [
    :session_id,
    :pid,
    :parent_session_id,
    :parent_pid,
    :task,
    :kickoff,
    :model,
    :call,
    :child_id,
    :started_at,
    :host,
    :node,
    :worktree_path,
    :branch,
    :token
  ]

  @type t :: %__MODULE__{
          session_id: String.t(),
          pid: pid(),
          parent_session_id: String.t() | nil,
          parent_pid: pid() | nil,
          task: String.t(),
          kickoff: String.t() | nil,
          model: String.t() | nil,
          call: MingaAgent.Tool.Invocation.key() | nil,
          child_id: String.t() | nil,
          started_at: DateTime.t(),
          host: String.t() | nil,
          node: node() | nil,
          worktree_path: String.t() | nil,
          branch: String.t() | nil,
          token: String.t() | nil
        }

  @doc "Creates a background sub-agent handle."
  @spec new(keyword()) :: t()
  def new(opts) do
    %__MODULE__{
      session_id: Keyword.fetch!(opts, :session_id),
      pid: Keyword.fetch!(opts, :pid),
      parent_session_id: Keyword.get(opts, :parent_session_id),
      parent_pid: Keyword.get(opts, :parent_pid),
      task: Keyword.fetch!(opts, :task),
      kickoff: Keyword.get(opts, :kickoff),
      model: Keyword.get(opts, :model),
      call: Keyword.get(opts, :call),
      child_id: Keyword.get(opts, :child_id),
      started_at: Keyword.get(opts, :started_at, DateTime.utc_now()),
      host: Keyword.get(opts, :host),
      node: Keyword.get(opts, :node),
      worktree_path: Keyword.get(opts, :worktree_path),
      branch: Keyword.get(opts, :branch),
      token: Keyword.get(opts, :token)
    }
  end

  @doc "Returns the stable public handle string."
  @spec id(t()) :: String.t()
  def id(%__MODULE__{session_id: session_id}), do: session_id

  @doc "Returns a short display label for UI surfaces."
  @spec label(t()) :: String.t()
  def label(%__MODULE__{session_id: session_id, task: task}) do
    trimmed = task |> String.split("\n") |> hd() |> String.trim()

    if trimmed == "" do
      session_id
    else
      "#{session_id}: #{truncate(trimmed, 40)}"
    end
  end

  @doc "Returns a copy of the handle with a different pid."
  @spec with_pid(t(), pid()) :: t()
  def with_pid(%__MODULE__{} = handle, pid) when is_pid(pid) do
    %{handle | pid: pid}
  end

  @doc "Returns a copy of the handle with a different parent pid."
  @spec with_parent_pid(t(), pid() | nil) :: t()
  def with_parent_pid(%__MODULE__{} = handle, parent_pid)
      when is_pid(parent_pid) or is_nil(parent_pid) do
    %{handle | parent_pid: parent_pid}
  end

  @doc "Returns a copy of the handle with a different session ID."
  @spec with_session_id(t(), String.t()) :: t()
  def with_session_id(%__MODULE__{} = handle, session_id) when is_binary(session_id) do
    %{handle | session_id: session_id}
  end

  @doc "Returns a copy of the handle with a different parent session ID."
  @spec with_parent_session_id(t(), String.t() | nil) :: t()
  def with_parent_session_id(%__MODULE__{} = handle, session_id)
      when is_binary(session_id) or is_nil(session_id) do
    %{handle | parent_session_id: session_id}
  end

  @spec truncate(String.t(), pos_integer()) :: String.t()
  defp truncate(text, max_len) do
    if String.length(text) > max_len do
      String.slice(text, 0, max_len - 3) <> "..."
    else
      text
    end
  end
end
