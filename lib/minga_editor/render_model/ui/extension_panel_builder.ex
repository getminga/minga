defmodule MingaEditor.RenderModel.UI.ExtensionPanelBuilder do
  @moduledoc false

  alias Minga.RenderModel.UI.ExtensionPanel
  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.Frontend.Emit.Context

  @spec cards(Context.t()) :: [PanelOffers.card()]
  def cards(%Context{intent: %{frame: frame}}), do: frame.extension_panels

  @spec build(Context.t()) :: ExtensionPanel.t()
  def build(%Context{} = ctx), do: %ExtensionPanel{panels: Enum.map(cards(ctx), & &1.panel)}
end
