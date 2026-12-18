defmodule Zaq.MCPFixtures do
  @moduledoc false

  alias Jido.MCP.JidoAI.ProxyGenerator

  def generated_mcp_proxy(endpoint_id, name) do
    tool = %{"name" => name, "inputSchema" => %{"type" => "object", "properties" => %{}}}
    {:ok, [proxy], _warnings, []} = ProxyGenerator.build_modules(endpoint_id, [tool])
    proxy
  end
end
