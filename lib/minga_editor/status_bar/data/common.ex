defmodule MingaEditor.StatusBar.Data.Common do
  @moduledoc false

  # The fields after `plan_limit` feed the modeline segments (`MingaEditor.Shell.Traditional.Modeline`).

  alias Minga.RenderModel.UI.StatusBar.Data, as: StatusData
  alias Minga.RenderModel.UI.StatusBar.Diagnostics
  alias MingaEditor.State.Operation
  alias MingaEditor.StatusBar.PlanLimit
  alias MingaEditor.UI.Theme

  @typedoc """
  The modeline's file name split into its parts: the name it was split from, the bare name, and its folder.
  The parts describe `status.file.name` only while that name is still `name`, so a surface that renames the file slot drops them.
  """
  @type file_parts :: %{name: String.t(), basename: String.t(), folder: String.t()}

  @type t :: %__MODULE__{
          status: StatusData.t(),
          raw_diagnostic_counts: Diagnostics.counts() | nil,
          mode_state: Minga.Mode.state() | nil,
          mode_override: String.t() | nil,
          buf_index: pos_integer(),
          buf_count: non_neg_integer(),
          notice: String.t() | nil,
          conflict_notice?: boolean(),
          notice_actions: [Minga.RenderModel.UI.EmptyList.Action.t()],
          selected_operation: Operation.t() | nil,
          agent_status_command: String.t() | nil,
          agent_theme_colors: Theme.Agent.t() | nil,
          git_degraded: boolean(),
          merge_conflict_count: non_neg_integer(),
          plan_limit: PlanLimit.t() | nil,
          needs_you_count: non_neg_integer(),
          compact_file_name: String.t() | nil,
          file_parts: file_parts() | nil,
          result_list_hint: MingaEditor.ResultListWorkflow.discovery() | nil,
          unreviewed_count: non_neg_integer(),
          minga_queued_count: non_neg_integer(),
          review:
            {Minga.Design.Tokens.state_id() | nil, non_neg_integer(), :review | :source} | nil,
          minga_id: String.t() | nil,
          minga_state: Minga.Design.Tokens.state_id() | nil,
          minga_title: String.t() | nil,
          minga_detail: String.t() | nil,
          conversation_focus?: boolean(),
          pane_header_active?: boolean(),
          source_caret?: boolean(),
          prompt_focus?: boolean(),
          onboarding_step_label: String.t() | nil,
          minga_progress: {non_neg_integer(), pos_integer()} | nil,
          minga_file: String.t() | nil,
          minga_here?: boolean(),
          session_agents: MingaEditor.Agent.WorkspaceStatus.session_summary() | nil,
          change_position: {pos_integer(), pos_integer()} | nil,
          change_target: Minga.RenderModel.UI.StatusBar.Segment.review_target() | nil,
          change_key: String.t(),
          failed_language_servers: [String.t()],
          config_problem: String.t() | nil,
          remote_upgrade_required: [String.t()],
          keymap_server: Minga.Keymap.server(),
          key_hints?: boolean(),
          commands_key?: boolean(),
          mcp_mode: :read_only | :sessions | nil,
          mcp_control?: boolean(),
          mcp_clients: non_neg_integer(),
          extensions_installing: [atom()],
          completion_anchor:
            {pid(), Minga.Buffer.Position.t(), pos_integer(),
             Minga.Config.Options.line_number_style()}
            | nil
        }

  @enforce_keys [
    :status,
    :raw_diagnostic_counts,
    :mode_state,
    :buf_index,
    :buf_count,
    :notice,
    :selected_operation,
    :agent_status_command,
    :agent_theme_colors,
    :git_degraded,
    :merge_conflict_count
  ]
  defstruct [
              conflict_notice?: false,
              mode_override: nil,
              notice_actions: [],
              plan_limit: nil,
              needs_you_count: 0,
              compact_file_name: nil,
              file_parts: nil,
              result_list_hint: nil,
              unreviewed_count: 0,
              minga_queued_count: 0,
              review: nil,
              minga_id: nil,
              minga_state: nil,
              minga_title: nil,
              minga_detail: nil,
              conversation_focus?: false,
              pane_header_active?: false,
              source_caret?: true,
              prompt_focus?: false,
              onboarding_step_label: nil,
              minga_progress: nil,
              minga_file: nil,
              minga_here?: false,
              session_agents: nil,
              change_position: nil,
              change_target: nil,
              change_key: "",
              failed_language_servers: [],
              config_problem: nil,
              remote_upgrade_required: [],
              keymap_server: Minga.Keymap.default_server(),
              key_hints?: true,
              commands_key?: true,
              mcp_mode: nil,
              mcp_control?: false,
              mcp_clients: 0,
              extensions_installing: [],
              completion_anchor: nil
            ] ++ @enforce_keys
end
