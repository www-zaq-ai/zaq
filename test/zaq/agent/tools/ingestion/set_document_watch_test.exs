defmodule Zaq.Agent.Tools.Ingestion.SetDocumentWatchTest do
  use ExUnit.Case, async: true

  alias Zaq.Agent.Tools.Ingestion.SetDocumentWatch

  test "pre-validation preserves non-map params" do
    assert {:ok, :raw_params} = SetDocumentWatch.on_before_validate_params(:raw_params)
  end
end
