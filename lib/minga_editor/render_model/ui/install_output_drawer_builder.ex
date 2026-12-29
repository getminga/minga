defmodule MingaEditor.RenderModel.UI.InstallOutputDrawerBuilder do
  @moduledoc "Projects the active Install Output drawer into the shared resident structured list."

  alias Minga.Extension.InstallJob
  alias Minga.RenderModel.UI.StructuredList
  alias Minga.RenderModel.UI.StructuredList.Control
  alias MingaEditor.Shell.Traditional.InstallOutputDrawer, as: Drawer

  @retry %Control{
    kind: :footer,
    key: "r",
    label: "retry",
    action_id: "retry",
    accessibility_label: "Retry the install"
  }
  @close %Control{
    kind: :footer,
    key: "q",
    label: "close",
    action_id: "close",
    accessibility_label: "Close install output"
  }

  @typep stage :: :waiting | :resolving | :downloading | :compiling | :ready | :failed

  @doc "Builds the Install Output list, keeping its queued lines lazy until encoding."
  @spec build(Drawer.t(), InstallJob.t() | nil, boolean()) :: StructuredList.t()
  def build(%Drawer{} = drawer, job, focused?) do
    stage = stage(job, drawer)
    {status, status_label} = status(stage)

    %StructuredList{
      surface_id: :install_output,
      instance_id: 0,
      placement: :drawer,
      offer: drawer.offer,
      focused?: focused?,
      flags: flags(drawer.follow?),
      status: status,
      status_label: status_label,
      height_percent: 0,
      selected_id: drawer.selected || 0,
      current_id: 0,
      # The protocol marks a line only while the run shows as failed.
      marked_id: if(stage == :failed, do: drawer.marked || 0, else: 0),
      anchor_id: 0,
      resume_generation: 0,
      scroll_sequence: 0,
      title: Atom.to_string(drawer.name),
      subtitle: "",
      footer_caption: "install output",
      hints: [],
      controls: controls(stage),
      banner: nil,
      empty: nil,
      first_retained_id: drawer.first_id,
      rows:
        {:install_output, %{first_id: drawer.first_id, count: drawer.count, lines: drawer.lines}}
    }
  end

  @spec flags(boolean()) :: byte()
  defp flags(follow?) do
    flags =
      Bitwise.bor(
        StructuredList.flag_selection_only_when_focused(),
        StructuredList.flag_contiguous_ids()
      )

    if follow?, do: Bitwise.bor(flags, StructuredList.flag_follow()), else: flags
  end

  @spec stage(InstallJob.t() | nil, Drawer.t()) :: stage()
  defp stage(_job, %Drawer{failed?: true}), do: :failed
  defp stage(_job, %Drawer{source: :tool, stage: :downloading}), do: :downloading
  defp stage(_job, %Drawer{source: :tool, stage: :ready}), do: :ready
  defp stage(_job, %Drawer{source: :tool, stage: stage}) when stage != nil, do: :compiling
  defp stage(_job, %Drawer{source: :tool}), do: :waiting
  defp stage(%InstallJob{stage: :failed}, _drawer), do: :waiting
  defp stage(%InstallJob{stage: stage}, _drawer), do: stage
  defp stage(nil, _drawer), do: :waiting

  @spec status(stage()) :: {StructuredList.status(), String.t()}
  defp status(:waiting), do: {:waiting, "Waiting"}
  defp status(:resolving), do: {:working, "Resolving"}
  defp status(:downloading), do: {:working, "Downloading"}
  defp status(:compiling), do: {:working, "Compiling"}
  defp status(:ready), do: {:ready, "Ready"}
  defp status(:failed), do: {:error, "Failed"}

  @spec controls(stage()) :: [Control.t()]
  defp controls(:failed), do: [@retry, @close]
  defp controls(_stage), do: [@close]
end
