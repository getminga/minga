defmodule MingaEditor.RenderModel.UI.AgentHelpBuilder do
  @moduledoc false

  alias Minga.Keymap.Scope.Agent
  alias Minga.RenderModel.UI.AgentHelp
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Frontend.Emit.Context

  @spec build(Context.t()) :: AgentHelp.t()
  def build(%Context{workspace: %{agent_ui: %UIState{panel: %{help_visible: true}}}} = ctx) do
    focus = help_focus(ctx.intent.frame.editing_model, ctx.intent.frame.capabilities.platform)
    %AgentHelp{visible?: true, groups: Agent.help_groups(focus)}
  end

  def build(%Context{}), do: %AgentHelp{}

  @spec help_focus(atom(), atom()) :: atom()
  defp help_focus(:cua, :macos), do: :cua_macos
  defp help_focus(:cua, _platform), do: :cua_linux
  defp help_focus(_vim, _platform), do: :chat
end
