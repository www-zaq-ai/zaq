defmodule Zaq.Agent.Tools.Ingestion.IndexDocumentValidationTest do
  use ExUnit.Case, async: true

  alias Zaq.Agent.Tools.Ingestion.IndexDocument

  test "pre-validation preserves non-map params" do
    assert {:ok, [:not, :a, :map]} =
             IndexDocument.on_before_validate_params([:not, :a, :map])
  end
end
