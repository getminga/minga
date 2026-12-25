defmodule MingaEditor.Effects.OnboardingSave do
  @moduledoc """
  Generation-owned typed effect for coordinated onboarding persistence (`config.exs` + `gui_settings.exs`).

  Runs off the Editor GenServer on a single bounded `Policy.fifo(0)` resource so slow disk I/O or `Writer` waits never freeze input or rendering and duplicate Finish actions are rejected while one save is running. Before deciding whether to roll back `config.exs` after an ambiguous settings-writer exit, verifies whether `gui_settings.exs` actually committed on disk.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Config.OnboardingWriter
  alias Minga.Config.Writer
  alias Minga.Core.FileIdentity
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Onboarding

  @resource {:onboarding, :save}

  @enforce_keys [:config_path, :gui_settings_path, :draft, :writer_server]
  defstruct [:config_path, :gui_settings_path, :draft, :writer_server, config_write_opts: []]

  @type t :: %__MODULE__{
          config_path: String.t(),
          gui_settings_path: String.t(),
          draft: OnboardingWriter.options_map(),
          writer_server: GenServer.server(),
          config_write_opts: keyword()
        }

  @typep save_context :: %{
           config_path: String.t(),
           gui_settings_path: String.t(),
           draft: OnboardingWriter.options_map(),
           writer_server: GenServer.server(),
           config_write_opts: keyword(),
           snapshot: OnboardingWriter.snapshot(),
           gui_preflight: Writer.preflight_result(),
           keys: [OnboardingWriter.managed_key()]
         }

  @doc "Builds a scheduler request on the single bounded onboarding-save resource."
  @spec request(
          String.t(),
          String.t(),
          OnboardingWriter.options_map(),
          GenServer.server(),
          keyword()
        ) :: Request.t()
  def request(
        config_path,
        gui_settings_path,
        draft,
        writer_server \\ Writer,
        config_write_opts \\ []
      )
      when is_binary(config_path) and is_binary(gui_settings_path) and is_map(draft) and
             is_list(config_write_opts) do
    effect = %__MODULE__{
      config_path: config_path,
      gui_settings_path: gui_settings_path,
      draft: draft,
      writer_server: writer_server,
      config_write_opts: config_write_opts
    }

    Request.new(effect, @resource, Policy.fifo(0))
  end

  @impl true
  @spec run(t()) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  def run(%__MODULE__{
        config_path: config_path,
        gui_settings_path: gui_settings_path,
        draft: draft,
        writer_server: writer_server,
        config_write_opts: config_write_opts
      }) do
    keys = OnboardingWriter.managed_keys()

    with {:ok, config_target_info, snapshot} <- snapshot_config(config_path),
         {:ok, gui_target_info} <- inspect_gui_target(gui_settings_path),
         :ok <- reject_shared_target(config_target_info, gui_target_info, gui_settings_path),
         {:ok, gui_preflight} <- preflight_gui_settings(writer_server, keys, gui_settings_path) do
      ctx = %{
        config_path: config_path,
        gui_settings_path: gui_settings_path,
        draft: draft,
        writer_server: writer_server,
        config_write_opts: config_write_opts,
        snapshot: snapshot,
        gui_preflight: gui_preflight,
        keys: keys
      }

      commit_with_rollback(ctx)
    end
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(
        %EditorState{} = state,
        %Outcome{
          request: %Request{id: request_id, effect: %__MODULE__{}},
          value: {status, _payload}
        } = outcome
      )
      when status in [:completed, :failed, :canceled] do
    case EditorState.take_onboarding_save(state, request_id) do
      :stale ->
        {state, outcome}

      {:ok, saved_onb, next_state} ->
        applied = apply_save_outcome(next_state, saved_onb, request_id, outcome)
        resumed = BufferManagement.resume_application_quit_after_onboarding_save(applied, status)
        {resumed, outcome}
    end
  end

  def apply(state, %Outcome{} = outcome), do: {state, outcome}

  @spec apply_save_outcome(EditorState.t(), Onboarding.t(), reference(), Outcome.t()) ::
          EditorState.t()
  defp apply_save_outcome(
         state,
         saved_onb,
         request_id,
         %Outcome{
           request: %Request{effect: %__MODULE__{draft: draft}},
           value: {:completed, :committed}
         }
       ) do
    apply_committed_outcome(state, saved_onb, request_id, draft)
  end

  defp apply_save_outcome(
         state,
         saved_onb,
         request_id,
         %Outcome{value: {:failed, {:save_error, message}}}
       )
       when is_binary(message) do
    apply_failed_outcome(state, saved_onb, request_id, message)
  end

  defp apply_save_outcome(
         state,
         saved_onb,
         request_id,
         %Outcome{
           request: %Request{effect: %__MODULE__{config_path: config_path}},
           value: {:failed, reason}
         }
       ) do
    message = OnboardingWriter.format_error(config_path, reason)
    apply_failed_outcome(state, saved_onb, request_id, message)
  end

  defp apply_save_outcome(state, _saved_onb, request_id, %Outcome{value: {:canceled, _reason}}) do
    apply_canceled_outcome(state, request_id)
  end

  @spec apply_committed_outcome(
          EditorState.t(),
          Onboarding.t(),
          reference(),
          OnboardingWriter.options_map()
        ) :: EditorState.t()
  defp apply_committed_outcome(state, saved_onb, request_id, draft) do
    next_state = OnboardingCommands.apply_committed_draft(state, draft)

    case current_modal(next_state) do
      {:onboarding, %Onboarding{save_request_id: ^request_id} = live_onb} ->
        next_state
        |> ModalWorkflow.transition({:onboarding, Onboarding.clear_save_error(live_onb)})
        |> ModalWorkflow.close()

      _other ->
        NoticeWorkflow.publish(next_state, "Setup saved to #{saved_onb.config_path_display}")
    end
  end

  @spec apply_failed_outcome(EditorState.t(), Onboarding.t(), reference(), String.t()) ::
          EditorState.t()
  defp apply_failed_outcome(state, saved_onb, request_id, message) do
    case current_modal(state) do
      {:onboarding, %Onboarding{save_request_id: ^request_id} = live_onb} ->
        ModalWorkflow.transition(
          state,
          {:onboarding, Onboarding.finish_save_error(live_onb, message)}
        )

      :none ->
        reopened = Onboarding.finish_save_error(saved_onb, message)

        state
        |> NoticeWorkflow.publish_failure("Setup failed to save: #{message}")
        |> ModalWorkflow.open({:onboarding, reopened})

      _other ->
        NoticeWorkflow.publish_failure(state, "Setup failed to save: #{message}")
    end
  end

  @spec apply_canceled_outcome(EditorState.t(), reference()) :: EditorState.t()
  defp apply_canceled_outcome(state, request_id) do
    case current_modal(state) do
      {:onboarding, %Onboarding{save_request_id: ^request_id} = live_onb} ->
        ModalWorkflow.transition(state, {:onboarding, Onboarding.clear_saving(live_onb)})

      _other ->
        NoticeWorkflow.publish(state, "Setup save canceled")
    end
  end

  @spec current_modal(EditorState.t()) :: term()
  defp current_modal(%EditorState{shell_runtime: %Runtime{state: %ShellState{modal: modal}}}),
    do: modal

  defp current_modal(_state), do: :none

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {status, _payload}})
      when status in [:completed, :failed, :canceled],
      do: true

  def render?(%Outcome{}), do: false

  # ── Persistence steps ──────────────────────────────────────────────────────

  @spec preflight_gui_settings(
          GenServer.server(),
          [OnboardingWriter.managed_key()],
          String.t()
        ) :: {:ok, Writer.preflight_result()} | {:error, {:save_error, String.t()}}
  defp preflight_gui_settings(writer_server, keys, gui_settings_path) do
    case Writer.preflight_clear(writer_server, keys, gui_settings_path) do
      {:ok, preflight} ->
        {:ok, preflight}

      {:error, reason} ->
        {:error, {:save_error, OnboardingWriter.format_error(gui_settings_path, reason)}}
    end
  end

  @spec snapshot_config(String.t()) ::
          {:ok, Writer.target_info(), OnboardingWriter.snapshot()}
          | {:error, {:save_error, String.t()}}
  defp snapshot_config(config_path) do
    case OnboardingWriter.snapshot_with_target(config_path) do
      {:ok, target_info, snapshot} ->
        {:ok, target_info, snapshot}

      {:error, reason} ->
        {:error, {:save_error, OnboardingWriter.format_error(config_path, reason)}}
    end
  end

  @spec inspect_gui_target(String.t()) ::
          {:ok, Writer.target_info()} | {:error, {:save_error, String.t()}}
  defp inspect_gui_target(gui_settings_path) do
    case Writer.inspect_target(gui_settings_path) do
      {:ok, target_info} ->
        {:ok, target_info}

      {:error, reason} ->
        {:error, {:save_error, OnboardingWriter.format_error(gui_settings_path, reason)}}
    end
  end

  @spec reject_shared_target(Writer.target_info(), Writer.target_info(), String.t()) ::
          :ok | {:error, {:save_error, String.t()}}
  defp reject_shared_target(config_info, gui_info, gui_settings_path) do
    same_path? = config_info.target_path == gui_info.target_path

    same_inode? =
      config_info.exists? and gui_info.exists? and
        FileIdentity.from_stat(config_info.stat) == FileIdentity.from_stat(gui_info.stat)

    if same_path? or same_inode? do
      {:error,
       {:save_error, OnboardingWriter.format_error(gui_settings_path, :shared_config_target)}}
    else
      :ok
    end
  end

  @spec commit_with_rollback(save_context()) ::
          {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp commit_with_rollback(%{config_path: config_path, snapshot: snapshot} = ctx) do
    config_token = make_ref()

    write_opts =
      Keyword.merge(ctx.config_write_opts,
        path: config_path,
        mode: :managed,
        expected_snapshot: snapshot,
        commit_observer: {self(), config_token}
      )

    case OnboardingWriter.write_with_outcome(ctx.draft, write_opts) do
      {:ok, receipt} ->
        drain_commit_observer(config_token)
        clear_settings_or_rollback(ctx, receipt)

      {:error, {:write_outcome_unconfirmed, intended}} ->
        resolve_unconfirmed_config_write(config_token, :write_outcome_unconfirmed, ctx, intended)

      {:error, {:post_commit_stamp_error, stamp_reason, intended}} ->
        drain_commit_observer(config_token)
        reconcile_config_write(:committed, stamp_reason, ctx, intended)

      {:error, reason} ->
        drain_commit_observer(config_token)
        {:error, {:save_error, OnboardingWriter.format_error(config_path, reason)}}
    end
  end

  @spec resolve_unconfirmed_config_write(
          reference(),
          term(),
          save_context(),
          OnboardingWriter.intended_revision()
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp resolve_unconfirmed_config_write(config_token, reason, ctx, intended) do
    case take_commit_participant(config_token) do
      nil ->
        drain_commit_observer(config_token)
        reconcile_config_write(:worker_lost, reason, ctx, intended)

      worker ->
        status = await_participant_outcome(config_token, worker)
        drain_commit_observer(config_token)
        resolve_config_participant_status(status, reason, ctx, intended)
    end
  end

  @spec resolve_config_participant_status(
          :committed
          | :aborted
          | {:refused, term()}
          | {:unconfirmed, Writer.unconfirmed_outcome()},
          term(),
          save_context(),
          OnboardingWriter.intended_revision()
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp resolve_config_participant_status(:committed, reason, ctx, intended) do
    reconcile_config_write(:committed, reason, ctx, intended)
  end

  defp resolve_config_participant_status(:aborted, reason, ctx, _intended) do
    {:error, {:save_error, OnboardingWriter.format_error(ctx.config_path, reason)}}
  end

  defp resolve_config_participant_status({:refused, refusal_reason}, _reason, ctx, _intended) do
    {:error, {:save_error, OnboardingWriter.format_error(ctx.config_path, refusal_reason)}}
  end

  defp resolve_config_participant_status(
         {:unconfirmed, outcome_kind},
         reason,
         ctx,
         intended
       ) do
    reconcile_config_write(outcome_kind, reason, ctx, intended)
  end

  @spec reconcile_config_write(
          :committed | Writer.unconfirmed_outcome(),
          term(),
          save_context(),
          OnboardingWriter.intended_revision()
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp reconcile_config_write(outcome_kind, reason, ctx, intended) do
    case OnboardingWriter.verify_written_config(
           ctx.config_path,
           ctx.snapshot,
           intended,
           outcome_kind
         ) do
      {:committed, receipt} ->
        clear_settings_or_rollback(ctx, receipt)

      :not_committed ->
        {:error, {:save_error, OnboardingWriter.format_error(ctx.config_path, reason)}}

      :ambiguous ->
        {:error,
         {:save_error,
          OnboardingWriter.format_ambiguous_config_error(
            ctx.config_path,
            ctx.gui_settings_path,
            reason
          )}}
    end
  end

  @spec clear_settings_or_rollback(save_context(), OnboardingWriter.write_receipt() | nil) ::
          {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp clear_settings_or_rollback(
         %{
           writer_server: writer_server,
           gui_preflight: gui_preflight,
           keys: keys
         } = ctx,
         receipt
       ) do
    commit_token = make_ref()

    before_commit = fn ->
      case OnboardingWriter.verify_written_receipt(ctx.config_path, receipt) do
        :ok -> :ok
        {:error, pair_reason} -> {:error, {:config_pair_changed, pair_reason}}
      end
    end

    result =
      Writer.clear_options(
        writer_server,
        keys,
        expected_target: gui_preflight.target_info,
        expected_stamp: gui_preflight.expected_stamp,
        expected_content_hash: gui_preflight.expected_content_hash,
        before_commit: before_commit,
        commit_observer: {self(), commit_token}
      )

    case result do
      :ok ->
        clear_receipt = take_clear_receipt(commit_token)
        drain_commit_observer(commit_token)
        verify_committed_pair(ctx, receipt, clear_receipt)

      {:error, {:config_pair_changed, pair_reason}} ->
        drain_commit_observer(commit_token)
        restore_retargeted_config(ctx, receipt, pair_reason)

      {:error, {:writer_exited, _exit_reason} = reason} ->
        resolve_writer_exit(commit_token, reason, ctx, receipt)

      {:error, :write_outcome_unconfirmed} ->
        resolve_unconfirmed_clear(commit_token, :write_outcome_unconfirmed, ctx, receipt)

      {:error, :noproc} ->
        resolve_writer_exit(commit_token, :noproc, ctx, receipt)

      {:error, reason} ->
        drain_commit_observer(commit_token)
        rollback_config(ctx, receipt, reason)
    end
  end

  @spec take_clear_receipt(reference()) :: Writer.clear_receipt() | nil
  defp take_clear_receipt(commit_token) do
    receive do
      {:clear_receipt, ^commit_token, clear_receipt} when is_map(clear_receipt) -> clear_receipt
    after
      0 -> nil
    end
  end

  @spec resolve_writer_exit(
          reference(),
          term(),
          save_context(),
          OnboardingWriter.write_receipt() | nil
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp resolve_writer_exit(commit_token, reason, ctx, receipt) do
    case take_commit_participant(commit_token) do
      nil ->
        drain_commit_observer(commit_token)
        rollback_config(ctx, receipt, reason)

      worker ->
        status = await_participant_outcome(commit_token, worker)
        drain_commit_observer(commit_token)
        resolve_participant_status(status, reason, ctx, receipt)
    end
  end

  @spec resolve_unconfirmed_clear(
          reference(),
          term(),
          save_context(),
          OnboardingWriter.write_receipt() | nil
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp resolve_unconfirmed_clear(commit_token, reason, ctx, receipt) do
    case take_commit_participant(commit_token) do
      nil ->
        drain_commit_observer(commit_token)
        reconcile_unconfirmed_clear(:worker_lost, reason, ctx, receipt)

      worker ->
        status = await_participant_outcome(commit_token, worker)
        drain_commit_observer(commit_token)
        resolve_participant_status(status, reason, ctx, receipt)
    end
  end

  @spec take_commit_participant(reference()) :: pid() | nil
  defp take_commit_participant(commit_token) do
    receive do
      {:native_save_participant, ^commit_token, worker} when is_pid(worker) -> worker
    after
      0 -> nil
    end
  end

  @spec await_participant_outcome(reference(), pid()) ::
          :committed
          | :aborted
          | {:refused, term()}
          | {:unconfirmed, Writer.unconfirmed_outcome()}
  defp await_participant_outcome(commit_token, worker) do
    ref = Process.monitor(worker)

    status =
      receive do
        {:native_save_outcome, ^commit_token, outcome_status} ->
          outcome_status

        {:DOWN, ^ref, :process, ^worker, _reason} ->
          {:unconfirmed, :worker_lost}
      end

    Process.demonitor(ref, [:flush])
    status
  end

  @spec drain_commit_observer(reference()) :: :ok
  defp drain_commit_observer(commit_token) do
    receive do
      {:native_save_participant, ^commit_token, _worker} -> drain_commit_observer(commit_token)
      {:native_save_outcome, ^commit_token, _status} -> drain_commit_observer(commit_token)
      {:clear_receipt, ^commit_token, _receipt} -> drain_commit_observer(commit_token)
    after
      0 -> :ok
    end
  end

  @spec resolve_participant_status(
          :committed
          | :aborted
          | {:refused, term()}
          | {:unconfirmed, Writer.unconfirmed_outcome()},
          term(),
          save_context(),
          OnboardingWriter.write_receipt() | nil
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp resolve_participant_status(:committed, reason, ctx, receipt) do
    reconcile_unconfirmed_clear(:committed, reason, ctx, receipt)
  end

  defp resolve_participant_status(:aborted, reason, ctx, receipt) do
    rollback_config(ctx, receipt, reason)
  end

  defp resolve_participant_status(
         {:refused, {:config_pair_changed, pair_reason}},
         _reason,
         ctx,
         receipt
       ) do
    restore_retargeted_config(ctx, receipt, pair_reason)
  end

  defp resolve_participant_status({:refused, refusal_reason}, _reason, ctx, receipt) do
    rollback_config(ctx, receipt, refusal_reason)
  end

  defp resolve_participant_status({:unconfirmed, outcome_kind}, reason, ctx, receipt) do
    reconcile_unconfirmed_clear(outcome_kind, reason, ctx, receipt)
  end

  @spec reconcile_unconfirmed_clear(
          :committed | Writer.unconfirmed_outcome(),
          term(),
          save_context(),
          OnboardingWriter.write_receipt() | nil
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp reconcile_unconfirmed_clear(outcome_kind, reason, ctx, receipt) do
    case Writer.verify_cleared_overlay_with_receipt(
           ctx.gui_settings_path,
           ctx.gui_preflight,
           outcome_kind
         ) do
      {:committed, clear_receipt} ->
        Writer.reconcile_cleared_options(ctx.writer_server, ctx.keys, ctx.gui_preflight)
        verify_committed_pair(ctx, receipt, clear_receipt)

      :not_committed ->
        rollback_config(ctx, receipt, reason)

      :ambiguous ->
        if outcome_kind == :committed and
             OnboardingWriter.verify_written_receipt(ctx.config_path, receipt) == :ok do
          rollback_config(ctx, receipt, :write_target_changed)
        else
          {:error,
           {:save_error,
            OnboardingWriter.format_ambiguous_settings_error(
              ctx.config_path,
              ctx.gui_settings_path,
              reason
            )}}
        end
    end
  end

  @spec verify_committed_pair(
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          Writer.clear_receipt() | nil
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp verify_committed_pair(ctx, receipt, clear_receipt) do
    config_status = OnboardingWriter.verify_written_receipt(ctx.config_path, receipt)

    gui_status =
      Writer.verify_clear_receipt(ctx.gui_settings_path, clear_receipt, ctx.gui_preflight)

    case {config_status, gui_status} do
      {:ok, :ok} ->
        {:ok, :committed}

      {{:error, pair_reason}, :ok} ->
        restore_overlay_after_config_divergence(ctx, clear_receipt, pair_reason)

      {:ok, {:error, gui_reason}} ->
        rollback_config(ctx, receipt, gui_reason)

      {{:error, pair_reason}, {:error, _gui_reason}} ->
        {:error,
         {:save_error,
          OnboardingWriter.format_pair_mismatch_error(
            ctx.config_path,
            ctx.gui_settings_path,
            pair_reason
          )}}
    end
  end

  @spec restore_overlay_after_config_divergence(
          save_context(),
          Writer.clear_receipt() | nil,
          term()
        ) :: {:error, {:save_error, String.t()}}
  defp restore_overlay_after_config_divergence(ctx, nil, pair_reason) do
    {:error,
     {:save_error,
      OnboardingWriter.format_pair_mismatch_error(
        ctx.config_path,
        ctx.gui_settings_path,
        pair_reason
      )}}
  end

  defp restore_overlay_after_config_divergence(ctx, clear_receipt, pair_reason) do
    restore_token = make_ref()

    restore_result =
      Writer.restore_cleared_overlay(
        ctx.writer_server,
        clear_receipt,
        commit_observer: {self(), restore_token}
      )

    outcome = reconcile_overlay_restore_result(restore_result, restore_token, ctx, clear_receipt)

    Minga.Log.warning(
      :config,
      "Setup cleared #{ctx.gui_settings_path} but #{ctx.config_path} could not be verified (#{inspect(pair_reason)}); gui_settings restore: #{inspect(outcome)}"
    )

    message =
      if outcome == :ok do
        OnboardingWriter.format_pair_restored_error(
          ctx.config_path,
          ctx.gui_settings_path,
          pair_reason
        )
      else
        OnboardingWriter.format_pair_mismatch_error(
          ctx.config_path,
          ctx.gui_settings_path,
          pair_reason
        )
      end

    {:error, {:save_error, message}}
  end

  @spec reconcile_overlay_restore_result(
          :ok | {:error, term()},
          reference(),
          save_context(),
          Writer.clear_receipt()
        ) :: :ok | :not_restored | :ambiguous | {:error, term()}
  defp reconcile_overlay_restore_result(:ok, restore_token, _ctx, _clear_receipt) do
    drain_commit_observer(restore_token)
    :ok
  end

  defp reconcile_overlay_restore_result(
         {:error, reason},
         restore_token,
         ctx,
         clear_receipt
       )
       when reason in [:write_outcome_unconfirmed, :writer_exited] do
    status =
      case take_commit_participant(restore_token) do
        nil -> {:unconfirmed, :worker_lost}
        worker -> await_participant_outcome(restore_token, worker)
      end

    drain_commit_observer(restore_token)

    case resolve_overlay_restore_participant(status, ctx, clear_receipt) do
      :restored ->
        Writer.sync_restored_overlay(ctx.writer_server, clear_receipt)
        :ok

      other ->
        other
    end
  end

  defp reconcile_overlay_restore_result(
         {:error, _reason} = error,
         restore_token,
         _ctx,
         _clear_receipt
       ) do
    drain_commit_observer(restore_token)
    error
  end

  @spec resolve_overlay_restore_participant(
          :committed
          | :aborted
          | {:refused, term()}
          | {:unconfirmed, Writer.unconfirmed_outcome()},
          save_context(),
          Writer.clear_receipt()
        ) :: :restored | :not_restored | :ambiguous
  defp resolve_overlay_restore_participant(:committed, ctx, clear_receipt) do
    Writer.verify_restored_overlay(ctx.gui_settings_path, clear_receipt, :committed)
  end

  defp resolve_overlay_restore_participant(:aborted, ctx, clear_receipt) do
    Writer.verify_restored_overlay(ctx.gui_settings_path, clear_receipt, :noproc)
  end

  defp resolve_overlay_restore_participant({:refused, _reason}, ctx, clear_receipt) do
    Writer.verify_restored_overlay(ctx.gui_settings_path, clear_receipt, :noproc)
  end

  defp resolve_overlay_restore_participant({:unconfirmed, outcome_kind}, ctx, clear_receipt) do
    Writer.verify_restored_overlay(ctx.gui_settings_path, clear_receipt, outcome_kind)
  end

  @spec restore_retargeted_config(
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          term()
        ) :: {:error, {:save_error, String.t()}}
  defp restore_retargeted_config(ctx, nil, pair_reason) do
    {:error,
     {:save_error,
      OnboardingWriter.format_ambiguous_config_error(
        ctx.config_path,
        ctx.gui_settings_path,
        pair_reason
      )}}
  end

  defp restore_retargeted_config(ctx, receipt, pair_reason) do
    {target_path, target_snapshot, target_receipt} =
      OnboardingWriter.original_target_rollback_spec(ctx.snapshot, receipt)

    rollback_token = make_ref()

    restore_opts =
      ctx.config_write_opts
      |> Keyword.take([:restore_fn])
      |> Keyword.merge(
        expected_receipt: target_receipt,
        commit_observer: {self(), rollback_token}
      )

    case OnboardingWriter.restore(target_path, target_snapshot, restore_opts) do
      :ok ->
        drain_commit_observer(rollback_token)

        {:error,
         {:save_error,
          OnboardingWriter.format_retargeted_config_restored_error(
            ctx.config_path,
            target_path,
            ctx.gui_settings_path,
            pair_reason
          )}}

      {:error, :write_outcome_unconfirmed} ->
        status =
          case take_commit_participant(rollback_token) do
            nil -> {:unconfirmed, :worker_lost}
            worker -> await_participant_outcome(rollback_token, worker)
          end

        drain_commit_observer(rollback_token)

        resolve_retargeted_rollback(
          status,
          ctx,
          target_path,
          target_snapshot,
          target_receipt,
          pair_reason
        )

      {:error, rollback_reason} ->
        drain_commit_observer(rollback_token)

        verify_stopped_retargeted_rollback(
          ctx,
          target_path,
          target_snapshot,
          target_receipt,
          rollback_reason,
          pair_reason
        )
    end
  end

  @spec resolve_retargeted_rollback(
          :committed
          | :aborted
          | {:refused, term()}
          | {:unconfirmed, Writer.unconfirmed_outcome()},
          save_context(),
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil,
          term()
        ) :: {:error, {:save_error, String.t()}}
  defp resolve_retargeted_rollback(
         :committed,
         ctx,
         target_path,
         target_snapshot,
         target_receipt,
         pair_reason
       ) do
    reconcile_retargeted_rollback(
      :committed,
      ctx,
      target_path,
      target_snapshot,
      target_receipt,
      :write_outcome_unconfirmed,
      pair_reason
    )
  end

  defp resolve_retargeted_rollback(
         :aborted,
         ctx,
         target_path,
         target_snapshot,
         target_receipt,
         pair_reason
       ) do
    verify_stopped_retargeted_rollback(
      ctx,
      target_path,
      target_snapshot,
      target_receipt,
      :write_outcome_unconfirmed,
      pair_reason
    )
  end

  defp resolve_retargeted_rollback(
         {:refused, refusal_reason},
         ctx,
         target_path,
         target_snapshot,
         target_receipt,
         pair_reason
       ) do
    verify_stopped_retargeted_rollback(
      ctx,
      target_path,
      target_snapshot,
      target_receipt,
      refusal_reason,
      pair_reason
    )
  end

  defp resolve_retargeted_rollback(
         {:unconfirmed, outcome_kind},
         ctx,
         target_path,
         target_snapshot,
         target_receipt,
         pair_reason
       ) do
    reconcile_retargeted_rollback(
      outcome_kind,
      ctx,
      target_path,
      target_snapshot,
      target_receipt,
      :write_outcome_unconfirmed,
      pair_reason
    )
  end

  @spec verify_stopped_retargeted_rollback(
          save_context(),
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil,
          term(),
          term()
        ) :: {:error, {:save_error, String.t()}}
  defp verify_stopped_retargeted_rollback(
         ctx,
         target_path,
         target_snapshot,
         target_receipt,
         rollback_reason,
         pair_reason
       ) do
    reconcile_retargeted_rollback(
      :noproc,
      ctx,
      target_path,
      target_snapshot,
      target_receipt,
      rollback_reason,
      pair_reason
    )
  end

  @spec reconcile_retargeted_rollback(
          :committed | Writer.unconfirmed_outcome(),
          save_context(),
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil,
          term(),
          term()
        ) :: {:error, {:save_error, String.t()}}
  defp reconcile_retargeted_rollback(
         outcome_kind,
         ctx,
         target_path,
         target_snapshot,
         target_receipt,
         rollback_reason,
         pair_reason
       ) do
    case OnboardingWriter.verify_restored_config(
           target_path,
           target_snapshot,
           target_receipt,
           outcome_kind
         ) do
      :restored ->
        {:error,
         {:save_error,
          OnboardingWriter.format_retargeted_config_restored_error(
            ctx.config_path,
            target_path,
            ctx.gui_settings_path,
            pair_reason
          )}}

      :not_restored ->
        {:error,
         {:save_error,
          OnboardingWriter.format_retargeted_config_unrestored_error(
            ctx.config_path,
            target_path,
            target_snapshot,
            rollback_reason,
            ctx.gui_settings_path,
            pair_reason,
            :not_restored
          )}}

      :ambiguous ->
        {:error,
         {:save_error,
          OnboardingWriter.format_retargeted_config_unrestored_error(
            ctx.config_path,
            target_path,
            target_snapshot,
            rollback_reason,
            ctx.gui_settings_path,
            pair_reason,
            :ambiguous
          )}}
    end
  end

  @spec rollback_config(save_context(), OnboardingWriter.write_receipt() | nil, term()) ::
          {:error, {:save_error, String.t()}}
  defp rollback_config(
         %{config_path: config_path, snapshot: snapshot, gui_settings_path: gui_settings_path} =
           ctx,
         receipt,
         clear_reason
       ) do
    rollback_token = make_ref()

    restore_opts =
      ctx.config_write_opts
      |> Keyword.take([:restore_fn])
      |> Keyword.merge(expected_receipt: receipt, commit_observer: {self(), rollback_token})

    case OnboardingWriter.restore(config_path, snapshot, restore_opts) do
      :ok ->
        drain_commit_observer(rollback_token)
        {:error, {:save_error, OnboardingWriter.format_error(gui_settings_path, clear_reason)}}

      {:error, :write_outcome_unconfirmed} ->
        resolve_unconfirmed_rollback(rollback_token, ctx, receipt, clear_reason)

      {:error, rollback_reason} ->
        drain_commit_observer(rollback_token)
        verify_stopped_rollback(ctx, receipt, rollback_reason, clear_reason)
    end
  end

  @spec resolve_unconfirmed_rollback(
          reference(),
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          term()
        ) :: {:error, {:save_error, String.t()}}
  defp resolve_unconfirmed_rollback(rollback_token, ctx, receipt, clear_reason) do
    status =
      case take_commit_participant(rollback_token) do
        nil -> {:unconfirmed, :worker_lost}
        worker -> await_participant_outcome(rollback_token, worker)
      end

    drain_commit_observer(rollback_token)
    resolve_rollback_participant_status(status, ctx, receipt, clear_reason)
  end

  @spec resolve_rollback_participant_status(
          :committed
          | :aborted
          | {:refused, term()}
          | {:unconfirmed, Writer.unconfirmed_outcome()},
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          term()
        ) :: {:error, {:save_error, String.t()}}
  defp resolve_rollback_participant_status(:committed, ctx, receipt, clear_reason) do
    reconcile_unconfirmed_rollback(:committed, ctx, receipt, clear_reason)
  end

  defp resolve_rollback_participant_status(:aborted, ctx, receipt, clear_reason) do
    verify_stopped_rollback(ctx, receipt, :write_outcome_unconfirmed, clear_reason)
  end

  defp resolve_rollback_participant_status(
         {:refused, refusal_reason},
         ctx,
         receipt,
         clear_reason
       ) do
    verify_stopped_rollback(ctx, receipt, refusal_reason, clear_reason)
  end

  defp resolve_rollback_participant_status(
         {:unconfirmed, outcome_kind},
         ctx,
         receipt,
         clear_reason
       ) do
    reconcile_unconfirmed_rollback(outcome_kind, ctx, receipt, clear_reason)
  end

  @spec reconcile_unconfirmed_rollback(
          :committed | Writer.unconfirmed_outcome(),
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          term()
        ) :: {:error, {:save_error, String.t()}}
  defp reconcile_unconfirmed_rollback(outcome_kind, ctx, receipt, clear_reason) do
    case OnboardingWriter.verify_restored_config(
           ctx.config_path,
           ctx.snapshot,
           receipt,
           outcome_kind
         ) do
      :restored ->
        {:error,
         {:save_error, OnboardingWriter.format_error(ctx.gui_settings_path, clear_reason)}}

      :not_restored ->
        report_rollback_failure(ctx, :write_outcome_unconfirmed, clear_reason)

      :ambiguous ->
        Minga.Log.warning(
          :config,
          "Rollback status of #{ctx.config_path} could not be confirmed after gui_settings clear failure"
        )

        {:error,
         {:save_error,
          OnboardingWriter.format_unconfirmed_rollback_error(
            ctx.config_path,
            ctx.snapshot,
            ctx.gui_settings_path,
            clear_reason
          )}}
    end
  end

  @spec verify_stopped_rollback(
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          term(),
          term()
        ) :: {:error, {:save_error, String.t()}}
  defp verify_stopped_rollback(ctx, receipt, rollback_reason, clear_reason) do
    case OnboardingWriter.verify_restored_config(ctx.config_path, ctx.snapshot, receipt, :noproc) do
      :restored ->
        {:error,
         {:save_error, OnboardingWriter.format_error(ctx.gui_settings_path, clear_reason)}}

      :not_restored ->
        report_rollback_failure(ctx, rollback_reason, clear_reason)

      :ambiguous when rollback_reason in [:rollback_conflict, :write_target_changed] ->
        report_rollback_failure(ctx, rollback_reason, clear_reason)

      :ambiguous ->
        report_ambiguous_stopped_rollback(ctx, rollback_reason, clear_reason)
    end
  end

  @spec report_ambiguous_stopped_rollback(save_context(), term(), term()) ::
          {:error, {:save_error, String.t()}}
  defp report_ambiguous_stopped_rollback(
         %{config_path: config_path, snapshot: snapshot, gui_settings_path: gui_settings_path},
         rollback_reason,
         clear_reason
       ) do
    Minga.Log.warning(
      :config,
      "Rollback of #{config_path} stopped (#{inspect(rollback_reason)}) without verifying contents after gui_settings clear failure"
    )

    {:error,
     {:save_error,
      OnboardingWriter.format_ambiguous_rollback_error(
        config_path,
        snapshot,
        rollback_reason,
        gui_settings_path,
        clear_reason
      )}}
  end

  @spec report_rollback_failure(save_context(), term(), term()) ::
          {:error, {:save_error, String.t()}}
  defp report_rollback_failure(
         %{config_path: config_path, snapshot: snapshot, gui_settings_path: gui_settings_path},
         rollback_reason,
         clear_reason
       ) do
    Minga.Log.warning(
      :config,
      "Failed to roll back #{config_path} after gui_settings clear failure: #{inspect(rollback_reason)}"
    )

    {:error,
     {:save_error,
      OnboardingWriter.format_rollback_error(
        config_path,
        snapshot,
        rollback_reason,
        gui_settings_path,
        clear_reason
      )}}
  end
end
