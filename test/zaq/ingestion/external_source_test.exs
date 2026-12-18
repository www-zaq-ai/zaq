defmodule Zaq.Ingestion.ExternalSourceTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Mox

  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion.ExternalSource

  setup :verify_on_exit!

  test "config_id/1 returns nil when no config id attribute is present" do
    record = %Record{id: "file-1", kind: :file, attributes: %{}}

    assert ExternalSource.config_id(record) == nil
  end

  test "attribute lookups return nil when record attributes are not a map" do
    record = %Record{id: "file-1", kind: :file, attributes: nil}

    assert ExternalSource.provider(record) == nil
    assert ExternalSource.config_id(record) == nil
    refute ExternalSource.external?(record)
  end

  test "source keeps distinct provider file ids" do
    attrs = %{"provider" => "google_drive", "config_id" => "cfg"}

    source_a =
      ExternalSource.source(%Record{
        id: "a",
        kind: :file,
        attributes: Map.put(attrs, "provider_record_id", "file/1")
      })

    source_b =
      ExternalSource.source(%Record{
        id: "b",
        kind: :file,
        attributes: Map.put(attrs, "provider_record_id", "file:1")
      })

    assert source_a != source_b
    assert source_a == "data_source/google_drive/cfg/file/1"
  end

  property "source preserves the data source namespace and record identity" do
    check all(
            provider <- StreamData.string(:printable, min_length: 1, max_length: 20),
            config_id <- StreamData.string(:printable, min_length: 1, max_length: 20),
            file_id <- StreamData.string(:printable, min_length: 1, max_length: 20)
          ) do
      source =
        ExternalSource.source(%Record{
          id: file_id,
          kind: :file,
          attributes: %{
            "provider" => provider,
            "config_id" => config_id,
            "provider_record_id" => file_id
          }
        })

      assert String.starts_with?(source, "data_source/")
      assert source == Enum.join(["data_source", provider, config_id, file_id], "/")
    end
  end

  property "malformed sources are rejected without routing" do
    context = %{node_router: Zaq.NodeRouterMock}

    check all(
            source <-
              StreamData.one_of([
                StreamData.integer(),
                StreamData.member_of([nil, :invalid_source]),
                StreamData.list_of(StreamData.integer(), max_length: 3)
              ]),
            max_runs: 20
          ) do
      assert ExternalSource.coordinates(source) == :error
      assert ExternalSource.fetch_record(source, context) == {:error, :not_found}
    end

    source = "data_source/disk//docs/report.md"
    assert ExternalSource.coordinates(source) == :error
    assert ExternalSource.fetch_record(source, context) == {:error, :not_found}
  end

  test "fetch_record routes requested fields and normalizes signed source identity" do
    signed_file = signed_file()

    expect(Zaq.NodeRouterMock, :dispatch, fn event ->
      assert event.next_hop.destination == :channels
      assert event.opts[:action] == :data_source_get_file
      assert event.actor == %{user_id: 7}

      assert event.request == %{
               provider: "disk",
               params: %{
                 "config_id" => "42",
                 "file_id" => "docs/report.md",
                 "required_record_fields" => ["mime_type"]
               }
             }

      %{event | response: {:ok, %{record: signed_file}}}
    end)

    assert {:ok,
            %Record{
              kind: :file,
              id: "docs/report.md",
              mime_type: "text/markdown",
              attributes: %{
                "origin" => "fixture",
                "provider" => "disk",
                "config_id" => "42",
                "provider_record_id" => "docs/report.md"
              }
            } = result} =
             ExternalSource.fetch_record(
               "data_source/disk/42/docs/report.md",
               %{
                 actor: %{user_id: 7},
                 node_router: Zaq.NodeRouterMock,
                 required_record_fields: ["mime_type"],
                 ignored: true
               }
             )

    assert result.provenance_ref == signed_file.provenance_ref
  end

  test "fetch_record does not return a file when a folder was requested" do
    expect(Zaq.NodeRouterMock, :dispatch, fn event ->
      assert event.request == %{
               provider: "disk",
               params: %{"config_id" => "42", "file_id" => "docs/report.md"}
             }

      %{event | response: {:ok, %{record: signed_file()}}}
    end)

    assert ExternalSource.fetch_record(
             "data_source/disk/42/docs/report.md",
             %{node_router: Zaq.NodeRouterMock},
             :folder
           ) == {:error, :not_found}
  end

  defp signed_file do
    {:ok, record} =
      Provenance.seal(
        %Record{
          id: "docs/report.md",
          kind: :file,
          mime_type: "text/markdown",
          attributes: %{"origin" => "fixture"}
        },
        %{"provider" => "disk", "config_id" => 42}
      )

    record
  end
end
