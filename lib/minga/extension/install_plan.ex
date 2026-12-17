defmodule Minga.Extension.InstallPlan do
  @moduledoc """
  Decides which declared extensions still need an install before they can start.

  Startup asks this once, before extensions start. When nothing is missing, extensions load before the first frame as they always have. When something is missing, the editor opens first and `Minga.Extension.BackgroundInstall` installs and activates the missing extensions afterwards.

  * A Hex extension is missing when the `Mix.install/2` build for the whole Hex dependency list is not on disk (`Minga.Extension.Hex.installed?/1`). Mix installs that list as one unit, so when one Hex extension is new, every Hex extension is installed again with it (Mix answers the already downloaded packages from its cache).
  * A Git extension is missing when its checkout does not exist yet (`Minga.Extension.Git.cloned?/2`).
  * Path and module extensions never need an install.

  Both checks only read the file system, so asking costs no network and no compile.
  """

  alias Minga.Extension.Entry
  alias Minga.Extension.Git
  alias Minga.Extension.Hex
  alias Minga.Extension.Registry, as: ExtRegistry

  @typedoc "Checks to use instead of the file system ones, for tests."
  @type opt ::
          {:hex_installed?, (GenServer.server() -> boolean())}
          | {:git_cloned?, (atom() -> boolean())}

  @doc "Returns the declared extensions that need an install, in config order."
  @spec missing(GenServer.server(), [opt()]) :: [atom()]
  def missing(registry \\ ExtRegistry, opts \\ []) do
    entries = ExtRegistry.in_config_order(registry)
    hex_installed? = Keyword.get(opts, :hex_installed?, &Hex.installed?/1)
    git_cloned? = Keyword.get(opts, :git_cloned?, &Git.cloned?/1)
    hex_missing? = Enum.any?(entries, &hex?/1) and not hex_installed?.(registry)

    for {name, entry} <- entries, missing?(entry, name, hex_missing?, git_cloned?), do: name
  end

  @spec missing?(Entry.t(), atom(), boolean(), (atom() -> boolean())) :: boolean()
  defp missing?(%Entry{source: {:hex, _opts}}, _name, hex_missing?, _git_cloned?),
    do: hex_missing?

  defp missing?(%Entry{source: {:git, _opts}}, name, _hex_missing?, git_cloned?),
    do: not git_cloned?.(name)

  defp missing?(%Entry{}, _name, _hex_missing?, _git_cloned?), do: false

  @spec hex?({atom(), Entry.t()}) :: boolean()
  defp hex?({_name, %Entry{source: {:hex, _opts}}}), do: true
  defp hex?(_entry), do: false
end
