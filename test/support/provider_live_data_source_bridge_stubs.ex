defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs do
  @moduledoc false

  alias Zaq.Contracts.{Record, RecordPage}

  import Zaq.Test.DocumentListingFixtures

  def put_bridge(provider, bridge_module) do
    channels = Application.get_env(:zaq, :channels, %{})
    provider_config = Map.get(channels, provider, %{})

    Application.put_env(
      :zaq,
      :channels,
      Map.put(channels, provider, Map.put(provider_config, :bridge, bridge_module))
    )
  end

  def record(id, name, kind \\ :folder) do
    %Record{id: id, name: name, kind: kind, permissions: []}
  end

  def page(records, cursor) do
    signed_listing_page(%RecordPage{
      resource_type: :folder,
      records: records,
      pagination: %{cursor: cursor, has_more?: not is_nil(cursor)}
    })
  end
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.UnexpectedResponse do
  @moduledoc false

  def list_files(_config, _params, _context), do: :unexpected
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.NoWebhookCapabilities do
  @moduledoc false

  alias Zaq.Channels.DataSourceBridge

  def capability_snapshot(_config) do
    {:ok,
     %{
       required: DataSourceBridge.required_capabilities(),
       resolved: %{list_items: true},
       labels: DataSourceBridge.capability_meta()
     }}
  end
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.WebhookCapabilities do
  @moduledoc false

  alias Zaq.Channels.DataSourceBridge

  def capability_snapshot(_config) do
    {:ok,
     %{
       required: DataSourceBridge.required_capabilities(),
       resolved: %{watch_changes_webhook: true},
       labels: DataSourceBridge.capability_meta()
     }}
  end
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.ContinuationThenHalt do
  @moduledoc false

  alias Zaq.Test.ProviderLiveDataSourceBridgeStubs, as: Stubs

  def list_files(_config, %{"page_token" => "next-1"}, _context) do
    {:ok,
     Stubs.page(
       [
         Stubs.record("folder-b", "Bravo"),
         Stubs.record("folder-a", "Alpha"),
         Stubs.record("folder-b", "Bravo")
       ],
       nil
     )}
  end

  def list_files(_config, _params, _context) do
    {:ok, Stubs.page([Stubs.record("folder-z", "Zulu")], "next-1")}
  end
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.StillMore do
  @moduledoc false

  alias Zaq.Test.ProviderLiveDataSourceBridgeStubs, as: Stubs

  def list_files(_config, _params, _context) do
    {:ok, Stubs.page([Stubs.record("folder-one", "Only One")], "still-more")}
  end
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.CaptureContext do
  @moduledoc false

  alias Zaq.Test.ProviderLiveDataSourceBridgeStubs, as: Stubs

  def list_files(_config, params, context) do
    send(self(), {:provider_live_list_files, params, context})
    {:ok, Stubs.page([Stubs.record("folder-captured", "Captured")], nil)}
  end
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.DisplayMessageError do
  @moduledoc false

  def list_files(_config, _params, _context) do
    {:error,
     %{
       message: "raw",
       display_message: "friendly",
       code: "E42",
       provider: "google_drive",
       status: 503
     }}
  end
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.NilError do
  @moduledoc false

  def list_files(_config, _params, _context), do: {:error, nil}
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.DuplicateRecord do
  @moduledoc false

  alias Zaq.Test.ProviderLiveDataSourceBridgeStubs, as: Stubs

  def list_files(_config, _params, _context) do
    record = Stubs.record("shared-folder", "Shared Folder")

    {:ok, Stubs.page([record, record], nil)}
  end
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.NonListRecordsPage do
  @moduledoc false

  alias Zaq.Contracts.RecordPage

  def list_files(_config, _params, _context) do
    {:ok, %RecordPage{resource_type: :folder, records: :not_a_list}}
  end
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.DefaultScopesSuccess do
  @moduledoc false

  alias Zaq.Test.ProviderLiveDataSourceBridgeStubs, as: Stubs

  def list_files(_config, _params, _context), do: {:ok, Stubs.page([], nil)}

  def oauth_default_scopes(_config), do: {:ok, ["scope.z", "scope.a", "scope.z"]}
end

defmodule Zaq.Test.ProviderLiveDataSourceBridgeStubs.DefaultScopesInvalid do
  @moduledoc false

  alias Zaq.Test.ProviderLiveDataSourceBridgeStubs, as: Stubs

  def list_files(_config, _params, _context), do: {:ok, Stubs.page([], nil)}

  def oauth_default_scopes(_config), do: {:ok, "not-a-list"}
end
