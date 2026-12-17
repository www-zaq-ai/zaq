defmodule Zaq.Agent.Actions.TranscriptionInputTest do
  use ExUnit.Case, async: true

  alias Zaq.Agent.Actions.TranscriptionInput
  alias Zaq.Contracts.Record

  test "materialize rejects a non-file Record" do
    record = %Record{id: "folder-1", kind: :folder}

    assert TranscriptionInput.materialize(record, %{}, 8) == {:error, :invalid_record}
  end

  test "materialize reports a lazy file without a handle as unavailable" do
    record = %Record{
      id: "file-1",
      kind: :file,
      content: nil,
      materialization_handle: nil
    }

    assert TranscriptionInput.materialize(record, %{}, 8) == {:error, :unavailable_record}
  end

  test "decode rejects a Record without bytes" do
    record = %Record{id: "file-1", kind: :file, content: nil}

    assert TranscriptionInput.decode(record, 8) == {:error, :invalid_content}
  end
end
