defmodule MingaEditor.Effects.OnboardingSave do
  @moduledoc """
  Generation-owned typed effect for coordinated onboarding persistence (`config.exs` + `gui_settings.exs`).

  Runs off the Editor GenServer on a single bounded `Policy.fifo(0)` resource so slow disk I/O or `Writer` waits never freeze input or rendering and duplicate Finish actions are rejected while one save is running. Before deciding whether to roll back `config.exs` after an ambiguous settings-writer exit, verifies whether `gui_settings.exs` actually committed on disk.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Config.OnboardingWriter
  alias Minga.Config.Writer
  alias Minga.Core.FileIdentity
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

    with {:ok, gui_preflight} <- preflight_gui_settings(writer_server, keys, gui_settings_path),
         {:ok, config_target_info, snapshot} <- snapshot_config(config_path),
         :ok <-
           reject_shared_target(config_target_info, gui_preflight.target_info, gui_settings_path) do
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
        {apply_save_outcome(next_state, saved_onb, request_id, outcome), outcome}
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
           config_path: config_path,
           snapshot: snapshot,
           writer_server: writer_server,
           gui_settings_path: gui_settings_path,
           gui_preflight: gui_preflight,
           keys: keys
         },
         receipt
       ) do
    commit_token = make_ref()

    result =
      Writer.clear_options(
        writer_server,
        keys,
        expected_target: gui_preflight.target_info,
        expected_stamp: gui_preflight.expected_stamp,
        expected_content_hash: gui_preflight.expected_content_hash,
        commit_observer: {self(), commit_token}
      )

    case result do
      :ok ->
        drain_commit_observer(commit_token)
        {:ok, :committed}

      {:error, {:writer_exited, _exit_reason} = reason} ->
        resolve_writer_exit(
          commit_token,
          reason,
          config_path,
          snapshot,
          receipt,
          gui_settings_path,
          gui_preflight
        )

      {:error, :write_outcome_unconfirmed} ->
        resolve_unconfirmed_clear(
          commit_token,
          :write_outcome_unconfirmed,
          config_path,
          snapshot,
          receipt,
          gui_settings_path,
          gui_preflight
        )

      {:error, :noproc} ->
        drain_commit_observer(commit_token)

        reconcile_unconfirmed_clear(
          :noproc,
          :noproc,
          config_path,
          snapshot,
          receipt,
          gui_settings_path,
          gui_preflight
        )

      {:error, reason} ->
        drain_commit_observer(commit_token)
        rollback_config(config_path, snapshot, receipt, gui_settings_path, reason)
    end
  end

  @spec resolve_writer_exit(
          reference(),
          term(),
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil,
          String.t(),
          Writer.preflight_result()
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp resolve_writer_exit(
         commit_token,
         reason,
         config_path,
         snapshot,
         receipt,
         gui_settings_path,
         gui_preflight
       ) do
    case take_commit_participant(commit_token) do
      nil ->
        drain_commit_observer(commit_token)
        rollback_config(config_path, snapshot, receipt, gui_settings_path, reason)

      worker ->
        status = await_participant_outcome(commit_token, worker)
        drain_commit_observer(commit_token)

        resolve_participant_status(
          status,
          reason,
          config_path,
          snapshot,
          receipt,
          gui_settings_path,
          gui_preflight
        )
    end
  end

  @spec resolve_unconfirmed_clear(
          reference(),
          term(),
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil,
          String.t(),
          Writer.preflight_result()
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp resolve_unconfirmed_clear(
         commit_token,
         reason,
         config_path,
         snapshot,
         receipt,
         gui_settings_path,
         gui_preflight
       ) do
    case take_commit_participant(commit_token) do
      nil ->
        drain_commit_observer(commit_token)

        reconcile_unconfirmed_clear(
          :worker_lost,
          reason,
          config_path,
          snapshot,
          receipt,
          gui_settings_path,
          gui_preflight
        )

      worker ->
        status = await_participant_outcome(commit_token, worker)
        drain_commit_observer(commit_token)

        resolve_participant_status(
          status,
          reason,
          config_path,
          snapshot,
          receipt,
          gui_settings_path,
          gui_preflight
        )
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
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil,
          String.t(),
          Writer.preflight_result()
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp resolve_participant_status(
         :committed,
         _reason,
         _config_path,
         _snapshot,
         _receipt,
         _gui_settings_path,
         _gui_preflight
       ),
       do: {:ok, :committed}

  defp resolve_participant_status(
         :aborted,
         reason,
         config_path,
         snapshot,
         receipt,
         gui_settings_path,
         _gui_preflight
       ) do
    rollback_config(config_path, snapshot, receipt, gui_settings_path, reason)
  end

  defp resolve_participant_status(
         {:refused, refusal_reason},
         _reason,
         config_path,
         snapshot,
         receipt,
         gui_settings_path,
         _gui_preflight
       ) do
    rollback_config(config_path, snapshot, receipt, gui_settings_path, refusal_reason)
  end

  defp resolve_participant_status(
         {:unconfirmed, outcome_kind},
         reason,
         config_path,
         snapshot,
         receipt,
         gui_settings_path,
         gui_preflight
       ) do
    reconcile_unconfirmed_clear(
      outcome_kind,
      reason,
      config_path,
      snapshot,
      receipt,
      gui_settings_path,
      gui_preflight
    )
  end

  @spec reconcile_unconfirmed_clear(
          Writer.unconfirmed_outcome(),
          term(),
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil,
          String.t(),
          Writer.preflight_result()
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp reconcile_unconfirmed_clear(
         outcome_kind,
         reason,
         config_path,
         snapshot,
         receipt,
         gui_settings_path,
         gui_preflight
       ) do
    case Writer.verify_cleared_overlay(gui_settings_path, gui_preflight, outcome_kind) do
      :committed ->
        {:ok, :committed}

      :not_committed ->
        rollback_config(config_path, snapshot, receipt, gui_settings_path, reason)

      :ambiguous ->
        {:error,
         {:save_error,
          OnboardingWriter.format_ambiguous_settings_error(
            config_path,
            gui_settings_path,
            reason
          )}}
    end
  end

  @spec rollback_config(
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil,
          String.t(),
          term()
        ) :: {:error, {:save_error, String.t()}}
  defp rollback_config(config_path, snapshot, receipt, gui_settings_path, clear_reason) do
    case OnboardingWriter.restore(config_path, snapshot, expected_receipt: receipt) do
      :ok ->
        {:error, {:save_error, OnboardingWriter.format_error(gui_settings_path, clear_reason)}}

      {:error, rollback_reason} ->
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
end
