defmodule Zaq.Engine.Extension.UI.ScopesTest do
  use ExUnit.Case, async: true

  use ExUnitProperties

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiArgument,
    UiBinding,
    UiConfirmation,
    UiControl,
    UiFormValues,
    UiValue,
    UiView
  }

  alias Zaq.Engine.Extension.UI.{Binding, Form, Reply, Scopes, View}

  test "a disconnected LiveView releases its scope even without a close gesture" do
    view_pid =
      spawn(fn ->
        receive do
          :disconnect -> :ok
        end
      end)

    owner = {1, "session", nil}

    view = %View{
      wire: %UiView{manifest_revision: "manifest", view_handle: "view", view_revision: "revision"},
      graph: nil,
      controls: %{},
      forms: %{}
    }

    {{:ok, %{instance: instance}}, scopes} = Scopes.open(%{}, owner, %{view_pid: view_pid}, view)
    monitor = scopes[instance].view_monitor
    send(view_pid, :disconnect)
    assert_receive {:DOWN, ^monitor, :process, ^view_pid, :normal}
    assert Scopes.caller_down(scopes, monitor) == %{}
  end

  test "confirmation is single-use, session-bound, and accepts no submission arm" do
    owner = {1, "session", nil}
    context = {make_ref(), 0}

    control = %UiControl{
      control_handle: "request-confirmation",
      action: :MUTATE,
      submit: :NO_SUBMISSION
    }

    view = %View{
      wire: %UiView{manifest_revision: "manifest", view_handle: "view", view_revision: "revision"},
      graph: nil,
      controls: %{
        control.control_handle => %{node_id: 1, form_id: nil, read_only?: false, control: control}
      },
      forms: %{}
    }

    scope = %{context: context, operator_scope: "opaque", mode: :editable, surface: :page}
    {{:ok, %{instance: instance}}, scopes} = Scopes.open(%{}, owner, scope, view)

    {{:ok, first, ^context, :interact_mutation, _, _}, scopes} =
      Scopes.reserve(scopes, owner, instance, {:node, 1}, nil, self())

    reply = %Reply{
      receipt: %{status: :MUTATION_STATUS_NOT_EXECUTED, items: []},
      effect: {:confirmation, %UiConfirmation{accept_handle: "accept-peer"}}
    }

    {{:ok, %{effect: {:confirmation, %{accept_handle: token}}}}, scopes} =
      Scopes.complete(scopes, owner, instance, first, {:ok, reply}, nil, nil)

    refute token == "accept-peer"
    accept = {:confirm, token}

    assert {{:error, :stale}, ^scopes} =
             Scopes.reserve(scopes, {1, "different-session", nil}, instance, accept, nil, self())

    assert {{:error, :wrong_submission_kind}, ^scopes} =
             Scopes.reserve(scopes, owner, instance, accept, {:values, %UiFormValues{}}, self())

    {{:ok, accepted, ^context, :interact_mutation, request, _}, scopes} =
      Scopes.reserve(scopes, owner, instance, accept, nil, self())

    assert request.control_handle == "accept-peer"
    assert request.submission == nil

    assert {{:error, :busy}, ^scopes} =
             Scopes.reserve(scopes, owner, instance, accept, nil, self())

    {{:error, :outcome_unknown}, scopes} =
      Scopes.complete(scopes, owner, instance, accepted, {:error, :outcome_unknown}, nil, nil)

    assert {{:error, :stale}, ^scopes} =
             Scopes.reserve(scopes, owner, instance, accept, nil, self())
  end

  property "only a valid bound submission consumes the write handle" do
    check all(invalid_value <- integer(21..100), valid_value <- integer(0..20)) do
      owner = {1, "session", nil}
      {{:ok, %{instance: instance}}, scopes} = open_bound_form(owner)
      gesture = {:node, 1}
      invalid = form_values(invalid_value)
      missing = {:values, %UiFormValues{}}

      assert {{:error, :stale}, ^scopes} =
               Scopes.reserve(
                 scopes,
                 {1, "other-session", nil},
                 instance,
                 gesture,
                 invalid,
                 self()
               )

      assert {{:error, {:invalid_submission, :invalid_value}}, ^scopes} =
               Scopes.reserve(scopes, owner, instance, gesture, invalid, self())

      assert {{:error, {:invalid_submission, :missing_required_binding}}, ^scopes} =
               Scopes.reserve(scopes, owner, instance, gesture, missing, self())

      assert {{:error, :wrong_submission_kind}, ^scopes} =
               Scopes.reserve(scopes, owner, instance, gesture, nil, self())

      valid = form_values(valid_value)

      {{:ok, :provider, token}, reserved} =
        Scopes.reserve(scopes, owner, instance, gesture, valid, self())

      assert {{:error, :busy}, ^reserved} =
               Scopes.reserve(reserved, owner, instance, gesture, valid, self())

      {{:ok, %{binding_effect: :applied}}, completed} =
        Scopes.complete_provider(reserved, owner, instance, token, {:ok, %{}})

      assert {{:error, :stale}, ^completed} =
               Scopes.reserve(completed, owner, instance, gesture, valid, self())
    end
  end

  defp open_bound_form(owner) do
    control = %UiControl{control_handle: "submit", action: :MUTATE, submit: :FORM_VALUES}

    binding = %Binding{
      protected?: false,
      wire: %UiBinding{
        id: "count",
        required: true,
        value_kind: :UI_VALUE_KIND_INTEGER,
        maximum: %UiValue{value: {:integer_value, 20}}
      }
    }

    trigger = %{
      target: %{access: :mutating},
      mappings: %{"count" => "count"},
      input_schema: %{
        "type" => "object",
        "properties" => %{"count" => %{"type" => "integer"}},
        "required" => ["count"]
      },
      refresh: []
    }

    view = %View{
      wire: %UiView{manifest_revision: "manifest", view_handle: "view", view_revision: "revision"},
      graph: nil,
      controls: %{"submit" => %{node_id: 1, form_id: 2, read_only?: false, control: control}},
      forms: %{2 => %Form{submit: :FORM_VALUES, bindings: %{"count" => binding}}},
      action_bindings: %{triggers: %{1 => trigger}, tables: %{}}
    }

    Scopes.open(%{}, owner, %{surface: :page}, view)
  end

  defp form_values(count) do
    argument = %UiArgument{id: "count", value: %UiValue{value: {:integer_value, count}}}
    {:values, %UiFormValues{fields: [argument]}}
  end
end
