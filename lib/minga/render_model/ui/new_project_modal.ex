defmodule Minga.RenderModel.UI.NewProjectModal do
  @moduledoc """
  Semantic render model for the window-level New project modal (`gui_new_project_modal`, `0xBD`, #6093).

  Carried on `MingaEditor.State.ModalOverlay` so it renders over `*home*` or any open buffer. The BEAM owns path resolution, existing-git detection, `Trust.broad?/1` guardrails, submitting state, button labels, shortcut hints, and creation steps.
  """

  @type t :: %__MODULE__{
          visible?: boolean(),
          is_existing_git?: boolean(),
          submitting?: boolean(),
          can_submit?: boolean(),
          title: String.t(),
          path_text: String.t(),
          resolved_path: String.t(),
          error: String.t(),
          status_text: String.t(),
          create_hint: String.t(),
          submit_label: String.t(),
          submit_key: String.t(),
          cancel_label: String.t(),
          cancel_key: String.t(),
          steps: [String.t()],
          generation: non_neg_integer(),
          acknowledged_edit_seq: non_neg_integer()
        }

  defstruct visible?: false,
            is_existing_git?: false,
            submitting?: false,
            can_submit?: false,
            title: "",
            path_text: "",
            resolved_path: "",
            error: "",
            status_text: "",
            create_hint: "",
            submit_label: "",
            submit_key: "",
            cancel_label: "",
            cancel_key: "",
            steps: [],
            generation: 0,
            acknowledged_edit_seq: 0

  @doc "Returns the hidden modal model."
  @spec hidden() :: t()
  def hidden, do: %__MODULE__{visible?: false}
end
