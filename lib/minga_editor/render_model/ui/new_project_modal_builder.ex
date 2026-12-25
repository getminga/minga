defmodule MingaEditor.RenderModel.UI.NewProjectModalBuilder do
  @moduledoc """
  Builds the semantic `Minga.RenderModel.UI.NewProjectModal` from `ModalOverlay` state (#6093).
  """

  alias Minga.RenderModel.UI.NewProjectModal
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload

  @default_steps ["1. mkdir -p", "2. git init", "3. Register and open Home"]

  @doc "Builds the New project modal render model for the current frame context."
  @spec build(Context.t()) :: NewProjectModal.t()
  def build(%Context{
        intent: %{
          frame: %{
            shell_state: %ShellState{modal: {:new_project, %NewProjectPayload{} = payload}}
          }
        }
      }) do
    build_payload(payload)
  end

  def build(%Context{}), do: NewProjectModal.hidden()

  @doc "Builds a visible `NewProjectModal` from an overlay payload."
  @spec build_payload(NewProjectPayload.t()) :: NewProjectModal.t()
  def build_payload(%NewProjectPayload{} = payload) do
    {submit_label, submit_key, can_submit?} = submit_chrome(payload)

    steps =
      cond do
        payload.is_existing_git? -> []
        payload.error != "" -> []
        payload.path_text |> String.trim() == "" -> @default_steps
        payload.can_submit? -> @default_steps
        true -> []
      end

    %NewProjectModal{
      visible?: true,
      is_existing_git?: payload.is_existing_git?,
      submitting?: payload.submitting?,
      can_submit?: can_submit?,
      title: "New project",
      path_text: payload.path_text,
      resolved_path: payload.resolved_path,
      error: payload.error,
      status_text: payload.status_text,
      create_hint: payload.create_hint,
      submit_label: submit_label,
      submit_key: submit_key,
      cancel_label: "Cancel",
      cancel_key: "Esc",
      steps: steps,
      generation: payload.generation,
      acknowledged_edit_seq: payload.acknowledged_edit_seq
    }
  end

  @spec submit_chrome(NewProjectPayload.t()) :: {String.t(), String.t(), boolean()}
  defp submit_chrome(%NewProjectPayload{submitting?: true}), do: {"Creating…", "", false}

  defp submit_chrome(%NewProjectPayload{is_existing_git?: true, can_submit?: can?}),
    do: {"Open project", "↩", can?}

  defp submit_chrome(%NewProjectPayload{can_submit?: can?}),
    do: {"Create project", "↩", can?}
end
