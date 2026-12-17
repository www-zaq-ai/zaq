defmodule Zaq.Engine.Workflows.ResultCheckpointTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Contracts.Record
  alias Zaq.Engine.Workflows.ResultCheckpoint

  property "only native Records are restored at their original positions in a JSON result" do
    check all(
            key <- string(:alphanumeric, min_length: 1, max_length: 20),
            bytes <- binary(min_length: 1, max_length: 40),
            prefix <- list_of(integer(), max_length: 5)
          ) do
      record = %Record{
        id: "audio",
        kind: :file,
        name: "voice.ogg",
        mime_type: "audio/ogg",
        content: Base.encode64(bytes),
        attributes: %{"encoding" => "base64"}
      }

      plain = json_round_trip(record)
      marked = Map.merge(plain, %{"__struct__" => "Elixir.Zaq.Contracts.Record", "version" => 1})
      result = %{cascade: %{key => prefix ++ [record, plain, marked]}}
      persisted = json_round_trip(result)
      metadata = result |> ResultCheckpoint.metadata() |> json_round_trip()

      assert ResultCheckpoint.restore(persisted, metadata) ==
               %{"cascade" => %{key => prefix ++ [record, plain, marked]}}

      assert ResultCheckpoint.restore(persisted, nil) == persisted
      assert ResultCheckpoint.restore(persisted, %{"version" => 2}) == persisted
    end
  end

  test "an ambiguous JSON key cannot make a plain map trusted" do
    record = %Record{id: "audio", kind: :file, content: "authorized"}
    plain = %{"id" => "audio", "kind" => "file", "content" => "supplied"}
    result = %{"collision" => plain, collision: record, actual: record}
    persisted = json_round_trip(result)
    restored = ResultCheckpoint.restore(persisted, ResultCheckpoint.metadata(result))

    assert restored["actual"] == record
    assert restored["collision"] == persisted["collision"]
    refute is_struct(restored["collision"])
  end

  defp json_round_trip(value), do: value |> Jason.encode!() |> Jason.decode!()
end
