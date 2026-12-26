defmodule MingaEditor.State.Onboarding.Extras do
  @moduledoc """
  BEAM-owned Step 5 (`:extras`) state and frozen `ON FINISH` checklist model for the `Servus.` onboarding wizard (#6177).

  Owns:
  - `Install minga CLI` detection/selection state and completion memory across retries.
  - `:agent_tool_approval` draft (`:none` | `:destructive` | `:all_preserved`), preserving existing `:all` untouched until the user explicitly chooses one of the two choices.
  - `:agent_sandbox_enabled` draft and async `SandboxBackend.Resolver.select/1` availability copy + Seatbelt/bwrap tooltip.
  - Optional editor extension source preference (`:hex` | `:git`) and hydrated per-extension source map so untouched managed declarations stay verbatim on `:setup` reopen.
  - Frozen, dependency-aware `ON FINISH` task rows (`FinishTask.t()`) layered over `#6172`/`#6174`'s shared Finish engine.
  """

  alias Minga.CLI.Installer
  alias Minga.Config.OnboardingExtensions
  alias Minga.RenderModel.UI.Onboarding.ExtensionOption
  alias Minga.RenderModel.UI.Onboarding.ExtrasSection
  alias Minga.RenderModel.UI.Onboarding.FinishResult
  alias Minga.RenderModel.UI.Onboarding.FinishTask

  @type approval_mode :: ExtrasSection.approval_mode()
  @type approval_option :: :none | :destructive | :all
  @type extension_source :: ExtrasSection.extension_source()
  @type sandbox_probe_result ::
          {:ok, module()} | {:error, atom(), String.t()}

  @type frozen_plan :: %{
          required(:has_gateway?) => boolean(),
          required(:changed_extensions) => [OnboardingExtensions.extension_id()],
          required(:added_extensions) => [OnboardingExtensions.extension_id()],
          required(:removed_extensions) => [OnboardingExtensions.extension_id()],
          required(:switched_extensions) => [OnboardingExtensions.extension_id()],
          required(:install_cli?) => boolean(),
          required(:cli_already_installed?) => boolean(),
          required(:cli_status_note) => String.t(),
          required(:has_mcp_harnesses?) => boolean(),
          required(:has_ssh_bootstrap?) => boolean(),
          required(:tasks) => [{String.t(), String.t()}]
        }

  @type t :: %__MODULE__{
          install_cli?: boolean(),
          cli_already_installed?: boolean(),
          cli_status: Installer.status() | :checking,
          cli_status_note: String.t(),
          cli_probe_ref: reference() | nil,
          cli_completed?: boolean(),
          cli_last_error: String.t() | nil,
          approval_mode: approval_mode(),
          approval_touched?: boolean(),
          initial_approval_option: approval_option(),
          saved_wizard_approval: approval_option() | nil,
          sandbox_enabled?: boolean(),
          sandbox_touched?: boolean(),
          sandbox_available?: boolean(),
          sandbox_fail_if_unavailable?: boolean(),
          sandbox_probe_ref: reference() | nil,
          sandbox_status_note: String.t(),
          sandbox_tooltip: String.t(),
          saved_wizard_sandbox: boolean() | nil,
          extension_source: extension_source(),
          extension_source_touched?: boolean(),
          initial_extension_sources: %{
            optional(OnboardingExtensions.extension_id()) =>
              OnboardingExtensions.detected_source()
          },
          finish_tasks: [FinishTask.t()],
          frozen_plan: frozen_plan() | nil,
          completed_task_ids: MapSet.t(String.t()),
          background_task_ids: MapSet.t(String.t()),
          saved_launch_task_ids: MapSet.t(String.t()),
          last_apply_done?: boolean(),
          last_apply_detail: String.t(),
          last_apply_override_note: String.t(),
          last_restart_pending?: boolean(),
          last_restart_summary: String.t(),
          last_save_detail: String.t()
        }

  @sandbox_tooltip "OS sandboxing confines agent shell commands using Seatbelt (sandbox-exec) on macOS or Bubblewrap (bwrap) on Linux."

  defstruct install_cli?: false,
            cli_already_installed?: false,
            cli_status: :checking,
            cli_status_note: "Checking for minga on PATH...",
            cli_probe_ref: nil,
            cli_completed?: false,
            cli_last_error: nil,
            approval_mode: :none,
            approval_touched?: false,
            initial_approval_option: :none,
            saved_wizard_approval: nil,
            sandbox_enabled?: false,
            sandbox_touched?: false,
            sandbox_available?: false,
            sandbox_fail_if_unavailable?: false,
            sandbox_probe_ref: nil,
            sandbox_status_note: "Checking OS sandbox availability...",
            sandbox_tooltip: @sandbox_tooltip,
            saved_wizard_sandbox: nil,
            extension_source: :hex,
            extension_source_touched?: false,
            initial_extension_sources: %{},
            finish_tasks: [],
            frozen_plan: nil,
            completed_task_ids: MapSet.new(),
            background_task_ids: MapSet.new(),
            saved_launch_task_ids: MapSet.new(),
            last_apply_done?: false,
            last_apply_detail: "",
            last_apply_override_note: "",
            last_restart_pending?: false,
            last_restart_summary: "",
            last_save_detail: ""

  @doc "Constructs initial Step 5 state hydrated from managed config and current options."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    saved_approval = normalize_approval_option(Keyword.get(opts, :saved_wizard_approval))
    current_approval = normalize_approval_option(Keyword.get(opts, :current_approval)) || :none
    effective_approval = saved_approval || current_approval
    approval_mode = approval_option_to_mode(effective_approval)

    saved_sandbox = normalize_boolean(Keyword.get(opts, :saved_wizard_sandbox))
    current_sandbox = normalize_boolean(Keyword.get(opts, :current_sandbox)) || false
    effective_sandbox = if is_nil(saved_sandbox), do: current_sandbox, else: saved_sandbox

    fail_if_unavailable? =
      normalize_boolean(Keyword.get(opts, :sandbox_fail_if_unavailable)) || false

    hydrated_extensions = Keyword.get(opts, :hydrated_extensions, %{})
    initial_sources = detect_initial_sources(hydrated_extensions)
    default_source = infer_default_source(initial_sources)

    %__MODULE__{
      approval_mode: approval_mode,
      approval_touched?: false,
      initial_approval_option: effective_approval,
      saved_wizard_approval: saved_approval,
      sandbox_enabled?: effective_sandbox,
      sandbox_touched?: false,
      sandbox_fail_if_unavailable?: fail_if_unavailable?,
      saved_wizard_sandbox: saved_sandbox,
      extension_source: default_source,
      extension_source_touched?: false,
      initial_extension_sources: initial_sources
    }
  end

  @doc "Returns the Seatbelt/bwrap tooltip copy."
  @spec sandbox_tooltip() :: String.t()
  def sandbox_tooltip, do: @sandbox_tooltip

  @doc "Maps wire byte `0..2` to an `onboarding_approval_mode` atom."
  @spec approval_from_wire(0 | 1 | 2) :: approval_mode()
  def approval_from_wire(0), do: :none
  def approval_from_wire(1), do: :destructive
  def approval_from_wire(2), do: :all_preserved

  @doc "Maps wire byte `0..1` to an `onboarding_extension_source` atom."
  @spec extension_source_from_wire(0 | 1) :: extension_source()
  def extension_source_from_wire(0), do: :hex
  def extension_source_from_wire(1), do: :git

  @doc "Maps an `approval_mode` back to the `:agent_tool_approval` option value."
  @spec approval_mode_to_option(approval_mode()) :: approval_option()
  def approval_mode_to_option(:none), do: :none
  def approval_mode_to_option(:destructive), do: :destructive
  def approval_mode_to_option(:all_preserved), do: :all

  @doc "Sets whether to install the `minga` CLI symlink (ignored when already installed)."
  @spec set_install_cli(t(), boolean()) :: t()
  def set_install_cli(%__MODULE__{cli_already_installed?: true} = state, _enabled?), do: state

  def set_install_cli(%__MODULE__{} = state, enabled?) when is_boolean(enabled?) do
    %{state | install_cli?: enabled?}
  end

  @doc "Updates the drafted `:agent_tool_approval` mode."
  @spec set_approval_mode(t(), approval_mode()) :: t()
  def set_approval_mode(%__MODULE__{} = state, :all_preserved) do
    if state.initial_approval_option == :all do
      %{state | approval_mode: :all_preserved, approval_touched?: false}
    else
      state
    end
  end

  def set_approval_mode(%__MODULE__{} = state, mode) when mode in [:none, :destructive] do
    %{state | approval_mode: mode, approval_touched?: true}
  end

  @doc "Updates the drafted `:agent_sandbox_enabled` toggle."
  @spec set_sandbox_enabled(t(), boolean()) :: t()
  def set_sandbox_enabled(%__MODULE__{} = state, enabled?) when is_boolean(enabled?) do
    %{state | sandbox_enabled?: enabled?, sandbox_touched?: true}
  end

  @doc "Updates the preferred optional extension source (`:hex` or `:git`)."
  @spec set_extension_source(t(), extension_source()) :: t()
  def set_extension_source(%__MODULE__{} = state, source) when source in [:hex, :git] do
    %{state | extension_source: source, extension_source_touched?: true}
  end

  @doc "Applies an async `Minga.CLI.Installer.inspect_cli/1` probe matching `ref`."
  @spec apply_cli_installer_probe(t(), reference(), Installer.status(), Installer.opts()) :: t()
  def apply_cli_installer_probe(%__MODULE__{cli_probe_ref: ref} = state, ref, status, opts)
      when is_reference(ref) do
    already? = match?({:already_installed, _path, _source}, status)
    note = Installer.status_note(status, opts)

    %{
      state
      | cli_status: status,
        cli_already_installed?: already?,
        install_cli?: if(already?, do: false, else: state.install_cli?),
        cli_status_note: note,
        cli_probe_ref: nil
    }
  end

  def apply_cli_installer_probe(%__MODULE__{} = state, _stale_ref, _status, _opts), do: state

  @doc "Applies an async `SandboxBackend.Resolver.select/1` probe matching `ref`."
  @spec apply_sandbox_probe(t(), reference(), sandbox_probe_result(), boolean()) :: t()
  def apply_sandbox_probe(%__MODULE__{sandbox_probe_ref: ref} = state, ref, result, fail_closed?)
      when is_reference(ref) and is_boolean(fail_closed?) do
    {available?, note} = format_sandbox_probe(result, fail_closed?)

    %{
      state
      | sandbox_available?: available?,
        sandbox_fail_if_unavailable?: fail_closed?,
        sandbox_status_note: note,
        sandbox_probe_ref: nil
    }
  end

  def apply_sandbox_probe(%__MODULE__{} = state, _stale_ref, _result, _fail_closed?), do: state

  @doc "Builds a human-readable sandbox availability note explaining effective unconfined vs fail-closed behavior."
  @spec format_sandbox_probe(sandbox_probe_result(), boolean()) :: {boolean(), String.t()}
  def format_sandbox_probe({:ok, backend}, _fail_closed?) do
    label = sandbox_backend_label(backend)
    {true, "#{label} is available to confine shell commands."}
  end

  def format_sandbox_probe({:error, _reason, detail}, true) do
    {false,
     "Sandbox unavailable (#{detail}). Commands will be refused (fail-closed) because agent_sandbox_fail_if_unavailable is enabled."}
  end

  def format_sandbox_probe({:error, _reason, detail}, false) do
    {false, "Sandbox unavailable (#{detail}). Commands will run unconfined with a warning."}
  end

  @doc "Returns existing selected extensions whose declaration source should switch under the user's explicit source selection."
  @spec switched_extensions(
          t(),
          MapSet.t(OnboardingExtensions.extension_id()),
          MapSet.t(OnboardingExtensions.extension_id())
        ) :: [OnboardingExtensions.extension_id()]
  def switched_extensions(%__MODULE__{extension_source_touched?: false}, _initial, _selected),
    do: []

  def switched_extensions(%__MODULE__{} = state, initial_plugins, selected_plugins) do
    initial_plugins
    |> MapSet.intersection(selected_plugins)
    |> MapSet.to_list()
    |> Enum.filter(fn id ->
      existing_source = Map.get(state.initial_extension_sources, id, :unknown)
      target_source = OnboardingExtensions.effective_source(id, state.extension_source)
      existing_source in [:hex, :git] and existing_source != target_source
    end)
    |> Enum.sort()
  end

  @doc "Computes the ordered `ON FINISH` `{id, label}` task list shared by idle preview and Finish execution."
  @spec plan_tasks(map()) :: [{String.t(), String.t()}]
  def plan_tasks(info) do
    save_label =
      if info.has_gateway?, do: "Save config.exs and gateway credential", else: "Save config.exs"

    [{"apply_config", "Apply settings"}, {"save_config", save_label}]
    |> maybe_add_task(info.changed_extensions != [], {"extensions", "Save extensions"})
    |> maybe_add_task(info.has_mcp_harnesses?, {"mcp_harnesses", "Register MCP harnesses"})
    |> maybe_add_task(info.has_ssh_bootstrap?, {"ssh_bootstrap", "Bootstrap remote hosts"})
    |> maybe_add_task(
      info.install_cli? or info.cli_already_installed?,
      {"cli_launcher", "Install minga CLI"}
    )
    |> Enum.reverse()
  end

  @doc "Projects pending `ON FINISH` checklist rows for display before Finish runs."
  @spec preview_tasks(map()) :: [FinishTask.t()]
  def preview_tasks(info) do
    info
    |> plan_tasks()
    |> Enum.reject(fn {id, _label} ->
      id == "cli_launcher" and info.cli_already_installed? and not info.install_cli?
    end)
    |> Enum.map(fn {id, label} ->
      %FinishTask{id: id, label: label, status: :pending, detail: ""}
    end)
  end

  @doc "Freezes the ordered `ON FINISH` task graph at the start of a Finish attempt, reusing the prior plan only when `reuse_plan?: true` (post-Save retry)."
  @spec freeze_plan(t(), map()) :: {frozen_plan(), [FinishTask.t()]}
  def freeze_plan(%__MODULE__{frozen_plan: %{} = plan} = state, %{reuse_plan?: true}) do
    tasks = running_tasks_for_retry(plan, state)
    {plan, tasks}
  end

  def freeze_plan(%__MODULE__{} = state, info) do
    tasks = plan_tasks(info)

    plan = %{
      has_gateway?: info.has_gateway?,
      changed_extensions: info.changed_extensions,
      added_extensions: info.added_extensions,
      removed_extensions: info.removed_extensions,
      switched_extensions: info.switched_extensions,
      install_cli?: info.install_cli?,
      cli_already_installed?: info.cli_already_installed?,
      cli_status_note: state.cli_status_note,
      has_mcp_harnesses?: info.has_mcp_harnesses?,
      has_ssh_bootstrap?: info.has_ssh_bootstrap?,
      tasks: tasks
    }

    initial_rows =
      Enum.map(tasks, fn {id, label} ->
        {status, detail} =
          if id == "save_config" do
            {:running, "Saving..."}
          else
            {:pending, "Waiting for Save config.exs"}
          end

        %FinishTask{id: id, label: label, status: status, detail: detail}
      end)

    {plan, initial_rows}
  end

  @doc "Applies the outcome of a Finish or Retry attempt onto the frozen checklist rows, preserving completed and background tasks."
  @spec apply_checklist_outcome(t(), frozen_plan(), map()) :: t()
  def apply_checklist_outcome(%__MODULE__{} = state, plan, outcome_info) do
    save_ok? = Map.fetch!(outcome_info, :save_ok?)
    apply_status = Map.fetch!(outcome_info, :apply_status)
    apply_detail = Map.get(outcome_info, :apply_detail, "")
    apply_override_note = Map.get(outcome_info, :apply_override_note, "")
    restart_pending? = Map.get(outcome_info, :restart_pending?, false)
    restart_summary = Map.get(outcome_info, :restart_summary, "")
    save_detail = Map.get(outcome_info, :save_detail, "")

    apply_already_done? =
      MapSet.member?(state.completed_task_ids, "apply_config") or
        MapSet.member?(state.saved_launch_task_ids, "apply_config")

    initial_mem = %{
      done: state.completed_task_ids,
      bg: state.background_task_ids,
      sl: state.saved_launch_task_ids,
      cli_done: state.cli_completed?,
      cli_err: nil,
      apply_detail: state.last_apply_detail
    }

    {final_mem, rows} =
      Enum.reduce(plan.tasks, {initial_mem, []}, fn {id, label}, {mem, rows_acc} ->
        {status, detail, next_cli_done, next_cli_err} =
          resolve_task_row(id, outcome_info, plan, mem)

        {done_acc, bg_acc, sl_acc} = record_task_memory(id, status, mem.done, mem.bg, mem.sl)

        next_mem = %{
          done: done_acc,
          bg: bg_acc,
          sl: sl_acc,
          cli_done: next_cli_done,
          cli_err: next_cli_err,
          apply_detail: mem.apply_detail
        }

        row = %FinishTask{id: id, label: label, status: status, detail: detail}
        {next_mem, [row | rows_acc]}
      end)

    apply_done? =
      apply_status in [:done, :saved_for_next_launch] or
        MapSet.member?(final_mem.done, "apply_config") or
        MapSet.member?(final_mem.sl, "apply_config")

    {next_apply_detail, next_override_note} =
      cond do
        apply_already_done? ->
          {state.last_apply_detail, state.last_apply_override_note}

        apply_status in [:done, :saved_for_next_launch] ->
          {apply_detail, apply_override_note}

        true ->
          {"", ""}
      end

    %{
      state
      | frozen_plan: plan,
        finish_tasks: Enum.reverse(rows),
        completed_task_ids: final_mem.done,
        background_task_ids: final_mem.bg,
        saved_launch_task_ids: final_mem.sl,
        cli_completed?: final_mem.cli_done,
        cli_last_error: final_mem.cli_err,
        last_apply_done?: apply_done?,
        last_apply_detail: next_apply_detail,
        last_apply_override_note: next_override_note,
        last_restart_pending?: state.last_restart_pending? or restart_pending?,
        last_restart_summary:
          if(restart_summary != "", do: restart_summary, else: state.last_restart_summary),
        last_save_detail: if(save_ok?, do: save_detail, else: state.last_save_detail)
    }
  end

  @doc "Returns true when Retry needs to re-run Apply (false once Apply has succeeded)."
  @spec retry_needs_apply?(t(), boolean()) :: boolean()
  def retry_needs_apply?(%__MODULE__{last_apply_done?: apply_done?}, _mcp_needs_retry?) do
    not apply_done?
  end

  @doc "Returns true when Retry needs to run the CLI symlink installer."
  @spec retry_needs_cli?(t()) :: boolean()
  def retry_needs_cli?(%__MODULE__{frozen_plan: %{install_cli?: true}, cli_completed?: false}),
    do: true

  def retry_needs_cli?(%__MODULE__{}), do: false

  @doc "Builds the semantic `ExtrasSection` render model for `gui_onboarding` (`0xBE`)."
  @spec to_render_model(
          t(),
          MapSet.t(OnboardingExtensions.extension_id()),
          boolean(),
          [FinishTask.t()]
        ) :: ExtrasSection.t()
  def to_render_model(%__MODULE__{} = state, selected_plugins, active_step?, preview_tasks \\ []) do
    extensions =
      Enum.map(OnboardingExtensions.extras(), fn entry ->
        %ExtensionOption{
          id: entry.wire_id,
          label: entry.name,
          recommended?: entry.recommended?,
          selected?: MapSet.member?(selected_plugins, entry.id),
          supports_hex?: OnboardingExtensions.supports_hex?(entry.id),
          supported_sources_note: entry.supported_sources_note
        }
      end)

    tasks =
      cond do
        state.finish_tasks != [] -> state.finish_tasks
        active_step? -> preview_tasks
        true -> []
      end

    %ExtrasSection{
      install_cli?: state.install_cli?,
      cli_already_installed?: state.cli_already_installed?,
      cli_status_note: state.cli_status_note,
      approval_mode: state.approval_mode,
      sandbox_enabled?: state.sandbox_enabled?,
      sandbox_available?: state.sandbox_available?,
      sandbox_status_note: state.sandbox_status_note,
      sandbox_tooltip: state.sandbox_tooltip,
      extension_source: state.extension_source,
      extensions: extensions,
      finish_tasks: tasks
    }
  end

  @doc "Advances the frozen `ON FINISH` checklist at the Save milestone so `save_config` shows `:done`, `apply_config` shows `:running`, and unfinished downstream rows stay `:blocked`."
  @spec mark_save_succeeded(t()) :: t()
  def mark_save_succeeded(%__MODULE__{frozen_plan: nil} = state), do: state

  def mark_save_succeeded(%__MODULE__{frozen_plan: plan} = state) do
    save_detail =
      if plan.has_gateway?,
        do: "Saved config.exs and gateway credential",
        else: "Saved config.exs and cleared gui_settings.exs"

    rows =
      Enum.map(state.finish_tasks, fn task ->
        advance_row_on_save(task, save_detail)
      end)

    %{
      state
      | finish_tasks: rows,
        completed_task_ids: MapSet.put(state.completed_task_ids, "save_config"),
        last_save_detail: save_detail
    }
  end

  @spec advance_row_on_save(FinishTask.t(), String.t()) :: FinishTask.t()
  defp advance_row_on_save(%FinishTask{id: "save_config"} = task, save_detail) do
    %{task | status: :done, detail: save_detail}
  end

  defp advance_row_on_save(%FinishTask{id: "apply_config"} = task, _save_detail) do
    %{task | status: :running, detail: "Applying..."}
  end

  defp advance_row_on_save(%FinishTask{status: status} = task, _save_detail)
       when status in [:done, :background, :saved_for_next_launch] do
    task
  end

  defp advance_row_on_save(%FinishTask{} = task, _save_detail) do
    %{task | status: :blocked, detail: "Waiting for Apply settings"}
  end

  @doc "Records SSH bootstrap hosts as dispatched (`:background`) in the frozen checklist."
  @spec mark_ssh_dispatched(t()) :: t()
  def mark_ssh_dispatched(%__MODULE__{} = state) do
    rows =
      Enum.map(state.finish_tasks, fn
        %FinishTask{id: "ssh_bootstrap"} = task ->
          %{task | status: :background, detail: "Continuing in background"}

        other ->
          other
      end)

    %{
      state
      | finish_tasks: rows,
        background_task_ids: MapSet.put(state.background_task_ids, "ssh_bootstrap")
    }
  end

  @doc "Clears any stale running state when the Finish worker crashes unexpectedly."
  @spec mark_tasks_after_crash(t(), boolean()) :: t()
  def mark_tasks_after_crash(%__MODULE__{frozen_plan: nil} = state, _saved?), do: state

  def mark_tasks_after_crash(%__MODULE__{} = state, saved?) do
    rows =
      Enum.map(state.finish_tasks, fn %FinishTask{id: id, status: status} = task ->
        cond do
          status in [:done, :background, :saved_for_next_launch] ->
            task

          not saved? and id == "save_config" ->
            %{task | status: :failed, detail: "Save worker stopped unexpectedly"}

          not saved? ->
            %{task | status: :blocked, detail: "Waiting for Save config.exs"}

          status == :running ->
            %{task | status: :failed, detail: "Worker stopped unexpectedly"}

          true ->
            task
        end
      end)

    %{state | finish_tasks: rows}
  end

  @doc "Builds a truthful `FinishResult` when Finish completes or fails with Step 5 checklist tasks."
  @spec combine_finish_result(
          FinishResult.t(),
          t(),
          {:ok, String.t()} | {:error, String.t()} | :skipped
        ) ::
          {FinishResult.t(), :ok | :error}
  def combine_finish_result(base_result, _state, :skipped) do
    tag = if base_result.phase == :completed, do: :ok, else: :error
    {base_result, tag}
  end

  def combine_finish_result(base_result, _state, {:ok, _detail}) do
    tag = if base_result.phase == :completed, do: :ok, else: :error
    {base_result, tag}
  end

  def combine_finish_result(
        %FinishResult{apply_outcome: :pending} = save_failure,
        _state,
        {:error, _cli_err}
      ) do
    {save_failure, :error}
  end

  def combine_finish_result(%FinishResult{} = base_result, _state, {:error, cli_err}) do
    recovery =
      cond do
        base_result.phase == :failed and base_result.recovery_text != "" ->
          "#{base_result.recovery_text} CLI install failed: #{cli_err}"

        base_result.recovery_text != "" ->
          "#{base_result.recovery_text} CLI install failed: #{cli_err} Choose Retry failed or continue to Home."

        true ->
          "#{cli_err} Choose Retry failed or continue to Home."
      end

    status =
      if base_result.phase == :failed do
        base_result.status_text
      else
        "Setup saved; minga CLI install failed"
      end

    result = %FinishResult{
      phase: :failed,
      apply_outcome: :partially_applied,
      status_text: status,
      recovery_text: recovery,
      restart_summary: base_result.restart_summary,
      can_retry?: true,
      can_open_home?: false,
      can_continue_to_home?: true
    }

    {result, :error}
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec resolve_task_row(String.t(), map(), frozen_plan(), map()) ::
          {FinishTask.status(), String.t(), boolean(), String.t() | nil}
  defp resolve_task_row("save_config", %{save_ok?: true} = info, _plan, mem) do
    detail = Map.get(info, :save_detail, "")
    {:done, if(detail == "", do: "Saved", else: detail), mem.cli_done, nil}
  end

  defp resolve_task_row("save_config", %{save_ok?: false} = info, _plan, mem) do
    detail = Map.get(info, :save_detail, "")
    {:failed, if(detail == "", do: "Save failed", else: detail), mem.cli_done, nil}
  end

  defp resolve_task_row(_id, %{save_ok?: false}, _plan, mem) do
    {:blocked, "Waiting for Save config.exs", mem.cli_done, nil}
  end

  defp resolve_task_row("apply_config", info, _plan, mem) do
    cond do
      MapSet.member?(mem.done, "apply_config") ->
        detail = if mem.apply_detail == "", do: "Applied live", else: mem.apply_detail
        {:done, detail, mem.cli_done, nil}

      MapSet.member?(mem.sl, "apply_config") ->
        detail = if mem.apply_detail == "", do: "Saved for next launch", else: mem.apply_detail
        {:saved_for_next_launch, detail, mem.cli_done, nil}

      true ->
        {Map.fetch!(info, :apply_status), Map.get(info, :apply_detail, ""), mem.cli_done, nil}
    end
  end

  defp resolve_task_row("extensions", info, _plan, mem) do
    if apply_failed?(info, mem) do
      {:blocked, "Waiting for Apply settings", mem.cli_done, nil}
    else
      {:saved_for_next_launch, "Saved for next launch", mem.cli_done, nil}
    end
  end

  defp resolve_task_row("mcp_harnesses", info, _plan, mem) do
    mcp_status = Map.get(info, :mcp_status, :skipped)

    cond do
      MapSet.member?(mem.done, "mcp_harnesses") ->
        {:done, "Configured", mem.cli_done, nil}

      mcp_status == :skipped and apply_failed?(info, mem) ->
        {:blocked, "Waiting for Apply settings", mem.cli_done, nil}

      mcp_status == :skipped ->
        {:blocked, "Waiting for MCP mode confirmation", mem.cli_done, nil}

      true ->
        {mcp_status, Map.get(info, :mcp_detail, ""), mem.cli_done, nil}
    end
  end

  defp resolve_task_row("ssh_bootstrap", info, _plan, mem) do
    cond do
      Map.get(info, :ssh_dispatched?, false) or MapSet.member?(mem.bg, "ssh_bootstrap") ->
        {:background, "Continuing in background", mem.cli_done, nil}

      apply_failed?(info, mem) ->
        {:blocked, "Waiting for Apply settings", mem.cli_done, nil}

      true ->
        {:pending, "Starts when you open Home", mem.cli_done, nil}
    end
  end

  defp resolve_task_row("cli_launcher", info, plan, mem) do
    resolve_cli_row(
      Map.get(info, :cli_result, :skipped),
      mem.cli_done,
      plan,
      mem.done,
      apply_failed?(info, mem)
    )
  end

  @spec apply_failed?(map(), map()) :: boolean()
  defp apply_failed?(info, mem) do
    not MapSet.member?(mem.done, "apply_config") and
      not MapSet.member?(mem.sl, "apply_config") and
      Map.fetch!(info, :apply_status) not in [:done, :saved_for_next_launch]
  end

  @spec resolve_cli_row(
          {:ok, String.t()} | {:error, String.t()} | :skipped,
          boolean(),
          frozen_plan(),
          MapSet.t(String.t()),
          boolean()
        ) :: {FinishTask.status(), String.t(), boolean(), String.t() | nil}
  defp resolve_cli_row(_cli_result, true, _plan, _done_acc, _apply_failed?),
    do: {:done, "Already completed", true, nil}

  defp resolve_cli_row({:ok, detail}, _cli_done, _plan, _done_acc, _apply_failed?),
    do: {:done, detail, true, nil}

  defp resolve_cli_row({:error, message}, _cli_done, _plan, _done_acc, _apply_failed?),
    do: {:failed, message, false, message}

  defp resolve_cli_row(:skipped, _cli_done, plan, done_acc, apply_failed?) do
    cond do
      MapSet.member?(done_acc, "cli_launcher") ->
        {:done, "Already completed", true, nil}

      plan.cli_already_installed? ->
        {:done, plan.cli_status_note, true, nil}

      apply_failed? ->
        {:blocked, "Waiting for Apply settings", false, nil}

      true ->
        {:pending, "Ready to link minga CLI", false, nil}
    end
  end

  @spec record_task_memory(
          String.t(),
          FinishTask.status(),
          MapSet.t(String.t()),
          MapSet.t(String.t()),
          MapSet.t(String.t())
        ) :: {MapSet.t(String.t()), MapSet.t(String.t()), MapSet.t(String.t())}
  defp record_task_memory(id, :done, done, bg, sl), do: {MapSet.put(done, id), bg, sl}
  defp record_task_memory(id, :background, done, bg, sl), do: {done, MapSet.put(bg, id), sl}

  defp record_task_memory(id, :saved_for_next_launch, done, bg, sl),
    do: {done, bg, MapSet.put(sl, id)}

  defp record_task_memory(_id, _other, done, bg, sl), do: {done, bg, sl}

  @spec running_tasks_for_retry(frozen_plan(), t()) :: [FinishTask.t()]
  defp running_tasks_for_retry(plan, state) do
    existing = Map.new(state.finish_tasks, fn task -> {task.id, task} end)

    Enum.map(plan.tasks, fn {id, label} ->
      case Map.get(existing, id) do
        %FinishTask{status: status} = task
        when status in [:done, :background, :saved_for_next_launch] ->
          task

        %FinishTask{status: status} when status in [:failed, :blocked, :pending] ->
          %FinishTask{id: id, label: label, status: :running, detail: "Retrying..."}

        _other ->
          %FinishTask{id: id, label: label, status: :running, detail: "Retrying..."}
      end
    end)
  end

  @spec maybe_add_task([{String.t(), String.t()}], boolean(), {String.t(), String.t()}) ::
          [{String.t(), String.t()}]
  defp maybe_add_task(list, true, item), do: [item | list]
  defp maybe_add_task(list, false, _item), do: list

  @spec detect_initial_sources(%{optional(OnboardingExtensions.extension_id()) => String.t()}) ::
          %{
            optional(OnboardingExtensions.extension_id()) =>
              OnboardingExtensions.detected_source()
          }
  defp detect_initial_sources(hydrated_extensions) when is_map(hydrated_extensions) do
    Map.new(hydrated_extensions, fn {id, line} ->
      {id, OnboardingExtensions.source_of_line(line)}
    end)
  end

  @spec infer_default_source(%{
          optional(OnboardingExtensions.extension_id()) => OnboardingExtensions.detected_source()
        }) :: extension_source()
  defp infer_default_source(initial_sources) do
    sources = Map.values(initial_sources)

    if :git in sources and :hex not in sources do
      :git
    else
      :hex
    end
  end

  @spec normalize_approval_option(term()) :: approval_option() | nil
  defp normalize_approval_option(mode) when mode in [:none, :destructive, :all], do: mode
  defp normalize_approval_option(_other), do: nil

  @spec approval_option_to_mode(approval_option()) :: approval_mode()
  defp approval_option_to_mode(:none), do: :none
  defp approval_option_to_mode(:destructive), do: :destructive
  defp approval_option_to_mode(:all), do: :all_preserved

  @spec normalize_boolean(term()) :: boolean() | nil
  defp normalize_boolean(value) when is_boolean(value), do: value
  defp normalize_boolean(_other), do: nil

  @spec sandbox_backend_label(module()) :: String.t()
  defp sandbox_backend_label(MingaAgent.Tools.SandboxBackend.SandboxExec),
    do: "Seatbelt (sandbox-exec)"

  defp sandbox_backend_label(MingaAgent.Tools.SandboxBackend.Bubblewrap),
    do: "Bubblewrap (bwrap)"

  defp sandbox_backend_label(other) do
    other |> Module.split() |> List.last()
  end
end
