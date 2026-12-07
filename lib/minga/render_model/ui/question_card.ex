defmodule Minga.RenderModel.UI.QuestionCard do
  @moduledoc "The committed inline question card. Frontends present these fields and send offer-bound actions."

  @type option :: %{
          label: String.t(),
          description: String.t(),
          recommended: boolean(),
          checked: boolean()
        }
  @type t :: %__MODULE__{
          offer: pos_integer(),
          focused: boolean(),
          step: non_neg_integer(),
          steps: [{String.t(), boolean()}],
          prompt: String.t(),
          multi_select: boolean(),
          options: [option()],
          highlight: non_neg_integer(),
          typed: String.t(),
          editing: boolean(),
          cursor: non_neg_integer(),
          submit_label: String.t(),
          queue_note: String.t()
        }

  @enforce_keys [:offer, :steps]
  defstruct offer: nil,
            focused: false,
            step: 0,
            steps: [],
            prompt: "",
            multi_select: false,
            options: [],
            highlight: 0,
            typed: "",
            editing: false,
            cursor: 0,
            submit_label: "",
            queue_note: ""
end
