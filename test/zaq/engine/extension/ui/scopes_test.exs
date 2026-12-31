defmodule Zaq.Engine.Extension.UI.ScopesTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiConfirmation, UiControl, UiFormValues, UiView}
  alias Zaq.Engine.Extension.UI.{Reply, Scopes, View}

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
end
