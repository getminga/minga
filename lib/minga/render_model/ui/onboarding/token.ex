defmodule Minga.RenderModel.UI.Onboarding.Token do
  @moduledoc false

  @type tone ::
          :none
          | :accent
          | :muted
          | :error
          | :warning
          | :info
          | :hint
          | :done
          | :minga
          | :syntax_keyword
          | :syntax_function
          | :syntax_type
          | :syntax_string
          | :syntax_number
          | :syntax_comment
          | :syntax_operator
          | :syntax_constant
          | :syntax_variable
          | :syntax_punctuation
          | :syntax_attribute
          | :syntax_module

  @type t :: %__MODULE__{
          text: String.t(),
          tone: tone()
        }

  defstruct text: "", tone: :none
end
