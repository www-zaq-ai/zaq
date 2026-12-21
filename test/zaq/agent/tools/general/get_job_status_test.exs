defmodule Zaq.Agent.Tools.General.GetJobStatusTest do
  use ExUnit.Case, async: true

  import Mox

  alias Zaq.Agent.Tools.General.GetJobStatus
  alias Zaq.Event
  alias Zaq.EventHop
  alias Zaq.NodeRouterMock

  setup :verify_on_exit!

  test "pre-validation preserves non-map params" do
    assert {:ok, nil} = GetJobStatus.on_before_validate_params(nil)
  end

  test "normalizes JSON-style arguments and returns the Engine snapshot" do
    actor = %{user_id: 42}

    snapshot = %{
      root_job_id: 123,
      total: 1,
      counts: %{"completed" => 1},
      result: nil,
      terminal: true,
      successful: true,
      details: [],
      next_offset: nil,
      suggested_poll_ms: nil
    }

    expect(NodeRouterMock, :dispatch, fn %Event{
                                           next_hop: %EventHop{
                                             destination: :engine,
                                             type: :sync
                                           },
                                           actor: ^actor,
                                           opts: [action: :get_job_status],
                                           request: request
                                         } = event ->
      assert request == %{
               root_job_id: 123,
               wait_ms: 0,
               limit: 25,
               offset: 0,
               include_completed: false
             }

      %{event | response: {:ok, snapshot}}
    end)

    assert {:ok, ^snapshot} =
             GetJobStatus.run(
               %{"root_job_id" => 123},
               %{actor: actor, node_router: NodeRouterMock}
             )
  end

  test "returns a validation error without routing when required input is missing" do
    assert {:error, _} = GetJobStatus.run(%{}, %{node_router: NodeRouterMock})
  end
end
