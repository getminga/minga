defmodule MingaEditor.Commands.Onboarding do
  @moduledoc """
  Orchestrates the `Servus.` onboarding wizard lifecycle (#6085).

  Handles strict first-run gating, `:setup` opening with pre-wizard rollback snapshots, live in-memory previews, atomic `config.exs` writes with synchronous `gui_settings.exs` key clearing and rollback on failure, first-run minimal-default skip writes, cancel rollback, and clipboard copy of the config preview.
  """

  alias Minga.Config.Loader
  alias Minga.Config.OnboardingWriter
  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.Project
  alias MingaEditor.AgentLifecycle
  alias MingaEditor.Commands.Launchpad, as: LaunchpadCommands
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Effects.OnboardingSave
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Startup
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Appearance
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.Onboarding
  alias MingaEditor.UI.Theme

  @type state :: EditorState.t()

  @doc "Opens the onboarding wizard if none is blocked by a conflict or quit prompt."
  @spec open(state(), keyword()) :: state()
  def open(%EditorState{} = state, opts \\ []) do
    origin = Keyword.get(opts, :origin, :setup)
    config_path = Keyword.get_lazy(opts, :config_path, &resolved_config_path/0)
    gui_settings_path = Keyword.get_lazy(opts, :gui_settings_path, &resolved_gui_settings_path/0)
    available_fonts = Keyword.get(opts, :available_fonts, [])

    snapshot = capture_snapshot(state)

    onboarding =
      Onboarding.new(
        origin: origin,
        config_path: config_path,
        gui_settings_path: gui_settings_path,
        rollback_snapshot: snapshot,
        available_fonts: available_fonts
      )

    case ModalWorkflow.open_result(state, {:onboarding, onboarding}) do
      {:ok, opened} ->
        if onboarding.font_family != snapshot.font_family or onboarding.custom_font_selected? do
          preview_font(opened, onboarding, [:font_family])
        else
          opened
        end

      {:error, :modal_busy} ->
        state
    end
  end

  @doc """
  Opens first-run onboarding ONLY when all four strict conditions hold:
  GUI launch (not headless/TUI/Storyboard/driver), no CLI file/dir arg, neither `config.exs` nor `gui_settings.exs` exists at `Minga.Config.Loader` paths, and no known projects or saved sessions exist.
  """
  @spec maybe_open_first_run(state(), keyword()) :: state()
  def maybe_open_first_run(%EditorState{} = state, opts \\ []) do
    facts = build_first_run_facts(state, opts)

    if state.workspace.buffers.active == nil and state.workspace.buffers.list == [] and
         Onboarding.should_auto_open?(facts) do
      open(state,
        origin: :first_run,
        config_path: facts.config_path,
        gui_settings_path: facts.gui_settings_path,
        available_fonts: Keyword.get(opts, :available_fonts, [])
      )
    else
      state
    end
  end

  @doc "Builds the explicit facts map evaluated by `MingaEditor.State.Onboarding.should_auto_open?/1`."
  @spec build_first_run_facts(state(), keyword()) :: Onboarding.first_run_facts()
  def build_first_run_facts(%EditorState{} = state, opts \\ []) do
    infer? =
      Keyword.get_lazy(opts, :infer_startup, fn ->
        Application.get_env(:minga, :infer_startup_project_root, true)
      end)

    startup_file =
      Keyword.get_lazy(opts, :startup_file, fn ->
        if infer?, do: Minga.CLI.startup_file()
      end)

    startup_directory =
      Keyword.get_lazy(opts, :startup_directory, fn ->
        if infer?, do: Minga.CLI.startup_directory()
      end)

    config_path = Keyword.get_lazy(opts, :config_path, &resolved_config_path/0)
    gui_settings_path = Keyword.get_lazy(opts, :gui_settings_path, &resolved_gui_settings_path/0)
    known_projects = Keyword.get_lazy(opts, :known_projects, fn -> safe_known_projects(state) end)
    session_dir = Keyword.get_lazy(opts, :session_dir, &resolved_session_dir/0)

    storyboard? =
      Keyword.get_lazy(opts, :storyboard?, fn ->
        state.session.storyboard? or Application.get_env(:minga, :storyboard, false)
      end)

    env_fn = Keyword.get(opts, :env_fn, &System.get_env/1)

    driver? =
      Keyword.get_lazy(opts, :driver?, fn ->
        match?(val when is_binary(val) and val != "", env_fn.("MINGA_DRIVER_SOCKET"))
      end)

    %{
      backend: state.frontend.backend,
      gui?: Capabilities.gui?(state.frontend.capabilities),
      startup_file: startup_file,
      startup_directory: startup_directory,
      config_path: config_path,
      gui_settings_path: gui_settings_path,
      known_projects: known_projects,
      session_dir: session_dir,
      storyboard?: storyboard?,
      driver?: driver?
    }
  end

  @doc "Jumps directly to a registered step while preserving drafts."
  @spec select_step(state(), Onboarding.step_id() | String.t()) :: state()
  def select_step(state, step_id) do
    update_onboarding(state, &Onboarding.select_step(&1, step_id))
  end

  @doc "Advances to the next registered step."
  @spec next(state()) :: state()
  def next(state) do
    update_onboarding(state, &Onboarding.next/1)
  end

  @doc "Moves back to the previous registered step."
  @spec back(state()) :: state()
  def back(state) do
    update_onboarding(state, &Onboarding.back/1)
  end

  @doc "Updates the draft editing model and previews it live in memory."
  @spec set_editing_model(state(), :vim | :cua) :: state()
  def set_editing_model(state, model) when model in [:vim, :cua] do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_editing_model(onboarding, model)

      state
      |> put_onboarding(updated)
      |> preview_editing_model(model)
    end)
  end

  @doc "Updates the draft theme and previews it live in memory."
  @spec set_theme(state(), String.t() | atom()) :: state()
  def set_theme(state, theme_id) when is_binary(theme_id) do
    case resolve_theme_atom(theme_id) do
      {:ok, theme_atom} -> set_theme(state, theme_atom)
      :error -> state
    end
  end

  def set_theme(state, theme_atom) when is_atom(theme_atom) do
    with_idle_onboarding(state, fn onboarding ->
      case Theme.get(theme_atom) do
        {:ok, %Theme{} = theme} ->
          updated = Onboarding.set_theme(onboarding, theme_atom)

          state
          |> put_onboarding(updated)
          |> preview_theme(theme_atom, theme)

        :error ->
          state
      end
    end)
  end

  @doc "Selects an installed/bundled font family, or `\"\"` for custom font mode, and previews live."
  @spec set_font_family(state(), String.t()) :: state()
  def set_font_family(state, family) when is_binary(family) do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_font_family(onboarding, family)

      state
      |> put_onboarding(updated)
      |> preview_font(updated, [:font_family])
    end)
  end

  @doc "Focuses or blurs the custom font text input."
  @spec set_custom_font_focus(state(), boolean()) :: state()
  def set_custom_font_focus(state, focused?) when is_boolean(focused?) do
    update_onboarding(state, &Onboarding.set_custom_font_focus(&1, focused?))
  end

  @doc "Updates the custom font text input and previews matching font or monospace fallback live."
  @spec set_custom_font_change(state(), String.t()) :: state()
  def set_custom_font_change(state, text) when is_binary(text) do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_custom_font_text(onboarding, text)

      state
      |> put_onboarding(updated)
      |> preview_font(updated, [:font_family])
    end)
  end

  @doc "Sets the draft font size (clamped to `6..72` pt) and previews it live."
  @spec set_font_size(state(), integer()) :: state()
  def set_font_size(state, size) when is_integer(size) do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_font_size(onboarding, size)

      state
      |> put_onboarding(updated)
      |> preview_font(updated, [:font_size])
    end)
  end

  @doc "Sets the draft font ligatures toggle and previews it live."
  @spec set_font_ligatures(state(), boolean()) :: state()
  def set_font_ligatures(state, enabled?) when is_boolean(enabled?) do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_font_ligatures(onboarding, enabled?)

      state
      |> put_onboarding(updated)
      |> preview_font(updated, [:font_ligatures])
    end)
  end

  @doc "Stores frontend-reported monospace font families and updates `custom_font_status`."
  @spec set_available_fonts(state(), String.t() | [String.t()]) :: state()
  def set_available_fonts(state, families) do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_available_fonts(onboarding, families)

      state
      |> put_onboarding(updated)
      |> preview_font(updated, [:font_family])
    end)
  end

  @doc "Copies the generated `config.exs` preview text to the clipboard."
  @spec copy_config_preview(state()) :: state()
  def copy_config_preview(state) do
    with_onboarding(state, fn onboarding ->
      text = OnboardingWriter.preview_text(Onboarding.draft_options(onboarding))
      Minga.Clipboard.write(text, state.interaction.clipboard_server)
      state
    end)
  catch
    :exit, _ -> state
  end

  @doc """
  Cancels onboarding.

  On `:setup`, immediately restores all pre-wizard options in memory and leaves `config.exs` and `gui_settings.exs` untouched on disk.
  On `:first_run`, writes the minimal default `config.exs` via `skip/1` so subsequent launches never loop back into onboarding.
  """
  @spec cancel(state(), keyword()) :: state()
  def cancel(state, opts \\ []) do
    with_onboarding(state, fn
      %Onboarding{saving?: true} ->
        state

      %Onboarding{origin: :first_run} ->
        skip(state, opts)

      %Onboarding{origin: :setup} = onboarding ->
        state
        |> restore_snapshot(onboarding.rollback_snapshot)
        |> ModalWorkflow.close()
    end)
  end

  @doc """
  Skips onboarding with defaults.

  On `:first_run`, writes a clean minimal default `config.exs` before entering `*home*`.
  If writing fails, keeps the wizard open with an inline `save_error`.
  On `:setup`, behaves as `cancel/2` without touching disk.
  """
  @spec skip(state(), keyword()) :: state()
  def skip(state, _opts \\ []) do
    with_onboarding(state, fn
      %Onboarding{saving?: true} ->
        state

      %Onboarding{origin: :setup} = onboarding ->
        state
        |> restore_snapshot(onboarding.rollback_snapshot)
        |> ModalWorkflow.close()

      %Onboarding{origin: :first_run} = onboarding ->
        case OnboardingWriter.write(%{}, path: onboarding.config_path, mode: :minimal) do
          :ok ->
            state
            |> restore_snapshot(onboarding.rollback_snapshot)
            |> ModalWorkflow.close()

          {:error, reason} ->
            error = OnboardingWriter.format_error(onboarding.config_path, reason)
            put_onboarding(state, Onboarding.set_save_error(onboarding, error))
        end
    end)
  end

  @doc """
  Persists onboarding choices atomically to `config.exs` and clears overlapping keys from `gui_settings.exs`.

  When `state.effect_scheduler` is running, dispatches the coordinated write off the Editor process via `MingaEditor.Effects.OnboardingSave` and guards duplicate Finish actions while saving. When `effect_scheduler` is `nil` (direct state unit tests), executes the effect synchronously.
  """
  @spec finish(state(), keyword()) :: state()
  def finish(state, opts \\ []) do
    writer_server = Keyword.get(opts, :writer_server, Writer)
    config_write_opts = Keyword.get(opts, :config_write_opts, [])

    with_onboarding(state, fn
      %Onboarding{saving?: true} ->
        state

      %Onboarding{} = onboarding ->
        finish_when_idle(state, onboarding, writer_server, config_write_opts)
    end)
  end

  @spec finish_when_idle(state(), Onboarding.t(), GenServer.server(), keyword()) :: state()
  defp finish_when_idle(state, onboarding, writer_server, config_write_opts) do
    cond do
      Interaction.onboarding_save?(state.interaction) ->
        state

      quit_in_progress?(state) ->
        put_onboarding(
          state,
          Onboarding.set_save_error(
            onboarding,
            "Quit in progress. Cancel quit or wait for it to finish before saving setup."
          )
        )

      true ->
        draft = Onboarding.draft_options(onboarding)

        request =
          OnboardingSave.request(
            onboarding.config_path,
            onboarding.gui_settings_path,
            draft,
            writer_server,
            config_write_opts
          )

        dispatch_finish(state, onboarding, request)
    end
  end

  @spec quit_in_progress?(state()) :: boolean()
  defp quit_in_progress?(%{session: %{application_quit: app_quit, pending_quit: pending}}) do
    app_quit != :idle or pending != nil
  end

  defp quit_in_progress?(_state), do: false

  @spec dispatch_finish(state(), Onboarding.t(), MingaEditor.Effect.Request.t()) :: state()
  defp dispatch_finish(%EditorState{effect_scheduler: nil} = state, onboarding, request) do
    saving_onb = Onboarding.begin_save(onboarding, request.id)

    saving_state =
      state
      |> put_onboarding(saving_onb)
      |> EditorState.start_onboarding_save(request.id, saving_onb)

    outcome =
      case OnboardingSave.run(request.effect) do
        {:ok, result} -> Outcome.completed(request, result)
        {:error, reason} -> Outcome.failed(request, reason)
      end

    {next_state, _outcome} = OnboardingSave.apply(saving_state, outcome)
    next_state
  end

  defp dispatch_finish(%EditorState{effect_scheduler: scheduler} = state, onboarding, request) do
    case EffectScheduler.schedule(scheduler, request) do
      {:ok, _id, _disposition} ->
        saving_onb = Onboarding.begin_save(onboarding, request.id)

        state
        |> put_onboarding(saving_onb)
        |> EditorState.start_onboarding_save(request.id, saving_onb)

      {:error, reason} when reason in [:already_admitted, :queue_full] ->
        state

      {:error, reason} ->
        message = OnboardingWriter.format_error(onboarding.config_path, reason)
        put_onboarding(state, Onboarding.finish_save_error(onboarding, message))
    end
  catch
    :exit, reason ->
      message = OnboardingWriter.format_error(onboarding.config_path, reason)
      put_onboarding(state, Onboarding.finish_save_error(onboarding, message))
  end

  # ── State helpers ─────────────────────────────────────────────────────────

  @spec with_idle_onboarding(state(), (Onboarding.t() -> state())) :: state()
  defp with_idle_onboarding(state, fun) do
    with_onboarding(state, fn
      %Onboarding{saving?: true} -> state
      onboarding -> fun.(onboarding)
    end)
  end

  @spec with_onboarding(state(), (Onboarding.t() -> state())) :: state()
  defp with_onboarding(
         %EditorState{
           shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
         },
         fun
       ) do
    fun.(onb)
  end

  defp with_onboarding(state, _fun), do: state

  @spec update_onboarding(state(), (Onboarding.t() -> Onboarding.t())) :: state()
  defp update_onboarding(state, fun) do
    with_onboarding(state, fn
      %Onboarding{saving?: true} -> state
      onboarding -> put_onboarding(state, fun.(onboarding))
    end)
  end

  @spec put_onboarding(state(), Onboarding.t()) :: state()
  defp put_onboarding(state, %Onboarding{} = onboarding) do
    ModalWorkflow.transition(state, {:onboarding, onboarding})
  end

  @spec capture_snapshot(state()) :: Onboarding.rollback_snapshot()
  defp capture_snapshot(%EditorState{} = state) do
    opts = state.interaction.options_server
    open_seq = System.unique_integer([:monotonic, :positive])

    preview_seqs =
      Map.new(
        [:editing_model, :theme, :font_family, :font_size, :font_ligatures],
        &{&1, open_seq}
      )

    %{
      editing_model: safe_option(opts, :editing_model, state.interaction.editing_model || :vim),
      theme: safe_option(opts, :theme, state.appearance.theme.name || :catppuccin_frappe),
      font_family: safe_option(opts, :font_family, "Menlo"),
      font_size: safe_option(opts, :font_size, 13),
      font_ligatures: safe_option(opts, :font_ligatures, true),
      font_size_override: state.appearance.font_size_override,
      preview_seqs: preview_seqs
    }
  end

  @spec restore_snapshot(state(), Onboarding.rollback_snapshot()) :: state()
  defp restore_snapshot(%EditorState{} = state, snapshot) do
    opts = state.interaction.options_server
    preview_seqs = Map.get(snapshot, :preview_seqs, %{})

    editing_model_changed? =
      option_changed_since?(opts, :editing_model, Map.get(preview_seqs, :editing_model))

    theme_changed? = option_changed_since?(opts, :theme, Map.get(preview_seqs, :theme))

    font_size_changed? =
      option_changed_since?(opts, :font_size, Map.get(preview_seqs, :font_size))

    restore_unmodified_option(opts, :editing_model, snapshot.editing_model, preview_seqs)
    restore_unmodified_option(opts, :theme, snapshot.theme, preview_seqs)
    restore_unmodified_option(opts, :font_family, snapshot.font_family, preview_seqs)
    restore_unmodified_option(opts, :font_size, snapshot.font_size, preview_seqs)
    restore_unmodified_option(opts, :font_ligatures, snapshot.font_ligatures, preview_seqs)

    editing_model =
      if editing_model_changed?,
        do: safe_option(opts, :editing_model, snapshot.editing_model),
        else: snapshot.editing_model

    theme_id =
      if theme_changed?,
        do: safe_option(opts, :theme, snapshot.theme),
        else: snapshot.theme

    font_size_override = if font_size_changed?, do: nil, else: snapshot.font_size_override

    state =
      state
      |> EditorState.set_editing_model(editing_model)
      |> put_font_size_override(font_size_override)

    state =
      case Theme.get(theme_id) do
        {:ok, %Theme{} = theme} -> apply_theme_live(state, theme)
        :error -> state
      end

    Startup.send_font_config(state)
    EditorState.reset_frontend_render_state(state)
  end

  @spec restore_unmodified_option(
          Options.server(),
          Options.option_name(),
          term(),
          %{atom() => pos_integer()}
        ) :: :ok
  defp restore_unmodified_option(opts, key, value, preview_seqs) do
    unless option_changed_since?(opts, key, Map.get(preview_seqs, key)) do
      safe_set(opts, key, value)
    end

    :ok
  end

  @spec preview_editing_model(state(), :vim | :cua) :: state()
  defp preview_editing_model(%EditorState{} = state, model) do
    state
    |> safe_preview_set(:editing_model, model)
    |> EditorState.set_editing_model(model)
  end

  @spec preview_theme(state(), atom(), Theme.t()) :: state()
  defp preview_theme(%EditorState{} = state, theme_atom, %Theme{} = theme) do
    state
    |> safe_preview_set(:theme, theme_atom)
    |> apply_theme_live(theme)
  end

  @spec apply_theme_live(state(), Theme.t()) :: state()
  defp apply_theme_live(state, %Theme{} = theme) do
    state
    |> EditorState.apply_theme(theme)
    |> AgentLifecycle.restyle_transcript()
    |> MingaEditor.Shell.Traditional.TaskReviewWorkflow.restyle()
  end

  @spec preview_font(state(), Onboarding.t(), [atom()]) :: state()
  defp preview_font(%EditorState{} = state, %Onboarding{} = onboarding, keys) do
    state =
      Enum.reduce(keys, state, fn
        :font_family, acc ->
          safe_preview_set(acc, :font_family, Onboarding.effective_font_family(onboarding))

        :font_size, acc ->
          safe_preview_set(acc, :font_size, onboarding.font_size)

        :font_ligatures, acc ->
          safe_preview_set(acc, :font_ligatures, onboarding.font_ligatures?)
      end)

    font_size_override = preview_font_size_override(state, onboarding, keys)

    state = %{
      state
      | appearance: Appearance.override_font_size(state.appearance, font_size_override)
    }

    Startup.send_font_config(state)
    EditorState.reset_frontend_render_state(state)
  end

  @spec preview_font_size_override(state(), Onboarding.t(), [atom()]) :: pos_integer() | nil
  defp preview_font_size_override(state, onboarding, keys) do
    if :font_size in keys do
      onboarding.font_size
    else
      opts = state.interaction.options_server

      if option_changed_since?(opts, :font_size, preview_seq(state, :font_size)),
        do: nil,
        else: onboarding.font_size
    end
  end

  @spec safe_preview_set(state(), atom(), term()) :: state()
  defp safe_preview_set(%EditorState{} = state, key, value) do
    opts = state.interaction.options_server

    update_onboarding_snapshot(state, fn snapshot ->
      preview_seqs = Map.get(snapshot, :preview_seqs, %{})
      snapshot = maybe_refresh_external_baseline(snapshot, opts, key, preview_seqs)
      safe_set(opts, key, value)
      seq = System.unique_integer([:monotonic, :positive])
      Map.put(snapshot, :preview_seqs, Map.put(preview_seqs, key, seq))
    end)
  end

  @spec maybe_refresh_external_baseline(
          Onboarding.rollback_snapshot(),
          Options.server(),
          atom(),
          %{atom() => pos_integer()}
        ) :: Onboarding.rollback_snapshot()
  defp maybe_refresh_external_baseline(snapshot, opts, key, preview_seqs) do
    if option_changed_since?(opts, key, Map.get(preview_seqs, key)) do
      external_val = safe_option(opts, key, Map.get(snapshot, key))

      snapshot
      |> Map.put(key, external_val)
      |> maybe_clear_snapshot_font_override(key)
    else
      snapshot
    end
  end

  @spec maybe_clear_snapshot_font_override(Onboarding.rollback_snapshot(), atom()) ::
          Onboarding.rollback_snapshot()
  defp maybe_clear_snapshot_font_override(snapshot, :font_size),
    do: Map.put(snapshot, :font_size_override, nil)

  defp maybe_clear_snapshot_font_override(snapshot, _key), do: snapshot

  @spec preview_seq(state(), atom()) :: integer() | nil
  defp preview_seq(state, key) do
    with_onboarding_snapshot(state, fn snapshot ->
      snapshot
      |> Map.get(:preview_seqs, %{})
      |> Map.get(key)
    end)
  end

  @spec update_onboarding_snapshot(
          state(),
          (Onboarding.rollback_snapshot() -> Onboarding.rollback_snapshot())
        ) :: state()
  defp update_onboarding_snapshot(state, fun) do
    with_onboarding(state, fn onboarding ->
      put_onboarding(state, %{onboarding | rollback_snapshot: fun.(onboarding.rollback_snapshot)})
    end)
  end

  @spec with_onboarding_snapshot(state(), (Onboarding.rollback_snapshot() -> term())) :: term()
  defp with_onboarding_snapshot(
         %EditorState{
           shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
         },
         fun
       ) do
    fun.(onb.rollback_snapshot)
  end

  defp with_onboarding_snapshot(_state, _fun), do: nil

  @doc false
  @spec apply_committed_draft(state(), OnboardingWriter.options_map(), integer() | nil) :: state()
  def apply_committed_draft(%EditorState{} = state, draft, started_seq \\ nil) do
    opts = state.interaction.options_server

    Enum.each(OnboardingWriter.managed_keys(), fn key ->
      if Map.has_key?(draft, key) and not option_changed_since?(opts, key, started_seq) do
        safe_set(opts, key, Map.fetch!(draft, key))
      end
    end)

    editing_model = live_or_draft_option(opts, :editing_model, draft)
    theme_id = live_or_draft_option(opts, :theme, draft)

    state =
      state
      |> EditorState.set_editing_model(editing_model)
      |> apply_committed_home_focus(editing_model)
      |> put_font_size_override(nil)

    state =
      case Theme.get(theme_id) do
        {:ok, %Theme{} = theme} -> apply_theme_live(state, theme)
        :error -> state
      end

    Startup.send_font_config(state)
    EditorState.reset_frontend_render_state(state)
  end

  @spec apply_committed_home_focus(state(), :vim | :cua) :: state()
  defp apply_committed_home_focus(state, editing_model) do
    if Launchpad.default_composer_focused?(editing_model) do
      LaunchpadCommands.focus_composer(state)
    else
      state
    end
  end

  @spec option_changed_since?(Options.server(), OnboardingWriter.managed_key(), integer() | nil) ::
          boolean()
  defp option_changed_since?(_opts, _key, nil), do: false
  defp option_changed_since?(nil, _key, _started_seq), do: false

  defp option_changed_since?(opts, key, started_seq) when is_integer(started_seq) do
    Options.changed_since?(opts, key, started_seq)
  end

  @spec live_or_draft_option(
          Options.server(),
          OnboardingWriter.managed_key(),
          OnboardingWriter.options_map()
        ) :: term()
  defp live_or_draft_option(opts, key, draft) do
    Options.get(opts, key)
  rescue
    ArgumentError -> Map.get(draft, key)
  catch
    :exit, _ -> Map.get(draft, key)
  end

  @spec put_font_size_override(state(), pos_integer() | nil) :: state()
  defp put_font_size_override(%EditorState{} = state, size) do
    %{state | appearance: Appearance.override_font_size(state.appearance, size)}
  end

  @spec resolve_theme_atom(String.t()) :: {:ok, atom()} | :error
  defp resolve_theme_atom(theme_id) do
    atom = String.to_existing_atom(theme_id)

    case Theme.get(atom) do
      {:ok, _theme} -> {:ok, atom}
      :error -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @spec resolved_config_path() :: String.t()
  defp resolved_config_path, do: OnboardingWriter.config_path()

  @spec resolved_gui_settings_path() :: String.t()
  defp resolved_gui_settings_path, do: Loader.gui_settings_path()

  @spec resolved_session_dir() :: String.t()
  defp resolved_session_dir do
    Path.join(
      System.get_env("XDG_DATA_HOME") || Path.expand("~/.local/share"),
      "minga/sessions"
    )
  end

  @spec safe_known_projects(state()) :: [term()]
  defp safe_known_projects(%EditorState{interaction: %{project_server: server}}) do
    Project.known_projects(server)
  catch
    :exit, _ -> []
  end

  @spec safe_option(Options.server(), Options.option_name(), term()) :: term()
  defp safe_option(server, name, fallback) do
    Options.get(server, name)
  catch
    :exit, _ -> fallback
  end

  @spec safe_set(Options.server(), Options.option_name(), term()) :: :ok
  defp safe_set(server, name, value) do
    _ = Options.set(server, name, value)
    :ok
  catch
    :exit, _ -> :ok
  end
end
