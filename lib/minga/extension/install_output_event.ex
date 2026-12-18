defmodule Minga.Extension.InstallOutputEvent do
  @moduledoc """
  Payload for `:extension_install_output`: the output one background install printed since the last event.

  `run` is the install run the output belongs to (`Minga.Extension.InstallJob.run/1`): the installer process and its attempt, so the output of a restarted installer is never taken for the run the one before it was showing. `seq` numbers the chunks of one run from 1, so a reader that started from `Minga.Extension.BackgroundInstall.output/2`, which says which chunk its text ends with, takes only the chunks after it. `text` is installer output as `Minga.Extension.BackgroundInstall` keeps it: whole lines, with URL credentials redacted.
  """

  alias Minga.Extension.InstallJob

  @enforce_keys [:name, :run, :seq, :text]
  defstruct [:name, :run, :seq, :text]

  @type t :: %__MODULE__{
          name: atom(),
          run: InstallJob.run(),
          seq: pos_integer(),
          text: String.t()
        }
end
