defmodule Minga.RenderModel.UI.Onboarding.ConfigPreviewLine do
  @moduledoc false

  alias Minga.RenderModel.UI.Onboarding.Token

  @type twist_kind :: :none | :single | :head | :body | :last

  @type t :: %__MODULE__{
          line_number: non_neg_integer(),
          is_active_step?: boolean(),
          twist_kind: twist_kind(),
          tokens: [Token.t()]
        }

  defstruct line_number: 1,
            is_active_step?: false,
            twist_kind: :none,
            tokens: []
end
