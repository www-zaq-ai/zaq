defmodule ZaqWeb.WorkflowEditingBrowserTest do
  @moduledoc "The approved workflow editor journey over an isolated Back Office endpoint."
  use ZaqWeb.ConnCase, async: false

  @moduletag :real_browser
  @password "StrongPass1!"
  @concat "Zaq.Agent.Tools.Workflow.Concat"

  import Mox
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Engine.Workflows
  alias Zaq.TestSupport.HistoryBrowser

  setup :verify_on_exit!

  for engine <- ~w(chromium firefox webkit) do
    @tag timeout: 120_000
    @tag browser_engine: engine
    test "#{engine}: edits steps and batches, rejects stale drafts and preserves run history" do
      set_mox_global()
      stub(Zaq.NodeRouterMock, :find_node, fn _ -> node() end)
      stub(Zaq.NodeRouterMock, :dispatch, &Zaq.NodeRouter.dispatch/1)
      Zaq.DataCase.isolate_event_registry()

      {:ok, admin} = Accounts.change_password(admin_fixture(), %{password: @password})
      {:ok, staff} = Accounts.change_password(staff_fixture(), %{password: @password})

      HistoryBrowser.run!(%{
        runner: "test/e2e/support/workflow-editing-browser.cjs",
        engine: unquote(engine),
        username: admin.username,
        staff_username: staff.username,
        password: @password,
        workflow_id: step_workflow().id,
        batch_workflow_id: batch_workflow().id
      })
    end
  end

  defp step_workflow do
    workflow!(
      "Step editing journey",
      [
        node("make_label", 0, %{"parts" => ["ZAQ", "528"], "separator" => "-"}),
        node("format_label", 1, %{"parts" => ["Case: {{label}}"]}),
        node("finish", 2, %{"parts" => ["{{message}}", "(local)"], "separator" => " "})
      ],
      [
        edge("make_label", "format_label", %{"label" => "make_label.result"}),
        edge("format_label", "finish", %{"message" => "format_label.result"})
      ]
    )
  end

  defp batch_workflow do
    batch = %{
      name: "batch",
      type: "action",
      index: 1,
      module: "Zaq.Agent.Tools.Workflow.Batch",
      params: %{
        "batch_size" => 3,
        "delivery" => "list",
        "process" => [
          %{
            "name" => "join_chunk",
            "type" => "action",
            "module" => @concat,
            "params" => %{"separator" => "|"}
          }
        ]
      }
    }

    workflow!(
      "Batch editing journey",
      [
        node("make_items", 0, %{"parts" => [~w(A B C D E)]}),
        batch
      ],
      [
        edge("make_items", "batch", %{"items" => "make_items.list"})
      ]
    )
  end

  defp workflow!(name, nodes, edges) do
    {:ok, workflow} =
      Workflows.create_workflow(%{name: name, status: "active", nodes: nodes, edges: edges})

    workflow
  end

  defp node(name, index, params),
    do: %{name: name, index: index, type: "action", module: @concat, params: params}

  defp edge(from, to, mapping), do: %{from: from, to: to, mapping: mapping}
end
