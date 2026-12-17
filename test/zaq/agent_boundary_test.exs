defmodule Zaq.AgentBoundaryTest do
  use ExUnit.Case, async: true

  alias Boundary.Mix.View
  alias Zaq.Agent.Tools.Ingestion.SetDocumentWatch
  alias Zaq.Channels.Api, as: ChannelsApi
  alias Zaq.Channels.DataSourceBridge
  alias Zaq.Channels.Events, as: ChannelsEvents
  alias Zaq.Contracts.Record
  alias Zaq.Engine.Api, as: EngineApi
  alias Zaq.Engine.Conversations
  alias Zaq.Engine.Events, as: EngineEvents
  alias Zaq.Engine.Messages
  alias Zaq.Engine.Resources.{Fields, Query, Registry}
  alias Zaq.Event
  alias Zaq.HttpRequest
  alias Zaq.Ingestion.Api, as: IngestionApi
  alias Zaq.Ingestion.{DocumentWatch, Events}
  alias Zaq.InternalBoundaries
  alias Zaq.Materialization.Handle
  alias Zaq.NodeRouter
  alias Zaq.Repo
  alias Zaq.System.SecretConfig
  alias Zaq.Types.EncryptedString

  test "the compiler expands the common role dependencies into Agent's grants" do
    expected = [Zaq, NodeRouter, Zaq.Contracts, InternalBoundaries]
    assert Enum.sort(Zaq.role_deps()) == Enum.sort(expected)

    %{deps: granted} = Boundary.get(View.build(), Zaq.Agent)
    assert Enum.all?(expected, &({&1, :runtime} in granted))
  end

  test "Agent may reference shared contracts and event builders, but not foreign adapters or implementations" do
    view = View.build()
    caller = SetDocumentWatch

    assert %{name: Zaq.Agent, check: %{out: true, aliases: true}} =
             Boundary.for_module(view, caller)

    allowed = [
      ChannelsEvents,
      EngineEvents,
      Events,
      NodeRouter,
      Record,
      Repo,
      HttpRequest,
      Handle,
      EncryptedString
    ]

    forbidden = [
      ChannelsApi,
      DataSourceBridge,
      EngineApi,
      Conversations,
      IngestionApi,
      DocumentWatch,
      SecretConfig
    ]

    assert rejected_targets(view, caller, allowed ++ forbidden) == Enum.sort(forbidden)
  end

  test "Agent shares resource field metadata without access to Engine schema bindings or queries" do
    view = View.build()
    caller = Zaq.Agent.Tools.Resources.QueryResources

    assert rejected_targets(view, caller, [Fields, Query, Registry], :call) ==
             Enum.sort([Query, Registry])

    assert rejected_targets(view, Fields, [Repo, Registry], :call) == Enum.sort([Repo, Registry])
  end

  test "an event-builder boundary does not inherit Agent's repository or service grants" do
    view = View.build()

    assert %{name: Events, check: %{out: true, aliases: true}} = Boundary.for_module(view, Events)

    assert rejected_targets(view, SetDocumentWatch, [Event, Repo, EngineEvents]) == []

    forbidden = [Repo, EngineEvents, IngestionApi, InternalBoundaries]
    assert rejected_targets(view, Events, [Event | forbidden]) == Enum.sort(forbidden)
  end

  test "using the contracts boundary does not grant privileged capabilities" do
    view = View.build()
    caller = Messages.Incoming
    forbidden = [EncryptedString, Handle, HttpRequest, Repo]

    assert %{name: Messages, check: %{out: true}} = Boundary.for_module(view, caller)
    assert rejected_targets(view, Record, [Handle], :call) == []
    assert rejected_targets(view, caller, [Record | forbidden], :call) == Enum.sort(forbidden)
  end

  defp rejected_targets(view, caller, targets, reference_type \\ :alias_reference) do
    references =
      Enum.map(targets, fn target ->
        %{
          from: caller,
          from_function: {:run, 2},
          to: target,
          mode: :runtime,
          type: reference_type,
          file: __ENV__.file,
          line: __ENV__.line
        }
      end)

    view
    |> Boundary.errors(references)
    |> Enum.flat_map(fn
      {:invalid_reference, %{reference: %{to: target}}} -> [target]
      _error -> []
    end)
    |> Enum.sort()
  end
end
