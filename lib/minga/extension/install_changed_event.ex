defmodule Minga.Extension.InstallChangedEvent do
  @moduledoc """
  Payload for `:extension_install_changed`: one background install moved, and where every install now stands.

  `job` is the install that changed. `jobs` is every install `Minga.Extension.BackgroundInstall` knows, in config order, so a subscriber can redraw the modeline and the extensions list from the event alone.
  """

  alias Minga.Extension.InstallJob

  @enforce_keys [:job, :jobs]
  defstruct [:job, :jobs]

  @type t :: %__MODULE__{job: InstallJob.t(), jobs: [InstallJob.t()]}

  @doc "Builds the payload for `job` changing among `jobs`."
  @spec new(InstallJob.t(), [InstallJob.t()]) :: t()
  def new(%InstallJob{} = job, jobs) when is_list(jobs), do: %__MODULE__{job: job, jobs: jobs}
end
