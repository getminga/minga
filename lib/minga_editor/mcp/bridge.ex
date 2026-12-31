defmodule MingaEditor.MCP.Bridge do
  @moduledoc """
  Editor tool routing schema shared with the stdio bridge's bootstrap catalog.
  """

  @catalog_path Path.join(__DIR__, "bridge.json")
  @external_resource @catalog_path
  @route_fields @catalog_path
                |> File.read!()
                |> JSON.decode!()
                |> Map.fetch!("tools")
                |> Enum.find(&(&1["name"] == "call_descriptor_tool"))
                |> get_in(["inputSchema", "properties", "arguments", "properties"])

  @doc "Adds the routing fields the bridge consumes before forwarding an editor tool call."
  @spec editor_tool(map()) :: map()
  def editor_tool(definition) do
    Map.update!(definition, "inputSchema", fn schema ->
      schema
      |> Map.update!("properties", &Map.merge(&1, @route_fields))
      |> Map.update("required", ["core_instance_id"], &["core_instance_id" | &1])
    end)
  end
end
