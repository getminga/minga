defmodule MingaEditor.Commands.Tasks do
  @moduledoc """
  Commands for the Agents drawer and the agent Review pane.

  `SPC a l` and a click on the modeline's needs-you segment run `:agent_tasks`; `SPC a t` runs `:agent_new_task`, the drawer's `c`. The drawer's own keys live in the `:tasks` keymap scope and run through `MingaEditor.Input.TasksDrawer`.
  """

  use MingaEditor.Commands.Provider

  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow

  command(:agent_tasks, "Agents",
    requires_buffer: false,
    execute: &TasksDrawerWorkflow.toggle/1
  )

  command(:agent_new_task, "New background agent",
    requires_buffer: false,
    execute: &TasksDrawerWorkflow.new_task/1
  )

  command(:task_review, "Review agent changes",
    execute: &TaskReviewWorkflow.open/1,
    requires_buffer: false
  )

  command(:task_review_keep, "Keep change", execute: &TaskReviewWorkflow.unwitnessed_decision/1)

  command(:task_review_reject, "Reject change",
    execute: &TaskReviewWorkflow.unwitnessed_decision/1
  )

  command(:task_review_diff, "Toggle inline diff", execute: &TaskReviewWorkflow.toggle_diff/1)

  command(:task_review_keep_all, "Keep all changes",
    execute: &TaskReviewWorkflow.unwitnessed_decision/1
  )

  command(:task_review_next, "Next change", execute: &TaskReviewWorkflow.navigate(&1, :next))

  command(:task_review_previous, "Previous change",
    execute: &TaskReviewWorkflow.navigate(&1, :previous)
  )

  command(:task_review_jump, "Go to change", execute: &TaskReviewWorkflow.jump/1)

  command(:task_review_conversation, "Focus agent",
    execute: &TaskReviewWorkflow.focus_conversation/1
  )

  command(:task_review_close, "Close review", execute: &TaskReviewWorkflow.close/1)
  command(:task_review_escape, "Dismiss review or preview", execute: &TaskReviewWorkflow.escape/1)
end
