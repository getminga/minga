defmodule MingaEditor.LiveDefinitionWorkflow do
  @moduledoc "Native review check inspection, explicit approval, and save controls."

  alias Minga.Buffer
  alias Minga.LiveDefinition.Admission
  alias Minga.Project.Root
  alias MingaEditor.Commands.Help
  alias MingaEditor.PickerUI
  alias MingaEditor.Quickfix
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, QuickfixDrawerWorkflow}
  alias MingaEditor.State
  alias MingaEditor.State.Conversations
  alias MingaEditor.UI.Picker.ReviewCheckSource

  @doc "Names the editor-owned source view, which control projections do not expose."
  @spec inspection_buffer_name() :: String.t()
  def inspection_buffer_name, do: "*Review Check Source*"

  @doc "Identifies the editor's private source buffer by its raw name."
  @spec private_buffer?(pid()) :: boolean()
  def private_buffer?(buffer), do: Buffer.buffer_name(buffer) == inspection_buffer_name()

  @doc "Checks whether a local file buffer belongs to the workspace that granted the trial."
  @spec input_scope(pid() | nil, String.t() | nil, String.t() | nil) ::
          :ok | {:error, :no_buffer | :outside_trial_workspace}
  def input_scope(buffer, path, workspace)
      when is_pid(buffer) and is_binary(path) and is_binary(workspace) do
    with :local <- Buffer.storage(buffer),
         {:ok, canonical} <- Root.canonical_path(path, allow_missing: true) do
      if String.starts_with?(canonical, workspace <> "/"),
        do: :ok,
        else: {:error, :outside_trial_workspace}
    else
      _other -> {:error, :outside_trial_workspace}
    end
  catch
    :exit, _reason -> {:error, :no_buffer}
  end

  def input_scope(_buffer, _path, _workspace), do: {:error, :no_buffer}

  @doc "Opens the exact saved proposal for inspection without executing it."
  @spec inspect_check(State.t()) :: State.t()
  def inspect_check(state) do
    with workspace when is_binary(workspace) <- Workspace.project_root(state.workspace),
         buffer when is_pid(buffer) <- state.workspace.buffers.active,
         :local <- Buffer.storage(buffer),
         path when is_binary(path) <- Buffer.file_path(buffer),
         {:ok, canonical} <- review_declaration_path(path, workspace) do
      owner = self()
      scope = source_scope(state, owner, workspace)
      request = make_ref()

      Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn ->
        send(
          owner,
          {:review_check_inspection, request, scope, Admission.read_proposal(canonical)}
        )
      end)

      state
      |> put_inspection({:reading, request})
      |> NoticeWorkflow.publish("Reading the saved review check")
    else
      _other ->
        NoticeWorkflow.publish(state, "Open a saved .review.json declaration in this project")
    end
  end

  defp review_declaration_path(path, workspace) do
    with {:ok, canonical} <- Root.canonical_path(path) do
      if String.ends_with?(canonical, ".review.json") and
           String.starts_with?(canonical, workspace <> "/"),
         do: {:ok, canonical},
         else: {:error, :outside_workspace}
    end
  end

  @doc "Displays the frozen manifest, source and scope for the proposal just inspected."
  @spec inspected(State.t(), reference(), Admission.scope(), term()) :: State.t()
  def inspected(
        %{interaction: %{review_check_inspection: {:reading, request}}} = state,
        request,
        scope,
        {:ok, proposal}
      ) do
    if current_origin?(state, scope) do
      case Admission.record_inspection(scope, proposal) do
        {:ok, inspection} -> show_inspection(state, inspection)
        {:error, reason} -> failure(state, reason)
      end
    else
      state
    end
  end

  def inspected(
        %{interaction: %{review_check_inspection: {:reading, request}}} = state,
        request,
        _scope,
        {:error, reason}
      ),
      do: state |> put_inspection(nil) |> failure(reason)

  def inspected(state, _request, _scope, _result), do: state

  @doc "Opens a native confirmation picker after the reviewer has the exact source open."
  @spec decide(State.t()) :: State.t()
  def decide(%{interaction: %{review_check_inspection: {:eligible, ref, scope}}} = state) do
    if current_origin?(state, scope),
      do: PickerUI.open(state, ReviewCheckSource, %{inspection: ref}),
      else: failure(state, :scope_unavailable)
  end

  def decide(state),
    do: NoticeWorkflow.publish(state, "Inspect a saved review check before trying it")

  @doc "Consumes the displayed decision once."
  @spec decide(State.t(), reference(), :try | :decline) :: State.t()
  def decide(
        %{interaction: %{review_check_inspection: {:eligible, ref, scope}}} = state,
        ref,
        decision
      ) do
    result =
      if current_origin?(state, scope) do
        case decision do
          :try -> Admission.authorize(ref)
          :decline -> Admission.decline(ref)
        end
      else
        Admission.decline(ref)
        {:error, :scope_unavailable}
      end

    state = put_inspection(state, nil)

    case {decision, result} do
      {:try, :ok} -> NoticeWorkflow.publish(state, "Preparing the approved review check")
      {:decline, :ok} -> NoticeWorkflow.publish(state, "Review check declined")
      {_decision, {:error, reason}} -> failure(state, reason)
    end
  end

  def decide(state, _ref, _decision), do: failure(state, :stale_inspection)

  @doc "Opens the current trial controls for this editor and project."
  @spec manage(State.t()) :: State.t()
  def manage(state) do
    case Admission.trials(Workspace.project_root(state.workspace)) do
      [] -> NoticeWorkflow.publish(state, "No review checks are authorized in this project")
      trials -> PickerUI.open(state, ReviewCheckSource, %{trials: trials})
    end
  end

  @doc "Runs one of the displayed trial controls."
  @spec control(State.t(), map(), atom()) :: State.t()
  def control(state, trial, action) do
    workspace = Workspace.project_root(state.workspace)

    if Enum.any?(Admission.trials(workspace), &same_management_offer?(&1, trial)) do
      case apply_control(state, trial, action) do
        {:ok, message} -> NoticeWorkflow.publish(state, message)
        {:error, reason} -> failure(state, reason)
      end
    else
      failure(state, :obsolete_trial)
    end
  end

  @typedoc "An exact native Save's trial scope and group as captured before any formatting."
  @type save_context :: {String.t(), String.t(), reference(), reference() | nil, String.t()} | nil

  @doc "Captures the current trial and group before the native Save can suspend."
  @spec capture_save(State.t(), String.t() | nil) :: save_context()
  def capture_save(state, path) when is_binary(path) do
    if String.ends_with?(path, ".ex") do
      with workspace when is_binary(workspace) <- Workspace.project_root(state.workspace),
           {:ok, canonical} <- Root.canonical_path(path),
           %{id: id, grant_id: grant, group: group} <-
             Enum.find(Admission.trials(workspace), &(canonical in &1.files)) do
        {workspace, id, grant, group, canonical}
      else
        _other -> nil
      end
    end
  end

  def capture_save(_state, _path), do: nil

  @doc "Consumes a completed native Save only for its captured trial and group."
  @spec saved(State.t(), String.t(), binary(), save_context()) :: State.t()
  def saved(state, path, receipt, {_workspace, id, _grant, group, member} = context) do
    if capture_save(state, path) == context,
      do: record_save(state, id, group, member, receipt),
      else: state
  end

  def saved(state, _path, _receipt, nil), do: state

  defp record_save(state, _id, nil, path, receipt) do
    save_notice(state, Admission.saved(path, receipt), "Review source saved. Preparing revision")
  end

  defp record_save(state, id, group, path, receipt) do
    save_notice(
      state,
      Admission.group_member(id, group, path, receipt),
      "Review source saved in the pending group"
    )
  end

  defp save_notice(state, :ok, message), do: NoticeWorkflow.publish(state, message)
  defp save_notice(state, :ignored, _message), do: state
  defp save_notice(state, {:error, reason}, _message), do: failure(state, reason)

  @doc "Clears only the exact findings list created by the retired trial."
  @spec retired(State.t(), Quickfix.id()) :: State.t()
  def retired(%{interaction: %{quickfix: %{id: id}}} = state, id) do
    state
    |> State.put_quickfix(%Quickfix{})
    |> QuickfixDrawerWorkflow.close_empty()
  end

  def retired(state, _other), do: state

  defp same_management_offer?(current, displayed) do
    keys = [:id, :grant_id, :epoch, :previous_revision, :group]
    Map.take(current, keys) == Map.take(displayed, keys)
  end

  defp source_scope(state, editor, workspace) do
    with session when is_pid(session) <- Conversations.session(state),
         id when is_binary(id) <- Conversations.id_for_session(state, session),
         {:ok,
          %{
            project_root: ^workspace,
            remote_session: nil,
            read_only_peek: nil,
            command_help_grant: grant
          }} <-
           Conversations.fetch(state, id) do
      %{
        editor: editor,
        session: session,
        workspace: workspace,
        attachment: {id, grant},
        origin: "Saved source inspected in a Minga conversation"
      }
    else
      _other ->
        %{
          editor: editor,
          session: editor,
          workspace: workspace,
          origin: "Local source selected in this editor"
        }
    end
  end

  defp current_origin?(state, %{workspace: workspace} = scope) do
    Workspace.project_root(state.workspace) == workspace and attached_origin?(state, scope)
  end

  defp attached_origin?(state, %{attachment: {id, grant}, session: session, workspace: root}) do
    case Conversations.fetch(state, id) do
      {:ok,
       %{
         session: ^session,
         project_root: ^root,
         remote_session: nil,
         read_only_peek: nil,
         command_help_grant: ^grant
       }} ->
        grant == nil or MingaAgent.CommandHelp.active?(grant)

      _other ->
        false
    end
  end

  defp attached_origin?(_state, _local_scope), do: true

  defp show_inspection(state, info) do
    %{declaration: declaration, revision: revision, bytes: bytes} = info.source

    {ref, eligibility} =
      case info.eligibility do
        :ok ->
          {info.ref,
           "Eligible for local trial. Use Try inspected review check in the command picker to approve or decline."}

        {:error, reason} ->
          Admission.decline(info.ref)
          {nil, "Cannot try this source: #{reason}"}
      end

    content =
      IO.iodata_to_binary([
        "# ",
        declaration.description,
        "\n\n",
        eligibility,
        "\n\n",
        "Source: ",
        declaration.path,
        "\n",
        "Origin: ",
        info.scope.origin,
        "\n",
        "Workspace: ",
        info.scope.workspace,
        "\n",
        "Command: ",
        declaration.command,
        "\n",
        "Module inventory: ",
        Enum.join(declaration.modules, ", "),
        "\n",
        "Proposed revision: ",
        revision_label(revision),
        "\n",
        "Active revision: ",
        revision_label(info.active_revision),
        "\n\n",
        "Try authorizes compilation and execution with your OS user privileges in this editor session.",
        " The check receives one captured buffer's text, including unsaved edits, and can return Quickfix findings.",
        " Saving source does not grant this permission. This trial is local and expires with the session.\n",
        Enum.map(bytes, fn {path, file} ->
          ["\n## ", Path.relative_to(path, declaration.root), "\n\n", file, "\n"]
        end)
      ])

    selection = if ref, do: {:eligible, ref, info.scope}
    state |> put_inspection(selection) |> Help.show_review_source(content)
  end

  defp put_inspection(state, ref),
    do: State.put_review_check_inspection(state, ref)

  defp revision_label(nil), do: "None"
  defp revision_label(bytes), do: Base.encode16(bytes, case: :lower)

  defp apply_control(_state, trial, :restore) do
    with :ok <- Admission.restore(trial.id), do: {:ok, "Restoring the previous review revision"}
  end

  defp apply_control(_state, trial, :remove) do
    with :ok <- Admission.revoke(trial.id), do: {:ok, "Review check removed"}
  end

  defp apply_control(_state, trial, :complete) do
    with :ok <- Admission.complete_group(trial.id, trial.group),
         do: {:ok, "Source group saved. Preparing revision"}
  end

  defp apply_control(_state, trial, :abort) do
    with :ok <- Admission.abort_group(trial.id, trial.group),
         do: {:ok, "Source group discarded. Written files stay saved"}
  end

  defp apply_control(state, trial, :begin) do
    changed =
      for buffer <- state.workspace.buffers.list,
          Buffer.storage(buffer) == :local,
          Buffer.dirty?(buffer),
          path when is_binary(path) <- [Buffer.file_path(buffer)],
          {:ok, canonical} <- [Root.canonical_path(path)],
          canonical in trial.files,
          uniq: true,
          do: canonical

    with {:ok, _group} <- Admission.begin_group(trial.id, changed) do
      {:ok, "Save all modified review files, then activate the completed group"}
    end
  end

  defp failure(state, reason) when is_binary(reason), do: NoticeWorkflow.publish(state, reason)

  defp failure(state, reason) do
    message =
      case reason do
        :stale_inspection ->
          "The proposal changed. Inspect its current source first"

        :scope_unavailable ->
          "The originating editor session is unavailable"

        :incomplete_save_group ->
          "Save each modified file before activating the group"

        :invalid_group_members ->
          "There are no modified files in this check to group"

        :unexpected_or_duplicate_member ->
          "This file was not expected in the group. Abort the group to start over"

        :declaration_changed ->
          "The review declaration changed. Inspect it again"

        :enoent ->
          "A review source file is missing"

        _other ->
          "Review check unavailable (#{inspect(reason, limit: 5, printable_limit: 100)})"
      end

    NoticeWorkflow.publish(state, message)
  end
end
