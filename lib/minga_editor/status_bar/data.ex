defmodule MingaEditor.StatusBar.Data do
  @moduledoc """
  Typed editor snapshot for the global status bar.

  Computed once per frame from editor state and consumed by the semantic emit
  path, which encodes it as the 0x76 (`gui_status_bar`) structured opcode for
  every live frontend.
  """

  alias Minga.Buffer, as: BufferAPI
  alias Minga.Config.ModelineSegments
  alias Minga.Config.Options
  alias Minga.Diagnostics
  alias Minga.Git
  alias Minga.Git.Repo, as: GitRepo
  alias Minga.LSP.SyncServer
  alias Minga.RenderModel.UI.StatusBar.Agent, as: SemanticStatusAgent
  alias Minga.RenderModel.UI.StatusBar.Cursor, as: StatusCursor
  alias Minga.RenderModel.UI.StatusBar.Data, as: SemanticStatusData
  alias Minga.RenderModel.UI.TasksDrawer
  alias Minga.RenderModel.UI.StatusBar.Diagnostics, as: StatusDiagnostics
  alias Minga.RenderModel.UI.StatusBar.File, as: StatusFile
  alias Minga.RenderModel.UI.StatusBar.Git, as: StatusGit
  alias Minga.RenderModel.UI.StatusBar.Indent, as: StatusIndent
  alias Minga.RenderModel.UI.StatusBar.Language, as: StatusLanguage
  alias Minga.RenderModel.UI.StatusBar.Selection, as: StatusSelection
  alias Minga.Session.ReviewIndex
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.ConnectionTarget
  alias MingaAgent.StatusCommand
  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.WorkspaceStatus
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Editing
  alias MingaEditor.RenderPipeline.WorkspaceIntent
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Session, as: EditorSessionState
  alias MingaEditor.ResultListWorkflow
  alias MingaEditor.Shell.Traditional.Modeline
  alias MingaEditor.Shell.Traditional.Notice
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.BufferLifecycle.FileIdentities
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.Prompt, as: PromptState
  alias MingaEditor.State.RouteUsage
  alias MingaEditor.StatusBar.Data.Agent, as: StatusAgent
  alias MingaEditor.StatusBar.Data.Buffer, as: StatusBuffer
  alias MingaEditor.StatusBar.Data.Common
  alias MingaEditor.UI.Theme

  @typedoc "Git diff summary: {added, modified, deleted} line counts."
  @type git_diff_summary :: {non_neg_integer(), non_neg_integer(), non_neg_integer()} | nil

  @typedoc "Parser availability status."
  @type parser_status :: :available | :unavailable | :restarting

  @typedoc "Indentation display information."
  @type indent_type :: :spaces | :tabs

  @typedoc "Visual selection size display information."
  @type selection_info :: {:chars, non_neg_integer()} | {:lines, pos_integer()} | nil

  @type t :: %__MODULE__{
          common: Common.t(),
          content: StatusBuffer.t() | StatusAgent.t()
        }

  @enforce_keys [:common, :content]
  defstruct @enforce_keys

  @doc """
  Builds the status bar data from the current editor state.

  Inspects the active window's content type and returns the appropriate typed
  content marker. Called once per render frame before the Chrome stage.
  """
  @spec from_state(EditorState.t() | map()) :: t()
  @spec from_state(EditorState.t() | map(), WorkspaceIntent.file_identities() | nil) :: t()
  @spec from_state(
          EditorState.t() | map(),
          WorkspaceIntent.file_identities() | nil,
          Minga.RenderModel.UI.FocusOwner.t() | nil
        ) :: t()
  def from_state(state, file_identities \\ nil, focus_owner \\ nil) do
    focus_owner = focus_owner || derive_focus_owner(state)

    state
    |> from_window(file_identities)
    |> with_tasks_focus(state, focus_owner)
    |> with_home_composer_focus(state, focus_owner)
    |> with_new_task_focus(state, focus_owner)
    |> with_new_project_focus(state, focus_owner)
    |> with_onboarding_focus(state)
    |> with_commands_key(state, focus_owner)
  end

  @spec derive_focus_owner(EditorState.t() | map()) :: Minga.RenderModel.UI.FocusOwner.t() | nil
  defp derive_focus_owner(%EditorState{} = state), do: MingaEditor.FocusOwner.derive(state)
  defp derive_focus_owner(_state), do: nil

  @spec from_window(EditorState.t() | map(), WorkspaceIntent.file_identities() | nil) :: t()
  defp from_window(state, file_identities) do
    case Map.get(state.workspace.windows.map, state.workspace.windows.active) do
      %{content: {kind, _ref}} when kind in [:agent_chat, :subagent_peek] ->
        build_agent_data(state)

      # Name the project home, not an inventory buffer hidden under it.
      %{content: {:empty, :semantic}} ->
        build_buffer_data(state, nil, file_identities)

      %{content: {:buffer, buffer}} ->
        build_focused_buffer_data(state, buffer, file_identities)

      _other_surface ->
        build_buffer_data(state, state.workspace.buffers.active, %{})
    end
  end

  # Names the focused Tasks drawer while retaining its covered source facts.
  @spec with_tasks_focus(t(), EditorState.t() | map(), Minga.RenderModel.UI.FocusOwner.t() | nil) ::
          t()
  defp with_tasks_focus(
         %__MODULE__{common: %Common{status: status} = common, content: content} = data,
         state,
         %Minga.RenderModel.UI.FocusOwner{surface: :tasks}
       ) do
    name = tasks_focus_name(state)

    content =
      case content do
        %StatusAgent{} = agent -> %{agent | queue_focused?: false}
        other -> other
      end

    status = %{status | file: %{status.file | name: name}, dirty?: false}

    %{
      data
      | common: %{common | status: status, compact_file_name: nil, result_list_hint: nil},
        content: content
    }
  end

  defp with_tasks_focus(%__MODULE__{} = data, _state, _focus_owner), do: data

  # The New task goal owns the keyboard while its source and Tasks row stay put
  # behind it, so the modeline names the prompt being typed into, not the covered buffer.
  # The editing mode is unchanged; the pill reports that typing inserts into the goal.
  @spec with_new_task_focus(
          t(),
          EditorState.t() | map(),
          Minga.RenderModel.UI.FocusOwner.t() | nil
        ) :: t()
  defp with_new_task_focus(
         %__MODULE__{common: %Common{status: status} = common} = data,
         %EditorState{
           shell_runtime: %{
             state: %{modal: {:prompt, %{prompt_ui: %PromptState{kind: :new_task} = prompt}}}
           }
         },
         %Minga.RenderModel.UI.FocusOwner{surface: :prompt}
       ) do
    {_label, _input, cursor} = PromptState.render_data(prompt)

    # The pill is a presentation fact about the goal field, not an editing-mode transition.
    status =
      struct!(status,
        mode: :insert,
        file: %StatusFile{name: MingaEditor.UI.Prompt.NewTask.title(), filetype: :text},
        dirty?: false,
        cursor: %StatusCursor{line: 0, col: cursor, line_count: 1},
        selection: %StatusSelection{},
        pending_keys: ""
      )

    %{
      data
      | common: %{
          common
          | status: status,
            mode_state: nil,
            prompt_focus?: true,
            # Leader keys type into the goal here, so the modeline teaches none of them.
            key_hints?: false,
            compact_file_name: nil,
            result_list_hint: nil
        }
    }
  end

  defp with_new_task_focus(%__MODULE__{} = data, _state, _focus_owner), do: data

  # The focused Home composer reports INSERT in Vim and CUA in CUA mode without changing editing mode.
  @spec with_home_composer_focus(
          t(),
          EditorState.t() | map(),
          Minga.RenderModel.UI.FocusOwner.t() | nil
        ) :: t()
  defp with_home_composer_focus(
         %__MODULE__{common: %Common{status: status} = common} = data,
         %EditorState{
           interaction: %{editing_model: editing_model},
           workspace: %{launchpad: %MingaEditor.State.Launchpad{composer_focused?: true}}
         },
         %Minga.RenderModel.UI.FocusOwner{surface: :empty_state}
       ) do
    case editing_model do
      :cua ->
        %{data | common: %{common | mode_override: "CUA"}}

      _vim ->
        %{
          data
          | common: %{
              common
              | status: struct!(status, mode: :insert, pending_keys: ""),
                mode_state: nil
            }
        }
    end
  end

  defp with_home_composer_focus(%__MODULE__{} = data, _state, _focus_owner), do: data

  # The New project modal owns the keyboard like New task, so the modeline reports INSERT and names the dialog.
  @spec with_new_project_focus(
          t(),
          EditorState.t() | map(),
          Minga.RenderModel.UI.FocusOwner.t() | nil
        ) :: t()
  defp with_new_project_focus(
         %__MODULE__{common: %Common{status: status} = common} = data,
         %EditorState{
           shell_runtime: %{
             state: %{modal: {:new_project, %MingaEditor.State.ModalOverlay.NewProject{}}}
           }
         },
         %Minga.RenderModel.UI.FocusOwner{surface: :prompt}
       ) do
    status =
      struct!(status,
        mode: :insert,
        file: %StatusFile{name: "New project", filetype: :text},
        dirty?: false,
        selection: %StatusSelection{},
        pending_keys: ""
      )

    %{
      data
      | common: %{
          common
          | status: status,
            mode_state: nil,
            mode_override: nil,
            prompt_focus?: true,
            key_hints?: false,
            compact_file_name: nil,
            result_list_hint: nil
        }
    }
  end

  defp with_new_project_focus(%__MODULE__{} = data, _state, _focus_owner), do: data

  # The Servus. onboarding wizard owns the whole pane, so the modeline names Welcome and the step count.
  @spec with_onboarding_focus(t(), EditorState.t() | map()) :: t()
  defp with_onboarding_focus(
         %__MODULE__{common: %Common{status: status} = common} = data,
         %EditorState{
           shell_runtime: %{
             state: %TraditionalState{
               modal: {:onboarding, %MingaEditor.State.Onboarding{} = onboarding}
             }
           }
         }
       ) do
    step_label =
      "#{MingaEditor.State.Onboarding.active_step_index(onboarding) + 1} of #{length(onboarding.steps)}"

    language = %StatusLanguage{
      lsp_status: if(status.language.lsp_status == :error, do: :error, else: :none),
      parser_status:
        if(status.language.parser_status == :unavailable, do: :unavailable, else: :available)
    }

    status =
      struct!(status,
        mode: :normal,
        file: %StatusFile{name: "Welcome", filetype: :text},
        dirty?: false,
        git: %StatusGit{},
        language: language,
        selection: %StatusSelection{},
        pending_keys: ""
      )

    %{
      data
      | common: %{
          common
          | status: status,
            raw_diagnostic_counts: nil,
            git_degraded: false,
            merge_conflict_count: 0,
            change_position: nil,
            conversation_focus?: false,
            mode_state: nil,
            mode_override: nil,
            source_caret?: false,
            onboarding_step_label: step_label,
            key_hints?: false,
            compact_file_name: nil,
            file_parts: nil,
            result_list_hint: nil
        }
    }
  end

  defp with_onboarding_focus(%__MODULE__{} = data, _state), do: data

  @spec tasks_focus_name(EditorState.t() | map()) :: String.t()
  defp tasks_focus_name(
         %EditorState{shell_runtime: %{state: %TraditionalState{} = shell}} = state
       ) do
    view = TraditionalState.drawers(shell).view

    case MingaEditor.RenderModel.UI.TasksDrawerBuilder.current_view(
           state.agent_connection.tasks,
           view
         ) do
      {:output, _row} -> TasksDrawer.output_buffer_name()
      {:diff, _row, _offer} -> TasksDrawer.approval_buffer_name()
      :list -> TasksDrawer.buffer_name()
    end
  end

  defp tasks_focus_name(_state), do: TasksDrawer.buffer_name()

  @doc "Records whether the focused surface displays a persistent GUI Jump Bar so the modeline can omit the duplicate label."
  @spec with_pane_header_active(t(), boolean()) :: t()
  def with_pane_header_active(%__MODULE__{common: %Common{} = common} = data, active?)
      when is_boolean(active?) do
    %{data | common: %{common | pane_header_active?: active?}}
  end

  @doc "Attaches GUI-ready configured modeline segments to status bar data."
  @spec with_modeline_segments(t(), Theme.t()) :: t()
  @spec with_modeline_segments(t(), Theme.t(), ModelineSegments.table()) :: t()
  def with_modeline_segments(status_bar_data, theme, modeline_segments_table \\ ModelineSegments)

  def with_modeline_segments(
        %__MODULE__{common: %Common{status: %SemanticStatusData{} = status} = common} = data,
        theme,
        modeline_segments_table
      ) do
    segments = Modeline.gui_segments(to_modeline_data(data), theme, modeline_segments_table)

    %{data | common: %{common | status: %{status | modeline_segments: segments}}}
  end

  # ── Buffer variant ─────────────────────────────────────────────────────────

  @spec build_buffer_data(
          EditorState.t() | map(),
          pid() | nil,
          WorkspaceIntent.file_identities() | nil
        ) :: t()
  defp build_buffer_data(state, buf, file_identities) do
    buf_snapshot = safe_status_bar_snapshot(buf)

    {filename, compact, parts} =
      if buf,
        do: modeline_file_names(state, buf, file_identities, buf_snapshot),
        else: {no_buffer_file_name(state), nil, nil}

    common = build_common_data(state, buf, filename, buf_snapshot)

    %__MODULE__{
      common: %{
        common
        | compact_file_name: compact,
          file_parts: parts,
          source_caret?: is_pid(buf),
          result_list_hint: result_list_hint(state, buf)
      },
      content: %StatusBuffer{}
    }
  end

  @spec result_list_hint(EditorState.t() | map(), pid() | nil) ::
          ResultListWorkflow.discovery() | nil
  defp result_list_hint(%EditorState{} = state, buffer) when is_pid(buffer),
    do: ResultListWorkflow.discovery(state, buffer)

  defp result_list_hint(_state, _buffer), do: nil

  @spec build_focused_buffer_data(
          EditorState.t() | map(),
          pid(),
          WorkspaceIntent.file_identities() | nil
        ) ::
          t()
  defp build_focused_buffer_data(%EditorState{} = state, buffer, file_identities) do
    case TaskReviewWorkflow.modeline_review(state) do
      {%TaskReview{} = review, :review, selection} ->
        # The native board names the reviewed source, while the terminal board names the focused Review buffer.
        data =
          if MingaEditor.Frontend.gui?(state.frontend.capabilities) do
            native_review_data(state, selection, file_identities)
          else
            data = build_buffer_data(state, buffer, file_identities)
            %{data | common: terminal_review_focus(data.common, selection)}
          end

        with_review_context(data, review, :review)

      {%TaskReview{} = review, :source, _selection} ->
        state
        |> build_buffer_data(buffer, file_identities)
        |> with_review_context(review, :source)

      nil ->
        build_buffer_data(state, buffer, file_identities)
    end
  end

  defp build_focused_buffer_data(state, buffer, file_identities),
    do: build_buffer_data(state, buffer, file_identities)

  @spec with_review_context(t(), TaskReview.t(), :review | :source) :: t()
  defp with_review_context(%__MODULE__{common: common} = data, review, focus) do
    %{
      data
      | common: %{
          common
          | review: {review_status(review), length(review.pending), focus},
            minga_state: common.minga_state || review_status(review),
            minga_title: common.minga_title || review.title
        }
    }
  end

  @spec native_review_data(
          EditorState.t(),
          TaskReviewWorkflow.source_selection() | nil,
          WorkspaceIntent.file_identities() | nil
        ) ::
          t()
  defp native_review_data(state, {_, source, _, _, ordinal, total} = selection, file_identities) do
    data = build_buffer_data(state, source, file_identities)
    target = TaskReviewWorkflow.modeline_selection_target(state, selection)

    %{
      data
      | common: %{
          data.common
          | change_position: {ordinal, total},
            change_target: {:task_review_selection, :task_review_next, target},
            change_key: "]h"
        }
    }
  end

  defp native_review_data(state, nil, _file_identities) do
    %__MODULE__{common: build_common_data(state, nil, ""), content: %StatusBuffer{}}
  end

  @spec review_status(TaskReview.t()) :: Minga.Design.Tokens.state_id() | nil
  defp review_status(%TaskReview{status: {status, _age}}), do: status
  defp review_status(%TaskReview{}), do: nil

  @spec terminal_review_focus(Common.t(), TaskReviewWorkflow.source_selection() | nil) ::
          Common.t()
  defp terminal_review_focus(%Common{status: status} = common, selection) do
    {branch, summary, degraded?} =
      case selection do
        {_id, buffer, path, _offer, _ordinal, _total} ->
          {branch, summary} = git_modeline_data(buffer)
          {branch, summary, git_degraded?(path)}

        nil ->
          {nil, nil, false}
      end

    status = %{
      status
      | file: %StatusFile{name: TaskReviewWorkflow.buffer_name(), filetype: :text},
        dirty?: false,
        git: %StatusGit{branch: branch, diff_summary: summary}
    }

    %{common | status: status, git_degraded: degraded?, compact_file_name: nil}
  end

  @spec snapshot_summary(map() | nil) :: {pos_integer(), boolean(), atom(), String.t() | nil}
  defp snapshot_summary(nil), do: {1, false, :text, nil}

  defp snapshot_summary(buf_snapshot),
    do:
      {buf_snapshot.line_count, buf_snapshot.dirty?, buf_snapshot.filetype || :text,
       buf_snapshot.file_path}

  @spec build_common_data(EditorState.t() | map(), pid() | nil, String.t(), map() | nil) ::
          Common.t()
  defp build_common_data(state, buf, file_name, buf_snapshot \\ nil) do
    buf_snapshot = buf_snapshot || safe_status_bar_snapshot(buf)
    {{line, col}, change_position, change_target} = review_cursor(state, buf, buf_snapshot)
    {line_count, dirty?, filetype, file_path} = snapshot_summary(buf_snapshot)

    {git_branch, git_diff_summary} = git_modeline_data(buf)
    git_degraded? = git_degraded?(file_path)
    diagnostic_counts = diagnostic_modeline_data_from_path(file_path)
    {id, entry, ui, agent_status} = conversation_facts(state)
    {minga_path, minga_here?} = minga_file(ui, id, buf)

    mode = Minga.Editing.mode(state)
    mode_state = Editing.mode_state(state)
    {indent_type, indent_size} = indent_info(state, buf, filetype, buf_snapshot)
    selection_info = selection_info(mode, mode_state, buf, {line, col})

    agent = agent_state(state)
    minga_state = minga_state(entry, ui, agent_status)
    background = background_subagent_summary(state)

    %Common{
      status: %SemanticStatusData{
        mode: mode,
        safe_mode?: Minga.SafeMode.active?(),
        cua_document_input?: MingaEditor.FocusOwner.cua_document_input?(state),
        dirty?: dirty?,
        cursor: %StatusCursor{line: line, col: col, line_count: line_count},
        diagnostics: %StatusDiagnostics{
          counts: diagnostic_counts || {0, 0, 0, 0}
        },
        language: %StatusLanguage{
          lsp_status: state.lsp.status,
          parser_status: parser_status(state)
        },
        git: %StatusGit{branch: git_branch, diff_summary: git_diff_summary},
        file: %StatusFile{name: file_name, filetype: filetype},
        message: nil,
        recording: Minga.Editing.macro_recording_status(state),
        indent: %StatusIndent{type: indent_type, size: indent_size},
        selection: selection_model(selection_info),
        agent: %SemanticStatusAgent{
          agent_status: agent_status,
          background_count: background.count,
          background_label: background.label,
          active_tool_name: if(id == remembered_id(state), do: agent.runtime.active_tool_name)
        },
        pending_keys: pending_keys(state, mode, mode_state)
      },
      raw_diagnostic_counts: diagnostic_counts,
      mode_state: mode_state,
      buf_index: state.workspace.buffers.active_index + 1,
      buf_count: Enum.count(state.workspace.buffers.list),
      notice: notice_message(state),
      conflict_notice?: conflict_notice?(state),
      notice_actions: notice_actions(state),
      selected_operation: OperationFeedback.selected(state.feedback.operation_feedback),
      agent_status_command:
        if(id == remembered_id(state), do: agent_status_command_content(state, agent)),
      # Colors follow the status the modeline shows, which comes from the active
      # workspace, not only from the live cache.
      agent_theme_colors: if(agent_status, do: Theme.agent_theme(theme(state)), else: nil),
      git_degraded: git_degraded?,
      merge_conflict_count: if(buf_snapshot, do: buf_snapshot.conflict_count, else: 0),
      plan_limit: plan_limit(state),
      needs_you_count: needs_you_count(state, agent_status),
      unreviewed_count: unreviewed_count(state, file_path),
      minga_queued_count: minga_queued_count(ui, id),
      minga_id: id,
      minga_state: minga_state,
      minga_title: task_title(entry, ui),
      minga_detail: task_detail(state, entry, ui, minga_state),
      minga_progress: minga_progress(entry, ui),
      minga_file: minga_path,
      minga_here?: minga_here?,
      session_agents: session_agents(state),
      change_position: change_position,
      change_target: change_target,
      change_key:
        if(change_target && match?(%EditorState{}, state),
          do: MingaEditor.Shell.Traditional.InFileReview.source_key(state, :next_minga_change),
          else: ""
        ),
      failed_language_servers: failed_language_servers(state),
      config_problem: config_problem(state),
      remote_upgrade_required: remote_upgrade_required(state),
      keymap_server: keymap_server(state),
      key_hints?: key_hints?(state),
      mcp_mode: mcp_mode(state),
      mcp_control?: mcp_control?(state),
      mcp_clients: mcp_clients(state),
      extensions_installing: extensions_installing(state),
      completion_anchor:
        if(is_pid(buf) and buf_snapshot != nil,
          do: {buf, {line, col}, line_count, buf_snapshot.line_numbers}
        )
    }
  end

  @spec review_cursor(EditorState.t() | map(), pid() | nil, map() | nil) ::
          {Minga.Buffer.Position.t(), Minga.Buffer.ReviewPosition.rank() | nil,
           Minga.RenderModel.UI.StatusBar.Segment.review_target() | nil}
  defp review_cursor(_state, nil, _buf_snapshot), do: {{0, 0}, nil, nil}

  defp review_cursor(state, buffer, %{cursor_and_rank: {cursor, rank}}) do
    case Map.get(state.workspace.windows.map, state.workspace.windows.active) do
      %{id: window, content: {:buffer, ^buffer}} ->
        case rank do
          nil ->
            {cursor, nil, nil}

          {rank_pair, version, sequence, revision, point} ->
            {cursor, rank_pair,
             {:next_minga_change, window, buffer, version, sequence, revision, point}}
        end

      _other ->
        {cursor, nil, nil}
    end
  end

  defp review_cursor(_state, _buffer, nil), do: {{0, 0}, nil, nil}

  @spec conversation_facts(EditorState.t() | map()) ::
          {String.t() | nil, Entry.t() | nil, UIState.t() | nil, WorkspaceStatus.t()}
  defp conversation_facts(%EditorState{} = state) do
    id = WorkspaceStatus.modeline_id(state)

    ui =
      case Conversations.fetch(state, id) do
        {:ok, %Conversation{ui: ui}} -> ui
        :error -> nil
      end

    {id, WorkspaceStatus.entry(state, id), ui, WorkspaceStatus.for_conversation(state, id)}
  end

  defp conversation_facts(state) do
    ui = state.workspace.agent_ui
    {UIState.task_id(ui), nil, ui, WorkspaceStatus.live_status(agent_state(state), ui)}
  end

  @spec remembered_id(EditorState.t() | map()) :: String.t() | nil
  defp remembered_id(%EditorState{last_conversation: id}), do: id
  defp remembered_id(_state), do: nil

  @spec minga_state(Entry.t() | nil, UIState.t() | nil, WorkspaceStatus.t()) ::
          Minga.Design.Tokens.state_id() | nil
  defp minga_state(_entry, %UIState{chat_lifecycle: {:failed, _}}, _status), do: :needs_you

  defp minga_state(%Entry{} = entry, _ui, status),
    do: Entry.state(entry) || Minga.Design.Tokens.agent_status_state(status)

  defp minga_state(nil, _ui, status), do: Minga.Design.Tokens.agent_status_state(status)

  @spec minga_queued_count(UIState.t() | nil, String.t() | nil) :: non_neg_integer()
  defp minga_queued_count(
         %UIState{queue: %QueueSurface{origin: {id, _, id}, contents: %{pending: pending}}},
         id
       ),
       do: length(pending)

  defp minga_queued_count(_ui, _id), do: 0

  @spec task_title(Entry.t() | nil, UIState.t() | nil) :: String.t() | nil
  defp task_title(%Entry{title: title}, _ui), do: title

  defp task_title(nil, %UIState{
         chat_lifecycle: {:failed, %{remedy: {:retry, %{follow_up: follow_up}}}}
       }) do
    case follow_up do
      {:prompt, goal, _} -> goal
      {:task_prompt, goal, _, _, _} -> goal
      _ -> nil
    end
  end

  defp task_title(nil, _ui), do: nil

  @spec task_detail(
          EditorState.t() | map(),
          Entry.t() | nil,
          UIState.t() | nil,
          Minga.Design.Tokens.state_id() | nil
        ) :: String.t() | nil
  defp task_detail(_state, _entry, %UIState{chat_lifecycle: {:failed, failure}}, _status),
    do: failure.message

  defp task_detail(state, %Entry{} = entry, _ui, _status),
    do: Entry.reason(entry, TaskWorkflow.task_time(state))

  defp task_detail(_state, _entry, _ui, _status), do: nil

  @spec minga_progress(Entry.t() | nil, UIState.t() | nil) ::
          {non_neg_integer(), pos_integer()} | nil
  defp minga_progress(%Entry{activity: activity}, _ui), do: Activity.progress(activity)
  defp minga_progress(nil, %UIState{activity: activity}), do: Activity.progress(activity)
  defp minga_progress(nil, nil), do: nil

  # Both sides are file identities, so a symlinked or differently spelled path is still "here".
  @spec minga_file(UIState.t() | nil, String.t() | nil, pid() | nil) ::
          {String.t() | nil, boolean()}
  defp minga_file(%UIState{activity: activity}, id, buf) do
    case Activity.current_file(activity, Activity.task_author(id)) do
      {identity, path} -> {path, is_pid(buf) and identity in Minga.Buffer.file_identities(buf)}
      nil -> {nil, false}
    end
  end

  defp minga_file(nil, _id, _buf), do: {nil, false}

  @spec config_problem(EditorState.t() | map()) :: String.t() | nil
  defp config_problem(%{feedback: %{config_problem: {%Minga.Config.LoadFailure{} = failure, _}}}),
    do: failure.message

  defp config_problem(_state), do: nil

  @spec remote_upgrade_required(EditorState.t() | map()) :: [String.t()]
  defp remote_upgrade_required(%{feedback: %MingaEditor.State.Feedback{} = feedback}),
    do: MingaEditor.State.Feedback.upgrade_required_hosts(feedback)

  defp remote_upgrade_required(_state), do: []

  @spec extensions_installing(EditorState.t() | map()) :: [atom()]
  defp extensions_installing(%{feedback: %MingaEditor.State.Feedback{} = feedback}),
    do: MingaEditor.State.Feedback.installing_extensions(feedback)

  defp extensions_installing(_state), do: []

  @spec failed_language_servers(EditorState.t() | map()) :: [String.t()]
  defp failed_language_servers(%{lsp: %MingaEditor.State.LSP{status: :error} = lsp}) do
    lsp
    |> MingaEditor.State.LSP.failed_servers()
    |> Enum.map(fn {{name, _root}, _reason} -> Atom.to_string(name) end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp failed_language_servers(_state), do: []

  # Clicks resolve through the same keymap the keys do, so a segment does what its key does.
  @spec keymap_server(EditorState.t() | map()) :: Minga.Keymap.server()
  defp keymap_server(%EditorState{interaction: %{keymap_server: server}}), do: server
  defp keymap_server(_state), do: Minga.Keymap.default_server()

  # CUA with the space leader turned off has no key for a leader binding, so segments name none.
  @spec key_hints?(EditorState.t() | map()) :: boolean()
  defp key_hints?(%EditorState{interaction: %{editing_model: :cua, options_server: options}}),
    do: Options.get(options, :space_leader) != :off

  defp key_hints?(_state), do: true

  # Reuse the input focus snapshot already supplied by the render pipeline.
  @spec with_commands_key(t(), EditorState.t() | map(), Minga.RenderModel.UI.FocusOwner.t() | nil) ::
          t()
  defp with_commands_key(%__MODULE__{common: common} = data, state, focus_owner) do
    %{data | common: %{common | commands_key?: commands_key?(state, focus_owner)}}
  end

  @spec commands_key?(EditorState.t() | map(), Minga.RenderModel.UI.FocusOwner.t() | nil) ::
          boolean()
  defp commands_key?(
         %EditorState{shell_runtime: %{state: %TraditionalState{whichkey: %{node: nil}}}} = state,
         %Minga.RenderModel.UI.FocusOwner{surface: surface}
       ) do
    Minga.Editing.binding_state(state) == :normal and
      not Minga.Editing.owns_next_key?(state) and
      not match?(%{pending: :replace}, Editing.mode_state(state)) and
      not MingaEditor.Input.AgentHelp.active?(state) and
      commands_surface_key?(surface, state)
  end

  defp commands_key?(%EditorState{}, _focus_owner), do: false
  defp commands_key?(_state, _focus_owner), do: true

  @spec commands_surface_key?(atom(), EditorState.t()) :: boolean()
  defp commands_surface_key?(:file_tree, state),
    do: MingaEditor.Input.FileTreeHandler.leader_root_key?(state)

  defp commands_surface_key?(surface, _state),
    do:
      surface in [
        :editor,
        :empty_state,
        :agent,
        :git_status,
        :queue,
        :tasks,
        :diagnostics,
        :quickfix,
        :output
      ]

  # Reads only route usage the Editor already recorded from events; no registry call on render.
  @spec plan_limit(EditorState.t() | map()) :: MingaEditor.StatusBar.PlanLimit.t() | nil
  defp plan_limit(%EditorState{agent_connection: connection, workspace: workspace}) do
    RouteUsage.plan_limit(
      connection.route_usage,
      UIState.contributed_route_id(workspace.agent_ui),
      DateTime.utc_now(),
      &MingaAgent.InferenceRouteRegistry.local_time/1
    )
  end

  defp plan_limit(_state), do: nil

  @doc "Projects the notice targets and the same optional key hints for the echo and its inspection picker."
  @spec notice_actions(EditorState.t() | map()) :: [Minga.RenderModel.UI.EmptyList.Action.t()]
  def notice_actions(
        %{shell_runtime: %{state: %{notice: %Notice{actions: [_ | _]} = notice}}} = state
      ) do
    if not conflict_notice?(state) and
         NoticeWorkflow.source_identity_current?(state, notice.action_source) do
      keymap = keymap_server(state)
      hints? = key_hints?(state)

      Enum.map(notice.actions, fn action ->
        key = notice_action_key(action, keymap, hints?)
        %{action | id: Notice.action_target(notice, action), key: key}
      end)
    else
      []
    end
  end

  def notice_actions(_state), do: []

  @spec notice_action_key(Minga.RenderModel.UI.EmptyList.Action.t(), term(), boolean()) ::
          String.t()
  defp notice_action_key(action, keymap, true), do: notice_action_key(action, keymap)
  defp notice_action_key(_action, _keymap, false), do: ""

  # The blocked Review notice names a captured decision, not the ordinary
  # cursor-based command whose leader sequence enters that decision.
  @spec notice_action_key(Minga.RenderModel.UI.EmptyList.Action.t(), term()) :: String.t()
  defp notice_action_key(%{id: "reject_blocking_change", key: key}, keymap),
    do: blocked_review_key(:reject_minga_change, key, keymap)

  defp notice_action_key(%{id: "keep_blocking_change", key: key}, keymap),
    do: blocked_review_key(:keep_minga_change, key, keymap)

  defp notice_action_key(%{id: id}, keymap),
    do: Minga.Keymap.Active.leader_key(String.to_existing_atom(id), keymap)

  @spec blocked_review_key(atom(), String.t(), term()) :: String.t()
  defp blocked_review_key(command, key, keymap) do
    if Minga.Keymap.Active.leader_key(command, keymap) == key, do: key, else: ""
  end

  @spec conflict_notice?(EditorState.t() | map()) :: boolean()
  defp conflict_notice?(state), do: is_binary(conflict_error(state))

  @spec conflict_error(EditorState.t() | map()) :: String.t() | nil
  defp conflict_error(%{shell_runtime: %{state: shell_state}}),
    do: conflict_error(%{shell_state: shell_state})

  defp conflict_error(%{
         shell_state: %{
           modal: {:conflict, %MingaEditor.State.ModalOverlay.Conflict{notice: notice}}
         }
       }),
       do: notice

  defp conflict_error(_state), do: nil

  @spec notice_message(EditorState.t() | map()) :: String.t() | nil
  defp notice_message(state), do: conflict_error(state) || ordinary_notice_message(state)

  @spec ordinary_notice_message(EditorState.t() | map()) :: String.t() | nil
  defp ordinary_notice_message(%{
         shell_runtime: %{state: %{notice: %Notice{message: message}}}
       }),
       do: message

  defp ordinary_notice_message(%{shell_state: %{notice: %Notice{message: message}}}), do: message
  defp ordinary_notice_message(_state), do: nil

  # ── Pending-key echo (vim showcmd) ─────────────────────────────────────────

  @spec pending_keys(EditorState.t() | map(), Minga.Mode.mode(), Minga.Mode.state() | nil) ::
          String.t()
  # The echo stays while which-key is open, so the modeline names the prefix the panel
  # is waiting on ("SPC a"). When a sequence resolves or is aborted, the FSM
  # count/pending/leader fields reset, so the derived string is empty again with no
  # extra bookkeeping (#2666 AC #3).
  defp pending_keys(state, mode, mode_state) do
    register_prefix(active_register_name(state)) <> Minga.Mode.pending_keys(mode, mode_state)
  end

  @spec active_register_name(EditorState.t() | map()) :: String.t()
  defp active_register_name(%EditorState{} = state), do: Editing.active_register(state)
  defp active_register_name(_state), do: ""

  @spec agent_state(EditorState.t() | map()) :: AgentState.t()
  defp agent_state(%EditorState{shell_runtime: %{state: %TraditionalState{} = shell_state}}),
    do: TraditionalState.agent(shell_state)

  defp agent_state(%{shell_state: %TraditionalState{} = shell_state}),
    do: TraditionalState.agent(shell_state)

  defp agent_state(_state), do: %AgentState{}

  @spec agent_session(EditorState.t() | map()) :: pid() | nil
  defp agent_session(%EditorState{} = state),
    do: MingaEditor.State.Conversations.session(state)

  defp agent_session(%{shell: shell, shell_state: shell_state}) when is_atom(shell),
    do: shell.active_session(shell_state)

  defp agent_session(_state), do: nil

  @spec register_prefix(String.t()) :: String.t()
  defp register_prefix(""), do: ""
  defp register_prefix(name), do: "\"" <> name

  # The project home (#4056) names itself, as Emacs names `*scratch*`.
  # Any other nil-buffer context (transient races) keeps the placeholder.
  @spec no_buffer_file_name(EditorState.t() | map()) :: String.t()
  defp no_buffer_file_name(state) do
    if state.workspace.launchpad,
      do: MingaEditor.RenderModel.UI.EmptyStateBuilder.buffer_name(),
      else: "[no file]"
  end

  @spec modeline_file_names(
          EditorState.t() | map(),
          pid(),
          WorkspaceIntent.file_identities() | nil,
          map() | nil
        ) :: {String.t(), String.t() | nil, Common.file_parts()}
  defp modeline_file_names(state, buf, identities, buf_snapshot) do
    name = if buf_snapshot, do: buf_snapshot.display_name, else: "[no file]"
    identity = modeline_file_identity(state, buf, identities)

    qualifier =
      case identity do
        %{qualifier: qualifier} when qualifier != "" -> "  " <> qualifier
        _unique_or_unresolved -> ""
      end

    # The modeline shows the name, then its folder.
    # The folder is the project-relative directory, or the distinguishing suffix outside the project.
    folder =
      case identity do
        %{directory: directory} when directory != "" -> directory
        %{qualifier: qualifier} -> qualifier
        nil -> ""
      end

    # The qualifier is the identity owner's distinguishing suffix. Never abbreviate it independently of the basename.
    compact =
      if String.length(name) > 14 do
        String.slice(name, 0, 7) <> "…" <> String.slice(name, -6, 6) <> qualifier
      end

    display = name <> qualifier
    {display, compact, %{name: display, basename: name, folder: folder}}
  end

  @spec modeline_file_identity(
          EditorState.t() | map(),
          pid(),
          WorkspaceIntent.file_identities() | nil
        ) :: FileIdentities.identity() | nil
  defp modeline_file_identity(_state, buf, identities) when is_map(identities),
    do: Map.get(identities, buf)

  defp modeline_file_identity(%EditorState{} = state, buf, nil) do
    root = SessionState.project_root(state.workspace)
    FileIdentities.resolve(state.buffer_lifecycle.file_identities, buf, root)
  end

  defp modeline_file_identity(_state, _buf, nil), do: nil

  @spec safe_status_bar_snapshot(pid() | nil) :: map() | nil
  defp safe_status_bar_snapshot(nil), do: nil

  defp safe_status_bar_snapshot(buf) when is_pid(buf) do
    BufferAPI.status_bar_snapshot(buf)
  catch
    :exit, _ -> nil
  end

  @spec indent_info(EditorState.t() | map(), pid() | nil, atom(), map() | nil) ::
          {indent_type(), pos_integer()}
  defp indent_info(state, buf, filetype, buf_snapshot) do
    options_server = options_server(state)
    indent_type = buffer_option(buf, buf_snapshot, options_server, filetype, :indent_with)
    indent_size = buffer_option(buf, buf_snapshot, options_server, filetype, :tab_width)
    {normalize_indent_type(indent_type), normalize_indent_size(indent_size)}
  end

  @spec buffer_option(
          pid() | nil,
          map() | nil,
          Options.server(),
          atom(),
          Options.option_name()
        ) :: term()
  defp buffer_option(_buf, %{} = snapshot, options_server, filetype, option) do
    case Map.get(snapshot, option, :error) do
      :error -> Options.get_for_filetype(options_server, option, filetype)
      value -> value
    end
  end

  defp buffer_option(_buf, nil, options_server, filetype, option) do
    Options.get_for_filetype(options_server, option, filetype)
  end

  @spec options_server(EditorState.t() | map()) :: Options.server()
  defp options_server(%EditorState{} = state), do: state.interaction.options_server
  defp options_server(%{options_server: server}), do: server
  defp options_server(_state), do: Options.default_server()

  @spec parser_status(EditorState.t() | map()) :: parser_status()
  defp parser_status(%EditorState{parser: %{parser_status: status}}), do: status
  defp parser_status(%{parser_status: status}), do: status

  @spec theme(EditorState.t() | map()) :: Theme.t()
  defp theme(%EditorState{appearance: %{theme: theme}}), do: theme
  defp theme(%{theme: theme}), do: theme

  @spec normalize_indent_type(term()) :: indent_type()
  defp normalize_indent_type(:tabs), do: :tabs
  defp normalize_indent_type(_value), do: :spaces

  @spec normalize_indent_size(term()) :: pos_integer()
  defp normalize_indent_size(value) when is_integer(value) and value > 0, do: value
  defp normalize_indent_size(_value), do: 2

  @spec selection_info(
          Minga.Mode.mode(),
          Minga.Mode.state() | nil,
          pid() | nil,
          BufferAPI.position()
        ) ::
          selection_info()
  defp selection_info(
         :visual,
         %{visual_type: :line, visual_anchor: {anchor_line, _}},
         _buf,
         {line, _}
       ) do
    {:lines, abs(anchor_line - line) + 1}
  end

  defp selection_info(:visual, %{visual_type: :char, visual_anchor: anchor}, buf, cursor)
       when is_pid(buf) do
    {:chars, BufferAPI.content_range_length(buf, anchor, cursor)}
  catch
    :exit, _ -> nil
  end

  defp selection_info(_mode, _mode_state, _buf, _cursor), do: nil

  @spec selection_model(selection_info()) :: StatusSelection.t()
  defp selection_model({:chars, count}), do: %StatusSelection{mode: :chars, size: count}
  defp selection_model({:lines, count}), do: %StatusSelection{mode: :lines, size: count}
  defp selection_model(nil), do: %StatusSelection{}

  # ── Agent variant ──────────────────────────────────────────────────────────

  # Every agent field comes from projections the Editor already holds; render
  # never asks the session process for anything, so a busy or stopped session
  # cannot stall the frame.
  @spec build_agent_data(EditorState.t() | map()) :: t()
  defp build_agent_data(state) do
    panel = state.workspace.agent_ui.panel
    queue_focused? = state.workspace.keymap_scope == :queue

    common =
      state
      |> build_common_data(nil, focused_conversation_name(state, queue_focused?))
      |> apply_queue_modeline_name(queue_focused?)
      |> apply_agent_modeline_theme(state)

    %__MODULE__{
      common: %{common | conversation_focus?: true},
      content: %StatusAgent{
        model_name: if(panel.model_name != "", do: panel.model_name, else: "Agent"),
        session_status: common.status.agent.agent_status,
        message_count: UIState.TranscriptProjection.turn_count(panel.transcript),
        queue_focused?: queue_focused?
      }
    }
  end

  @spec apply_queue_modeline_name(Common.t(), boolean()) :: Common.t()
  defp apply_queue_modeline_name(%Common{status: status} = common, true) do
    file = %StatusFile{name: QueueSurface.buffer_name(), filetype: :text}
    %{common | status: %{status | file: file, dirty?: false}}
  end

  defp apply_queue_modeline_name(common, false), do: common

  @spec apply_agent_modeline_theme(Common.t(), EditorState.t() | map()) :: Common.t()
  defp apply_agent_modeline_theme(%Common{} = common, state) do
    %{common | agent_theme_colors: Theme.agent_theme(theme(state))}
  end

  # A pending approval needs no text of its own: the status speaks as Needs you.
  @spec agent_status_command_content(EditorState.t() | map(), AgentState.t()) :: String.t() | nil
  defp agent_status_command_content(state, agent) do
    StatusCommand.content(agent_status_command_context(state, agent))
  end

  @spec agent_status_command_context(EditorState.t() | map(), AgentState.t()) ::
          StatusCommand.context()
  defp agent_status_command_context(state, agent) do
    agent_ui = state.workspace.agent_ui

    %{
      session_id: connected_session_id(agent_ui.connection, agent_session(state)),
      model: Panel.model_label(agent_ui.panel),
      status: agent.runtime.status,
      workdir: status_command_workdir(state)
    }
  end

  # The status command runs where the editor works: the project, else the folder it was opened on.
  # Reading the process working directory here would call the file server from the Editor on every refresh.
  @spec status_command_workdir(EditorState.t() | map()) :: String.t() | nil
  defp status_command_workdir(%{workspace: %{file_tree: file_tree}}),
    do: file_tree.project_root || file_tree.original_root

  defp status_command_workdir(_state), do: nil

  # The cached connection names the session it describes. A connection left
  # over from a stopped or replaced session must not lend its id to the next one.
  @spec connected_session_id(ConnectionSnapshot.t() | nil, pid() | nil) :: String.t() | nil
  defp connected_session_id(
         %ConnectionSnapshot{target: %ConnectionTarget{session: session, session_id: id}},
         session
       )
       when is_pid(session),
       do: id

  defp connected_session_id(_connection, _session), do: nil

  # ── Git helpers ────────────────────────────────────────────────────────────

  @doc "Returns {branch_name | nil, diff_summary | nil} for the status bar."
  @spec git_modeline_data(pid() | nil) :: {String.t() | nil, git_diff_summary()}
  def git_modeline_data(nil), do: {nil, nil}

  def git_modeline_data(buf) when is_pid(buf) do
    case Git.tracking_pid(buf) do
      nil ->
        {nil, nil}

      git_pid ->
        try do
          Git.modeline_info(git_pid)
        catch
          :exit, _ -> {nil, nil}
        end
    end
  end

  @doc """
  Returns true when the tracked repo's cached status is degraded for `path`.

  Reads the published `StatusSnapshot` directly from Registry ETS (no `GenServer.call` and no git shell-out). Degraded means the last `git status` was trimmed (e.g. timed out on a huge full checkout), so the modeline shows a visible indicator rather than implying the status is complete.
  """
  @spec git_degraded?(String.t() | nil) :: boolean()
  def git_degraded?(nil), do: false

  def git_degraded?(path) when is_binary(path) do
    case GitRepo.resident_status_for_path(path) do
      {:ok, %Minga.Git.Repo.StatusSnapshot{degraded?: degraded?}} -> degraded?
      _other -> false
    end
  end

  @doc "Returns the diagnostic count 4-tuple for the active buffer, or nil."
  @spec diagnostic_modeline_data(pid() | nil) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()} | nil
  def diagnostic_modeline_data(nil), do: nil

  def diagnostic_modeline_data(buf) when is_pid(buf) do
    path =
      try do
        BufferAPI.file_path(buf)
      catch
        :exit, _ -> nil
      end

    diagnostic_modeline_data_from_path(path)
  end

  @spec diagnostic_modeline_data_from_path(String.t() | nil) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()} | nil
  defp diagnostic_modeline_data_from_path(nil), do: nil

  defp diagnostic_modeline_data_from_path(path) do
    Diagnostics.count_tuple(SyncServer.path_to_uri(path))
  end

  # ── Adapters for Modeline.render/5 ────────────────────────────────────────

  @doc """
  Converts a `StatusBar.Data.t()` to the map shape expected by `Modeline.render/5`.

  Both variants carry the same common fields and produce identical modeline data.
  """
  @spec to_modeline_data(t()) :: MingaEditor.Shell.Traditional.Modeline.modeline_data()
  def to_modeline_data(%__MODULE__{common: common, content: %StatusAgent{queue_focused?: true}}),
    do:
      common
      |> data_to_modeline_data()
      |> Map.put(:queue_focused?, true)
      |> Map.put(:pane_header_active?, false)

  def to_modeline_data(%__MODULE__{common: %Common{} = common}), do: data_to_modeline_data(common)

  @spec data_to_modeline_data(Common.t()) ::
          MingaEditor.Shell.Traditional.Modeline.modeline_data()
  defp data_to_modeline_data(%Common{status: %SemanticStatusData{} = status} = common) do
    selection_info = modeline_selection_info(status.selection)

    %{
      mode: status.mode,
      mode_state: common.mode_state,
      mode_override: common.mode_override,
      safe_mode: status.safe_mode?,
      file_name: status.file.name,
      file_basename: file_part(common.file_parts, status.file.name, :basename),
      file_folder: file_part(common.file_parts, status.file.name, :folder),
      compact_file_name: common.compact_file_name,
      result_list_hint: common.result_list_hint,
      filetype: status.file.filetype,
      dirty_marker: if(status.dirty?, do: " ● ", else: ""),
      cursor_line: status.cursor.line,
      cursor_col: status.cursor.col,
      line_count: status.cursor.line_count,
      buf_index: common.buf_index,
      buf_count: common.buf_count,
      macro_recording: status.recording,
      agent_status: status.agent.agent_status,
      active_tool_name: status.agent.active_tool_name,
      agent_status_command: common.agent_status_command,
      agent_theme_colors: common.agent_theme_colors,
      lsp_status: status.language.lsp_status,
      parser_status: status.language.parser_status,
      git_branch: status.git.branch,
      git_diff_summary: status.git.diff_summary,
      git_degraded: common.git_degraded,
      diagnostic_counts: common.raw_diagnostic_counts,
      indent_type: status.indent.type,
      indent_size: status.indent.size,
      selection_info: selection_info,
      background_subagent_count: status.agent.background_count,
      active_background_subagent_label: status.agent.background_label,
      merge_conflict_count: common.merge_conflict_count,
      plan_limit: common.plan_limit,
      needs_you_count: common.needs_you_count,
      unreviewed_count: common.unreviewed_count,
      minga_queued_count: common.minga_queued_count,
      minga_id: common.minga_id,
      minga_state: common.minga_state,
      minga_title: common.minga_title,
      minga_detail: common.minga_detail,
      conversation_focus?: common.conversation_focus?,
      pane_header_active?: common.pane_header_active?,
      source_caret?: common.source_caret?,
      prompt_focus?: common.prompt_focus?,
      onboarding_step_label: common.onboarding_step_label,
      review: common.review,
      minga_progress: common.minga_progress,
      minga_file: common.minga_file,
      minga_here?: common.minga_here?,
      session_agents: common.session_agents,
      change_position: common.change_position,
      change_target: common.change_target,
      change_key: common.change_key,
      failed_language_servers: common.failed_language_servers,
      config_problem: common.config_problem,
      remote_upgrade_required: common.remote_upgrade_required,
      keymap_server: common.keymap_server,
      key_hints?: common.key_hints?,
      commands_key?: common.commands_key?,
      mcp_mode: common.mcp_mode,
      mcp_control?: common.mcp_control?,
      mcp_clients: common.mcp_clients,
      extensions_installing: common.extensions_installing
    }
  end

  @spec modeline_selection_info(StatusSelection.t()) :: selection_info()
  defp modeline_selection_info(%StatusSelection{mode: :chars, size: count}), do: {:chars, count}
  defp modeline_selection_info(%StatusSelection{mode: :lines, size: count}), do: {:lines, count}
  defp modeline_selection_info(%StatusSelection{}), do: nil

  @spec needs_you_count(EditorState.t() | map(), atom() | nil) :: non_neg_integer()
  defp needs_you_count(%EditorState{} = state, _status),
    do: WorkspaceStatus.needs_you_count(state)

  defp needs_you_count(_state, agent_status), do: active_needs_you(agent_status)

  @spec session_agents(EditorState.t() | map()) :: WorkspaceStatus.session_summary() | nil
  defp session_agents(%EditorState{} = state), do: WorkspaceStatus.session_summary(state)
  defp session_agents(_state), do: nil

  @spec focused_conversation_name(EditorState.t() | map(), boolean()) :: String.t()
  defp focused_conversation_name(_state, true), do: ""

  defp focused_conversation_name(%EditorState{} = state, false),
    do: WorkspaceStatus.focused_title(state) || "New agent"

  defp focused_conversation_name(_state, false), do: "New agent"

  # The project's files with unreviewed Minga changes, open or not (ADR-0012, decision 7).
  @spec unreviewed_count(EditorState.t() | map(), String.t() | nil) :: non_neg_integer()
  defp unreviewed_count(%{workspace: %MingaEditor.Session.State{} = workspace}, path) do
    root = if is_binary(path), do: ReviewIndex.root_for_path(path)

    case root || MingaEditor.Session.State.project_root(workspace) do
      root when is_binary(root) -> ReviewIndex.count(root)
      nil -> 0
    end
  end

  defp unreviewed_count(_state, _path), do: 0

  @spec active_needs_you(atom() | nil) :: 0 | 1
  defp active_needs_you(agent_status) do
    if Minga.Design.Tokens.agent_status_state(agent_status) == :needs_you, do: 1, else: 0
  end

  # The parts belong to the name they were split from; a surface that renamed the file slot shows its own name whole.
  @spec file_part(Common.file_parts() | nil, String.t(), :basename | :folder) :: String.t() | nil
  defp file_part(%{name: name} = parts, name, part), do: Map.fetch!(parts, part)
  defp file_part(_parts, _name, _part), do: nil

  @spec mcp_clients(EditorState.t() | map()) :: non_neg_integer()
  defp mcp_clients(%EditorState{session: session}),
    do: EditorSessionState.mcp_client_count(session)

  defp mcp_clients(%{mcp_clients: count}) when is_integer(count) and count >= 0, do: count
  defp mcp_clients(_state), do: 0

  @spec mcp_mode(EditorState.t() | map()) :: EditorSessionState.mcp_mode() | nil
  defp mcp_mode(%EditorState{session: session}), do: EditorSessionState.mcp_mode(session)
  defp mcp_mode(%{mcp_mode: mode}) when mode in [:read_only, :sessions], do: mode
  defp mcp_mode(_state), do: nil

  @spec mcp_control?(EditorState.t() | map()) :: boolean()
  defp mcp_control?(%EditorState{} = state), do: MingaEditor.MCP.Control.active?(state)
  defp mcp_control?(%{mcp_control?: active?}) when is_boolean(active?), do: active?
  defp mcp_control?(_state), do: false

  @spec background_subagent_summary(EditorState.t() | map()) :: %{
          count: non_neg_integer(),
          label: String.t() | nil
        }
  defp background_subagent_summary(%EditorState{agent_connection: %{tasks: tasks}}) do
    running =
      for %{item: %MingaEditor.Agent.Tasks.Entry{parent: parent} = entry} <-
            MingaEditor.Agent.Tasks.tree(tasks),
          is_pid(parent),
          MingaEditor.Agent.Tasks.Entry.state(entry) == :working,
          do: entry

    %{count: length(running), label: Enum.find_value(running, & &1.title)}
  end

  defp background_subagent_summary(_state), do: %{count: 0, label: nil}
end
