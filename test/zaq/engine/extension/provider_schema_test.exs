defmodule Zaq.Engine.Extension.ProviderSchemaTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Contracts.ActionInvocation
  alias Zaq.Engine.Extension.{ExternalActionContext, ProviderSchema}
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.ExternalActionContext, as: WireContext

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

  test "projects each additional principal and source without copying private identity metadata" do
    for {actor, source, actor_type, actor_id, execution_source} <- [
          {%{person_id: 17}, :agent, :ACTOR_TYPE_PERSON, "17", :EXECUTION_SOURCE_AGENT},
          {%{kind: :bo_user, subject: "private-subject", user_id: 41}, :back_office,
           :ACTOR_TYPE_BO_USER, "41", :EXECUTION_SOURCE_BACK_OFFICE},
          {%{kind: :anonymous, subject: "private-subject"}, :workflow, :ACTOR_TYPE_ANONYMOUS, nil,
           :EXECUTION_SOURCE_WORKFLOW},
          {%{kind: :system, subject: "private-subject"}, :schedule, :ACTOR_TYPE_SYSTEM, nil,
           :EXECUTION_SOURCE_SCHEDULE},
          {%{kind: :system, subject: "private-subject"}, :system, :ACTOR_TYPE_SYSTEM, nil,
           :EXECUTION_SOURCE_SYSTEM}
        ] do
      assert {:ok,
              %WireContext{
                actor_type: ^actor_type,
                actor_id: ^actor_id,
                execution_source: ^execution_source
              }} = ExternalActionContext.project(actor, source, %{}, %{})
    end
  end

  property "only allowlisted trusted facts survive context projection" do
    check all(
            value <- string(:alphanumeric, min_length: 1),
            is_dm <- boolean(),
            index <- integer(0..80)
          ) do
      actor = %{person_id: 17, name: value, team_ids: [42]}
      lineage = %{tool_call_id: "call", tool_invocation_path: ["call"], tool_entry_id: value}

      provenance = %{
        is_dm: is_dm,
        workflow_step_index: index,
        actor_id: value,
        arguments: %{unexpected: value},
        callback: fn -> value end,
        credentials: value
      }

      assert {:ok,
              %WireContext{
                actor_type: :ACTOR_TYPE_PERSON,
                actor_id: "17",
                execution_source: :EXECUTION_SOURCE_AGENT,
                tool_call_id: "call",
                tool_invocation_path: ["call"],
                is_dm: is_dm,
                workflow_step_index: index
              }} == ExternalActionContext.project(actor, :agent, lineage, provenance)
    end
  end

  test "rejects malformed or oversized lineage and bounds the encoded context" do
    actor = %{person_id: 17}
    path = [String.duplicate("r", 256) | Enum.map(1..15, fn _ -> Ecto.UUID.generate() end)]
    tool_call_id = ActionInvocation.id(path)
    lineage = %{tool_call_id: tool_call_id, tool_invocation_path: path}

    assert {:ok, %WireContext{tool_invocation_path: ^path, tool_call_id: ^tool_call_id}} =
             ExternalActionContext.project(actor, :agent, lineage, %{})

    for invalid_path <- [false, %{}, ["different"], path ++ [Ecto.UUID.generate()]] do
      assert {:error, :invalid_argument} =
               ExternalActionContext.project(
                 actor,
                 :agent,
                 %{lineage | tool_invocation_path: invalid_path},
                 %{}
               )
    end

    assert {:error, :invalid_argument} = ExternalActionContext.project(actor, :agent, [], %{})

    assert {:error, :invalid_argument} =
             ExternalActionContext.project(actor, :agent, lineage, nil)

    large_value = String.duplicate("a", 256)

    provenance =
      Map.new(
        ~w(conversation_id execution_id user_message_id channel_provider channel_config_id channel_id
           thread_id message_id workflow_id workflow_run_id workflow_step_id workflow_step_name
           schedule_id)a,
        &{&1, large_value}
      )

    assert {:error, :invalid_argument} =
             ExternalActionContext.project(actor, :agent, lineage, provenance)
  end
end
