defmodule MingaEditor.RenderModel.UI.InstallOutputDrawerBuilder do
  @moduledoc "Projects the Show output drawer and its install's stage into shared frontend chrome."

  alias Minga.Extension.InstallJob
  alias Minga.RenderModel.UI.InstallOutputDrawer
  alias MingaEditor.Shell.Traditional.InstallOutputDrawer, as: Drawer

  @caption "install output"
  @close {:close, "q", "close"}
  @retry {:retry, "r", "retry"}

  @doc "Builds the drawer on screen, or the hidden drawer when it is not showing."
  @spec build(Drawer.t() | nil, InstallJob.t() | nil, boolean()) :: InstallOutputDrawer.t()
  def build(nil, _job, _focused?), do: InstallOutputDrawer.hidden()

  def build(%Drawer{} = drawer, job, focused?) do
    stage = stage(job, drawer)

    %InstallOutputDrawer{
      offer: drawer.offer,
      focused?: focused?,
      name: Atom.to_string(drawer.name),
      stage: stage,
      stage_label: label(stage),
      caption: @caption,
      hints: hints(stage),
      follow?: drawer.follow?,
      selected: drawer.selected,
      # The protocol marks a line only while the run shows as failed.
      marked: if(stage == :failed, do: drawer.marked),
      first_id: drawer.first_id,
      count: drawer.count,
      lines: drawer.lines
    }
  end

  # The drawer's own run decides failure, so the header and the mark agree. A failed job behind a drawer that is not
  # failed is the last run, which a retry has just queued again before the editor hears the installer's change.
  @spec stage(InstallJob.t() | nil, Drawer.t()) :: InstallOutputDrawer.stage()
  defp stage(_job, %Drawer{failed?: true}), do: :failed
  defp stage(_job, %Drawer{source: :tool, stage: :downloading}), do: :downloading
  defp stage(_job, %Drawer{source: :tool, stage: :ready}), do: :ready
  defp stage(_job, %Drawer{source: :tool, stage: s}) when s != nil, do: :compiling
  defp stage(_job, %Drawer{source: :tool}), do: :waiting
  defp stage(%InstallJob{stage: :failed}, _drawer), do: :waiting
  defp stage(%InstallJob{stage: stage}, _drawer), do: stage
  defp stage(nil, _drawer), do: :waiting

  @spec label(InstallOutputDrawer.stage()) :: String.t()
  defp label(:waiting), do: "Waiting"
  defp label(:resolving), do: "Resolving"
  defp label(:downloading), do: "Downloading"
  defp label(:compiling), do: "Compiling"
  defp label(:ready), do: "Ready"
  defp label(:failed), do: "Failed"

  @spec hints(InstallOutputDrawer.stage()) :: [InstallOutputDrawer.hint()]
  defp hints(:failed), do: [@retry, @close]
  defp hints(_stage), do: [@close]
end
