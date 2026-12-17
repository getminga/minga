defmodule Minga.Test.Storyboard.ExtensionFixtures do
  @moduledoc "Extensions for the background install scenes: the config's declarations, the installed ones' versions, and the installer's scripted reports."

  @doc "A config whose extensions are all installed."
  @spec installed() :: [{atom(), term()}]
  def installed do
    [
      minga_git_extended: {:module, __MODULE__.GitExtended},
      minga_org: {:module, __MODULE__.Org},
      minga_hello: {:module, __MODULE__.Hello}
    ]
  end

  @doc "A config with four extensions still to install between two installed ones."
  @spec installing() :: [{atom(), term()}]
  def installing do
    [
      minga_git_extended: {:module, __MODULE__.GitExtended},
      minga_org: :hex,
      minga_tools: :hex,
      minga_knowledge_graph: :hex,
      minga_snippets: :hex,
      minga_hello: {:module, __MODULE__.Hello}
    ]
  end

  @doc "One extension compiling, one waiting, one failed and one ready."
  @spec installing_script() :: [term()]
  def installing_script do
    [
      {:done, :minga_snippets, :ok},
      {:done, :minga_knowledge_graph, {:error, "Mix.install failed: {:failed_connect, []}"}},
      {:stage, [:minga_org], :compiling}
    ]
  end

  @doc "minga_knowledge_graph fails to reach Hex."
  @spec failed_install_script() :: [term()]
  def failed_install_script do
    [
      {:output, [:minga_knowledge_graph],
       "Resolving Hex dependencies...\nResolution completed in 0.12s\n* Getting minga_knowledge_graph (Hex package)\n** (Mix) httpc request failed: {:failed_connect, [{:to_address, {~c\"repo.hex.pm\", 443}}, {:inet, [:inet], :timeout}]}\n"},
      {:done, :minga_knowledge_graph,
       {:error,
        "Mix.install failed: httpc request failed: {:failed_connect, [{:to_address, {~c\"repo.hex.pm\", 443}}]}"}}
    ]
  end

  @doc "minga_knowledge_graph fails to reach Hex, then minga_org fails to resolve, so two failure cards show."
  @spec two_failed_installs_script() :: [term()]
  def two_failed_installs_script do
    failed_install_script() ++
      [
        {:output, [:minga_org],
         "Resolving Hex dependencies...\n** (Mix) Hex dependency resolution failed: no version of minga_org matches ~> 0.5\n"},
        {:done, :minga_org,
         {:error, "Mix.install failed: no version of minga_org matches ~> 0.5"}}
      ]
  end

  defmodule GitExtended do
    @moduledoc false
    @spec name() :: atom()
    def name, do: :minga_git_extended
    @spec description() :: String.t()
    def description, do: "Git status, blame and history"
    @spec version() :: String.t()
    def version, do: "0.9.1"
  end

  defmodule Org do
    @moduledoc false
    @spec name() :: atom()
    def name, do: :minga_org
    @spec description() :: String.t()
    def description, do: "Org files"
    @spec version() :: String.t()
    def version, do: "0.4.2"
  end

  defmodule Hello do
    @moduledoc false
    @spec name() :: atom()
    def name, do: :minga_hello
    @spec description() :: String.t()
    def description, do: "A first extension"
    @spec version() :: String.t()
    def version, do: "0.1.0"
  end
end
