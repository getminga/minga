defmodule MingaEditor.ExtensionInstallWorkflow do
  @moduledoc """
  Presents background extension installs in the editor.

  `Minga.Extension.BackgroundInstall` publishes every change as `:extension_install_changed`. The editor keeps the latest list of installs (`MingaEditor.State.Feedback.track_extension_installs/2`), which the modeline's Installing chip counts, and relists an open `SPC h e l` in place. A failed install becomes an error card. A finished install says nothing here, because the installer already added its one line to `*Messages*`; only a retry that succeeds also says so in the echo line, since you asked for it.
  """

  alias Minga.Extension.BackgroundInstall
  alias Minga.Extension.InstallChangedEvent
  alias Minga.Extension.InstallJob
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback

  @doc """
  Reads where the installs stand when the editor starts, since some may have moved before it subscribed, and shows a card for any that already failed.
  """
  @spec load(EditorState.t()) :: EditorState.t()
  def load(%EditorState{} = state) do
    jobs = current_jobs(state.extension_surfaces.extension_installer)
    state = %{state | feedback: Feedback.track_extension_installs(state.feedback, jobs)}

    jobs
    |> Enum.filter(&(&1.stage == :failed))
    |> Enum.reduce(state, &Notifications.report_extension_install_failure(&2, &1))
  end

  @doc """
  Applies one published install change.

  An event with no `job` only says where every install stands, which a restarted installer publishes first: the editor replaces the list it kept, so the Installing chip stops counting installs the old installer never finished, and an open Show output drawer leaves the old installer's run for the new one's.
  """
  @spec changed(EditorState.t(), InstallChangedEvent.t()) :: EditorState.t()
  def changed(%EditorState{} = state, %InstallChangedEvent{job: nil, jobs: jobs}) do
    %{state | feedback: Feedback.track_extension_installs(state.feedback, jobs)}
    |> InstallOutputDrawerWorkflow.installs_replaced(jobs)
    |> ExtensionsDrawerWorkflow.installs_changed()
    |> MingaEditor.schedule_render(16)
  end

  def changed(%EditorState{} = state, %InstallChangedEvent{job: job, jobs: jobs}) do
    previous = Feedback.extension_install(state.feedback, job.name)
    state = %{state | feedback: Feedback.track_extension_installs(state.feedback, jobs)}

    state
    |> present(previous, job)
    |> InstallOutputDrawerWorkflow.install_changed(job)
    |> ExtensionsDrawerWorkflow.installs_changed()
    |> MingaEditor.schedule_render(16)
  end

  @spec present(EditorState.t(), InstallJob.t() | nil, InstallJob.t()) :: EditorState.t()
  defp present(state, %InstallJob{stage: :failed}, %InstallJob{stage: :failed}), do: state

  defp present(state, _previous, %InstallJob{stage: :failed} = job),
    do: Notifications.report_extension_install_failure(state, job)

  defp present(state, %InstallJob{stage: :ready}, %InstallJob{stage: :ready}), do: state

  defp present(state, _previous, %InstallJob{stage: :ready, failures: failures, name: name})
       when failures > 0 do
    state
    |> Notifications.retire_extension_install_failure(name)
    |> NoticeWorkflow.publish("#{name} installed")
  end

  defp present(state, _previous, _job), do: state

  @spec current_jobs(GenServer.server()) :: [InstallJob.t()]
  defp current_jobs(installer) do
    BackgroundInstall.jobs(installer)
  catch
    :exit, _not_running -> []
  end
end
