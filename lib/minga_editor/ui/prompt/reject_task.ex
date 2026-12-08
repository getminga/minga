defmodule MingaEditor.UI.Prompt.RejectTask do
  @moduledoc """
  Confirms `SPC a u`: rejecting the task that edited this buffer last, in every file it edited (ADR-0012, decision 6).

  With unsaved files the prompt asks to save them first: "Save N files and reject the task? (y/n)". `MingaEditor.Shell.Traditional.RejectWorkflow` runs the confirmed reject.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias Minga.Buffer.UndoHistory
  alias Minga.Core.Plural
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec label() :: String.t()
  def label, do: "Reject all changes? Your edits stay."

  @max_label_bytes 255

  @doc "Describes the observed scope. An oversized title continues in the readonly prompt value so the wire label still names the scope and consequence."
  @spec presentation(
          UndoHistory.review_scope(),
          String.t() | nil,
          Minga.Buffer.TaskReject.scope(),
          non_neg_integer()
        ) :: keyword()
  def presentation(task, title, scope, unsaved) do
    question = label(task, title, scope, unsaved)

    if byte_size(question) <= @max_label_bytes do
      [label: question]
    else
      budget = @max_label_bytes - byte_size(label(task, "", scope, unsaved)) - byte_size("…")
      excerpt = String.byte_slice(title, 0, budget) <> "…"
      [label: label(task, excerpt, scope, unsaved), default: " Agent: “#{title}”."]
    end
  end

  @spec label(
          UndoHistory.review_scope(),
          String.t() | nil,
          Minga.Buffer.TaskReject.scope(),
          non_neg_integer()
        ) :: String.t()
  defp label(task, title, %{complete?: false}, 0),
    do: "Reject all from #{task_name(task, title)}? Scope incomplete. Your edits stay."

  defp label(task, title, %{complete?: false}, unsaved),
    do:
      "Save #{file_count(unsaved)}, then reject all from #{task_name(task, title)}? Scope incomplete. Your edits stay."

  defp label(task, title, scope, 0),
    do: "Reject all #{scope_words(scope)} from #{task_name(task, title)}? Your edits stay."

  defp label(task, title, scope, unsaved),
    do:
      "Save #{file_count(unsaved)}, then reject #{scope_words(scope)} from #{task_name(task, title)}? Your edits stay."

  @spec scope_words(Minga.Buffer.TaskReject.scope()) :: String.t()
  defp scope_words(%{changes: changes, files: 0}),
    do: Plural.count(changes, "change", "changes")

  defp scope_words(%{changes: changes, files: files}),
    do: "#{Plural.count(changes, "change", "changes")} in #{file_count(files)}"

  @spec file_count(non_neg_integer()) :: String.t()
  defp file_count(count), do: Plural.count(count, "file", "files")

  @doc "How *Messages* and notices name `task`."
  @spec task_label(UndoHistory.review_scope()) :: String.t()
  def task_label({:minga, :untasked}), do: "Minga's edits without an agent"
  def task_label({:minga, id}), do: "agent #{short_id(id)}"
  def task_label(:multiple_tasks), do: "the selected agents"

  @impl true
  @spec on_submit(String.t(), EditorState.t()) :: EditorState.t()
  def on_submit(_text, state), do: unavailable(state)

  @impl true
  @spec on_submit(String.t(), EditorState.t(), map() | nil) :: EditorState.t()
  def on_submit(_text, state, %{task: _task, offer: _offer} = context),
    do: RejectWorkflow.confirm_task(state, context)

  def on_submit(text, state, _context), do: on_submit(text, state)

  @spec task_name(UndoHistory.review_scope(), String.t() | nil) :: String.t()
  defp task_name({:minga, :untasked}, _title), do: "Minga (no agent)"
  defp task_name(task, nil), do: task_label(task)

  defp task_name(_task, title), do: "“#{title}”"

  @spec unavailable(EditorState.t()) :: EditorState.t()
  defp unavailable(state),
    do: NoticeWorkflow.publish(state, "Nothing rejected. The original buffer is unavailable.")

  @spec short_id(String.t()) :: String.t()
  defp short_id(id) do
    case String.split_at(id, 14) do
      {prefix, ""} -> prefix
      {prefix, _rest} -> prefix <> "…"
    end
  end
end
