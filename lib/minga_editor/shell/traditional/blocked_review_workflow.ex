defmodule MingaEditor.Shell.Traditional.BlockedReviewWorkflow do
  @moduledoc "Names a blocked user history step and resolves its revision-bound review offer."

  alias Minga.Buffer
  alias Minga.Buffer.UndoHistory
  alias Minga.RenderModel.UI.EmptyList.Action
  alias MingaEditor.MessageLog
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.ModelineInspection
  alias MingaEditor.Shell.Traditional.Notice
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.WhichKey

  @type inspection :: {ModelineInspection.origin(), ShellState.blocked_review()}

  @actions [
    %Action{id: "reject_blocking_change", key: "SPC a d", label: "Reject"},
    %Action{id: "keep_blocking_change", key: "SPC a y", label: "Keep"}
  ]

  @spec move_history(EditorState.t(), pid(), :undo | :redo) :: EditorState.t()
  def move_history(state, buffer, operation) do
    case Buffer.move_history(buffer, operation) do
      {:blocked, {:overlaps, key}, nil} ->
        state
        |> put_offer(nil)
        |> NoticeWorkflow.publish(blocked_message(operation, key))

      {:blocked, {:overlaps, key}, target} ->
        state
        |> put_offer({buffer, target, Buffer.file_path(buffer)})
        |> NoticeWorkflow.publish(blocked_message(operation, key), @actions)

      :ok ->
        put_offer(state, nil)

      {:error, :read_only} ->
        state
        |> put_offer(nil)
        |> NoticeWorkflow.publish("Buffer is read-only")

      {:error, reason} ->
        state
        |> put_offer(nil)
        |> NoticeWorkflow.publish("#{verb(operation)} refused: #{inspect(reason)}")
    end
  end

  @spec offered_for?(EditorState.t(), pid()) :: boolean()
  def offered_for?(state, buffer) do
    match?(
      %ShellState{blocked_review: {^buffer, _target, _path}},
      Runtime.state(state.shell_runtime)
    )
  end

  @doc "Keeps the exact blocker only through the shortcut offered by its notice."
  @spec before_key(EditorState.t(), non_neg_integer(), non_neg_integer()) :: EditorState.t()
  def before_key(
        %{shell_runtime: %{state: %ShellState{blocked_review: {buffer, _target, _path}} = shell}} =
          state,
        key,
        mods
      ) do
    if state.workspace.buffers.active == buffer and offered_key?(shell, key, mods),
      do: state,
      else: put_offer(state, nil)
  end

  def before_key(state, _key, _mods), do: state

  @spec offered_key?(ShellState.t(), non_neg_integer(), non_neg_integer()) :: boolean()
  defp offered_key?(%ShellState{notice: %Notice{actions: @actions}}, 32, 0), do: true
  defp offered_key?(%ShellState{whichkey: %WhichKey{prefix_keys: ["SPC"]}}, ?a, 0), do: true

  defp offered_key?(%ShellState{whichkey: %WhichKey{prefix_keys: ["SPC", "a"]}}, key, 0),
    do: key in [?y, ?d]

  defp offered_key?(_shell, _key, _mods), do: false

  @doc "Transfers the visible blocker into an inspection, retiring the direct shortcut offer."
  @spec capture_inspection(EditorState.t()) :: {inspection() | nil, EditorState.t()}
  def capture_inspection(
        %{
          workspace: %{buffers: %{active: buffer}},
          shell_runtime: %{
            state: %ShellState{
              notice: %Notice{actions: @actions},
              blocked_review: {buffer, _, _} = offer
            }
          }
        } = state
      ) do
    {{ModelineInspection.origin(state), offer}, put_offer(state, nil)}
  end

  def capture_inspection(state), do: {nil, state}

  @doc "Executes only the admitted blocker, in its original source context."
  @spec decide_inspection(EditorState.t(), inspection() | nil, :keep | :reject) :: EditorState.t()
  def decide_inspection(state, {origin, offer}, decision) do
    if ModelineInspection.origin(state) == origin do
      InFileReview.sequence(
        state,
        {:decide_blocking_change, offer, decision},
        &decide_prepared/2
      )
    else
      state
    end
  catch
    :exit, _reason ->
      NoticeWorkflow.publish(state, "Nothing changed. The original buffer is unavailable.")
  end

  def decide_inspection(state, nil, _decision), do: state

  @spec decide(EditorState.t(), pid(), :keep | :reject) :: EditorState.t()
  def decide(state, buffer, decision) do
    case Runtime.state(state.shell_runtime) do
      %ShellState{blocked_review: {^buffer, _target, _path} = offer} ->
        state
        |> put_offer(nil)
        |> InFileReview.sequence(
          {:decide_blocking_change, offer, decision},
          &decide_prepared/2
        )

      %ShellState{} ->
        NoticeWorkflow.publish(state, "No blocked Minga change in this buffer. Try undo again.")
    end
  catch
    :exit, _reason ->
      state
      |> put_offer(nil)
      |> NoticeWorkflow.publish("Nothing changed. The original buffer is unavailable.")
  end

  @doc "Resolves the exact blocker captured when the user activated its action."
  @spec decide_prepared(
          EditorState.t(),
          {:decide_blocking_change, ShellState.blocked_review(), :keep | :reject}
        ) :: EditorState.t()
  def decide_prepared(state, {:decide_blocking_change, {buffer, target, path}, decision}) do
    case decision do
      :keep ->
        InFileReview.keep_blocker(state, buffer, target)

      :reject ->
        InFileReview.reject_blocker(state, buffer, target, path)
    end
  catch
    :exit, _reason ->
      NoticeWorkflow.publish(state, "Nothing changed. The original buffer is unavailable.")
  end

  @typep reject_result ::
           {:ok, [UndoHistory.rejected_unit()]} | UndoHistory.blocked() | {:error, term()}

  @doc "Reports a Reject on an unnamed buffer, where there is no disk write."
  @spec report_reject(EditorState.t(), reject_result()) :: EditorState.t()
  def report_reject(state, result), do: NoticeWorkflow.publish(state, decision_message(result))

  @doc "Reports the exact Reject write outcome without displacing a newer unrelated notice."
  @spec report_reject(
          EditorState.t(),
          reject_result(),
          Path.t(),
          :messages | NoticeWorkflow.publication_origin()
        ) :: EditorState.t()
  def report_reject(state, result, path, destination) do
    {message, level} =
      case result do
        {:ok, _} ->
          {"Rejected the blocking Minga change in #{path}.", :info}

        {:error, :write_outcome_unconfirmed} ->
          {"Could not confirm the Reject write for #{path}. Check the file before retrying.",
           :warning}

        _refused ->
          {"#{decision_message(result)} (#{path})", :warning}
      end

    case destination do
      :messages ->
        MessageLog.append_to_store(state, message, level)

      origin ->
        case NoticeWorkflow.publish_correlated(state, message, origin) do
          {:ok, shown} when result != {:error, :write_outcome_unconfirmed} -> shown
          {:ok, shown} -> MessageLog.append_to_store(shown, message, level)
          :superseded -> MessageLog.append_to_store(state, message, level)
        end
    end
  end

  @spec decision_message(reject_result()) :: String.t()
  defp decision_message({:ok, _receipts}), do: "Rejected the blocking Minga change"

  defp decision_message({:blocked, {:overlaps, key}}),
    do: "Nothing rejected. Overlaps #{change_name(key)}."

  defp decision_message({:error, :unsaved_edits}),
    do: "Nothing rejected. Save the file, then retry the blocked command."

  defp decision_message({:error, :review_move_in_progress}),
    do: "Nothing rejected. The file is being moved or reviewed. Try undo again."

  defp decision_message({:error, :stale_review}),
    do: "Nothing rejected. The blocker changed. Try undo again to review the current blocker."

  defp decision_message({:error, :buffer_unavailable}),
    do: "Nothing rejected. The original buffer is unavailable."

  defp decision_message({:error, reason}), do: "Nothing changed: #{inspect(reason)}"

  @spec put_offer(EditorState.t(), ShellState.blocked_review() | nil) :: EditorState.t()
  defp put_offer(%{shell_runtime: %{state: %ShellState{blocked_review: offer}}} = state, offer),
    do: state

  defp put_offer(state, offer) do
    shell_state = state.shell_runtime |> Runtime.state() |> ShellState.put_blocked_review(offer)
    %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state)}
  end

  @spec blocked_message(:undo | :redo, UndoHistory.minga_group() | :you) :: String.t()
  defp blocked_message(operation, key), do: "#{verb(operation)} blocked: #{change_name(key)}"

  @spec change_name(UndoHistory.minga_group() | :you) :: String.t()
  defp change_name({:minga, task, step}), do: "Minga #{short_id(task)}/#{short_id(step)}"
  defp change_name({:untasked, step}), do: "Minga change #{step}"
  defp change_name(:you), do: "your edit"

  @spec verb(:undo | :redo) :: String.t()
  defp verb(:undo), do: "Undo"
  defp verb(:redo), do: "Redo"

  @spec short_id(String.t()) :: String.t()
  defp short_id(id) do
    case String.split_at(id, -4) do
      {"", suffix} -> suffix
      {_prefix, suffix} -> "…" <> suffix
    end
  end
end
