defmodule MingaEditor.Layout.FooterOverlays do
  @moduledoc "BEAM visibility source for footer-band overlay placement."

  alias MingaEditor.Agent.SessionDetails
  alias MingaEditor.Layout.NotificationCard
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.Shell.Traditional.Observatory
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.ExtensionSurfaces

  @typedoc """
  A visible footer overlay: its registry surface id and its band content height, or for notifications the newest card, which `MingaEditor.Layout.NotificationCard` sizes and right-aligns.
  """
  @type entry ::
          {surface_id :: atom(),
           content_height :: non_neg_integer() | :max | {:card, NotificationCard.item()}}

  @doc "Returns visible footer-band overlays for the frame, back-to-front by z."
  @spec visible(map()) :: [entry()]
  def visible(state) do
    [
      {:extension_overlay, extension_overlay_visible?(state),
       content_height_extension_overlay(state)},
      {:notifications, notifications_visible?(state), content_height_notifications(state)},
      {:observatory, observatory_visible?(state), content_height_observatory(state)},
      {:extension_panel, extension_panel_visible?(state), :max},
      {:float_popup, float_popup_visible?(state), :max}
    ]
    |> Enum.filter(fn {_id, visible?, _height} -> visible? end)
    |> Enum.map(fn {id, _visible?, height} -> {id, height} end)
  end

  # The terminal draws only the newest notification, as one card; the older ones are counted in its border.
  @spec content_height_notifications(map()) :: {:card, NotificationCard.item()} | 0
  defp content_height_notifications(%Input{intent: %{frame: %{notifications: %{items: items}}}})
       when is_list(items),
       do: newest_card(items)

  defp content_height_notifications(%{feedback: %{notifications: %{items: items}}})
       when is_list(items),
       do: newest_card(items)

  defp content_height_notifications(_state), do: 0

  @spec newest_card([NotificationCard.item()]) :: {:card, NotificationCard.item()} | 0
  defp newest_card([]), do: 0
  defp newest_card(items), do: {:card, Enum.at(items, -1)}

  @spec content_height_observatory(map()) :: non_neg_integer()
  defp content_height_observatory(state) do
    case observatory(state) do
      %Observatory{} = observatory -> observatory_content_height(Observatory.data(observatory))
      nil -> 1
    end
  end

  @spec observatory_content_height(MingaEditor.Observatory.Data.t() | nil) :: non_neg_integer()
  defp observatory_content_height(%{tree: tree}),
    do: 1 + Enum.count(Minga.SystemObserver.TreeNode.flatten(tree))

  defp observatory_content_height(nil), do: 1

  @spec content_height_extension_overlay(map()) :: non_neg_integer()
  defp content_height_extension_overlay(state) do
    1 + Enum.count(Minga.Extension.Overlay.all(extension_overlay_registry(state)))
  end

  # ── Per-surface visibility, each reading the builder's underlying source ──────

  # Float popup: an observatory inspection float, or a window carrying a :float
  # popup rule. Mirrors MingaEditor.RenderModel.UI.FloatPopupBuilder.
  @spec float_popup_visible?(map()) :: boolean()
  defp float_popup_visible?(state) do
    observatory_inspection_visible?(observatory(state)) or
      session_details_visible?(state) or
      float_window_visible?(state)
  end

  @spec session_details_visible?(map()) :: boolean()
  defp session_details_visible?(%{
         workspace: %{agent_ui: %{panel: %{session_details: %SessionDetails{}}}}
       }),
       do: true

  defp session_details_visible?(_state), do: false

  @spec observatory_inspection_visible?(Observatory.t() | nil) :: boolean()
  defp observatory_inspection_visible?(%Observatory{} = observatory),
    do: match?(%{visible: true}, Observatory.inspection(observatory))

  defp observatory_inspection_visible?(nil), do: false

  defp float_window_visible?(%Input{windows: %{map: map}}) when is_map(map) do
    Enum.any?(map, fn
      {_id,
       %{
         popup_meta: %MingaEditor.UI.Popup.Active{
           rule: %Minga.Popup.Rule{display: :float}
         }
       }} ->
        true

      _ ->
        false
    end)
  end

  @spec float_window_visible?(map()) :: boolean()
  defp float_window_visible?(%{workspace: %{windows: %{map: map}}}) when is_map(map) do
    Enum.any?(map, fn
      {_id,
       %{
         popup_meta: %MingaEditor.UI.Popup.Active{
           rule: %Minga.Popup.Rule{display: :float}
         }
       }} ->
        true

      _ ->
        false
    end)
  end

  defp float_window_visible?(_state), do: false

  @spec extension_panel_visible?(map()) :: boolean()
  defp extension_panel_visible?(%{intent: %{frame: frame}}), do: frame.extension_panels != []

  defp extension_panel_visible?(state) do
    Minga.Extension.Publication.has_visible_panels?(ExtensionSurfaces.of(state).panel_publication)
  end

  # Observatory: the BEAM observatory panel is toggled on in shell_state.
  # Mirrors MingaEditor.RenderModel.UI.ObservatoryBuilder.
  @spec observatory_visible?(map()) :: boolean()
  defp observatory_visible?(state) do
    case observatory(state) do
      %Observatory{} = observatory -> Observatory.visible?(observatory)
      nil -> false
    end
  end

  defp observatory(%Input{intent: %{frame: %{shell_state: %TraditionalState{} = shell_state}}}),
    do: TraditionalState.observatory(shell_state)

  @spec observatory(map()) :: Observatory.t() | nil
  defp observatory(%MingaEditor.State{
         shell_runtime: %{state: %TraditionalState{} = shell_state}
       }),
       do: TraditionalState.observatory(shell_state)

  defp observatory(_state), do: nil

  defp notifications_visible?(%Input{intent: %{frame: %{notifications: %{items: [_ | _]}}}}),
    do: true

  # Notifications: any active notification item.
  # Mirrors MingaEditor.RenderModel.UI.NotificationsBuilder (visible when items present).
  @spec notifications_visible?(map()) :: boolean()
  defp notifications_visible?(%MingaEditor.State{feedback: %{notifications: %{items: [_ | _]}}}),
    do: true

  defp notifications_visible?(_state), do: false

  # Extension overlay: any registered extension inline overlay.
  # Mirrors MingaEditor.RenderModel.UI.ExtensionOverlayBuilder (entries present).
  @spec extension_overlay_visible?(map()) :: boolean()
  defp extension_overlay_visible?(state) do
    Minga.Extension.Overlay.all(extension_overlay_registry(state)) != []
  end

  @spec extension_overlay_registry(map()) :: Minga.Extension.Overlay.table()
  defp extension_overlay_registry(state),
    do: ExtensionSurfaces.of(state).extension_overlay_registry
end
