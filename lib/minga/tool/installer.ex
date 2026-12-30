defmodule Minga.Tool.Installer do
  @moduledoc """
  Behaviour for tool installers.

  Each installation method (npm, pip, cargo, go install, GitHub releases)
  implements this behaviour. The `Tool.Manager` dispatches to the
  appropriate installer based on the recipe's `:method` field.

  ## DI pattern

  An installer backend is a `{module, context}` pair. The context is passed
  unchanged to the module's callbacks and may hold instance-specific state.

  `for_method/1` selects the default module for a recipe method, honoring
  module overrides in `:minga, :tool_installers`. These backends receive
  `nil` as context. For a single Manager instance, pass an `:installer`
  backend when starting it.
  """

  alias Minga.Tool.Recipe

  @typedoc "Installer module paired with its callback context."
  @type backend :: {module(), term()}

  @typedoc "Progress stage reported during installation."
  @type progress_stage :: :downloading | :extracting | :installing | :linking | :verifying

  @typedoc "Progress callback invoked by installers to report status."
  @type progress_callback :: (progress_stage(), String.t() -> :ok)

  @callback install(Recipe.t(), dest_dir :: String.t(), progress_callback(), context :: term()) ::
              {:ok, version :: String.t()} | {:error, term()}

  @callback uninstall(Recipe.t(), dest_dir :: String.t(), context :: term()) ::
              :ok | {:error, term()}

  @callback installed_version(Recipe.t(), dest_dir :: String.t(), context :: term()) ::
              {:ok, String.t()} | nil

  @doc """
  Returns the latest published version of the recipe's package.

  The call must give up within `latest_version_timeout_seconds/0`. `Minga.Tool.Manager` kills a lookup that runs longer, but killing the lookup process does not stop a subprocess it started, so each backend bounds its own subprocess or network request.
  """
  @callback latest_version(Recipe.t(), context :: term()) ::
              {:ok, String.t()} | {:error, term()}

  @latest_version_timeout_seconds 10

  @doc "Seconds a latest-version lookup may spend in its subprocess or network request."
  @spec latest_version_timeout_seconds() :: pos_integer()
  def latest_version_timeout_seconds, do: @latest_version_timeout_seconds

  @doc "curl arguments that bound a latest-version request to `latest_version_timeout_seconds/0`."
  @spec curl_timeout_args() :: [String.t()]
  def curl_timeout_args, do: ["--max-time", Integer.to_string(@latest_version_timeout_seconds)]

  @doc "Removes an installer's destination directory."
  @spec remove_installation(String.t()) :: :ok | {:error, File.posix()}
  def remove_installation(dest_dir) do
    case File.rm_rf(dest_dir) do
      {:ok, _} -> :ok
      {:error, reason, _} -> {:error, reason}
    end
  end

  @doc "Returns the default installer backend for a given method atom."
  @spec for_method(atom()) :: backend()
  def for_method(method) when is_atom(method) do
    overrides = Application.get_env(:minga, :tool_installers, %{})

    case Map.get(overrides, method) do
      nil -> default_backend(method)
      module -> {module, nil}
    end
  end

  @spec default_backend(atom()) :: backend()
  defp default_backend(:npm), do: {Minga.Tool.Installer.Npm, nil}
  defp default_backend(:pip), do: {Minga.Tool.Installer.Pip, nil}
  defp default_backend(:cargo), do: {Minga.Tool.Installer.Cargo, nil}
  defp default_backend(:go_install), do: {Minga.Tool.Installer.GoInstall, nil}
  defp default_backend(:github_release), do: {Minga.Tool.Installer.GitHubRelease, nil}
end
