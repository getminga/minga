defmodule Minga.RenderModel.UI.Onboarding.RemoteHost do
  @moduledoc false

  @type t :: %__MODULE__{
          id: String.t(),
          display: String.t(),
          host: String.t(),
          user: String.t(),
          has_port?: boolean(),
          port: non_neg_integer()
        }

  @enforce_keys [:id, :display, :host]
  defstruct id: "",
            display: "",
            host: "",
            user: "",
            has_port?: false,
            port: 0
end
