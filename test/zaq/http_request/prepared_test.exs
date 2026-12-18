defmodule Zaq.HttpRequest.PreparedTest do
  use ExUnit.Case, async: true

  alias Zaq.HttpRequest.Prepared
  alias Zaq.System.OutboundHttpPolicy

  test "inspect preserves an absent credential in diagnostics" do
    url = "https://example.com/v1/items"

    prepared = %Prepared{
      method: "GET",
      url: url,
      uri: URI.parse(url),
      headers: %{},
      query: %{},
      body_format: "none",
      timeout_ms: 1_000,
      doc_reference: url,
      policy: %OutboundHttpPolicy{}
    }

    inspected = inspect(prepared, limit: :infinity)

    assert inspected =~ "credential: nil"
    refute inspected =~ "[REDACTED]"
  end
end
