defmodule MingaAgent.SessionCatalog.ChangedEvent do
  @moduledoc "Payload for `:session_catalog_changed`: the saved session catalog for `dir` advanced to `{epoch, revision}`."

  @enforce_keys [:dir, :epoch, :revision]
  defstruct [:dir, :epoch, :revision]

  @type t :: %__MODULE__{
          dir: String.t(),
          epoch: pos_integer(),
          revision: non_neg_integer()
        }
end
