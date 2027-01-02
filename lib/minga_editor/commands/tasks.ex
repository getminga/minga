defmodule MingaEditor.Commands.Tasks do
  @moduledoc """
  Commands for the Agents drawer and the agent Review pane.

  `SPC a l` and a click on the modeline's needs-you segment run `:agent_tasks`; `SPC a t` runs `:agent_new_task`, the drawer's `c`. The drawer's own keys live in the `:tasks` keymap scope and run through `MingaEditor.Input.TasksDrawer`.
  """

  use MingaEditor.Commands.Provider

  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow

  command(:agent_tasks, "Sessions",
    requires_buffer: false,
    execute: &SessionsSidebarWorkflow.toggle/1
  )

  command(:agent_new_task, "New background agent",
    requires_buffer: false,
    execute: &MingaEditor.Shell.Traditional.TasksDrawerWorkflow.new_task/1
  )

  command(:task_review, "Review agent changes",
    execute: &TaskReviewWorkflow.open/1,
    requires_buffer: false
  )

  command(:task_review_keep, "Keep change", execute: &TaskReviewWorkflow.unwitnessed_decision/1)

  command(:task_review_reject, "Reject change",
    execute: &TaskReviewWorkflow.unwitnessed_decision/1
  )

  command(:task_review_skip_file, "Skip to next file",
    execute: &TaskReviewWorkflow.skip_file/1,
    requires_buffer: false
  )

  command(:task_review_diff, "Toggle inline diff",
    execute: &TaskReviewWorkflow.toggle_diff/1,
    requires_buffer: false
  )

  command(:task_review_keep_all, "Keep all changes",
    execute: &TaskReviewWorkflow.unwitnessed_decision/1
  )

  command(:task_review_reject_all, "Reject remaining changes",
    execute: &TaskReviewWorkflow.confirm_reject_all/1,
    requires_buffer: false
  )

  command(:task_review_expand_all, "Expand all files",
    execute: &TaskReviewWorkflow.expand_all/1,
    requires_buffer: false
  )

  command(:task_review_collapse_settled, "Collapse settled",
    execute: &TaskReviewWorkflow.collapse_settled/1,
    requires_buffer: false
  )

  command(:task_review_focus, "Focus review",
    execute: &TaskReviewWorkflow.focus_pane/1,
    requires_buffer: false
  )

  command(:task_review_step_down, "Next review row",
    execute: &TaskReviewWorkflow.step_row(&1, :next)
  )

  command(:task_review_step_up, "Previous review row",
    execute: &TaskReviewWorkflow.step_row(&1, :previous)
  )

  command(:task_review_next, "Next change", execute: &TaskReviewWorkflow.navigate(&1, :next))

  command(:task_review_previous, "Previous change",
    execute: &TaskReviewWorkflow.navigate(&1, :previous)
  )

  command(:task_review_jump, "Go to change", execute: &TaskReviewWorkflow.jump/1)

  command(:task_review_verification, "View verification output",
    execute: &TaskReviewWorkflow.open_verification/1
  )

  command(:task_review_conversation, "Focus agent",
    execute: &TaskReviewWorkflow.focus_conversation/1,
    requires_buffer: false
  )

  command(:task_review_close, "Close review",
    execute: &TaskReviewWorkflow.close/1,
    requires_buffer: false
  )

  command(:task_review_escape, "Dismiss review or preview", execute: &TaskReviewWorkflow.escape/1)
end
