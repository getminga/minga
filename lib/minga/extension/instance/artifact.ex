defmodule Minga.Extension.Instance.Artifact do
  @moduledoc "Immutable current-generation artifact view and normalized runtime child policy."

  alias Minga.Extension.{InvocationContext, Manifest}
  alias Minga.Keymap.ExtensionShortcuts

  @type restart :: :permanent | :transient | :temporary

  @enforce_keys [:module, :manifest, :source, :owned_modules, :child_spec, :restart]
  defstruct [
    :module,
    :manifest,
    :source,
    :owned_modules,
    :child_spec,
    :restart,
    sidebar_policy: :unrestricted,
    keybindings: {[], %{}},
    command_visibility: :unknown
  ]

  @type t :: %__MODULE__{
          module: module(),
          manifest: Manifest.t(),
          source: {:extension, atom()},
          owned_modules: [module()],
          child_spec: Supervisor.child_spec(),
          restart: restart(),
          sidebar_policy: InvocationContext.sidebar_policy(),
          keybindings: {[Minga.Extension.keybind_spec()], ExtensionShortcuts.scopes()},
          command_visibility: Minga.Command.Registry.visibility()
        }

  @doc "Builds an artifact while preserving the declaration's original restart policy."
  @spec build(
          atom(),
          module(),
          Manifest.t(),
          [module()],
          keyword(),
          Minga.Command.Registry.visibility()
        ) ::
          {:ok, t()} | {:error, term()}
  def build(name, module, manifest, owned_modules, config, visibility \\ :unknown) do
    with {:ok, regular, focused} <- ExtensionShortcuts.compile(manifest.keybindings) do
      original =
        module.child_spec(config) |> Supervisor.child_spec([]) |> Map.put(:modules, [module])

      restart = Map.get(original, :restart, :permanent)

      if restart in [:permanent, :transient, :temporary] do
        {:ok,
         %__MODULE__{
           module: module,
           manifest: manifest,
           source: {:extension, name},
           owned_modules: Enum.sort(Enum.uniq(owned_modules)),
           child_spec: Map.put(original, :restart, :temporary),
           restart: restart,
           keybindings: {regular, focused},
           command_visibility: visibility
         }}
      else
        {:error, {:invalid_restart_policy, restart}}
      end
    end
  rescue
    error -> {:error, {:child_spec_failed, Exception.message(error)}}
  catch
    kind, reason -> {:error, {:child_spec_failed, {kind, reason}}}
  end

  @doc "Records scoped sidebar declarations for extensions that may still target the raw-key SDK."
  @spec with_sidebar_policy(t(), [String.t() | nil]) :: t()
  def with_sidebar_policy(%__MODULE__{keybindings: {_regular, focused}} = artifact, requirements) do
    if Enum.all?(requirements, &(is_nil(&1) or Version.match?("0.2.2", &1))) do
      ids = for {{:sidebar, id}, _bindings} <- focused, into: MapSet.new(), do: id
      %{artifact | sidebar_policy: ids}
    else
      artifact
    end
  end

  @doc "Returns whether a runtime exit should be replaced."
  @spec restart?(restart(), term()) :: boolean()
  def restart?(:permanent, _reason), do: true
  def restart?(:temporary, _reason), do: false
  def restart?(:transient, :normal), do: false
  def restart?(:transient, :shutdown), do: false
  def restart?(:transient, {:shutdown, _reason}), do: false
  def restart?(:transient, _reason), do: true

  @doc "Returns whether an exit is a crash for public lifecycle projection."
  @spec crash?(term()) :: boolean()
  def crash?(:normal), do: false
  def crash?(:shutdown), do: false
  def crash?({:shutdown, _reason}), do: false
  def crash?(_reason), do: true
end
