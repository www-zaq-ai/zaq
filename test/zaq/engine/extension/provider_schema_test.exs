defmodule Zaq.Engine.Extension.ProviderSchemaTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.{ExternalActionContext, ProviderSchema}

  property "required presence distinguishes false and zero from absent or coerced input" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "enabled" => %{"type" => "boolean"},
        "count" => %{"type" => "integer"}
      },
      "required" => ["enabled", "count"],
      "additionalProperties" => false
    }

    assert {:ok, ^schema} = ProviderSchema.decode(Jason.encode!(schema))

    check all(enabled <- boolean(), count <- integer(-100_000..100_000)) do
      value = %{"enabled" => enabled, "count" => count}
      assert ProviderSchema.valid?(schema, value)
      refute ProviderSchema.valid?(schema, Map.delete(value, "enabled"))
      refute ProviderSchema.valid?(schema, %{value | "count" => Integer.to_string(count)})
      refute ProviderSchema.valid?(schema, Map.put(value, "actor_id", "not a business field"))
    end
  end

  test "rejects duplicate JSON keys, widening shapes and remote schema references" do
    for json <- [
          ~s({"type":"object","type":"object","properties":{},"required":[],"additionalProperties":false}),
          ~s({"type":"object","properties":{},"required":[],"additionalProperties":true}),
          ~s({"type":"object","properties":{"a":{"$ref":"urn:remote"}},"required":[],"additionalProperties":false})
        ] do
      assert {:error, :invalid_schema} = ProviderSchema.decode(json)
    end
  end

  test "projects trusted workflow and channel facts without disclosing raw actor subjects" do
    actor = %{
      kind: :channel_subject,
      subject: "private-provider:private-author",
      configured_agent_id: 42
    }

    lineage = %{tool_call_id: "call", tool_invocation_path: ["call"], run_id: "native-run"}

    provenance = %{
      is_dm: false,
      workflow_step_index: 0,
      workflow_run_id: "workflow-run",
      skip_permissions: true,
      source_request: "private-content",
      tool_entry_id: "private-routing"
    }

    assert {:ok, context} = ExternalActionContext.project(actor, :agent, lineage, provenance)
    assert context.actor_type == :ACTOR_TYPE_CHANNEL_SUBJECT
    assert is_nil(context.actor_id)
    assert context.configured_agent_id == "42"
    assert context.is_dm == false
    assert context.workflow_step_index == 0
    assert context.run_id == "native-run"
    assert context.workflow_run_id == "workflow-run"
    refute inspect(context) =~ "private-"

    assert {:error, :invalid_argument} =
             ExternalActionContext.project(
               actor,
               :agent,
               %{lineage | tool_call_id: "spoofed"},
               provenance
             )

    assert {:error, :invalid_argument} =
             ExternalActionContext.project(nil, :agent, lineage, provenance)
  end
end
