defmodule Zaq.Test.DocumentListingFixtures do
  @moduledoc false

  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Contracts.RecordPage

  def signed_listing_page(page_or_records, claims \\ %{})

  def signed_listing_page(%RecordPage{records: records} = page, claims) do
    records =
      Enum.map(records, fn record ->
        {:ok, signed_record} = Provenance.seal(record, claims)
        signed_record
      end)

    %{page | records: records}
  end

  def signed_listing_page(records, claims) when is_list(records) do
    signed_listing_page(%RecordPage{resource_type: :item, records: records}, claims)
  end
end
