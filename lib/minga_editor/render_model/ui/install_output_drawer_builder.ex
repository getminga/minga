defmodule MingaEditor.RenderModel.UI.InstallOutputDrawerBuilder do
  @moduledoc "Projects the Show output drawer and its install's stage into shared frontend chrome."

  alias Minga.Extension.InstallJob
  alias Minga.RenderModel.UI.InstallOutputDrawer
  alias MingaEditor.Shell.Traditional.InstallOutputDrawer, as: Drawer

  @footer "install output"

  @doc "Builds the drawer on screen, or the hidden drawer when it is not showing."
  @spec build(Drawer.t() | nil, InstallJob.t() | nil, boolean()) :: InstallOutputDrawer.t()
  def build(nil, _job, _focused?), do: InstallOutputDrawer.hidden()

  def build(%Drawer{} = drawer, job, focused?) do
    stage = stage(job, drawer)
    {state, label} = state(stage)

    %InstallOutputDrawer{
      offer: drawer.offer,
      focused?: focused?,
      title: Atom.to_string(drawer.name),
      state: state,
      state_label: label,
      footer: @footer,
      hints: hints(stage),
      lines: drawer.lines,
      failing: line_id(drawer.failing),
      cursor: line_id(drawer.cursor),
      follow?: drawer.follow?
    }
  end

  # The drawer's own run decides failure, so the header and the tint agree. A failed job behind a drawer that is not
  # failed is the last run, which a retry has just queued again before the editor hears the installer's change.
  @spec stage(InstallJob.t() | nil, Drawer.t()) :: InstallJob.stage() | nil
  defp stage(_job, %Drawer{failed?: true}), do: :failed
  defp stage(%InstallJob{stage: :failed}, _drawer), do: :waiting
  defp stage(%InstallJob{stage: stage}, _drawer), do: stage
  defp stage(nil, _drawer), do: nil

  @spec state(InstallJob.stage() | nil) :: {Minga.Design.Tokens.state_id() | nil, String.t()}
  defp state(:waiting), do: {:waiting, "Waiting"}
  defp state(:resolving), do: {:working, "Resolving"}
  defp state(:downloading), do: {:working, "Downloading"}
  defp state(:compiling), do: {:working, "Compiling"}
  defp state(:ready), do: {:done, "Ready"}
  defp state(:failed), do: {:failed, "Failed"}
  defp state(nil), do: {nil, ""}

  @spec hints(InstallJob.stage() | nil) :: [InstallOutputDrawer.hint()]
  defp hints(:failed), do: [{"r", "retry"}, {"q", "close"}]
  defp hints(_stage), do: [{"q", "close"}]

  @spec line_id(non_neg_integer() | nil) :: pos_integer() | nil
  defp line_id(nil), do: nil
  defp line_id(index), do: index + 1
end
