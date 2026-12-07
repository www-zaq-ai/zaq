defmodule Zaq.Contracts.Sheets.RangeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Contracts.Sheets.Range

  describe "parse_matching_ranges/2" do
    test "keeps independently positioned bounds and quoted titles" do
      assert {:ok, %{source: source, destination: destination}} =
               Range.parse_matching_ranges("'Jad''s ! sheet'!Z2:AA4", "'sheet 1 copied'!B8:C10")

      assert source == %{
               sheet_title: "Jad's ! sheet",
               start_row: 1,
               end_row: 4,
               start_column: 25,
               end_column: 27
             }

      assert destination == %{
               sheet_title: "sheet 1 copied",
               start_row: 7,
               end_row: 10,
               start_column: 1,
               end_column: 3
             }
    end

    test "rejects mismatched dimensions and invalid ranges on either side" do
      for {source, destination} <- [
            {"S!A1:B2", "D!A1:B3"},
            {"S!A1:B2", "D!A1:C2"},
            {"S!A1:B2", "D!A1:D1"},
            {"A1", "D!A1"},
            {"S!A1", "A1"},
            {nil, "D!A1"},
            {"S!A1", "D!A:A"}
          ] do
        assert {:error, _} = Range.parse_matching_ranges(source, destination)
      end
    end

    property "equal shapes retain offsets and one extra row is rejected" do
      check all(
              source_row <- integer(1..1000),
              destination_row <- integer(1..1000),
              height <- integer(1..100),
              {last_column, width} <- member_of([{"A", 1}, {"Z", 26}, {"AA", 27}])
            ) do
        source = "S!A#{source_row}:#{last_column}#{source_row + height - 1}"
        destination = "'D !'!A#{destination_row}:#{last_column}#{destination_row + height - 1}"
        assert {:ok, bounds} = Range.parse_matching_ranges(source, destination)
        assert bounds.source.end_row - bounds.source.start_row == height
        assert bounds.destination.end_row - bounds.destination.start_row == height
        assert bounds.source.end_column - bounds.source.start_column == width
        assert bounds.destination.end_column - bounds.destination.start_column == width

        assert {:error, :sheet_range_dimension_mismatch} =
                 Range.parse_matching_ranges(
                   source,
                   "D!A#{destination_row}:#{last_column}#{destination_row + height}"
                 )
      end
    end
  end

  describe "parse_a1/1" do
    test "parses finite, sheet-qualified cells and rectangles without broadening bounds" do
      assert Range.parse_a1("Sheet1!B4") ==
               {:ok,
                %{sheet_title: "Sheet1", start_row: 3, end_row: 4, start_column: 1, end_column: 2}}

      assert Range.parse_a1("'Quarter 1'!A1:AA12") ==
               {:ok,
                %{
                  sheet_title: "Quarter 1",
                  start_row: 0,
                  end_row: 12,
                  start_column: 0,
                  end_column: 27
                }}

      assert {:ok, %{sheet_title: "Jad's ! sheet"}} = Range.parse_a1("'Jad''s ! sheet'!A1")
    end

    test "rejects ambiguous, open, reversed and malformed references" do
      for range <- [
            nil,
            123,
            %{},
            "",
            "A1",
            "NamedRange",
            "Sheet!A:A",
            "Sheet!A1:B",
            "Sheet!A0",
            "Sheet!A01",
            "Sheet!B2:A3",
            "Sheet!A3:B2",
            "!A1",
            "''!A1",
            "Quarter 1!A1",
            "Jad's!A1",
            "'Bad'quote'!A1",
            "S!A1!B2",
            "S!a1",
            "S!A1\nignored"
          ] do
        assert {:error, _} = Range.parse_a1(range), inspect(range)
      end
    end

    property "positive finite row intervals retain their exact bounds" do
      check all(
              first <- integer(1..100_000),
              height <- integer(0..1000),
              {column, start_column, end_column} <-
                member_of([{"A", 0, 1}, {"Z", 25, 26}, {"AA", 26, 27}, {"ZZ", 701, 702}])
            ) do
        last = first + height
        assert {:ok, parsed} = Range.parse_a1("'A!B'!#{column}#{first}:#{column}#{last}")

        assert parsed == %{
                 sheet_title: "A!B",
                 start_row: first - 1,
                 end_row: last,
                 start_column: start_column,
                 end_column: end_column
               }
      end
    end
  end

  describe "normalize/1" do
    test "trims whitespace and returns non-empty" do
      assert Range.normalize("  Sheet1!A1:B2  ") == "Sheet1!A1:B2"
    end

    test "returns nil when empty after trim" do
      assert Range.normalize("   ") == nil
      assert Range.normalize("\n\t  ") == nil
    end

    test "returns nil for non-binary values" do
      assert Range.normalize(nil) == nil
      assert Range.normalize(123) == nil
      assert Range.normalize(:atom) == nil
      assert Range.normalize(%{}) == nil
    end
  end

  describe "valid_a1?/1" do
    test "returns true for valid trimmed inputs" do
      assert Range.valid_a1?("Sheet1!A1")
      assert Range.valid_a1?("  Sheet1!A1:B2  ")
    end

    test "returns false for invalid binaries" do
      refute Range.valid_a1?("Sheet1A1")
      refute Range.valid_a1?("Sheet1!a1")
      refute Range.valid_a1?("Sheet1!1A")
      refute Range.valid_a1?("Sheet1!A")
    end

    test "returns false for non-binary values" do
      refute Range.valid_a1?(nil)
      refute Range.valid_a1?(42)
      refute Range.valid_a1?(:sheet)
      refute Range.valid_a1?(["Sheet1!A1"])
    end
  end
end
