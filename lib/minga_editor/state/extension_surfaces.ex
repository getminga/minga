defmodule MingaEditor.State.ExtensionSurfaces do
  @moduledoc """
  Per-editor registries through which extensions contribute behavior and UI.

  Keeping registry identities together makes editor isolation explicit without
  moving daemon-singleton extension lifecycle into the Editor process.
  """

  @type t :: %__MODULE__{
          events_registry: Minga.Events.registry(),
          sidebar_registry: MingaEditor.Extension.Sidebar.table(),
          shell_registry_snapshot: MingaEditor.Shell.Registry.Snapshot.t() | nil,
          agent_semantic_ui_registry: MingaEditor.Agent.SemanticUI.Registry.table(),
          extension_panel_registry: Minga.Extension.Panel.table(),
          extension_overlay_registry: Minga.Extension.Overlay.table(),
          extension_registry: GenServer.server(),
          extension_installer: GenServer.server()
        }

  defstruct events_registry: Minga.EventBus,
            sidebar_registry: nil,
            shell_registry_snapshot: nil,
            agent_semantic_ui_registry: MingaEditor.Agent.SemanticUI.Registry,
            extension_panel_registry: Minga.Extension.Panel,
            extension_overlay_registry: Minga.Extension.Overlay,
            extension_registry: Minga.Extension.Registry,
            extension_installer: Minga.Extension.BackgroundInstall

  @doc """
  Creates extension registry state. Without a sidebar registry, the state has no sidebars.

  `:extension_registry` is the `Minga.Extension.Registry` the editor lists your extensions from (`SPC h e l`), and `:extension_installer` the `Minga.Extension.BackgroundInstall` it retries installs and reads their output through; both default to the application's.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    %__MODULE__{
      events_registry: Keyword.get(opts, :events_registry, Minga.EventBus),
      sidebar_registry: Keyword.get(opts, :sidebar_registry),
      shell_registry_snapshot: Keyword.get(opts, :shell_registry_snapshot),
      agent_semantic_ui_registry:
        Keyword.get(opts, :agent_semantic_ui_registry, MingaEditor.Agent.SemanticUI.Registry),
      extension_panel_registry:
        Keyword.get(opts, :extension_panel_registry, Minga.Extension.Panel),
      extension_overlay_registry:
        Keyword.get(opts, :extension_overlay_registry, Minga.Extension.Overlay),
      extension_registry: Keyword.get(opts, :extension_registry, Minga.Extension.Registry),
      extension_installer:
        Keyword.get(opts, :extension_installer, Minga.Extension.BackgroundInstall)
    }
  end

  @doc """
  Returns the registries of an editor state, or of a render input or emit context built from one.

  Layout and the render model both read extension surfaces through this value, so they always read the same tables. A value that carries no registries is a caller error and fails here: reading the application's tables in its place would let another editor in the same VM put its surfaces into this one's frame.
  """
  @spec of(map()) :: t()
  def of(%{extension_surfaces: %__MODULE__{} = surfaces}), do: surfaces
  def of(%{intent: %{frame: %{extension_surfaces: %__MODULE__{} = surfaces}}}), do: surfaces

  @doc "Installs the event registry selected for this editor."
  @spec install_events_registry(t(), Minga.Events.registry()) :: t()
  def install_events_registry(%__MODULE__{} = surfaces, registry),
    do: %{surfaces | events_registry: registry}

  @doc "Installs the semantic agent UI registry selected for this editor."
  @spec install_agent_semantic_ui_registry(
          t(),
          MingaEditor.Agent.SemanticUI.Registry.table()
        ) :: t()
  def install_agent_semantic_ui_registry(%__MODULE__{} = surfaces, table) when is_atom(table),
    do: %{surfaces | agent_semantic_ui_registry: table}
end
