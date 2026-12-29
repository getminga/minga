defmodule MingaEditor.Commands.Onboarding.Integrations do
  @moduledoc """
  Step 4 (`:integrations`) orchestration for the `Servus.` onboarding wizard (#6174).

  Handles local MCP server mode selection, async `minga-mcp setup --json` harness probing, SSH target draft management, reduction-before-registration sequencing during Finish, per-harness selective retry, and post-Home `Bootstrap.setup/2` task handoff with per-host completion/failure notices.
  """

  alias Minga.Remote.Bootstrap
  alias Minga.RenderModel.UI.Onboarding.FinishResult
  alias MingaEditor.Effects.McpServerReconfigure
  alias MingaEditor.Effects.McpSetup
  alias MingaEditor.Onboarding.FinishRunner
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Onboarding
  alias MingaEditor.State.Onboarding.Integrations, as: IntegrationsState

  @type state :: EditorState.t()

  @type mcp_step_meta :: %{
          required(:harness_entries) => [map()],
          required(:live_mode) => IntegrationsState.mcp_mode() | nil,
          required(:error) => String.t() | nil,
          required(:held?) => boolean(),
          required(:pending_targets) => [String.t()],
          optional(:held_reason) => :reduction | :increase | nil
        }

  @type post_save_ctx :: %{
          required(:saved_mcp_mode) => IntegrationsState.mcp_mode(),
          required(:selected_targets) => [String.t()],
          required(:failed_harness_ids) => [String.t()],
          required(:retry?) => boolean(),
          required(:mcp_registration_held?) => boolean(),
          required(:pending_mcp_targets) => [String.t()],
          optional(:mcp_held_reason) => :reduction | :increase | nil,
          optional(:mcp_reconfigure_error) => String.t() | nil,
          required(:live_mcp_mode_fun) => (-> IntegrationsState.mcp_mode()),
          optional(:effective_mcp_mode_fun) => (-> IntegrationsState.mcp_mode() | nil),
          required(:reconfigure_mcp_fun) => (IntegrationsState.mcp_mode() ->
                                               {:ok, IntegrationsState.mcp_mode()}
                                               | {:error, term()}),
          required(:stop_mcp_endpoint_fun) => (-> :ok),
          required(:mcp_apply_fun) => ([String.t()], keyword() -> {:ok, map()} | {:error, term()}),
          optional(:project_dir) => String.t() | nil
        }

  @doc "Updates the drafted `:mcp_server` mode (atom or wire integer `0..2`)."
  @spec set_mcp_server(Onboarding.t(), IntegrationsState.mcp_mode() | 0 | 1 | 2) :: Onboarding.t()
  def set_mcp_server(%Onboarding{} = onboarding, mode) when mode in 0..2 do
    set_mcp_server(onboarding, IntegrationsState.mode_from_wire(mode))
  end

  def set_mcp_server(%Onboarding{} = onboarding, mode)
      when mode in [:off, :read_only, :sessions] do
    if Onboarding.finish_running?(onboarding) or onboarding.config_saved? do
      onboarding
    else
      %{onboarding | integrations: IntegrationsState.set_mcp_mode(onboarding.integrations, mode)}
    end
  end

  @doc "Toggles selection for a selectable MCP harness by ID."
  @spec toggle_mcp_harness(Onboarding.t(), String.t()) :: Onboarding.t()
  def toggle_mcp_harness(%Onboarding{} = onboarding, harness_id) when is_binary(harness_id) do
    if Onboarding.finish_running?(onboarding) or onboarding.config_saved? do
      onboarding
    else
      %{
        onboarding
        | integrations: IntegrationsState.toggle_harness(onboarding.integrations, harness_id)
      }
    end
  end

  @doc "Updates focus on the Step 4 SSH target input field."
  @spec remote_host_focus(Onboarding.t(), boolean()) :: Onboarding.t()
  def remote_host_focus(%Onboarding{} = onboarding, focused?) when is_boolean(focused?) do
    %{
      onboarding
      | integrations: IntegrationsState.set_remote_focus(onboarding.integrations, focused?)
    }
  end

  @doc "Updates the Step 4 SSH target draft text and recomputes validation state."
  @spec remote_host_change(Onboarding.t(), String.t()) :: Onboarding.t()
  def remote_host_change(%Onboarding{} = onboarding, text) when is_binary(text) do
    if Onboarding.finish_running?(onboarding) do
      onboarding
    else
      %{
        onboarding
        | integrations: IntegrationsState.set_remote_draft(onboarding.integrations, text)
      }
    end
  end

  @doc "Validates and adds the current SSH target draft to the remote host list."
  @spec remote_host_add(Onboarding.t()) :: Onboarding.t()
  def remote_host_add(%Onboarding{} = onboarding) do
    if Onboarding.finish_running?(onboarding) do
      onboarding
    else
      %{onboarding | integrations: IntegrationsState.add_remote_host(onboarding.integrations)}
    end
  end

  @doc "Removes a remote host by exact endpoint ID."
  @spec remote_host_remove(Onboarding.t(), String.t()) :: Onboarding.t()
  def remote_host_remove(%Onboarding{} = onboarding, host_id) when is_binary(host_id) do
    if Onboarding.finish_running?(onboarding) do
      onboarding
    else
      %{
        onboarding
        | integrations: IntegrationsState.remove_remote_host(onboarding.integrations, host_id)
      }
    end
  end

  @doc "Starts an async `MingaEditor.Effects.McpSetup.inspect_setup/1` probe off the Editor GenServer."
  @spec start_mcp_probe(Onboarding.t(), keyword()) :: Onboarding.t()
  def start_mcp_probe(%Onboarding{} = onboarding, opts \\ []) do
    ref = make_ref()
    caller = Keyword.get(opts, :notify_pid, self())
    inspect_fun = Keyword.get(opts, :mcp_inspect_fun, &McpSetup.inspect_setup/1)
    inspect_opts = Keyword.get(opts, :mcp_inspect_opts, [])

    _ =
      Task.start(fn ->
        result = inspect_fun.(inspect_opts)
        send(caller, {:onboarding_mcp_probe, ref, result})
      end)

    %{onboarding | integrations: %{onboarding.integrations | mcp_probe_ref: ref}}
  end

  @doc "Applies an async MCP harness probe result matching `ref`."
  @spec handle_mcp_probe(
          Onboarding.t(),
          reference(),
          {:ok, map(), String.t()} | {:error, String.t()}
        ) :: Onboarding.t()
  def handle_mcp_probe(%Onboarding{} = onboarding, ref, result) do
    %{
      onboarding
      | integrations: IntegrationsState.apply_mcp_probe(onboarding.integrations, ref, result)
    }
  end

  @doc "Builds the post-save Step 4 execution context from onboarding state and caller options."
  @spec build_post_save_ctx(Onboarding.t(), keyword()) :: post_save_ctx()
  def build_post_save_ctx(%Onboarding{integrations: integrations} = onboarding, opts) do
    retry? = Keyword.get(opts, :retry?, false)

    saved_mcp_mode =
      if onboarding.origin == :first_run or integrations.mcp_touched? do
        integrations.mcp_mode
      else
        integrations.saved_wizard_mcp_mode || integrations.initial_mcp_mode
      end

    %{
      saved_mcp_mode: saved_mcp_mode,
      selected_targets: IntegrationsState.selected_harness_ids(integrations),
      failed_harness_ids: IntegrationsState.failed_harness_ids(integrations),
      retry?: retry?,
      mcp_registration_held?: integrations.mcp_registration_held?,
      mcp_held_reason: integrations.mcp_held_reason,
      mcp_reconfigure_error: integrations.mcp_reconfigure_error,
      pending_mcp_targets: integrations.pending_mcp_targets,
      live_mcp_mode_fun: Keyword.get(opts, :live_mcp_mode_fun, &McpServerReconfigure.live_mode/0),
      effective_mcp_mode_fun: resolve_effective_mcp_mode_fun(opts),
      reconfigure_mcp_fun:
        Keyword.get(opts, :reconfigure_mcp_fun, &McpServerReconfigure.reconfigure_mode/1),
      stop_mcp_endpoint_fun:
        Keyword.get(opts, :stop_mcp_endpoint_fun, &McpServerReconfigure.stop_endpoint/0),
      mcp_apply_fun: Keyword.get(opts, :mcp_apply_fun, &default_mcp_apply/2),
      project_dir: Keyword.get(opts, :project_dir)
    }
  end

  @type pre_apply_reduction ::
          :not_needed
          | {:ok, IntegrationsState.mcp_mode()}
          | {:error, String.t(), mcp_step_meta()}

  @doc """
  Enforces an MCP access reduction immediately at the successful Save milestone, strictly before remaining config reload or Apply work runs.

  Returns `:not_needed` when no reduction is required, `{:ok, confirmed_mode}` when the reduced mode is confirmed, or `{:error, error, held_meta}` after stopping the old endpoint so registration stays held until Retry confirms the requested mode.
  """
  @spec enforce_reduction_on_save(post_save_ctx()) :: pre_apply_reduction()
  def enforce_reduction_on_save(ctx) do
    saved_mode = ctx.saved_mcp_mode
    live_mode = safe_live_mode(ctx.live_mcp_mode_fun)

    if IntegrationsState.reduction?(live_mode, saved_mode) do
      targets = resolve_targets(ctx, saved_mode)

      case confirm_reconfigure(ctx, saved_mode) do
        {:ok, confirmed_mode} ->
          {:ok, confirmed_mode}

        {:error, reason} ->
          {:error, error, meta} = handle_reduction_failure(ctx, saved_mode, targets, reason)
          {:error, error, meta}
      end
    else
      :not_needed
    end
  end

  @doc """
  Executes post-save MCP mode enforcement and harness registration on top of a `FinishRunner` outcome.

  - Save failures (`apply_outcome: :pending`) skip MCP reconfiguration and registration entirely.
  - Digest-rejected Apply-only retries (`retry?: true`, `apply_outcome: :rejected`, `can_retry?: false`) skip all integration effects so live MCP state and held targets remain untouched.
  - Access reductions (`Sessions -> Read-only`, `Sessions -> Off`, `Read-only -> Off`) execute immediately even when an extension change delays the rest of Apply. Effective mode must match before any harness registration runs. On failure, stops the old endpoint and holds registration until retry confirms the requested mode.
  - `:off` never registers harnesses.
  - Mode increases run only after an `:applied` reload; a failed live increase holds harness registration until Retry succeeds. Mode increases waiting for restart still register selected harnesses when live access is no broader than the saved mode, distinguishing written harness settings from effective live mode in `FinishResult`.
  - Retry only re-runs failed harnesses (or held targets after a failed reduction or failed live increase).
  """
  @spec run_post_save_integrations(
          FinishRunner.outcome(),
          post_save_ctx(),
          pre_apply_reduction()
        ) :: {FinishRunner.outcome(), mcp_step_meta() | nil}
  def run_post_save_integrations(base_outcome, ctx, pre_apply_reduction \\ :not_needed)

  def run_post_save_integrations(
        {:error, %FinishResult{apply_outcome: :pending}, _msg} = save_failure,
        _ctx,
        _pre_apply_reduction
      ) do
    {save_failure, empty_meta()}
  end

  def run_post_save_integrations(
        {:error, %FinishResult{apply_outcome: :rejected, can_retry?: false}, _msg} =
          retry_conflict,
        %{retry?: true},
        _pre_apply_reduction
      ) do
    {retry_conflict, nil}
  end

  def run_post_save_integrations(base_outcome, ctx, {:error, error, held_meta}) do
    {reduction_failed_outcome(base_outcome, ctx.saved_mcp_mode, error), held_meta}
  end

  def run_post_save_integrations(base_outcome, ctx, pre_apply_reduction) do
    live_mode = resolve_post_save_live_mode(ctx, pre_apply_reduction)
    applied? = match?({:ok, %FinishResult{apply_outcome: :applied}}, base_outcome)
    target_mode = effective_target_mode(ctx, applied?)
    targets = resolve_targets(ctx, target_mode)

    base_outcome =
      maybe_note_effective_mode_override(base_outcome, ctx.saved_mcp_mode, target_mode)

    flags = %{
      saved_mode: target_mode,
      requested_mode: ctx.saved_mcp_mode,
      live_mode: live_mode,
      targets: targets,
      restart_pending?: restart_pending_outcome?(base_outcome),
      applied?: applied?,
      reduction?: IntegrationsState.reduction?(live_mode, target_mode),
      increase?: IntegrationsState.increase?(live_mode, target_mode)
    }

    dispatch_post_save(base_outcome, ctx, flags)
  end

  @spec resolve_post_save_live_mode(post_save_ctx(), pre_apply_reduction()) ::
          IntegrationsState.mcp_mode()
  defp resolve_post_save_live_mode(_ctx, {:ok, confirmed_mode}), do: confirmed_mode

  defp resolve_post_save_live_mode(ctx, :not_needed), do: safe_live_mode(ctx.live_mcp_mode_fun)

  @spec dispatch_post_save(FinishRunner.outcome(), post_save_ctx(), map()) ::
          {FinishRunner.outcome(), mcp_step_meta()}
  defp dispatch_post_save(base_outcome, ctx, %{reduction?: true} = flags) do
    enforce_and_maybe_register(base_outcome, ctx, flags.saved_mode, flags.targets)
  end

  defp dispatch_post_save(base_outcome, ctx, %{increase?: true, restart_pending?: true} = flags) do
    register_with_restart_note(
      base_outcome,
      ctx,
      flags.live_mode,
      flags.saved_mode,
      flags.targets
    )
  end

  defp dispatch_post_save(base_outcome, ctx, %{increase?: true, applied?: true} = flags) do
    apply_live_increase_and_register(
      base_outcome,
      ctx,
      flags.live_mode,
      flags.saved_mode,
      flags.targets
    )
  end

  defp dispatch_post_save(base_outcome, ctx, %{increase?: true} = flags) do
    # Reload was rejected or partially applied: keep live MCP access unchanged and preserve unattempted targets.
    {base_outcome,
     %{
       harness_entries: [],
       live_mode: flags.live_mode,
       error: Map.get(ctx, :mcp_reconfigure_error),
       held?: true,
       held_reason: :increase,
       pending_targets: flags.targets
     }}
  end

  defp dispatch_post_save(base_outcome, ctx, flags) do
    maybe_register_harnesses(
      base_outcome,
      ctx,
      flags.live_mode,
      flags.saved_mode,
      flags.targets,
      flags.restart_pending?
    )
  end

  @spec resolve_effective_mcp_mode_fun(keyword()) :: (-> IntegrationsState.mcp_mode() | nil)
  defp resolve_effective_mcp_mode_fun(opts) do
    case Keyword.fetch(opts, :effective_mcp_mode_fun) do
      {:ok, fun} when is_function(fun, 0) -> fun
      _absent -> default_effective_mcp_mode_fun(opts)
    end
  end

  @spec default_effective_mcp_mode_fun(keyword()) :: (-> IntegrationsState.mcp_mode() | nil)
  defp default_effective_mcp_mode_fun(opts) do
    loader_server = Keyword.get(opts, :loader_server, Minga.Config.Loader)
    options_server = Keyword.get(opts, :options_server)

    if loader_server != nil and options_server != nil do
      fn -> safe_runtime_mcp_server(options_server) end
    else
      fn -> nil end
    end
  end

  @spec safe_runtime_mcp_server(Minga.Config.Options.server()) ::
          IntegrationsState.mcp_mode() | nil
  defp safe_runtime_mcp_server(options_server) do
    Minga.CLI.runtime_mcp_server(options_server)
  catch
    :exit, _reason -> nil
  end

  @spec effective_target_mode(post_save_ctx(), boolean()) :: IntegrationsState.mcp_mode()
  defp effective_target_mode(ctx, true) do
    case Map.get(ctx, :effective_mcp_mode_fun) do
      fun when is_function(fun, 0) ->
        case safe_effective_mode(fun) do
          mode when mode in [:off, :read_only, :sessions] -> mode
          _nil -> ctx.saved_mcp_mode
        end

      _absent ->
        ctx.saved_mcp_mode
    end
  end

  defp effective_target_mode(ctx, false), do: ctx.saved_mcp_mode

  @spec safe_effective_mode((-> IntegrationsState.mcp_mode() | nil)) ::
          IntegrationsState.mcp_mode() | nil
  defp safe_effective_mode(fun) do
    fun.()
  catch
    :exit, _reason -> nil
  end

  @spec maybe_note_effective_mode_override(
          FinishRunner.outcome(),
          IntegrationsState.mcp_mode(),
          IntegrationsState.mcp_mode()
        ) :: FinishRunner.outcome()
  defp maybe_note_effective_mode_override(
         {:ok, %FinishResult{apply_outcome: :applied} = result},
         requested_mode,
         effective_mode
       )
       when requested_mode != effective_mode do
    note =
      "Effective MCP server mode is #{IntegrationsState.mode_label(effective_mode)} from config (overriding requested #{IntegrationsState.mode_label(requested_mode)})."

    {:ok,
     %{
       result
       | status_text: "Setup saved (MCP #{IntegrationsState.mode_label(effective_mode)})",
         recovery_text: note
     }}
  end

  defp maybe_note_effective_mode_override(outcome, _requested_mode, _effective_mode), do: outcome

  @doc "Spawns background `Bootstrap.setup/2` tasks for any newly added SSH hosts not yet dispatched."
  @spec dispatch_bootstrap_hosts(Onboarding.t(), keyword()) :: Onboarding.t()
  def dispatch_bootstrap_hosts(%Onboarding{integrations: integrations} = onboarding, opts \\ []) do
    pending = IntegrationsState.pending_bootstrap_hosts(integrations)

    if pending == [] do
      onboarding
    else
      caller = Keyword.get(opts, :notify_pid, self())
      bootstrap_fun = Keyword.get(opts, :bootstrap_fun, &Bootstrap.setup/2)
      bootstrap_opts = Keyword.get(opts, :bootstrap_opts, [])

      Enum.each(pending, &spawn_bootstrap_task(&1, caller, bootstrap_fun, bootstrap_opts))

      %{
        onboarding
        | integrations: IntegrationsState.mark_hosts_dispatched(integrations, pending)
      }
    end
  end

  @spec spawn_bootstrap_task(
          String.t(),
          pid(),
          (String.t(), keyword() -> {:ok, map()} | {:error, term()}),
          keyword()
        ) :: :ok
  defp spawn_bootstrap_task(host_id, caller, bootstrap_fun, bootstrap_opts) do
    _ =
      Task.start(fn ->
        result = safe_bootstrap(bootstrap_fun, host_id, bootstrap_opts)
        send(caller, {:onboarding_remote_bootstrap_result, host_id, result})
      end)

    :ok
  end

  @doc "Publishes a per-host completion or failure notice after background `Bootstrap.setup/2` finishes."
  @spec handle_remote_bootstrap_result(state(), String.t(), {:ok, map()} | {:error, term()}) ::
          state()
  def handle_remote_bootstrap_result(state, host_id, {:ok, info}) when is_binary(host_id) do
    node_label = Map.get(info, :node, "remote node")
    message = "Registered remote host #{host_id} (#{node_label})."
    Minga.Log.info(:distribution, message)
    Minga.API.message(message)
    NoticeWorkflow.publish(state, message)
  end

  def handle_remote_bootstrap_result(state, host_id, {:error, reason}) when is_binary(host_id) do
    message = "Remote setup failed for #{host_id}: #{format_bootstrap_error(reason)}"
    Minga.Log.warning(:distribution, message)
    Minga.API.message(message)
    NoticeWorkflow.publish(state, message)
  end

  @doc "Applies Step 4 MCP step metadata onto an `Onboarding` struct."
  @spec apply_step_meta(Onboarding.t(), mcp_step_meta()) :: Onboarding.t()
  def apply_step_meta(%Onboarding{integrations: integrations} = onboarding, meta) do
    updated =
      integrations
      |> IntegrationsState.apply_harness_results(meta.harness_entries)
      |> IntegrationsState.record_mcp_reconfigure(
        meta.live_mode,
        meta.error,
        meta.held?,
        meta.pending_targets,
        Map.get(meta, :held_reason)
      )

    %{onboarding | integrations: updated}
  end

  # ── Private helpers ─────────────────────────────────────────────────────────

  @spec enforce_and_maybe_register(
          FinishRunner.outcome(),
          post_save_ctx(),
          IntegrationsState.mcp_mode(),
          [String.t()]
        ) :: {FinishRunner.outcome(), mcp_step_meta()}
  defp enforce_and_maybe_register(base_outcome, ctx, saved_mode, targets) do
    case confirm_reconfigure(ctx, saved_mode) do
      {:ok, confirmed_mode} ->
        restart_pending? = restart_pending_outcome?(base_outcome)

        maybe_register_harnesses(
          base_outcome,
          ctx,
          confirmed_mode,
          saved_mode,
          targets,
          restart_pending?
        )

      {:error, reason} ->
        {:error, error, meta} = handle_reduction_failure(ctx, saved_mode, targets, reason)
        {reduction_failed_outcome(base_outcome, saved_mode, error), meta}
    end
  end

  @spec handle_reduction_failure(
          post_save_ctx(),
          IntegrationsState.mcp_mode(),
          [String.t()],
          term()
        ) :: {:error, String.t(), mcp_step_meta()}
  defp handle_reduction_failure(ctx, saved_mode, targets, reason) do
    ctx.stop_mcp_endpoint_fun.()
    error = format_reconfigure_error(saved_mode, reason)

    meta = %{
      harness_entries: [],
      live_mode: :off,
      error: error,
      held?: true,
      held_reason: :reduction,
      pending_targets: targets
    }

    {:error, error, meta}
  end

  @spec reduction_failed_outcome(
          FinishRunner.outcome(),
          IntegrationsState.mcp_mode(),
          String.t()
        ) :: FinishRunner.outcome()
  defp reduction_failed_outcome(base_outcome, saved_mode, error) do
    result = %FinishResult{
      phase: :failed,
      apply_outcome: :partially_applied,
      status_text: "MCP access reduction failed",
      recovery_text:
        "#{error} Stopped the previous MCP endpoint for safety. Harness registration is held until Retry confirms #{IntegrationsState.mode_label(saved_mode)} mode.",
      restart_summary: base_restart_summary(base_outcome),
      can_retry?: true,
      can_open_home?: false,
      can_continue_to_home?: true
    }

    {:error, result, result.recovery_text}
  end

  @spec confirm_reconfigure(post_save_ctx(), IntegrationsState.mcp_mode()) ::
          {:ok, IntegrationsState.mcp_mode()} | {:error, term()}
  defp confirm_reconfigure(ctx, target_mode) do
    case ctx.reconfigure_mcp_fun.(target_mode) do
      {:ok, _reported} ->
        confirmed = safe_live_mode(ctx.live_mcp_mode_fun)

        if confirmed == target_mode do
          {:ok, confirmed}
        else
          {:error, {:unconfirmed_mode, confirmed}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec apply_live_increase_and_register(
          FinishRunner.outcome(),
          post_save_ctx(),
          IntegrationsState.mcp_mode(),
          IntegrationsState.mcp_mode(),
          [String.t()]
        ) :: {FinishRunner.outcome(), mcp_step_meta()}
  defp apply_live_increase_and_register(base_outcome, ctx, live_mode, saved_mode, targets) do
    case confirm_reconfigure(ctx, saved_mode) do
      {:ok, confirmed_mode} ->
        maybe_register_harnesses(base_outcome, ctx, confirmed_mode, saved_mode, targets, false)

      {:error, reason} ->
        error = format_reconfigure_error(saved_mode, reason)

        result = %FinishResult{
          phase: :failed,
          apply_outcome: :partially_applied,
          status_text: "Setup saved; MCP server could not start",
          recovery_text:
            "#{error} Effective MCP mode remains #{IntegrationsState.mode_label(live_mode)}. Harness registration is held until Retry starts #{IntegrationsState.mode_label(saved_mode)} mode.",
          restart_summary: base_restart_summary(base_outcome),
          can_retry?: true,
          can_open_home?: false,
          can_continue_to_home?: true
        }

        meta = %{
          harness_entries: [],
          live_mode: live_mode,
          error: error,
          held?: true,
          held_reason: :increase,
          pending_targets: targets
        }

        {{:error, result, result.recovery_text}, meta}
    end
  end

  @spec register_with_restart_note(
          FinishRunner.outcome(),
          post_save_ctx(),
          IntegrationsState.mcp_mode(),
          IntegrationsState.mcp_mode(),
          [String.t()]
        ) :: {FinishRunner.outcome(), mcp_step_meta()}
  defp register_with_restart_note(base_outcome, ctx, live_mode, saved_mode, targets) do
    {harness_entries, counts} = run_harness_apply(ctx, targets)

    restart_note =
      restart_mode_summary(
        live_mode,
        saved_mode,
        base_restart_summary(base_outcome),
        counts.configured != []
      )

    outcome =
      build_combined_outcome(base_outcome, counts, restart_note, true, live_mode, saved_mode)

    meta = %{
      harness_entries: harness_entries,
      live_mode: live_mode,
      error: nil,
      held?: false,
      pending_targets: []
    }

    {outcome, meta}
  end

  @spec maybe_register_harnesses(
          FinishRunner.outcome(),
          post_save_ctx(),
          IntegrationsState.mcp_mode(),
          IntegrationsState.mcp_mode(),
          [String.t()],
          boolean()
        ) :: {FinishRunner.outcome(), mcp_step_meta()}
  defp maybe_register_harnesses(base_outcome, _ctx, live_mode, _saved_mode, [], _restart_pending?) do
    meta = %{
      harness_entries: [],
      live_mode: live_mode,
      error: nil,
      held?: false,
      pending_targets: []
    }

    {base_outcome, meta}
  end

  defp maybe_register_harnesses(
         base_outcome,
         ctx,
         live_mode,
         saved_mode,
         targets,
         restart_pending?
       ) do
    {harness_entries, counts} = run_harness_apply(ctx, targets)
    restart_summary = base_restart_summary(base_outcome)

    outcome =
      build_combined_outcome(
        base_outcome,
        counts,
        restart_summary,
        restart_pending?,
        live_mode,
        saved_mode
      )

    meta = %{
      harness_entries: harness_entries,
      live_mode: live_mode,
      error: nil,
      held?: false,
      pending_targets: []
    }

    {outcome, meta}
  end

  @spec run_harness_apply(post_save_ctx(), [String.t()]) ::
          {[map()], %{configured: [String.t()], failed: [String.t()], skipped: [String.t()]}}
  defp run_harness_apply(_ctx, []) do
    {[], %{configured: [], failed: [], skipped: []}}
  end

  defp run_harness_apply(ctx, targets) do
    opts = if is_binary(ctx.project_dir), do: [project_dir: ctx.project_dir], else: []

    entries =
      case ctx.mcp_apply_fun.(targets, opts) do
        {:ok, %{"harnesses" => harnesses}} when is_list(harnesses) ->
          harnesses

        {:ok, _other} ->
          Enum.map(targets, &failed_harness_entry(&1, "Unexpected minga-mcp response"))

        {:error, reason} ->
          msg = if is_binary(reason), do: reason, else: inspect(reason)
          Enum.map(targets, &failed_harness_entry(&1, msg))
      end

    {entries, classify_entries(entries)}
  end

  @spec failed_harness_entry(String.t(), String.t()) :: map()
  defp failed_harness_entry(id, error) do
    %{"id" => id, "name" => id, "status" => "failed", "error" => error}
  end

  @spec classify_entries([map()]) :: %{
          configured: [String.t()],
          failed: [String.t()],
          skipped: [String.t()]
        }
  defp classify_entries(entries) do
    {configured, failed, skipped} =
      Enum.reduce(entries, {[], [], []}, fn entry, {ok_acc, fail_acc, skip_acc} ->
        name = Map.get(entry, "name") || Map.get(entry, "id") || "unknown"
        status = Map.get(entry, "status")
        err = Map.get(entry, "error", "")

        case status do
          "configured" -> {[name | ok_acc], fail_acc, skip_acc}
          "failed" -> {ok_acc, ["#{name} (#{err})" | fail_acc], skip_acc}
          "skipped" -> {ok_acc, fail_acc, [name | skip_acc]}
          _other -> {ok_acc, fail_acc, skip_acc}
        end
      end)

    %{
      configured: Enum.reverse(configured),
      failed: Enum.reverse(failed),
      skipped: Enum.reverse(skipped)
    }
  end

  @spec build_combined_outcome(
          FinishRunner.outcome(),
          %{configured: [String.t()], failed: [String.t()], skipped: [String.t()]},
          String.t(),
          boolean(),
          IntegrationsState.mcp_mode(),
          IntegrationsState.mcp_mode()
        ) :: FinishRunner.outcome()
  defp build_combined_outcome(
         base_outcome,
         counts,
         restart_summary,
         restart_pending?,
         live_mode,
         saved_mode
       ) do
    ok_count = length(counts.configured)
    fail_count = length(counts.failed)
    total = ok_count + fail_count

    cond do
      fail_count > 0 ->
        mode_note =
          if restart_pending? and live_mode != saved_mode do
            " MCP server remains #{IntegrationsState.mode_label(live_mode)} until restart (requested #{IntegrationsState.mode_label(saved_mode)})."
          else
            ""
          end

        status =
          if total > 0 do
            "Configured #{ok_count} of #{total} harnesses; #{fail_count} failed"
          else
            "Harness setup failed"
          end

        recovery =
          "Failed: #{Enum.join(counts.failed, "; ")}.#{mode_note} Retry failed or continue to Home."

        result = %FinishResult{
          phase: :failed,
          apply_outcome: :partially_applied,
          status_text: status,
          recovery_text: recovery,
          restart_summary: restart_summary,
          can_retry?: true,
          can_open_home?: false,
          can_continue_to_home?: true
        }

        {:error, result, recovery}

      restart_pending? ->
        written_note =
          if ok_count > 0 do
            "Saved for next launch (configured #{ok_count} #{harness_word(ok_count)})"
          else
            "Saved for next launch"
          end

        result = %FinishResult{
          phase: :completed,
          apply_outcome: :saved_for_next_launch,
          status_text: written_note,
          recovery_text:
            "Your config.exs changes were saved. Restart Minga (SPC q r) to apply pending changes.",
          restart_summary: restart_summary,
          can_retry?: false,
          can_open_home?: true,
          can_continue_to_home?: false
        }

        {:ok, result}

      true ->
        base_outcome
    end
  end

  @spec resolve_targets(post_save_ctx(), IntegrationsState.mcp_mode()) :: [String.t()]
  defp resolve_targets(_ctx, :off), do: []

  defp resolve_targets(
         %{retry?: true, mcp_registration_held?: true, pending_mcp_targets: pending},
         _mode
       ),
       do: pending

  defp resolve_targets(%{retry?: true, failed_harness_ids: failed}, _mode), do: failed
  defp resolve_targets(%{selected_targets: selected}, _mode), do: selected

  @spec default_mcp_apply([String.t()], keyword()) :: {:ok, map()} | {:error, term()}
  defp default_mcp_apply(targets, opts) do
    effect = %McpSetup{
      action: :apply,
      targets: targets,
      scope: "user",
      project_dir: Keyword.get(opts, :project_dir)
    }

    McpSetup.run(effect)
  end

  @spec safe_live_mode((-> IntegrationsState.mcp_mode())) :: IntegrationsState.mcp_mode()
  defp safe_live_mode(fun) do
    case fun.() do
      mode when mode in [:off, :read_only, :sessions] -> mode
      _other -> :off
    end
  catch
    :exit, _reason -> :off
  end

  @spec safe_bootstrap(
          (String.t(), keyword() -> {:ok, map()} | {:error, term()}),
          String.t(),
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  defp safe_bootstrap(bootstrap_fun, host_id, opts) do
    bootstrap_fun.(host_id, opts)
  rescue
    error -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec restart_pending_outcome?(FinishRunner.outcome()) :: boolean()
  defp restart_pending_outcome?({:ok, %FinishResult{apply_outcome: :saved_for_next_launch}}),
    do: true

  defp restart_pending_outcome?(_other), do: false

  @spec base_restart_summary(FinishRunner.outcome()) :: String.t()
  defp base_restart_summary({:ok, %FinishResult{restart_summary: summary}}), do: summary
  defp base_restart_summary({:error, %FinishResult{restart_summary: summary}, _msg}), do: summary

  @spec restart_mode_summary(
          IntegrationsState.mcp_mode(),
          IntegrationsState.mcp_mode(),
          String.t(),
          boolean()
        ) :: String.t()
  defp restart_mode_summary(live_mode, saved_mode, existing, wrote_harnesses?) do
    mcp_note =
      if wrote_harnesses? do
        "Harness settings were written for #{IntegrationsState.mode_label(saved_mode)} mode, while the live MCP server remains #{IntegrationsState.mode_label(live_mode)} until restart."
      else
        "Live MCP server remains #{IntegrationsState.mode_label(live_mode)} until restart (requested #{IntegrationsState.mode_label(saved_mode)} mode)."
      end

    if existing == "", do: mcp_note, else: "#{mcp_note} #{existing}"
  end

  @spec format_reconfigure_error(IntegrationsState.mcp_mode(), term()) :: String.t()
  defp format_reconfigure_error(mode, reason) do
    "Could not switch MCP server to #{IntegrationsState.mode_label(mode)}: #{inspect(reason)}."
  end

  @spec format_bootstrap_error(term()) :: String.t()
  defp format_bootstrap_error(reason) when is_binary(reason), do: reason

  defp format_bootstrap_error({:ssh_command_failed, status, out})
       when is_binary(out) and out != "",
       do: "SSH exited #{status}: #{out}"

  defp format_bootstrap_error({:ssh_bootstrap_failed, status, out})
       when is_binary(out) and out != "",
       do: "bootstrap exited #{status}: #{out}"

  defp format_bootstrap_error(reason), do: inspect(reason)

  @spec harness_word(non_neg_integer()) :: String.t()
  defp harness_word(1), do: "harness"
  defp harness_word(_count), do: "harnesses"

  @spec empty_meta() :: mcp_step_meta()
  defp empty_meta do
    %{harness_entries: [], live_mode: nil, error: nil, held?: false, pending_targets: []}
  end
end
