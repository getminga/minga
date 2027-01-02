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
          panel_publication: Minga.Extension.Publication.t() | nil,
          panel_owner_monitor: reference() | nil,
          sidebar_view: MingaEditor.Extension.Sidebar.View.t(),
          right_sidebar: MingaEditor.Extension.Sidebar.Entry.t() | nil,
          displayed_sidebar_offer: MingaEditor.Extension.Sidebar.Offers.target() | nil,
          panel_offers: MingaEditor.Extension.PanelOffers.t(),
          displayed_panel_offers: %{pos_integer() => MingaEditor.Extension.PanelOffers.target()},
          native_focus: MingaEditor.Extension.NativeFocus.selection(),
          extension_overlay_registry: Minga.Extension.Overlay.table(),
          extension_registry: GenServer.server(),
          extension_installer: GenServer.server()
        }

  defstruct events_registry: Minga.EventBus,
            sidebar_registry: nil,
            right_sidebar: nil,
            shell_registry_snapshot: nil,
            panel_publication: nil,
            panel_owner_monitor: nil,
            sidebar_view: %MingaEditor.Extension.Sidebar.View{},
            displayed_sidebar_offer: nil,
            panel_offers: %MingaEditor.Extension.PanelOffers{},
            displayed_panel_offers: %{},
            native_focus: nil,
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
      panel_publication: Keyword.get(opts, :panel_publication),
      panel_owner_monitor: Keyword.get(opts, :panel_owner_monitor),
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

  @doc "Drops Editor-only panel state before handing a frame to the renderer."
  @spec for_render(t()) :: t()
  def for_render(%__MODULE__{} = surfaces),
    do: %{
      surfaces
      | panel_publication: nil,
        panel_owner_monitor: nil,
        sidebar_view: %MingaEditor.Extension.Sidebar.View{},
        right_sidebar: right_sidebar(surfaces),
        displayed_sidebar_offer: nil,
        panel_offers: %MingaEditor.Extension.PanelOffers{},
        displayed_panel_offers: %{},
        native_focus: nil
    }

  defp right_sidebar(surfaces) do
    view = surfaces.sidebar_view

    Enum.find_value([view, view.peer], fn
      %{entry: %{placement: :right} = entry, offer: offer} when is_integer(offer) ->
        state = %{extension_surfaces: surfaces}
        focus = MingaEditor.Extension.NativeFocus

        focused? =
          if focus.legacy_rail?(state),
            do: entry.focused?,
            else: focus.focused?(state, :rail, offer)

        %{entry | offer: offer, focused?: focused?}

      _other ->
        nil
    end)
  end
end
