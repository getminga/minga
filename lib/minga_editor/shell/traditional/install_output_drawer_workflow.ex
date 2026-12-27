defmodule MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow do
  @moduledoc """
  Show output: one extension's install output in the bottom drawer, and the drawer's keys and clicks.

  The drawer starts from the output `Minga.Extension.BackgroundInstall` kept so far (`output/2`) and then follows the `:extension_install_output` events of that install attempt, so it is live while the install runs and costs nothing while it is closed. A failure marks the line that says why and selects it. `r` retries a failed install: the drawer shows the new run as a new offer and follows it. `y` copies the selected line through the clipboard. A retry or a select is addressed by the offer the frontend was shown, so one aimed at a run that was replaced since does nothing; a close is honoured whatever its offer.
  """

  alias Minga.Extension.BackgroundInstall
  alias Minga.Extension.InstallJob
  alias Minga.Extension.InstallOutputEvent
  alias Minga.Tool.Manager, as: ToolManager
  alias MingaEditor.Commands.Extensions, as: ExtensionCommands
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.InstallOutputDrawer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback

  @typedoc "A frontend click: close the drawer, retry the failed install, or select the line with that id."
  @type action :: :close | :retry | {:select, pos_integer()}

  @doc "Opens the drawer on `name`'s install output with the keyboard."
  @spec open(EditorState.t(), atom()) :: EditorState.t()
  def open(%EditorState{} = state, name) when is_atom(name) do
    case installer_output(state, name) do
      {:ok, %{run: run, seq: seq, text: text}} ->
        drawer = InstallOutputDrawer.new(name, next_offer(), run, seq, text)
        drawer = follow_seed_job(drawer, Feedback.extension_install(state.feedback, name))
        update(state, &TraditionalState.open_install_output_drawer(&1, drawer))

      {:error, :unknown} ->
        NoticeWorkflow.publish(state, "#{name} did not install in the background")

      :not_running ->
        NoticeWorkflow.publish(state, "Extension installs are not running")
    end
  end

  @doc "Opens the drawer on a tool's install output with the keyboard."
  @spec open_tool(EditorState.t(), atom()) :: EditorState.t()
  def open_tool(%EditorState{} = state, name) when is_atom(name) do
    case tool_output(name) do
      {:ok, %{run: run, seq: seq, text: text, stage: stage, failed?: failed?, reason: reason}} ->
        drawer =
          InstallOutputDrawer.new(name, next_offer(), run, seq, text,
            source: :tool,
            stage: stage
          )

        drawer =
          if failed? do
            InstallOutputDrawer.failed(drawer, reason || "install failed")
          else
            drawer
          end

        update(state, &TraditionalState.open_install_output_drawer(&1, drawer))

      {:error, :unknown} ->
        NoticeWorkflow.publish(state, "No install output yet for #{name}")

      :not_running ->
        NoticeWorkflow.publish(state, "Tool manager is not running")
    end
  end

  @doc "Appends a live tool install progress line when the drawer shows that exact tool run and `seq` is newer."
  @spec tool_progress(
          EditorState.t(),
          atom(),
          InstallJob.run(),
          pos_integer(),
          atom(),
          String.t()
        ) :: EditorState.t()
  def tool_progress(%EditorState{} = state, name, run, seq, stage, message) do
    case kept(state) do
      %InstallOutputDrawer{name: ^name, source: :tool, run: ^run, seq: held} = drawer
      when seq > held ->
        updated =
          drawer
          |> InstallOutputDrawer.output(run, seq, "#{message}\n")
          |> InstallOutputDrawer.set_stage(stage)

        replace(state, updated)

      _other ->
        state
    end
  end

  @doc "Marks tool install output complete when the drawer shows that exact tool run."
  @spec tool_complete(EditorState.t(), atom(), InstallJob.run(), pos_integer(), String.t()) ::
          EditorState.t()
  def tool_complete(%EditorState{} = state, name, run, seq, version) do
    case kept(state) do
      %InstallOutputDrawer{name: ^name, source: :tool, run: ^run} = drawer ->
        updated =
          drawer
          |> InstallOutputDrawer.output(run, seq, "Installed #{name} v#{version}\n")
          |> InstallOutputDrawer.set_stage(:ready)
          |> InstallOutputDrawer.finish()

        replace(state, updated)

      _other ->
        state
    end
  end

  @doc "Marks tool install output failed when the drawer shows that exact tool run."
  @spec tool_failed(EditorState.t(), atom(), InstallJob.run(), pos_integer(), term()) ::
          EditorState.t()
  def tool_failed(%EditorState{} = state, name, run, seq, reason) do
    case kept(state) do
      %InstallOutputDrawer{name: ^name, source: :tool, run: ^run} = drawer ->
        reason_str = if is_binary(reason), do: reason, else: inspect(reason)

        updated =
          drawer
          |> InstallOutputDrawer.output(run, seq, "Install failed: #{reason_str}\n")
          |> InstallOutputDrawer.set_stage(:failed)
          |> InstallOutputDrawer.failed(reason_str)

        replace(state, updated)

      _other ->
        state
    end
  end

  @doc "Adds new output of the install the drawer shows, on screen or covered, and draws a frame for it."
  @spec output(EditorState.t(), InstallOutputEvent.t()) :: EditorState.t()
  def output(%EditorState{} = state, %InstallOutputEvent{name: name} = event) do
    case kept(state) do
      %InstallOutputDrawer{name: ^name, source: :extension} = drawer ->
        state
        |> replace(InstallOutputDrawer.output(drawer, event.run, event.seq, event.text))
        |> MingaEditor.schedule_render(16)

      _other ->
        state
    end
  end

  @doc "Whether the drawer is on screen and has the keyboard."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell |> TraditionalState.drawers() |> Drawers.focused?(:install_output)

  def focused?(%EditorState{}), do: false

  @doc "Closes the drawer and brings back the drawer it covered."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state) do
    offer = OutputDrawerWorkflow.offer_on_uncover(shell, :install_output)
    update(state, &TraditionalState.close_install_output_drawer(&1, offer))
  end

  def close(%EditorState{} = state), do: state

  @doc "Moves the selection one line."
  @spec move(EditorState.t(), :next | :previous) :: EditorState.t()
  def move(%EditorState{} = state, direction),
    do: change_shown(state, &InstallOutputDrawer.move(&1, direction))

  @doc """
  Retries the failed install the drawer shows; the drawer shows the new run as a new offer and follows it. An install that has not failed is left alone.
  """
  @spec retry(EditorState.t()) :: EditorState.t()
  def retry(%EditorState{} = state) do
    case shown(state) do
      %InstallOutputDrawer{name: name} = drawer ->
        if failed?(state, drawer), do: retry_shown(state, drawer, name), else: state

      nil ->
        state
    end
  end

  @doc "Copies the selected line through the clipboard; with nothing selected, nothing is copied."
  @spec copy(EditorState.t()) :: EditorState.t()
  def copy(%EditorState{} = state) do
    with %InstallOutputDrawer{selected: id} = drawer when is_integer(id) <- shown(state),
         text when is_binary(text) <- InstallOutputDrawer.line(drawer, id) do
      state
      |> Helpers.force_clipboard_sync(text)
      |> NoticeWorkflow.publish("Copied the line")
    else
      _nothing -> state
    end
  end

  @doc """
  Applies a click from the frontend. A close is honoured whatever its offer; a retry or a select only for the run on screen.
  """
  @spec click(EditorState.t(), non_neg_integer(), action()) :: EditorState.t()
  def click(%EditorState{} = state, _offer, :close) do
    if shown(state), do: close(state), else: state
  end

  def click(%EditorState{} = state, offer, action) do
    case shown(state) do
      %InstallOutputDrawer{offer: ^offer} -> apply_click(state, action)
      _stale -> state
    end
  end

  @doc """
  Follows an install change for the extension the drawer shows: a failure marks its line, a finished run shows its last line, and a new attempt started elsewhere, such as `SPC ! r`, starts the drawer over.
  """
  @spec install_changed(EditorState.t(), InstallJob.t()) :: EditorState.t()
  def install_changed(%EditorState{} = state, %InstallJob{name: name} = job) do
    case kept(state) do
      %InstallOutputDrawer{name: ^name, source: :extension} = drawer ->
        replace(state, follow_job(drawer, job))

      _other ->
        state
    end
  end

  @doc """
  Follows a restarted installer's first word, which says where every install stands. The drawer still shows a run of the installer before it, whose output will never come, and the new installer counts its runs from attempt 1 again. So the drawer starts over on the new installer's run of its extension, or, when the new installer has no such install, ends the run it shows.
  """
  @spec installs_replaced(EditorState.t(), [InstallJob.t()]) :: EditorState.t()
  def installs_replaced(%EditorState{} = state, jobs) when is_list(jobs) do
    case kept(state) do
      %InstallOutputDrawer{name: name, source: :extension} = drawer ->
        case Enum.find(jobs, &(&1.name == name)) do
          %InstallJob{} = job -> replace(state, follow_job(drawer, job))
          nil -> replace(state, InstallOutputDrawer.finish(drawer))
        end

      nil ->
        state
    end
  end

  # The editor's list of installs may still be the last word of an installer that `output/2`'s has replaced since, so
  # opening only follows a job of the installer the output came from.
  @spec follow_seed_job(InstallOutputDrawer.t(), InstallJob.t() | nil) :: InstallOutputDrawer.t()
  defp follow_seed_job(
         %InstallOutputDrawer{run: {installer, _attempt}} = drawer,
         %InstallJob{installer: installer} = job
       ),
       do: follow_job(drawer, job)

  defp follow_seed_job(drawer, _job), do: drawer

  @spec follow_job(InstallOutputDrawer.t(), InstallJob.t()) :: InstallOutputDrawer.t()
  # A job of another installer: the drawer's run is over for good, so it shows this job's run from the start.
  defp follow_job(
         %InstallOutputDrawer{run: {shown_installer, _attempt}} = drawer,
         %InstallJob{installer: installer} = job
       )
       when installer != shown_installer,
       do:
         drawer
         |> InstallOutputDrawer.restart(next_offer(), InstallJob.run(job))
         |> follow_job(job)

  defp follow_job(
         %InstallOutputDrawer{run: {installer, shown}} = drawer,
         %InstallJob{installer: installer, attempt: attempt} = job
       )
       when attempt > shown do
    if InstallJob.active?(job),
      do: InstallOutputDrawer.restart(drawer, next_offer(), InstallJob.run(job)),
      else: drawer
  end

  defp follow_job(drawer, %InstallJob{stage: :failed} = job) do
    if InstallOutputDrawer.failed?(drawer),
      do: drawer,
      else: InstallOutputDrawer.failed(drawer, BackgroundInstall.reason_line(job))
  end

  defp follow_job(drawer, %InstallJob{stage: :ready}), do: InstallOutputDrawer.finish(drawer)
  defp follow_job(drawer, _job), do: drawer

  @spec apply_click(EditorState.t(), :retry | {:select, pos_integer()}) :: EditorState.t()
  defp apply_click(state, :retry), do: retry(state)

  defp apply_click(state, {:select, id}),
    do: change_shown(state, &InstallOutputDrawer.select(&1, id))

  @spec retry_shown(EditorState.t(), InstallOutputDrawer.t(), atom()) :: EditorState.t()
  defp retry_shown(state, %InstallOutputDrawer{source: :tool, max_bytes: max_bytes}, name) do
    case ToolManager.install(name) do
      :ok ->
        case tool_output(name) do
          {:ok, %{run: run, seq: seq, text: text, stage: stage}} ->
            next_drawer =
              InstallOutputDrawer.new(name, next_offer(), run, seq, text,
                source: :tool,
                stage: stage,
                max_bytes: max_bytes
              )

            replace(state, next_drawer)

          _unavailable ->
            NoticeWorkflow.publish(state, "Retrying #{name}...")
        end

      {:error, reason} ->
        NoticeWorkflow.publish(state, "Cannot retry #{name}: #{reason}")
    end
  end

  defp retry_shown(state, drawer, name) do
    case ExtensionCommands.request_retry(state, name) do
      # The installer has started the next attempt by the time retry answers; its change event follows.
      {:ok, state} ->
        {installer, attempt} = drawer.run

        replace(
          state,
          InstallOutputDrawer.restart(drawer, next_offer(), {installer, attempt + 1})
        )

      {:error, state} ->
        state
    end
  end

  @spec failed?(EditorState.t(), InstallOutputDrawer.t()) :: boolean()
  defp failed?(_state, %InstallOutputDrawer{source: :tool} = drawer),
    do: InstallOutputDrawer.failed?(drawer)

  defp failed?(state, drawer) do
    InstallOutputDrawer.failed?(drawer) or
      match?(%InstallJob{stage: :failed}, Feedback.extension_install(state.feedback, drawer.name))
  end

  @spec next_offer() :: pos_integer()
  defp next_offer, do: System.unique_integer([:positive, :monotonic])

  @spec tool_output(atom()) ::
          {:ok, ToolManager.install_output()} | {:error, :unknown} | :not_running
  defp tool_output(name) do
    ToolManager.install_output(name)
  catch
    :exit, _not_running -> :not_running
  end

  @spec installer_output(EditorState.t(), atom()) ::
          {:ok, BackgroundInstall.output()} | {:error, :unknown} | :not_running
  defp installer_output(state, name) do
    BackgroundInstall.output(state.extension_surfaces.extension_installer, name)
  catch
    :exit, _not_running -> :not_running
  end

  # The drawer on screen.
  @spec shown(EditorState.t()) :: InstallOutputDrawer.t() | nil
  defp shown(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.install_output_drawer(shell)

  defp shown(%EditorState{}), do: nil

  # The drawer whether on screen or covered by another drawer, so it is current when it comes back.
  @spec kept(EditorState.t()) :: InstallOutputDrawer.t() | nil
  defp kept(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell.install_output_drawer

  defp kept(%EditorState{}), do: nil

  @spec change_shown(EditorState.t(), (InstallOutputDrawer.t() -> InstallOutputDrawer.t())) ::
          EditorState.t()
  defp change_shown(state, fun) do
    case shown(state) do
      nil -> state
      drawer -> replace(state, fun.(drawer))
    end
  end

  @spec replace(EditorState.t(), InstallOutputDrawer.t()) :: EditorState.t()
  defp replace(state, drawer),
    do: update(state, &TraditionalState.update_install_output_drawer(&1, drawer))

  @spec update(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  defp update(%EditorState{shell_runtime: runtime} = state, fun) do
    case Runtime.state(runtime) do
      %TraditionalState{} = shell ->
        %{state | shell_runtime: Runtime.install_traditional_state(runtime, fun.(shell))}

      _other ->
        state
    end
  end
end
