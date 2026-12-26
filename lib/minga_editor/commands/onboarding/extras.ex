defmodule MingaEditor.Commands.Onboarding.Extras do
  @moduledoc """
  Step 5 (`:extras`) orchestration for the `Servus.` onboarding wizard (#6177).

  Handles `Install minga CLI` probes/linking, `:agent_tool_approval` edits (preserving `:all`), async `SandboxBackend.Resolver.select/1` probing off the Editor GenServer, catalog-driven optional extension selection and source switching, and updating the frozen, dependency-aware `ON FINISH` checklist over `#6172`/`#6174`'s shared Finish engine.
  """

  alias Minga.CLI.Installer
  alias Minga.Config.OnboardingExtensions
  alias Minga.RenderModel.UI.Onboarding.FinishResult
  alias Minga.RenderModel.UI.Onboarding.FinishTask
  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaEditor.Onboarding.FinishRunner
  alias MingaEditor.State.Onboarding
  alias MingaEditor.State.Onboarding.Extras, as: ExtrasState
  alias MingaEditor.State.Onboarding.Integrations, as: IntegrationsState

  @type cli_result :: {:ok, String.t()} | {:error, String.t()} | :skipped

  @doc "Toggles whether to install the `minga` CLI symlink. Locked while running or after Save."
  @spec set_install_cli(Onboarding.t(), boolean() | 0 | 1) :: Onboarding.t()
  def set_install_cli(%Onboarding{} = onboarding, 0), do: set_install_cli(onboarding, false)
  def set_install_cli(%Onboarding{} = onboarding, 1), do: set_install_cli(onboarding, true)

  def set_install_cli(%Onboarding{} = onboarding, enabled?) when is_boolean(enabled?) do
    if edit_locked?(onboarding) do
      onboarding
    else
      %{onboarding | extras: ExtrasState.set_install_cli(onboarding.extras, enabled?)}
    end
  end

  @doc "Updates `:agent_tool_approval` draft (`:none | :destructive | :all_preserved` or wire byte `0..2`). Locked while running or after Save."
  @spec set_agent_approval(Onboarding.t(), ExtrasState.approval_mode() | 0 | 1 | 2) ::
          Onboarding.t()
  def set_agent_approval(%Onboarding{} = onboarding, mode) when mode in 0..2 do
    set_agent_approval(onboarding, ExtrasState.approval_from_wire(mode))
  end

  def set_agent_approval(%Onboarding{} = onboarding, mode)
      when mode in [:none, :destructive, :all_preserved] do
    if edit_locked?(onboarding) do
      onboarding
    else
      %{onboarding | extras: ExtrasState.set_approval_mode(onboarding.extras, mode)}
    end
  end

  @doc "Updates `:agent_sandbox_enabled` draft. Locked while running or after Save."
  @spec set_sandbox_enabled(Onboarding.t(), boolean() | 0 | 1) :: Onboarding.t()
  def set_sandbox_enabled(%Onboarding{} = onboarding, 0),
    do: set_sandbox_enabled(onboarding, false)

  def set_sandbox_enabled(%Onboarding{} = onboarding, 1),
    do: set_sandbox_enabled(onboarding, true)

  def set_sandbox_enabled(%Onboarding{} = onboarding, enabled?) when is_boolean(enabled?) do
    if edit_locked?(onboarding) do
      onboarding
    else
      %{onboarding | extras: ExtrasState.set_sandbox_enabled(onboarding.extras, enabled?)}
    end
  end

  @doc "Updates preferred source (`:hex` or `:git` or wire byte `0..1`) for optional extensions. Locked while running or after Save."
  @spec set_extension_source(Onboarding.t(), ExtrasState.extension_source() | 0 | 1) ::
          Onboarding.t()
  def set_extension_source(%Onboarding{} = onboarding, source) when source in 0..1 do
    set_extension_source(onboarding, ExtrasState.extension_source_from_wire(source))
  end

  def set_extension_source(%Onboarding{} = onboarding, source) when source in [:hex, :git] do
    if edit_locked?(onboarding) do
      onboarding
    else
      %{onboarding | extras: ExtrasState.set_extension_source(onboarding.extras, source)}
    end
  end

  @doc "Toggles an optional editor extension by wire ID or atom ID. Locked while running or after Save."
  @spec toggle_extension(Onboarding.t(), String.t() | OnboardingExtensions.extension_id()) ::
          Onboarding.t()
  def toggle_extension(%Onboarding{} = onboarding, extension_id) do
    if edit_locked?(onboarding) do
      onboarding
    else
      flip_selected_plugin(onboarding, extension_id)
    end
  end

  @spec flip_selected_plugin(Onboarding.t(), String.t() | OnboardingExtensions.extension_id()) ::
          Onboarding.t()
  defp flip_selected_plugin(onboarding, extension_id) do
    case OnboardingExtensions.fetch(extension_id) do
      {:ok, %{id: id}} ->
        next_selected =
          if MapSet.member?(onboarding.selected_plugins, id),
            do: MapSet.delete(onboarding.selected_plugins, id),
            else: MapSet.put(onboarding.selected_plugins, id)

        %{onboarding | selected_plugins: next_selected}

      :error ->
        onboarding
    end
  end

  @doc "Returns true when Step 5 edits must be locked (while Finish runs or after Save succeeded)."
  @spec edit_locked?(Onboarding.t()) :: boolean()
  def edit_locked?(%Onboarding{} = onboarding) do
    Onboarding.finish_running?(onboarding) or onboarding.config_saved?
  end

  @doc "Starts an async `Minga.CLI.Installer.inspect_cli/1` probe off the Editor GenServer."
  @spec start_cli_installer_probe(Onboarding.t(), keyword()) :: Onboarding.t()
  def start_cli_installer_probe(%Onboarding{} = onboarding, opts \\ []) do
    ref = make_ref()
    caller = Keyword.get(opts, :notify_pid, self())
    installer_opts = Keyword.get(opts, :cli_installer_opts, [])
    inspect_fun = Keyword.get(opts, :cli_inspect_fun, &Installer.inspect_cli/1)

    _ =
      Task.start(fn ->
        status = inspect_fun.(installer_opts)
        send(caller, {:onboarding_cli_installer_probe, ref, status, installer_opts})
      end)

    %{onboarding | extras: %{onboarding.extras | cli_probe_ref: ref}}
  end

  @doc "Applies an async CLI installer probe result matching `ref`."
  @spec handle_cli_installer_probe(Onboarding.t(), reference(), Installer.status(), keyword()) ::
          Onboarding.t()
  def handle_cli_installer_probe(%Onboarding{} = onboarding, ref, status, installer_opts) do
    %{
      onboarding
      | extras:
          ExtrasState.apply_cli_installer_probe(onboarding.extras, ref, status, installer_opts)
    }
  end

  @doc "Starts an async `SandboxBackend.Resolver.select/1` probe off the Editor GenServer."
  @spec start_sandbox_probe(Onboarding.t(), keyword()) :: Onboarding.t()
  def start_sandbox_probe(%Onboarding{} = onboarding, opts \\ []) do
    ref = make_ref()
    caller = Keyword.get(opts, :notify_pid, self())
    probe_fun = Keyword.get(opts, :sandbox_probe_fun, &SandboxResolver.select/1)

    fail_closed_fun =
      Keyword.get(opts, :sandbox_fail_if_unavailable_fun, fn ->
        SandboxResolver.fail_if_unavailable?()
      end)

    _ =
      Task.start(fn ->
        result = probe_fun.([])
        fail_closed? = fail_closed_fun.() == true
        send(caller, {:onboarding_sandbox_probe, ref, result, fail_closed?})
      end)

    %{onboarding | extras: %{onboarding.extras | sandbox_probe_ref: ref}}
  end

  @doc "Applies an async sandbox availability probe result matching `ref`."
  @spec handle_sandbox_probe(
          Onboarding.t(),
          reference(),
          ExtrasState.sandbox_probe_result(),
          boolean()
        ) :: Onboarding.t()
  def handle_sandbox_probe(%Onboarding{} = onboarding, ref, result, fail_closed?) do
    %{
      onboarding
      | extras: ExtrasState.apply_sandbox_probe(onboarding.extras, ref, result, fail_closed?)
    }
  end

  @doc "Freezes the `ON FINISH` task graph onto `onboarding` before starting a Finish or Retry attempt."
  @spec freeze_for_finish(Onboarding.t()) :: {Onboarding.t(), ExtrasState.frozen_plan()}
  def freeze_for_finish(%Onboarding{} = onboarding) do
    info = %{
      reuse_plan?: onboarding.config_saved?,
      has_gateway?: Onboarding.gateway_commit(onboarding) != nil,
      changed_extensions: Onboarding.changed_extensions(onboarding),
      added_extensions: Onboarding.added_extensions(onboarding),
      removed_extensions: Onboarding.removed_extensions(onboarding),
      switched_extensions: Onboarding.switched_extensions(onboarding),
      install_cli?: onboarding.extras.install_cli?,
      cli_already_installed?: onboarding.extras.cli_already_installed?,
      has_mcp_harnesses?: selected_mcp_harnesses?(onboarding),
      has_ssh_bootstrap?: IntegrationsState.pending_bootstrap_hosts(onboarding.integrations) != []
    }

    {plan, tasks} = ExtrasState.freeze_plan(onboarding.extras, info)

    updated_extras =
      if onboarding.config_saved? do
        %{onboarding.extras | frozen_plan: plan, finish_tasks: tasks}
      else
        %{
          onboarding.extras
          | frozen_plan: plan,
            finish_tasks: tasks,
            completed_task_ids: MapSet.new(),
            background_task_ids: MapSet.new(),
            saved_launch_task_ids: MapSet.new(),
            cli_completed?: false,
            cli_last_error: nil,
            last_apply_done?: false,
            last_apply_detail: "",
            last_apply_override_note: "",
            last_restart_pending?: false,
            last_restart_summary: ""
        }
      end

    {%{onboarding | extras: updated_extras}, plan}
  end

  @doc "Runs the CLI symlink installer step when requested and not yet completed."
  @spec run_cli_install_if_needed(
          FinishRunner.outcome(),
          ExtrasState.frozen_plan(),
          ExtrasState.t(),
          keyword()
        ) :: cli_result()
  def run_cli_install_if_needed(
        {:error, %FinishResult{apply_outcome: :pending}, _msg},
        _plan,
        _extras,
        _opts
      ),
      do: :skipped

  def run_cli_install_if_needed(
        {:error, %FinishResult{apply_outcome: :rejected, can_retry?: false}, _msg},
        _plan,
        _extras,
        _opts
      ),
      do: :skipped

  def run_cli_install_if_needed(_outcome, %{install_cli?: false}, _extras, _opts), do: :skipped

  def run_cli_install_if_needed(_outcome, _plan, %ExtrasState{cli_completed?: true}, _opts),
    do: :skipped

  def run_cli_install_if_needed(_outcome, _plan, _extras, opts) do
    installer_opts = Keyword.get(opts, :cli_installer_opts, [])
    install_fun = Keyword.get(opts, :cli_install_fun, &Installer.install/1)

    case install_fun.(installer_opts) do
      {:ok, install_outcome} ->
        {:ok, Installer.format_outcome(install_outcome)}

      {:error, reason} ->
        {:error, Installer.format_error(reason)}
    end
  end

  @doc "Returns true when `onboarding` has a selected MCP mode != `:off` with selected harnesses."
  @spec selected_mcp_harnesses?(Onboarding.t()) :: boolean()
  def selected_mcp_harnesses?(%Onboarding{steps: steps, integrations: integrations}) do
    :integrations in steps and
      integrations.mcp_mode != :off and
      IntegrationsState.selected_harness_ids(integrations) != []
  end

  @doc "Returns true when Step 4 retry still has failed or held MCP work to perform."
  @spec mcp_needs_retry?(Onboarding.t()) :: boolean()
  def mcp_needs_retry?(%Onboarding{steps: steps, integrations: integrations}) do
    :integrations in steps and
      (integrations.mcp_registration_held? or
         IntegrationsState.failed_harness_ids(integrations) != [])
  end

  @doc "Applies the outcome of Save, Apply, Step 4 MCP/SSH, and CLI installer to the frozen checklist and returns updated `{outcome, extras}`."
  @spec finalize_finish(
          Onboarding.t(),
          FinishRunner.outcome(),
          ExtrasState.frozen_plan(),
          cli_result(),
          map() | nil,
          boolean(),
          FinishRunner.outcome() | nil,
          keyword()
        ) :: {FinishRunner.outcome(), ExtrasState.t()}
  def finalize_finish(
        %Onboarding{} = onboarding,
        outcome,
        plan,
        cli_result,
        step4_meta,
        ssh_dispatched?,
        base_outcome \\ nil,
        opts \\ []
      ) do
    apply_source = base_outcome || outcome

    {base_result, _s_ok, _s_detail, _a_status, _a_detail, _r_pending, restart_summary} =
      decompose_outcome(outcome, plan, onboarding.extras)

    {_ignored_res, save_ok?, save_detail, apply_status, apply_detail, restart_pending?,
     _ignored_sum} =
      decompose_outcome(apply_source, plan, onboarding.extras)

    {base_result, apply_detail, apply_override_note} =
      maybe_note_safety_overrides(base_result, apply_status, apply_detail, onboarding, opts)

    restart_summary =
      maybe_append_sole_provider_note(restart_summary, onboarding, plan, restart_pending?)

    base_result = %{base_result | restart_summary: restart_summary}
    {mcp_status, mcp_detail} = decompose_mcp(step4_meta, onboarding.integrations)

    next_extras =
      ExtrasState.apply_checklist_outcome(onboarding.extras, plan, %{
        save_ok?: save_ok?,
        save_detail: save_detail,
        apply_status: apply_status,
        apply_detail: apply_detail,
        apply_override_note: apply_override_note,
        cli_result: cli_result,
        mcp_status: mcp_status,
        mcp_detail: mcp_detail,
        ssh_dispatched?: ssh_dispatched?,
        restart_pending?: restart_pending?,
        restart_summary: restart_summary
      })

    {combined_result, tag} =
      ExtrasState.combine_finish_result(base_result, next_extras, cli_result)

    final_outcome =
      case tag do
        :ok -> {:ok, combined_result}
        :error -> {:error, combined_result, combined_result.recovery_text}
      end

    {final_outcome, next_extras}
  end

  @doc "Builds a completed `FinishResult` when Retry only re-ran the CLI launcher (preserving already-completed Apply and restart state)."
  @spec synthetic_outcome_from_previous(ExtrasState.t()) :: FinishRunner.outcome()
  def synthetic_outcome_from_previous(%ExtrasState{last_restart_pending?: true} = extras) do
    {:ok,
     %FinishResult{
       phase: :completed,
       apply_outcome: :saved_for_next_launch,
       status_text: "Saved for next launch",
       recovery_text:
         "Your config.exs changes were saved. Restart Minga to apply pending changes.",
       restart_summary: extras.last_restart_summary,
       can_retry?: false,
       can_open_home?: true,
       can_continue_to_home?: false
     }}
  end

  def synthetic_outcome_from_previous(%ExtrasState{last_apply_override_note: note} = extras)
      when note != "" do
    {:ok,
     %FinishResult{
       phase: :completed,
       apply_outcome: :applied,
       status_text: "Setup saved (config override active)",
       recovery_text: note,
       restart_summary: extras.last_restart_summary,
       can_retry?: false,
       can_open_home?: true,
       can_continue_to_home?: false
     }}
  end

  def synthetic_outcome_from_previous(%ExtrasState{} = extras) do
    {:ok,
     %FinishResult{
       phase: :completed,
       apply_outcome: :applied,
       status_text: "Setup saved",
       recovery_text: "",
       restart_summary: extras.last_restart_summary,
       can_retry?: false,
       can_open_home?: true,
       can_continue_to_home?: false
     }}
  end

  @doc "Returns a sole-provider availability notice when Claude Code or Antigravity is the only newly selected AI provider."
  @spec sole_provider_restart_note(Onboarding.t(), [OnboardingExtensions.extension_id()]) ::
          String.t()
  def sole_provider_restart_note(%Onboarding{} = onboarding, added_extensions) do
    immediate_provider_ready? =
      onboarding.saved_api_keys != [] or
        onboarding.oauth_status == :signed_in or
        onboarding.apple_selected? or
        onboarding.gateway_has_existing? or
        Onboarding.gateway_commit(onboarding) != nil

    ai_added = Enum.filter(added_extensions, &(&1 in [:claude_bridge, :minga_antigravity]))

    if not immediate_provider_ready? and ai_added != [] do
      names = Enum.map_join(ai_added, " and ", &extension_display_name/1)
      "#{names} will be available after Minga restarts and finishes installing."
    else
      ""
    end
  end

  @spec extension_display_name(OnboardingExtensions.extension_id()) :: String.t()
  defp extension_display_name(id) do
    case OnboardingExtensions.fetch(id) do
      {:ok, %{name: name}} -> name
      :error -> Atom.to_string(id)
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec decompose_outcome(FinishRunner.outcome(), ExtrasState.frozen_plan(), ExtrasState.t()) ::
          {FinishResult.t(), boolean(), String.t(), FinishTask.status(), String.t(), boolean(),
           String.t()}
  defp decompose_outcome(
         {:error, %FinishResult{apply_outcome: :pending} = result, msg},
         _plan,
         _extras
       ) do
    {result, false, msg, :blocked, "Waiting for Save config.exs", false, result.restart_summary}
  end

  defp decompose_outcome({:ok, %FinishResult{apply_outcome: :applied} = result}, plan, _extras) do
    save_detail =
      if plan.has_gateway?,
        do: "Saved config.exs and gateway credential",
        else: "Saved config.exs and cleared gui_settings.exs"

    {result, true, save_detail, :done, "Applied live", false, result.restart_summary}
  end

  defp decompose_outcome(
         {:ok, %FinishResult{apply_outcome: :saved_for_next_launch} = result},
         plan,
         _extras
       ) do
    save_detail =
      if plan.has_gateway?,
        do: "Saved config.exs and gateway credential",
        else: "Saved config.exs and cleared gui_settings.exs"

    {result, true, save_detail, :saved_for_next_launch, "Saved for next launch", true,
     result.restart_summary}
  end

  defp decompose_outcome(
         {:error, %FinishResult{apply_outcome: outcome} = result, msg},
         plan,
         extras
       ) do
    save_detail =
      if plan.has_gateway?,
        do: "Saved config.exs and gateway credential",
        else: "Saved config.exs and cleared gui_settings.exs"

    apply_status =
      cond do
        extras.last_restart_pending? -> :saved_for_next_launch
        extras.last_apply_done? -> :done
        outcome in [:partially_applied, :rejected] -> :failed
        true -> :failed
      end

    apply_detail =
      case apply_status do
        :done -> "Applied live"
        :saved_for_next_launch -> "Saved for next launch"
        :failed -> msg
      end

    {result, true, save_detail, apply_status, apply_detail, extras.last_restart_pending?,
     result.restart_summary}
  end

  @spec decompose_mcp(map() | nil, IntegrationsState.t()) ::
          {FinishTask.status() | :skipped, String.t()}
  defp decompose_mcp(nil, _integrations), do: {:skipped, ""}

  defp decompose_mcp(%{held?: true, error: error}, _integrations) do
    {:blocked, error || "Waiting for MCP mode confirmation"}
  end

  defp decompose_mcp(%{harness_entries: entries}, _integrations) when is_list(entries) do
    {ok_count, failed_names} =
      Enum.reduce(entries, {0, []}, fn entry, {ok, failed} ->
        case Map.get(entry, "status") do
          "configured" -> {ok + 1, failed}
          "failed" -> {ok, [Map.get(entry, "name") || Map.get(entry, "id") || "harness" | failed]}
          _other -> {ok, failed}
        end
      end)

    cond do
      entries == [] ->
        {:skipped, ""}

      failed_names != [] ->
        {:failed, "Failed: #{failed_names |> Enum.reverse() |> Enum.join(", ")}"}

      ok_count > 0 ->
        label = if ok_count == 1, do: "harness", else: "harnesses"
        {:done, "Configured #{ok_count} #{label}"}

      true ->
        {:skipped, ""}
    end
  end

  defp decompose_mcp(_meta, _integrations), do: {:skipped, ""}

  @spec maybe_note_safety_overrides(
          FinishResult.t(),
          FinishTask.status(),
          String.t(),
          Onboarding.t(),
          keyword()
        ) :: {FinishResult.t(), String.t(), String.t()}
  defp maybe_note_safety_overrides(result, :done, apply_detail, onboarding, opts) do
    case safety_override_notes(onboarding, opts) do
      [] ->
        {result, apply_detail, ""}

      notes ->
        summary = Enum.join(notes, " ")
        updated_result = apply_safety_override_to_result(result, summary)
        {updated_result, "Applied with config override: #{summary}", summary}
    end
  end

  defp maybe_note_safety_overrides(result, _status, apply_detail, _onboarding, _opts),
    do: {result, apply_detail, ""}

  @spec apply_safety_override_to_result(FinishResult.t(), String.t()) :: FinishResult.t()
  defp apply_safety_override_to_result(%FinishResult{phase: :completed} = result, summary) do
    %{
      result
      | status_text: "Setup saved (config override active)",
        recovery_text: summary
    }
  end

  defp apply_safety_override_to_result(%FinishResult{} = result, summary) do
    recovery =
      if result.recovery_text == "", do: summary, else: "#{summary} #{result.recovery_text}"

    %{result | recovery_text: recovery}
  end

  @spec safety_override_notes(Onboarding.t(), keyword()) :: [String.t()]
  defp safety_override_notes(%Onboarding{steps: steps} = onboarding, opts) do
    requested =
      if :extras in steps do
        Onboarding.draft_options(onboarding)
        |> Map.take([:agent_tool_approval, :agent_sandbox_enabled])
      else
        %{}
      end

    if map_size(requested) == 0 do
      []
    else
      compare_effective_safety(requested, opts)
    end
  end

  @spec compare_effective_safety(map(), keyword()) :: [String.t()]
  defp compare_effective_safety(requested, opts) do
    effective_fun = resolve_effective_safety_fun(opts)

    case effective_fun.() do
      effective when is_map(effective) ->
        Enum.flat_map([:agent_tool_approval, :agent_sandbox_enabled], fn key ->
          format_safety_mismatch(key, requested, effective)
        end)

      _unavailable ->
        []
    end
  end

  @spec format_safety_mismatch(atom(), map(), map()) :: [String.t()]
  defp format_safety_mismatch(key, requested, effective) do
    case {Map.fetch(requested, key), Map.fetch(effective, key)} do
      {{:ok, wanted}, {:ok, actual}} when actual != wanted ->
        [
          "Effective #{key} is #{inspect(actual)} from config (overriding requested #{inspect(wanted)})."
        ]

      _match_or_absent ->
        []
    end
  end

  @spec resolve_effective_safety_fun(keyword()) :: (-> map() | nil)
  defp resolve_effective_safety_fun(opts) do
    case Keyword.fetch(opts, :effective_safety_fun) do
      {:ok, fun} when is_function(fun, 0) -> fun
      _absent -> default_effective_safety_fun(opts)
    end
  end

  @spec default_effective_safety_fun(keyword()) :: (-> map() | nil)
  defp default_effective_safety_fun(opts) do
    loader_server = Keyword.get(opts, :loader_server, Minga.Config.Loader)
    options_server = Keyword.get(opts, :options_server)

    if loader_server != nil and options_server != nil do
      fn -> read_effective_safety(options_server) end
    else
      fn -> nil end
    end
  end

  @spec read_effective_safety(Minga.Config.Options.server()) :: map() | nil
  defp read_effective_safety(options_server) do
    %{
      agent_tool_approval: Minga.Config.Options.get(options_server, :agent_tool_approval),
      agent_sandbox_enabled: Minga.Config.Options.get(options_server, :agent_sandbox_enabled)
    }
  catch
    :exit, _reason -> nil
  end

  @spec maybe_append_sole_provider_note(
          String.t(),
          Onboarding.t(),
          ExtrasState.frozen_plan(),
          boolean()
        ) :: String.t()
  defp maybe_append_sole_provider_note(summary, onboarding, plan, true) do
    note = sole_provider_restart_note(onboarding, plan.added_extensions)

    cond do
      note == "" -> summary
      String.contains?(summary, note) -> summary
      summary == "" -> note
      true -> "#{summary} #{note}"
    end
  end

  defp maybe_append_sole_provider_note(summary, _onboarding, _plan, false), do: summary
end
