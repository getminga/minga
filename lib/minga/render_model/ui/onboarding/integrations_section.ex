defmodule Minga.RenderModel.UI.Onboarding.IntegrationsSection do
  @moduledoc false

  alias Minga.RenderModel.UI.Onboarding.McpHarness
  alias Minga.RenderModel.UI.Onboarding.RemoteHost

  @type mcp_mode :: :off | :read_only | :sessions

  @type t :: %__MODULE__{
          mcp_mode: mcp_mode(),
          mcp_summary: String.t(),
          harnesses: [McpHarness.t()],
          remote_hosts: [RemoteHost.t()],
          remote_draft: String.t(),
          can_add_remote?: boolean(),
          remote_error: String.t()
        }

  defstruct mcp_mode: :off,
            mcp_summary: "",
            harnesses: [],
            remote_hosts: [],
            remote_draft: "",
            can_add_remote?: false,
            remote_error: ""
end
