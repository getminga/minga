defmodule Minga.Extension.InstallOutputEvent do
  @moduledoc """
  Payload for `:extension_install_output`: the output one background install printed since the last event.

  `seq` numbers the chunks of one install attempt from 1, so a reader that started from `Minga.Extension.BackgroundInstall.output/2`, which says which chunk its text ends with, takes only the chunks after it. `text` is installer output as `Minga.Extension.BackgroundInstall` keeps it: whole lines, with URL credentials redacted.
  """

  @enforce_keys [:name, :attempt, :seq, :text]
  defstruct [:name, :attempt, :seq, :text]

  @type t :: %__MODULE__{
          name: atom(),
          attempt: pos_integer(),
          seq: pos_integer(),
          text: String.t()
        }
end
