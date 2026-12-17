defmodule MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow do
  @moduledoc """
  Show output: one extension's install output in the bottom drawer, and the drawer's keys and clicks.

  The output is `*install <name>*`, the read-only buffer `Minga.Extension.BackgroundInstall` fills while the install runs. The installer keeps that buffer under its output limit and brings it up to date at most every `:flush_ms`, so copying its lines whenever it changes is bounded work, and the drawer is live while the install runs. A failure tints the line that says why and puts the cursor on it. `r` retries a failed install: the installer clears the buffer and starts the run over, and the drawer shows the new run as a new offer and follows it. A click is addressed by the offer the frontend was shown, so a click on a run that was replaced since does nothing.
  """

  alias Minga.Extension.BackgroundInstall
  alias Minga.Extension.InstallJob
  alias MingaEditor.Commands.Extensions, as: ExtensionCommands
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.InstallOutputDrawer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback

  @typedoc "A frontend click: close the drawer, retry the failed install, or put the cursor on a line (its index)."
  @type action :: :close | :retry | {:select, non_neg_integer()}

  @doc "Opens the drawer on `name`'s install output with the keyboard."
  @spec open(EditorState.t(), atom()) :: EditorState.t()
  def open(%EditorState{} = state, name) when is_atom(name) do
    case output_buffer(state, name) do
      {:ok, buffer} ->
        drawer = InstallOutputDrawer.new(name, buffer, next_offer(), read(buffer))
        drawer = mark_failure(drawer, Feedback.extension_install(state.feedback, name))
        update(state, &TraditionalState.open_install_output_drawer(&1, drawer))

      {:error, :unknown} ->
        NoticeWorkflow.publish(state, "#{name} did not install in the background")

      :not_running ->
        NoticeWorkflow.publish(state, "Extension installs are not running")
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

  @doc "Moves the cursor one line."
  @spec move(EditorState.t(), :next | :previous) :: EditorState.t()
  def move(%EditorState{} = state, direction),
    do: change_shown(state, &InstallOutputDrawer.move(&1, direction))

  @doc """
  Retries the failed install the drawer shows. The buffer clears and the drawer follows the new run; an install that has not failed is left alone.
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

  @doc "Applies a click only to the run the frontend showed, while the drawer is on screen."
  @spec click(EditorState.t(), pos_integer(), action()) :: EditorState.t()
  def click(%EditorState{} = state, offer, action) do
    case shown(state) do
      %InstallOutputDrawer{offer: ^offer} -> apply_click(state, action)
      _stale -> state
    end
  end

  @doc """
  Copies the lines again when `buffer` is the output the drawer shows. Returns whether the drawer changed, so the caller can draw a frame.
  """
  @spec buffer_changed(EditorState.t(), pid()) :: {EditorState.t(), boolean()}
  def buffer_changed(%EditorState{} = state, buffer) when is_pid(buffer) do
    case kept(state) do
      %InstallOutputDrawer{buffer: ^buffer} = drawer ->
        {replace(state, InstallOutputDrawer.refresh(drawer, read(buffer), next_offer())), true}

      _other ->
        {state, false}
    end
  end

  @doc """
  Follows an install change for the extension the drawer shows: a failure tints its line, and a run started elsewhere, such as `SPC ! r`, starts the drawer over.
  """
  @spec install_changed(EditorState.t(), InstallJob.t()) :: EditorState.t()
  def install_changed(%EditorState{} = state, %InstallJob{name: name} = job) do
    case kept(state) do
      %InstallOutputDrawer{name: ^name} = drawer -> replace(state, follow_job(drawer, job))
      _other -> state
    end
  end

  @spec follow_job(InstallOutputDrawer.t(), InstallJob.t()) :: InstallOutputDrawer.t()
  defp follow_job(drawer, %InstallJob{stage: :failed} = job) do
    if InstallOutputDrawer.failed?(drawer),
      do: drawer,
      else:
        drawer
        |> InstallOutputDrawer.refresh(read(drawer.buffer), next_offer())
        |> mark_failure(job)
  end

  defp follow_job(drawer, %InstallJob{} = job) do
    if InstallOutputDrawer.failed?(drawer) and InstallJob.active?(job),
      do: InstallOutputDrawer.restart(drawer, next_offer(), read(drawer.buffer)),
      else: drawer
  end

  @spec apply_click(EditorState.t(), action()) :: EditorState.t()
  defp apply_click(state, :close), do: close(state)
  defp apply_click(state, :retry), do: retry(state)

  defp apply_click(state, {:select, index}),
    do: change_shown(state, &InstallOutputDrawer.select(&1, index))

  @spec retry_shown(EditorState.t(), InstallOutputDrawer.t(), atom()) :: EditorState.t()
  defp retry_shown(state, drawer, name) do
    case ExtensionCommands.request_retry(state, name) do
      # The installer has cleared the output by the time retry answers; its change event follows.
      {:ok, state} ->
        replace(state, InstallOutputDrawer.restart(drawer, next_offer(), read(drawer.buffer)))

      {:error, state} ->
        state
    end
  end

  @spec failed?(EditorState.t(), InstallOutputDrawer.t()) :: boolean()
  defp failed?(state, drawer) do
    InstallOutputDrawer.failed?(drawer) or
      match?(%InstallJob{stage: :failed}, Feedback.extension_install(state.feedback, drawer.name))
  end

  @spec mark_failure(InstallOutputDrawer.t(), InstallJob.t() | nil) :: InstallOutputDrawer.t()
  defp mark_failure(drawer, %InstallJob{stage: :failed} = job),
    do: InstallOutputDrawer.failed(drawer, BackgroundInstall.reason_line(job))

  defp mark_failure(drawer, _job), do: drawer

  @spec read(pid()) :: String.t()
  defp read(buffer) do
    Minga.Buffer.content(buffer)
  catch
    :exit, _gone -> ""
  end

  @spec next_offer() :: pos_integer()
  defp next_offer, do: System.unique_integer([:positive, :monotonic])

  @spec output_buffer(EditorState.t(), atom()) :: {:ok, pid()} | {:error, :unknown} | :not_running
  defp output_buffer(state, name) do
    BackgroundInstall.output_buffer(state.extension_surfaces.extension_installer, name)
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
