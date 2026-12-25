defmodule MingaEditor.Effects.OnboardingSave do
  @moduledoc """
  Generation-owned typed effect for coordinated onboarding persistence (`config.exs` + `gui_settings.exs`).

  Runs off the Editor GenServer on a single bounded `Policy.fifo(0)` resource so slow disk I/O or `Writer` waits never freeze input or rendering and duplicate Finish actions are rejected while one save is running. Before deciding whether to roll back `config.exs` after an ambiguous settings-writer exit, verifies whether `gui_settings.exs` actually committed on disk.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Config.OnboardingWriter
  alias Minga.Config.Writer
  alias Minga.Config.WriterHistory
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
  defstruct [
    :config_path,
    :gui_settings_path,
    :draft,
    :writer_server,
    :started_seq,
    config_write_opts: [],
    changes: nil,
    overlay_keys: nil
  ]

  @type t :: %__MODULE__{
          config_path: String.t(),
          gui_settings_path: String.t(),
          draft: OnboardingWriter.options_map(),
          writer_server: GenServer.server(),
          started_seq: integer() | nil,
          config_write_opts: keyword(),
          changes: OnboardingWriter.managed_changes() | nil,
          overlay_keys: [OnboardingWriter.managed_option_key()] | nil
        }

  @typep save_context :: %{
           config_path: String.t(),
           gui_settings_path: String.t(),
           draft: OnboardingWriter.options_map(),
           writer_server: GenServer.server(),
           started_seq: integer() | nil,
           config_write_opts: keyword(),
           snapshot: OnboardingWriter.snapshot(),
           gui_preflight: Writer.preflight_result(),
           keys: [OnboardingWriter.managed_option_key()]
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
      started_seq: System.unique_integer([:monotonic, :positive]),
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
        started_seq: started_seq,
        config_write_opts: config_write_opts,
        changes: changes,
        overlay_keys: overlay_keys
      }) do
    keys = overlay_keys || OnboardingWriter.managed_keys()
    preflight_opts = if is_integer(started_seq), do: [started_seq: started_seq], else: []

    effective_write_opts =
      if is_map(changes),
        do: Keyword.put(config_write_opts, :changes, changes),
        else: config_write_opts

    with {:ok, config_target_info, snapshot} <- snapshot_config(config_path),
         :ok <- reject_shared_target_early(config_target_info, gui_settings_path),
         {:ok, gui_preflight} <-
           preflight_gui_settings(writer_server, keys, gui_settings_path, preflight_opts),
         :ok <-
           reject_shared_target(config_target_info, gui_preflight.target_info, gui_settings_path) do
      ctx = %{
        config_path: config_path,
        gui_settings_path: gui_settings_path,
        draft: draft,
        writer_server: writer_server,
        started_seq: started_seq,
        config_write_opts: effective_write_opts,
        snapshot: snapshot,
        gui_preflight: gui_preflight,
        keys: keys
      }

      commit_with_rollback(ctx)
    end
  end

  @doc "Runs `run/1` and returns the SHA-256 digest of the exact committed `config.exs` bytes plus the `Writer` clear receipt for targeted rollback."
  @spec run_with_digest(t()) ::
          {:ok, %{config_digest: binary(), clear_receipt: Writer.clear_receipt() | nil}}
          | {:error, {:save_error, String.t()}}
  def run_with_digest(%__MODULE__{} = effect) do
    previous = Process.put(:minga_onboarding_save_digest, :pending)

    try do
      case run(effect) do
        {:ok, :committed} ->
          {digest, clear_receipt} =
            case Process.get(:minga_onboarding_save_digest) do
              {:committed, hash, receipt} when is_binary(hash) ->
                {hash, receipt}

              {:committed, _missing, receipt} ->
                {read_digest_fallback(effect.config_path), receipt}

              _missing ->
                {read_digest_fallback(effect.config_path), nil}
            end

          {:ok, %{config_digest: digest, clear_receipt: clear_receipt}}

        {:error, _reason} = error ->
          error
      end
    after
      if is_nil(previous) do
        Process.delete(:minga_onboarding_save_digest)
      else
        Process.put(:minga_onboarding_save_digest, previous)
      end
    end
  end

  @spec read_digest_fallback(String.t()) :: binary()
  defp read_digest_fallback(path) do
    case File.read(path) do
      {:ok, bytes} -> :crypto.hash(:sha256, bytes)
      {:error, _reason} -> <<>>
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
           request: %Request{effect: %__MODULE__{draft: draft, started_seq: started_seq}},
           value: {:completed, :committed}
         }
       ) do
    apply_committed_outcome(state, saved_onb, request_id, draft, started_seq)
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
          OnboardingWriter.options_map(),
          integer() | nil
        ) :: EditorState.t()
  defp apply_committed_outcome(state, saved_onb, request_id, draft, started_seq) do
    next_state = OnboardingCommands.apply_committed_draft(state, draft, started_seq)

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
          [OnboardingWriter.managed_option_key()],
          String.t(),
          keyword()
        ) :: {:ok, Writer.preflight_result()} | {:error, {:save_error, String.t()}}
  defp preflight_gui_settings(writer_server, keys, gui_settings_path, opts) do
    case Writer.preflight_clear(writer_server, keys, gui_settings_path, opts) do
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

  @spec reject_shared_target_early(Writer.target_info(), String.t()) ::
          :ok | {:error, {:save_error, String.t()}}
  defp reject_shared_target_early(config_info, gui_settings_path) do
    case Writer.resolve_target_location(gui_settings_path) do
      {:ok, gui_loc} -> reject_shared_target(config_info, gui_loc, gui_settings_path)
      {:error, _reason} -> :ok
    end
  end

  @spec reject_shared_target(Writer.target_info(), Writer.target_info(), String.t()) ::
          :ok | {:error, {:save_error, String.t()}}
  defp reject_shared_target(config_info, gui_info, gui_settings_path) do
    if Writer.targets_match?(config_info, gui_info) do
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
        staged_identity = take_staged_identity(config_token)
        drain_commit_observer(config_token)
        clear_settings_or_rollback(ctx, attach_receipt_staged_identity(receipt, staged_identity))

      {:error, {:write_outcome_unconfirmed, intended}} ->
        resolve_unconfirmed_config_write(config_token, :write_outcome_unconfirmed, ctx, intended)

      {:error, {:post_commit_stamp_error, stamp_reason, intended}} ->
        staged_identity = take_staged_identity(config_token)
        drain_commit_observer(config_token)

        reconcile_config_write(
          :committed,
          stamp_reason,
          ctx,
          attach_config_staged_identity(intended, staged_identity)
        )

      {:error, reason} ->
        drain_commit_observer(config_token)
        fail_before_clear(ctx, reason)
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
        staged_identity = take_staged_identity(config_token)
        drain_commit_observer(config_token)

        reconcile_config_write(
          :worker_lost,
          reason,
          ctx,
          attach_config_staged_identity(intended, staged_identity)
        )

      worker ->
        status = await_participant_outcome(config_token, worker)
        staged_identity = take_staged_identity(config_token)
        drain_commit_observer(config_token)

        resolve_config_participant_status(
          status,
          reason,
          ctx,
          attach_config_staged_identity(intended, staged_identity)
        )
    end
  end

  @spec attach_receipt_staged_identity(
          OnboardingWriter.write_receipt() | nil,
          :missing | {:known, FileIdentity.t()}
        ) :: OnboardingWriter.write_receipt() | nil
  defp attach_receipt_staged_identity(nil, _staged_identity), do: nil

  defp attach_receipt_staged_identity(%{staged_identity: nil} = receipt, {:known, identity}) do
    %{receipt | staged_identity: identity}
  end

  defp attach_receipt_staged_identity(receipt, _staged_identity), do: receipt

  @spec attach_config_staged_identity(
          OnboardingWriter.intended_revision(),
          :missing | {:known, FileIdentity.t()}
        ) :: OnboardingWriter.intended_revision()
  defp attach_config_staged_identity(%{staged_identity: nil} = intended, {:known, identity}) do
    %{intended | staged_identity: identity}
  end

  defp attach_config_staged_identity(intended, _staged_identity), do: intended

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
    fail_before_clear(ctx, reason)
  end

  defp resolve_config_participant_status({:refused, refusal_reason}, _reason, ctx, _intended) do
    fail_before_clear(ctx, refusal_reason)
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
        fail_before_clear(ctx, reason)

      :ambiguous ->
        reconcile_ambiguous_config_write(reason, ctx, intended)
    end
  end

  @spec fail_before_clear(save_context(), term()) :: {:error, {:save_error, String.t()}}
  defp fail_before_clear(ctx, reason) do
    captured_edits = preflight_edits_snapshot(ctx.gui_preflight)
    edits_recovery = recover_uncommitted_clear_edits(ctx, nil, captured_edits)

    {:error, {:save_error, OnboardingWriter.format_error(ctx.config_path, reason)}}
    |> maybe_append_lost_edits_note(ctx.gui_settings_path, edits_recovery)
  end

  @spec reconcile_ambiguous_config_write(
          term(),
          save_context(),
          OnboardingWriter.intended_revision()
        ) :: {:error, {:save_error, String.t()}}
  defp reconcile_ambiguous_config_write(reason, ctx, intended) do
    case OnboardingWriter.verify_committed_config_target(ctx.snapshot, intended) do
      {:ok, target_receipt} ->
        restore_retargeted_config(ctx, target_receipt, :write_target_changed)

      :error ->
        {:error,
         {:save_error,
          OnboardingWriter.format_ambiguous_config_error(
            ctx.config_path,
            ctx.gui_settings_path,
            reason,
            intended.target_path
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

    clear_opts =
      [
        blocked_config_paths: blocked_config_paths(ctx, receipt),
        expected_target: gui_preflight.target_info,
        expected_stamp: gui_preflight.expected_stamp,
        expected_content_hash: gui_preflight.expected_content_hash,
        before_commit: before_commit,
        commit_observer: {self(), commit_token}
      ]
      |> maybe_put_opt(:expected_writer_instance, Map.get(gui_preflight, :writer_instance))
      |> maybe_put_opt(:started_seq, ctx.started_seq)

    result = Writer.clear_options(writer_server, keys, clear_opts)

    case result do
      :ok ->
        {next_ctx, clear_receipt, staged_identity} = collect_clear_observer(commit_token, ctx)
        verify_committed_pair(next_ctx, receipt, clear_receipt, staged_identity)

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

  @spec collect_clear_observer(reference(), save_context()) ::
          {save_context(), Writer.clear_receipt() | nil, :missing | {:known, FileIdentity.t()}}
  defp collect_clear_observer(commit_token, ctx) do
    clear_receipt = take_clear_receipt(commit_token)
    clear_intent = take_clear_intent(commit_token)
    pre_clear_edits = take_pre_clear_edits(commit_token)
    staged_identity = take_staged_identity(commit_token)
    drain_commit_observer(commit_token)

    resolved_identity =
      case {staged_identity, clear_intent} do
        {{:known, _}, _} -> staged_identity
        {:missing, %{staged_identity: {_, _, _, _} = id}} -> {:known, id}
        _other -> :missing
      end

    next_preflight =
      ctx.gui_preflight
      |> apply_clear_intent(clear_intent)
      |> attach_pre_clear_edits(pre_clear_edits)

    {%{ctx | gui_preflight: next_preflight}, clear_receipt, resolved_identity}
  end

  @spec take_clear_receipt(reference()) :: Writer.clear_receipt() | nil
  defp take_clear_receipt(commit_token) do
    receive do
      {:clear_receipt, ^commit_token, clear_receipt} when is_map(clear_receipt) -> clear_receipt
    after
      0 -> nil
    end
  end

  @spec take_clear_intent(reference()) :: map() | nil
  defp take_clear_intent(commit_token) do
    receive do
      {:clear_intent, ^commit_token, clear_intent} when is_map(clear_intent) -> clear_intent
    after
      0 -> nil
    end
  end

  @spec take_pre_clear_edits(reference()) :: map() | nil
  defp take_pre_clear_edits(commit_token) do
    receive do
      {:pre_clear_edits, ^commit_token, pre_clear_edits} when is_map(pre_clear_edits) ->
        pre_clear_edits
    after
      0 -> nil
    end
  end

  @spec attach_pre_clear_edits(Writer.preflight_result(), map() | nil) ::
          Writer.preflight_result()
  defp attach_pre_clear_edits(gui_preflight, nil), do: gui_preflight

  defp attach_pre_clear_edits(gui_preflight, pre_clear_edits) do
    Map.put(gui_preflight, :pre_clear_edits, pre_clear_edits)
  end

  @spec apply_clear_intent(Writer.preflight_result(), map() | nil) :: Writer.preflight_result()
  defp apply_clear_intent(gui_preflight, nil), do: gui_preflight

  defp apply_clear_intent(gui_preflight, clear_intent) do
    %{
      gui_preflight
      | target_info: clear_intent.target_info,
        expected_bytes: clear_intent.bytes,
        write_needed?: true,
        expected_stamp: clear_intent.pre_stamp,
        expected_content_hash: clear_intent.pre_content_hash,
        original_bytes: clear_intent.pre_original_bytes
    }
    |> Map.put(:clear_intent, clear_intent)
  end

  @spec take_staged_identity(reference()) :: :missing | {:known, FileIdentity.t()}
  defp take_staged_identity(commit_token) do
    receive do
      {:staged_identity, ^commit_token, {_, _, _, _} = identity} -> {:known, identity}
    after
      0 -> :missing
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
        {next_ctx, clear_receipt, staged_identity} = collect_clear_observer(commit_token, ctx)

        if clear_receipt != nil do
          verify_committed_pair(next_ctx, receipt, clear_receipt, staged_identity)
        else
          rollback_config(next_ctx, receipt, reason)
        end

      worker ->
        status = await_participant_outcome(commit_token, worker)
        {next_ctx, clear_receipt, staged_identity} = collect_clear_observer(commit_token, ctx)

        resolve_participant_status(
          status,
          reason,
          next_ctx,
          receipt,
          clear_receipt,
          staged_identity
        )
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
        {next_ctx, clear_receipt, staged_identity} = collect_clear_observer(commit_token, ctx)

        if clear_receipt != nil do
          verify_committed_pair(next_ctx, receipt, clear_receipt, staged_identity)
        else
          reconcile_unconfirmed_clear(:worker_lost, reason, next_ctx, receipt, staged_identity)
        end

      worker ->
        status = await_participant_outcome(commit_token, worker)
        {next_ctx, clear_receipt, staged_identity} = collect_clear_observer(commit_token, ctx)

        resolve_participant_status(
          status,
          reason,
          next_ctx,
          receipt,
          clear_receipt,
          staged_identity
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
      {:clear_receipt, ^commit_token, _receipt} -> drain_commit_observer(commit_token)
      {:clear_intent, ^commit_token, _intent} -> drain_commit_observer(commit_token)
      {:pre_clear_edits, ^commit_token, _edits} -> drain_commit_observer(commit_token)
      {:staged_identity, ^commit_token, _identity} -> drain_commit_observer(commit_token)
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
          OnboardingWriter.write_receipt() | nil,
          Writer.clear_receipt() | nil,
          :missing | {:known, FileIdentity.t()}
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp resolve_participant_status(
         :committed,
         reason,
         ctx,
         receipt,
         clear_receipt,
         staged_identity
       ) do
    if clear_receipt != nil do
      verify_committed_pair(ctx, receipt, clear_receipt, staged_identity)
    else
      reconcile_unconfirmed_clear(:committed, reason, ctx, receipt, staged_identity)
    end
  end

  defp resolve_participant_status(
         :aborted,
         reason,
         ctx,
         receipt,
         _clear_receipt,
         _staged_identity
       ) do
    rollback_config(ctx, receipt, reason)
  end

  defp resolve_participant_status(
         {:refused, {:config_pair_changed, pair_reason}},
         _reason,
         ctx,
         receipt,
         _clear_receipt,
         _staged_identity
       ) do
    restore_retargeted_config(ctx, receipt, pair_reason)
  end

  defp resolve_participant_status(
         {:refused, refusal_reason},
         _reason,
         ctx,
         receipt,
         _clear_receipt,
         _staged_identity
       ) do
    rollback_config(ctx, receipt, refusal_reason)
  end

  defp resolve_participant_status(
         {:unconfirmed, outcome_kind},
         reason,
         ctx,
         receipt,
         clear_receipt,
         staged_identity
       ) do
    if clear_receipt != nil do
      verify_committed_pair(ctx, receipt, clear_receipt, staged_identity)
    else
      reconcile_unconfirmed_clear(outcome_kind, reason, ctx, receipt, staged_identity)
    end
  end

  @spec reconcile_unconfirmed_clear(
          :committed | Writer.unconfirmed_outcome(),
          term(),
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          :missing | {:known, FileIdentity.t()}
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp reconcile_unconfirmed_clear(outcome_kind, reason, ctx, receipt, staged_identity) do
    case Writer.verify_cleared_overlay_with_receipt(
           ctx.gui_settings_path,
           ctx.gui_preflight,
           outcome_kind,
           staged_identity
         ) do
      {:committed, clear_receipt} ->
        Writer.reconcile_cleared_options(
          ctx.writer_server,
          ctx.keys,
          attach_staged_identity(ctx.gui_preflight, staged_identity)
        )

        verify_committed_pair(ctx, receipt, clear_receipt, staged_identity)

      :not_committed ->
        rollback_config(ctx, receipt, :clear_not_committed)

      :ambiguous ->
        reconcile_ambiguous_clear_target(outcome_kind, reason, ctx, receipt, staged_identity)
    end
  end

  @spec reconcile_ambiguous_clear_target(
          :committed | Writer.unconfirmed_outcome(),
          term(),
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          :missing | {:known, FileIdentity.t()}
        ) :: {:error, {:save_error, String.t()}}
  defp reconcile_ambiguous_clear_target(outcome_kind, reason, ctx, receipt, staged_identity) do
    case Writer.verify_committed_overlay_target(ctx.gui_preflight, outcome_kind, staged_identity) do
      {:committed, recovered_clear_receipt} ->
        config_status = OnboardingWriter.verify_written_receipt(ctx.config_path, receipt)

        compensate_diverged_pair(
          ctx,
          receipt,
          recovered_clear_receipt,
          config_status,
          {:error, :write_target_changed}
        )

      :not_committed ->
        gui_target = ctx.gui_preflight.target_info.target_path
        rollback_config(ctx, receipt, {:retargeted_not_committed, gui_target})

      :ambiguous ->
        config_status = OnboardingWriter.verify_written_receipt(ctx.config_path, receipt)
        gui_target = ctx.gui_preflight.target_info.target_path

        if outcome_kind == :committed do
          compensate_diverged_pair_with_gui_comp(
            ctx,
            receipt,
            {:committed_unverified, gui_target},
            config_status,
            {:error, :write_target_changed}
          )
        else
          {:error,
           {:save_error,
            OnboardingWriter.format_ambiguous_settings_error(
              ctx.config_path,
              ctx.gui_settings_path,
              reason,
              gui_target,
              {config_status, receipt}
            )}}
        end
    end
  end

  @spec attach_staged_identity(Writer.preflight_result(), :missing | {:known, FileIdentity.t()}) ::
          Writer.preflight_result()
  defp attach_staged_identity(preflight, {:known, {_, _, _, _} = identity}) do
    Map.put(preflight, :staged_identity, identity)
  end

  defp attach_staged_identity(preflight, _other), do: preflight

  @spec verify_committed_pair(
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          Writer.clear_receipt() | nil,
          :missing | {:known, FileIdentity.t()}
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp verify_committed_pair(ctx, receipt, clear_receipt, staged_identity) do
    config_status = OnboardingWriter.verify_written_receipt(ctx.config_path, receipt)

    {resolved_clear_receipt, gui_status} =
      resolve_pair_gui_status(ctx, clear_receipt, staged_identity)

    case {config_status, gui_status} do
      {:ok, :ok} ->
        maybe_record_save_digest(receipt, resolved_clear_receipt)
        {:ok, :committed}

      _diverged ->
        compensate_diverged_pair(ctx, receipt, resolved_clear_receipt, config_status, gui_status)
    end
  end

  @spec maybe_record_save_digest(
          OnboardingWriter.write_receipt() | nil,
          Writer.clear_receipt() | nil
        ) :: :ok
  defp maybe_record_save_digest(receipt, resolved_clear_receipt) do
    if Process.get(:minga_onboarding_save_digest) == :pending do
      digest = if is_map(receipt), do: Map.get(receipt, :content_hash), else: nil
      Process.put(:minga_onboarding_save_digest, {:committed, digest, resolved_clear_receipt})
    end

    :ok
  end

  @spec resolve_pair_gui_status(
          save_context(),
          Writer.clear_receipt() | nil,
          :missing | {:known, FileIdentity.t()}
        ) :: {Writer.clear_receipt() | nil, :ok | {:error, term()}}
  defp resolve_pair_gui_status(ctx, nil, staged_identity) do
    case Writer.verify_cleared_overlay_with_receipt(
           ctx.gui_settings_path,
           ctx.gui_preflight,
           :committed,
           staged_identity
         ) do
      {:committed, recovered} ->
        {recovered, :ok}

      _other ->
        case Writer.verify_committed_overlay_target(
               ctx.gui_preflight,
               :committed,
               staged_identity
             ) do
          {:committed, recovered} -> {recovered, {:error, :write_target_changed}}
          _unconfirmed -> {nil, {:error, :write_target_changed}}
        end
    end
  end

  defp resolve_pair_gui_status(ctx, clear_receipt, staged_identity) do
    status =
      Writer.verify_clear_receipt(
        ctx.gui_settings_path,
        clear_receipt,
        ctx.gui_preflight,
        staged_identity
      )

    {clear_receipt, status}
  end

  @spec compensate_diverged_pair(
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          Writer.clear_receipt() | nil,
          :ok | {:error, term()},
          :ok | {:error, term()}
        ) :: {:error, {:save_error, String.t()}}
  defp compensate_diverged_pair(ctx, receipt, clear_receipt, config_status, gui_status) do
    blocked_paths = blocked_config_paths(ctx, receipt)
    shared_target_now? = active_gui_shares_config_target?(ctx.gui_settings_path, blocked_paths)

    park_result =
      if shared_target_now? and ctx.writer_server != nil do
        Writer.disarm_if_shared_target(ctx.writer_server, blocked_paths)
      else
        :ok
      end

    gui_comp =
      ctx
      |> compensate_overlay_target(clear_receipt, blocked_paths)
      |> merge_parked_keys_into_gui_comp(park_result)

    effective_gui_status =
      if shared_target_now?, do: {:error, :shared_config_target}, else: gui_status

    compensate_diverged_pair_with_gui_comp(
      ctx,
      receipt,
      gui_comp,
      config_status,
      effective_gui_status,
      park_result
    )
  end

  @spec merge_parked_keys_into_gui_comp(
          OnboardingWriter.pair_gui_comp(),
          :ok | {:parked, [Writer.option_name()]}
        ) :: OnboardingWriter.pair_gui_comp()
  defp merge_parked_keys_into_gui_comp(gui_comp, :ok), do: gui_comp

  defp merge_parked_keys_into_gui_comp({:restored, target_path}, {:parked, parked_keys}) do
    {:restored_edits_lost, target_path, :shared_config_target, parked_keys}
  end

  defp merge_parked_keys_into_gui_comp(
         {:restored_edits_lost, target_path, reason, keys},
         {:parked, parked_keys}
       ) do
    {:restored_edits_lost, target_path, reason, Enum.uniq(keys ++ parked_keys) |> Enum.sort()}
  end

  defp merge_parked_keys_into_gui_comp(gui_comp, {:parked, _parked_keys}), do: gui_comp

  @spec compensate_diverged_pair_with_gui_comp(
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          OnboardingWriter.pair_gui_comp(),
          :ok | {:error, term()},
          :ok | {:error, term()},
          :ok | {:parked, [Writer.option_name()]}
        ) :: {:error, {:save_error, String.t()}}
  defp compensate_diverged_pair_with_gui_comp(
         ctx,
         receipt,
         gui_comp,
         config_status,
         gui_status,
         park_result \\ :ok
       ) do
    config_comp = compensate_config_target(ctx, receipt)

    Minga.Log.warning(
      :config,
      "Setup config/settings pair diverged (config=#{summarize_reason(config_status)}, gui=#{summarize_reason(gui_status)}); compensation: config=#{summarize_config_comp(config_comp)} gui=#{summarize_gui_comp(gui_comp)}"
    )

    message =
      OnboardingWriter.format_pair_compensation_error(
        ctx.config_path,
        ctx.gui_settings_path,
        {config_status, gui_status},
        config_comp,
        gui_comp
      )

    {:error,
     {:save_error,
      append_unreported_parked_keys(message, ctx.gui_settings_path, gui_comp, park_result)}}
  end

  @spec append_unreported_parked_keys(
          String.t(),
          String.t(),
          OnboardingWriter.pair_gui_comp(),
          :ok | {:parked, [Writer.option_name()]}
        ) :: String.t()
  defp append_unreported_parked_keys(message, _gui_settings_path, _gui_comp, :ok), do: message

  defp append_unreported_parked_keys(
         message,
         _gui_settings_path,
         {:restored_edits_lost, _target, _reason, _keys},
         {:parked, _parked_keys}
       ),
       do: message

  defp append_unreported_parked_keys(
         message,
         gui_settings_path,
         _gui_comp,
         {:parked, parked_keys}
       ) do
    OnboardingWriter.append_lost_pending_edits_note(
      message,
      gui_settings_path,
      :shared_config_target,
      parked_keys
    )
  end

  @spec summarize_config_comp(OnboardingWriter.pair_config_comp()) :: String.t()
  defp summarize_config_comp(:not_written), do: "not_written"
  defp summarize_config_comp({:restored, target_path}), do: "restored(#{target_path})"

  defp summarize_config_comp({status_tag, target_path, _snapshot, reason}) do
    "#{status_tag}(#{target_path}, #{summarize_reason(reason)})"
  end

  @spec summarize_gui_comp(OnboardingWriter.pair_gui_comp()) :: String.t()
  defp summarize_gui_comp(:not_written), do: "not_written"
  defp summarize_gui_comp(:unconfirmed_commit), do: "unconfirmed_commit"

  defp summarize_gui_comp({:committed_unverified, target_path}),
    do: "committed_unverified(#{target_path})"

  defp summarize_gui_comp({:restored, target_path}), do: "restored(#{target_path})"

  defp summarize_gui_comp({:restored_edits_lost, target_path, reason, keys}) do
    "restored_edits_lost(#{target_path}, #{length(keys)}, #{summarize_reason(reason)})"
  end

  defp summarize_gui_comp({status_tag, target_path, reason}) do
    "#{status_tag}(#{target_path}, #{summarize_reason(reason)})"
  end

  @spec summarize_reason(term()) :: String.t()
  defp summarize_reason(:ok), do: "ok"
  defp summarize_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp summarize_reason({:error, inner}), do: "error(#{summarize_reason(inner)})"

  defp summarize_reason(tuple) when is_tuple(tuple) and tuple_size(tuple) >= 1 do
    case elem(tuple, 0) do
      tag when is_atom(tag) -> Atom.to_string(tag)
      _other -> "error"
    end
  end

  defp summarize_reason(_other), do: "error"

  @spec compensate_config_target(save_context(), OnboardingWriter.write_receipt() | nil) ::
          OnboardingWriter.pair_config_comp()
  defp compensate_config_target(_ctx, nil), do: :not_written

  defp compensate_config_target(ctx, receipt) do
    {target_path, target_snapshot, target_receipt} =
      OnboardingWriter.original_target_rollback_spec(ctx.snapshot, receipt)

    {status_kind, _outcome_kind, rollback_reason} =
      run_original_target_restore(ctx, target_path, target_snapshot, target_receipt)

    case status_kind do
      :restored -> {:restored, target_path}
      :not_restored -> {:not_restored, target_path, target_snapshot, rollback_reason}
      :ambiguous -> {:ambiguous, target_path, target_snapshot, rollback_reason}
    end
  end

  @spec compensate_overlay_target(
          save_context(),
          Writer.clear_receipt() | nil,
          [String.t()]
        ) ::
          OnboardingWriter.pair_gui_comp()
  defp compensate_overlay_target(_ctx, nil, _blocked_paths), do: :unconfirmed_commit
  defp compensate_overlay_target(_ctx, %{noop?: true}, _blocked_paths), do: :not_written

  defp compensate_overlay_target(ctx, %{target_path: target_path} = clear_receipt, blocked_paths) do
    direct_receipt = %{clear_receipt | requested_path: target_path, symlink?: false}
    restore_token = make_ref()

    history_opts =
      ctx.config_write_opts
      |> Keyword.take([:history_ledger])
      |> Keyword.put(:blocked_config_paths, blocked_paths)

    restore_opts = Keyword.put(history_opts, :commit_observer, {self(), restore_token})

    restore_result =
      Writer.restore_cleared_overlay(
        ctx.writer_server,
        clear_receipt,
        restore_opts
      )

    case restore_result do
      {:ok, :disk_only} ->
        drain_commit_observer(restore_token)
        finalize_verified_overlay_restore(ctx.writer_server, clear_receipt, blocked_paths)

      {:error, :shared_config_target} ->
        drain_commit_observer(restore_token)

        case Writer.verify_restored_overlay(target_path, direct_receipt, :committed) do
          :restored -> {:restored, target_path}
          :not_restored -> {:not_restored, target_path, :shared_config_target}
          :ambiguous -> {:ambiguous, target_path, :shared_config_target}
        end

      {:error, {:sync_failed, sync_reason, lost_keys}} ->
        drain_commit_observer(restore_token)
        {:restored_edits_lost, target_path, sync_reason, lost_keys}

      {:error, reason} when reason in [:noproc, :writer_exited] ->
        handle_writer_unavailable_overlay_restore(
          ctx.writer_server,
          restore_token,
          reason,
          clear_receipt,
          direct_receipt,
          history_opts,
          blocked_paths
        )

      other ->
        reconcile_overlay_target_restore_result(
          other,
          restore_token,
          ctx.writer_server,
          clear_receipt,
          direct_receipt,
          false,
          blocked_paths
        )
    end
  end

  @spec handle_writer_unavailable_overlay_restore(
          GenServer.server() | nil,
          reference(),
          term(),
          Writer.clear_receipt(),
          Writer.clear_receipt(),
          keyword(),
          [String.t()]
        ) :: OnboardingWriter.pair_gui_comp()
  defp handle_writer_unavailable_overlay_restore(
         writer_server,
         restore_token,
         reason,
         %{target_path: target_path} = clear_receipt,
         direct_receipt,
         history_opts,
         blocked_paths
       ) do
    case take_commit_participant(restore_token) do
      nil ->
        drain_commit_observer(restore_token)
        direct_token = make_ref()
        direct_opts = Keyword.put(history_opts, :commit_observer, {self(), direct_token})

        direct_result =
          Writer.restore_cleared_overlay_target(
            clear_receipt,
            direct_opts
          )

        reconcile_overlay_target_restore_result(
          direct_result,
          direct_token,
          writer_server,
          clear_receipt,
          direct_receipt,
          true,
          blocked_paths
        )

      worker ->
        status = await_participant_outcome(restore_token, worker)
        drain_commit_observer(restore_token)

        case resolve_overlay_restore_participant(status, target_path, direct_receipt) do
          :restored ->
            finalize_verified_overlay_restore(writer_server, clear_receipt, blocked_paths)

          :not_restored ->
            {:not_restored, target_path, reason}

          :ambiguous ->
            {:ambiguous, target_path, reason}
        end
    end
  end

  @spec reconcile_overlay_target_restore_result(
          :ok | {:error, term()},
          reference(),
          GenServer.server() | nil,
          Writer.clear_receipt(),
          Writer.clear_receipt(),
          boolean(),
          [String.t()]
        ) :: OnboardingWriter.pair_gui_comp()
  defp reconcile_overlay_target_restore_result(
         :ok,
         restore_token,
         writer_server,
         %{target_path: target_path} = clear_receipt,
         _direct_receipt,
         handoff_writer?,
         blocked_paths
       ) do
    drain_commit_observer(restore_token)

    if handoff_writer?,
      do: finalize_verified_overlay_restore(writer_server, clear_receipt, blocked_paths),
      else: {:restored, target_path}
  end

  defp reconcile_overlay_target_restore_result(
         {:error, :write_outcome_unconfirmed},
         restore_token,
         writer_server,
         %{target_path: target_path} = clear_receipt,
         direct_receipt,
         _handoff_writer?,
         blocked_paths
       ) do
    status =
      case take_commit_participant(restore_token) do
        nil -> {:unconfirmed, :worker_lost}
        worker -> await_participant_outcome(restore_token, worker)
      end

    drain_commit_observer(restore_token)

    case resolve_overlay_restore_participant(status, target_path, direct_receipt) do
      :restored -> finalize_verified_overlay_restore(writer_server, clear_receipt, blocked_paths)
      :not_restored -> {:not_restored, target_path, :write_outcome_unconfirmed}
      :ambiguous -> {:ambiguous, target_path, :write_outcome_unconfirmed}
    end
  end

  defp reconcile_overlay_target_restore_result(
         {:error, reason},
         restore_token,
         writer_server,
         %{target_path: target_path} = clear_receipt,
         direct_receipt,
         _handoff_writer?,
         blocked_paths
       ) do
    drain_commit_observer(restore_token)

    case Writer.verify_restored_overlay(target_path, direct_receipt, :noproc) do
      :restored -> finalize_verified_overlay_restore(writer_server, clear_receipt, blocked_paths)
      :not_restored -> {:not_restored, target_path, reason}
      :ambiguous -> {:ambiguous, target_path, reason}
    end
  end

  @spec finalize_verified_overlay_restore(
          GenServer.server() | nil,
          Writer.clear_receipt(),
          [String.t()]
        ) ::
          OnboardingWriter.pair_gui_comp()
  defp finalize_verified_overlay_restore(
         nil,
         %{target_path: target_path} = clear_receipt,
         _blocked_paths
       ) do
    sync_failure_result(target_path, :noproc, Writer.queued_edit_keys(clear_receipt))
  end

  defp finalize_verified_overlay_restore(
         writer_server,
         %{target_path: target_path} = clear_receipt,
         blocked_paths
       ) do
    lost_keys = Writer.queued_edit_keys(clear_receipt)

    sync_opts = [verified_restored?: true, blocked_config_paths: blocked_paths]

    case Writer.sync_restored_overlay(writer_server, clear_receipt, sync_opts) do
      :ok ->
        {:restored, target_path}

      {:error, {:sync_failed, reason, failed_keys}} ->
        {:restored_edits_lost, target_path, reason, failed_keys}

      {:error, reason} ->
        sync_failure_result(target_path, reason, lost_keys)
    end
  end

  @spec sync_failure_result(String.t(), term(), [Writer.option_name()]) ::
          OnboardingWriter.pair_gui_comp()
  defp sync_failure_result(target_path, _reason, []), do: {:restored, target_path}

  defp sync_failure_result(target_path, reason, lost_keys),
    do: {:restored_edits_lost, target_path, reason, lost_keys}

  @spec resolve_overlay_restore_participant(
          :committed
          | :aborted
          | {:refused, term()}
          | {:unconfirmed, Writer.unconfirmed_outcome()},
          String.t(),
          Writer.clear_receipt()
        ) :: :restored | :not_restored | :ambiguous
  defp resolve_overlay_restore_participant(:committed, target_path, direct_receipt) do
    Writer.verify_restored_overlay(target_path, direct_receipt, :committed)
  end

  defp resolve_overlay_restore_participant(:aborted, target_path, direct_receipt) do
    Writer.verify_restored_overlay(target_path, direct_receipt, :noproc)
  end

  defp resolve_overlay_restore_participant({:refused, _reason}, target_path, direct_receipt) do
    Writer.verify_restored_overlay(target_path, direct_receipt, :noproc)
  end

  defp resolve_overlay_restore_participant(
         {:unconfirmed, outcome_kind},
         target_path,
         direct_receipt
       ) do
    Writer.verify_restored_overlay(target_path, direct_receipt, outcome_kind)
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

    {status_kind, _outcome_kind, rollback_reason} =
      run_original_target_restore(ctx, target_path, target_snapshot, target_receipt)

    case status_kind do
      :restored ->
        {:error,
         {:save_error,
          OnboardingWriter.format_retargeted_config_restored_error(
            ctx.config_path,
            target_path,
            ctx.gui_settings_path,
            pair_reason
          )}}

      other when other in [:not_restored, :ambiguous] ->
        {:error,
         {:save_error,
          OnboardingWriter.format_retargeted_config_unrestored_error(
            ctx.config_path,
            target_path,
            target_snapshot,
            rollback_reason,
            ctx.gui_settings_path,
            pair_reason,
            other
          )}}
    end
  end

  @spec run_original_target_restore(
          save_context(),
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil
        ) ::
          {:restored | :not_restored | :ambiguous, :ok | :write_outcome_unconfirmed | :stopped,
           term()}
  defp run_original_target_restore(ctx, target_path, target_snapshot, target_receipt) do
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
        {:restored, :ok, nil}

      {:error, :write_outcome_unconfirmed} ->
        status =
          case take_commit_participant(rollback_token) do
            nil -> {:unconfirmed, :worker_lost}
            worker -> await_participant_outcome(rollback_token, worker)
          end

        drain_commit_observer(rollback_token)

        {verify_outcome_kind, report_outcome_kind, rollback_reason} =
          case status do
            :committed -> {:committed, :write_outcome_unconfirmed, :write_outcome_unconfirmed}
            :aborted -> {:noproc, :stopped, :write_outcome_unconfirmed}
            {:refused, refusal_reason} -> {:noproc, :stopped, refusal_reason}
            {:unconfirmed, kind} -> {kind, :write_outcome_unconfirmed, :write_outcome_unconfirmed}
          end

        {OnboardingWriter.verify_restored_config(
           target_path,
           target_snapshot,
           target_receipt,
           verify_outcome_kind
         ), report_outcome_kind, rollback_reason}

      {:error, rollback_reason} ->
        drain_commit_observer(rollback_token)

        {OnboardingWriter.verify_restored_config(
           target_path,
           target_snapshot,
           target_receipt,
           :noproc
         ), :stopped, rollback_reason}
    end
  end

  @spec rollback_config(save_context(), OnboardingWriter.write_receipt() | nil, term()) ::
          {:error, {:save_error, String.t()}}
  defp rollback_config(
         %{config_path: config_path, snapshot: snapshot} = ctx,
         receipt,
         clear_reason
       ) do
    {target_path, target_snapshot, target_receipt} =
      if receipt != nil,
        do: OnboardingWriter.original_target_rollback_spec(snapshot, receipt),
        else: {config_path, snapshot, nil}

    retargeted? = receipt != nil and not target_still_active?(config_path, target_path)
    clear_intent = get_in(ctx.gui_preflight, [:clear_intent])

    captured_edits =
      clear_intent ||
        get_in(ctx.gui_preflight, [:pre_clear_edits]) ||
        preflight_edits_snapshot(ctx.gui_preflight)

    clear_uncommitted_pending_clear(ctx, clear_intent)

    {status_kind, outcome_kind, rollback_reason} =
      run_original_target_restore(ctx, target_path, target_snapshot, target_receipt)

    edits_recovery = recover_uncommitted_clear_edits(ctx, receipt, captured_edits)

    report_rollback_outcome(
      status_kind,
      outcome_kind,
      rollback_reason,
      clear_reason,
      retargeted?,
      ctx,
      target_path,
      target_snapshot
    )
    |> maybe_append_lost_edits_note(ctx.gui_settings_path, edits_recovery)
  end

  @spec maybe_put_opt(keyword(), atom(), term()) :: keyword()
  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  @spec preflight_edits_snapshot(Writer.preflight_result()) :: map()
  defp preflight_edits_snapshot(gui_preflight) do
    Map.take(gui_preflight, [
      :pre_dirty_values,
      :pre_pending_options,
      :clear_seq,
      :writer_instance,
      :history_epoch,
      :history_scope
    ])
  end

  @spec clear_uncommitted_pending_clear(save_context(), map() | nil) :: :ok
  defp clear_uncommitted_pending_clear(_ctx, nil), do: :ok

  defp clear_uncommitted_pending_clear(ctx, %{history_scope: scope}) when scope != nil do
    ledger = Keyword.get(ctx.config_write_opts, :history_ledger, WriterHistory.default_ledger())
    WriterHistory.clear_pending_clear(ledger, scope)
  end

  defp clear_uncommitted_pending_clear(_ctx, _clear_intent), do: :ok

  @spec recover_uncommitted_clear_edits(
          save_context(),
          OnboardingWriter.write_receipt() | nil,
          map() | nil
        ) :: :ok | {:lost, term(), [Writer.option_name()]}
  defp recover_uncommitted_clear_edits(ctx, receipt, clear_intent) do
    blocked_paths = blocked_config_paths(ctx, receipt)
    shared? = active_gui_shares_config_target?(ctx.gui_settings_path, blocked_paths)

    parked_keys =
      if shared? and ctx.writer_server != nil do
        case Writer.disarm_if_shared_target(ctx.writer_server, blocked_paths) do
          {:parked, keys} -> keys
          :ok -> []
        end
      else
        []
      end

    replay_result =
      replay_captured_edits(ctx, ctx.writer_server, clear_intent, blocked_paths, shared?)

    case {replay_result, parked_keys} do
      {:ok, []} -> :ok
      {:ok, keys} -> {:lost, :shared_config_target, keys}
      {{:lost, reason, keys}, more} -> {:lost, reason, Enum.uniq(keys ++ more) |> Enum.sort()}
    end
  end

  @spec replay_captured_edits(
          save_context(),
          GenServer.server() | nil,
          map() | nil,
          [String.t()],
          boolean()
        ) :: :ok | {:lost, term(), [Writer.option_name()]}
  defp replay_captured_edits(_ctx, _writer_server, nil, _blocked_paths, _shared?), do: :ok

  defp replay_captured_edits(ctx, writer_server, clear_intent, blocked_paths, shared?) do
    ledger = Keyword.get(ctx.config_write_opts, :history_ledger, WriterHistory.default_ledger())
    keys = Writer.uncommitted_edit_keys(clear_intent, ledger)
    ledger_ok? = history_ledger_matches_intent?(clear_intent, ledger)

    cond do
      keys == [] and ledger_ok? ->
        :ok

      keys == [] ->
        check_empty_edits_against_writer(writer_server, clear_intent, blocked_paths)

      shared? ->
        {:lost, :shared_config_target, keys}

      writer_server == nil ->
        {:lost, :noproc, keys}

      true ->
        do_recover_uncommitted_edits(writer_server, clear_intent, blocked_paths, keys)
    end
  end

  @spec history_ledger_matches_intent?(map(), WriterHistory.ledger()) :: boolean()
  defp history_ledger_matches_intent?(%{history_epoch: epoch}, ledger) when is_integer(epoch) do
    WriterHistory.current_epoch(ledger) == {:ok, epoch}
  end

  defp history_ledger_matches_intent?(_clear_intent, _ledger), do: true

  @spec check_empty_edits_against_writer(
          GenServer.server() | nil,
          map(),
          [String.t()]
        ) :: :ok | {:lost, term(), [Writer.option_name()]}
  defp check_empty_edits_against_writer(nil, _clear_intent, _blocked_paths),
    do: {:lost, :history_unavailable, []}

  defp check_empty_edits_against_writer(writer_server, clear_intent, blocked_paths) do
    case do_recover_uncommitted_edits(writer_server, clear_intent, blocked_paths, []) do
      :ok -> :ok
      {:lost, _reason, _keys} -> {:lost, :history_unavailable, []}
    end
  end

  @spec do_recover_uncommitted_edits(
          GenServer.server(),
          map(),
          [String.t()],
          [Writer.option_name()]
        ) :: :ok | {:lost, term(), [Writer.option_name()]}
  defp do_recover_uncommitted_edits(writer_server, clear_intent, blocked_paths, keys) do
    case Writer.recover_uncommitted_edits(
           writer_server,
           clear_intent,
           blocked_config_paths: blocked_paths
         ) do
      :ok -> :ok
      {:error, {:sync_failed, reason, lost_keys}} -> {:lost, reason, lost_keys}
      {:error, reason} -> {:lost, reason, keys}
    end
  end

  @spec maybe_append_lost_edits_note(
          {:error, {:save_error, String.t()}},
          String.t(),
          :ok | {:lost, term(), [Writer.option_name()]}
        ) :: {:error, {:save_error, String.t()}}
  defp maybe_append_lost_edits_note(result, _gui_settings_path, :ok), do: result

  defp maybe_append_lost_edits_note(
         {:error, {:save_error, message}},
         gui_settings_path,
         {:lost, reason, lost_keys}
       ) do
    {:error,
     {:save_error,
      OnboardingWriter.append_lost_pending_edits_note(
        message,
        gui_settings_path,
        reason,
        lost_keys
      )}}
  end

  @spec blocked_config_paths(save_context(), OnboardingWriter.write_receipt() | nil) ::
          [String.t()]
  defp blocked_config_paths(ctx, nil), do: [ctx.config_path]

  defp blocked_config_paths(ctx, %{target_path: target_path}) when is_binary(target_path) do
    Enum.uniq([ctx.config_path, target_path])
  end

  @spec active_gui_shares_config_target?(String.t(), [String.t()]) :: boolean()
  defp active_gui_shares_config_target?(gui_settings_path, blocked_paths) do
    case Writer.resolve_target_location(gui_settings_path) do
      {:ok, gui_loc} -> Enum.any?(blocked_paths, &path_shares_location?(&1, gui_loc))
      {:error, _reason} -> false
    end
  end

  @spec path_shares_location?(String.t(), Writer.target_info()) :: boolean()
  defp path_shares_location?(cfg_path, gui_loc) do
    case Writer.resolve_target_location(cfg_path) do
      {:ok, cfg_loc} -> Writer.targets_match?(gui_loc, cfg_loc)
      {:error, _reason} -> false
    end
  end

  @spec target_still_active?(String.t(), String.t()) :: boolean()
  defp target_still_active?(config_path, expected_target_path) do
    match?({:ok, %{target_path: ^expected_target_path}}, Writer.inspect_target(config_path))
  end

  @spec report_rollback_outcome(
          :restored | :not_restored | :ambiguous,
          :ok | :write_outcome_unconfirmed | :stopped,
          term(),
          term(),
          boolean(),
          save_context(),
          String.t(),
          OnboardingWriter.snapshot()
        ) :: {:error, {:save_error, String.t()}}
  defp report_rollback_outcome(
         :restored,
         _outcome_kind,
         _rollback_reason,
         :clear_not_committed,
         retargeted?,
         ctx,
         target_path,
         _target_snapshot
       ) do
    {:error,
     {:save_error,
      OnboardingWriter.format_clear_not_committed_error(
        ctx.config_path,
        target_path,
        ctx.gui_settings_path,
        retargeted?
      )}}
  end

  defp report_rollback_outcome(
         :restored,
         _outcome_kind,
         _rollback_reason,
         {:retargeted_not_committed, gui_target},
         retargeted?,
         ctx,
         target_path,
         _target_snapshot
       ) do
    {:error,
     {:save_error,
      OnboardingWriter.format_retargeted_clear_not_committed_error(
        ctx.config_path,
        target_path,
        ctx.gui_settings_path,
        gui_target,
        retargeted?
      )}}
  end

  defp report_rollback_outcome(
         :restored,
         _outcome_kind,
         _rollback_reason,
         clear_reason,
         true,
         ctx,
         target_path,
         _target_snapshot
       ) do
    {:error,
     {:save_error,
      OnboardingWriter.format_retargeted_config_restored_after_clear_error(
        ctx.config_path,
        target_path,
        ctx.gui_settings_path,
        clear_reason
      )}}
  end

  defp report_rollback_outcome(
         :restored,
         _outcome_kind,
         _rollback_reason,
         clear_reason,
         false,
         ctx,
         _target_path,
         _target_snapshot
       ) do
    {:error, {:save_error, OnboardingWriter.format_error(ctx.gui_settings_path, clear_reason)}}
  end

  defp report_rollback_outcome(
         :ambiguous,
         :write_outcome_unconfirmed,
         _rollback_reason,
         clear_reason,
         retargeted?,
         ctx,
         target_path,
         target_snapshot
       ) do
    {report_path, report_snapshot} =
      rollback_report_target(retargeted?, ctx, target_path, target_snapshot)

    Minga.Log.warning(
      :config,
      "Rollback status of #{report_path} could not be confirmed after gui_settings clear failure"
    )

    {:error,
     {:save_error,
      OnboardingWriter.format_unconfirmed_rollback_error(
        report_path,
        report_snapshot,
        ctx.gui_settings_path,
        clear_reason
      )}}
  end

  defp report_rollback_outcome(
         status_kind,
         _outcome_kind,
         rollback_reason,
         clear_reason,
         retargeted?,
         ctx,
         target_path,
         target_snapshot
       )
       when status_kind == :not_restored or
              rollback_reason in [:rollback_conflict, :write_target_changed] do
    {report_path, report_snapshot} =
      rollback_report_target(retargeted?, ctx, target_path, target_snapshot)

    report_rollback_failure(
      report_path,
      report_snapshot,
      ctx.gui_settings_path,
      rollback_reason,
      clear_reason
    )
  end

  defp report_rollback_outcome(
         :ambiguous,
         _outcome_kind,
         rollback_reason,
         clear_reason,
         retargeted?,
         ctx,
         target_path,
         target_snapshot
       ) do
    {report_path, report_snapshot} =
      rollback_report_target(retargeted?, ctx, target_path, target_snapshot)

    report_ambiguous_stopped_rollback(
      report_path,
      report_snapshot,
      ctx.gui_settings_path,
      rollback_reason,
      clear_reason
    )
  end

  @spec rollback_report_target(
          boolean(),
          save_context(),
          String.t(),
          OnboardingWriter.snapshot()
        ) :: {String.t(), OnboardingWriter.snapshot()}
  defp rollback_report_target(true, _ctx, target_path, target_snapshot),
    do: {target_path, target_snapshot}

  defp rollback_report_target(false, ctx, _target_path, _target_snapshot),
    do: {ctx.config_path, ctx.snapshot}

  @spec report_ambiguous_stopped_rollback(
          String.t(),
          OnboardingWriter.snapshot(),
          String.t(),
          term(),
          term()
        ) ::
          {:error, {:save_error, String.t()}}
  defp report_ambiguous_stopped_rollback(
         config_path,
         snapshot,
         gui_settings_path,
         rollback_reason,
         clear_reason
       ) do
    Minga.Log.warning(
      :config,
      "Rollback of #{config_path} stopped (#{summarize_reason(rollback_reason)}) without verifying contents after gui_settings clear failure"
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

  @spec report_rollback_failure(
          String.t(),
          OnboardingWriter.snapshot(),
          String.t(),
          term(),
          term()
        ) ::
          {:error, {:save_error, String.t()}}
  defp report_rollback_failure(
         config_path,
         snapshot,
         gui_settings_path,
         rollback_reason,
         clear_reason
       ) do
    Minga.Log.warning(
      :config,
      "Failed to roll back #{config_path} after gui_settings clear failure: #{summarize_reason(rollback_reason)}"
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
