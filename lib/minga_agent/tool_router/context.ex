defmodule MingaAgent.ToolRouter.Context do
  @moduledoc """
  Routing context captured by agent tool callbacks.

  `project_view` routes access to the live workspace. Without one, reads use open buffers or disk and mutations require an open buffer.

  `edit_source` names who the routed edits belong to. A context bound to an admitted tool call carries Minga's author key; any other context carries the legacy unattributed `:agent` source.
  """

  alias Minga.Buffer.EditSource
  alias MingaAgent.ProjectView

  @type t :: %__MODULE__{
          project_view: ProjectView.t() | nil,
          edit_source: EditSource.undo_source()
        }

  defstruct project_view: nil, edit_source: :agent

  @doc "Attributes the routed edits, including those through the ProjectView, to `source`."
  @spec attribute(t(), EditSource.undo_source()) :: t()
  def attribute(%__MODULE__{project_view: nil} = context, source),
    do: %{context | edit_source: source}

  def attribute(%__MODULE__{project_view: %ProjectView{} = view} = context, source),
    do: %{context | edit_source: source, project_view: ProjectView.attribute(view, source)}

  @doc "Routes to another checked view without losing edit attribution."
  @spec with_view(t(), ProjectView.t()) :: t()
  def with_view(%__MODULE__{} = context, %ProjectView{} = view),
    do: %{context | project_view: ProjectView.attribute(view, context.edit_source)}
end
