unless Code.ensure_loaded?(Minga.MCP.Protocol) do
  Code.require_file("../../lib/mcp/protocol.ex", __DIR__)
end

for module <- ~w(command evaluator client proxy manifest runner) do
  Code.require_file(module <> ".exs", __DIR__)
end
