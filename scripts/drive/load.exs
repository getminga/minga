unless Code.ensure_loaded?(Minga.MCP.Protocol) do
  Code.require_file("../../lib/mcp/protocol.ex", __DIR__)
end

for module <- ~w(profile instance assertions actions runtime runner mcp cli) do
  Code.require_file("#{module}.exs", __DIR__)
end
