defmodule ZaqWeb.PreviewReferenceTest do
  use ExUnit.Case, async: true

  alias Zaq.Contracts.Record
  alias ZaqWeb.PreviewReference

  test "sign_record/2 returns nil when record has no materialization handle" do
    record = %Record{id: "record-1", kind: :file}

    assert PreviewReference.sign_record(record, %{id: "user-1"}) == nil
  end

  test "sign_record/2 rejects a plain map that resembles a materializable record" do
    record = %{
      id: "record-1",
      kind: :file,
      path: "/archive/report.pdf",
      materialization_handle: "handle-1"
    }

    viewer = %{id: "user-1"}

    assert PreviewReference.sign_record(record, viewer) == nil
  end

  test "binds the source to a string-keyed user without carrying a handle" do
    record = %Record{
      id: "record-1",
      kind: :file,
      path: "/archive/quarterly/report.pdf",
      attributes: nil,
      materialization_handle: "handle-1"
    }

    token = PreviewReference.sign_record(record, %{"id" => "user-1"})
    assert {:ok, payload} = PreviewReference.verify(token, %{"id" => "user-1"})

    assert payload["source"] == "/archive/quarterly/report.pdf"
    refute Map.has_key?(payload, "handle")
    refute Map.has_key?(payload, "filename")
    assert payload["user_id"] == "user-1"
    assert payload["v"] == 2
    assert payload["type"] == "record"
    assert {:error, :invalid_preview_reference} = PreviewReference.verify(token, %{id: "user-2"})
  end

  test "uses the record id as the source when path is absent" do
    record = %Record{
      id: "generated.txt",
      kind: :file,
      materialization_handle: "handle-1"
    }

    token = PreviewReference.sign_record(record, %{id: "user-1"})
    assert {:ok, payload} = PreviewReference.verify(token, %{id: "user-1"})

    assert payload["source"] == "generated.txt"
  end

  test "does not mint references without source or viewer identity" do
    record = %Record{
      id: nil,
      kind: :file,
      path: nil,
      name: nil,
      attributes: nil,
      materialization_handle: "handle-1"
    }

    assert is_nil(PreviewReference.sign_record(record, %{id: "user-1"}))

    assert is_nil(
             PreviewReference.sign_record(%{record | id: "file-1"}, %{username: "anonymous"})
           )
  end

  test "verify/2 rejects non-binary token" do
    assert PreviewReference.verify(nil, %{id: "user-1"}) ==
             {:error, :invalid_preview_reference}
  end

  test "verify/2 rejects a signed payload with a nil viewer id" do
    token =
      Phoenix.Token.sign(ZaqWeb.Endpoint, "bo-preview-reference", %{
        "v" => 2,
        "type" => "record",
        "user_id" => nil,
        "source" => "/archive/report.pdf"
      })

    assert PreviewReference.verify(token, %{id: nil}) == {:error, :invalid_preview_reference}
  end
end
