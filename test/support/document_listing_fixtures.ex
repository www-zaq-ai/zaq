defmodule Zaq.Test.DocumentListingFixtures do
  @moduledoc false

  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Contracts.RecordPage

  def signed_listing_page(%RecordPage{records: records} = page) do
    records =
      Enum.map(records, fn record ->
        {:ok, signed_record} = Provenance.seal(record)
        signed_record
      end)

    %{page | records: records}
  end

  def signed_listing_page(records) when is_list(records) do
    signed_listing_page(%RecordPage{resource_type: :item, records: records})
  end
end
