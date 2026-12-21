defmodule ZaqWeb.ChangesetErrorsTest do
  use ExUnit.Case, async: true

  alias ZaqWeb.ChangesetErrors

  test "non-interpolated validation metadata does not enter messages" do
    changeset =
      Ecto.Changeset.change({%{}, %{files: :map}})
      |> Ecto.Changeset.add_error(:files, "Required for file delivery",
        capabilities: {:ok, %{resolved: %{file: :native}}}
      )

    assert ChangesetErrors.format(changeset) == "files: Required for file delivery"
  end

  defmodule SampleSchema do
    use Ecto.Schema

    embedded_schema do
      field :name, :string
      field :count, :integer
    end

    def changeset(attrs) do
      %__MODULE__{}
      |> Ecto.Changeset.cast(attrs, [:name, :count])
      |> Ecto.Changeset.validate_required([:name])
      |> Ecto.Changeset.validate_number(:count, greater_than: 3)
    end
  end

  test "formats errors as a joined string by default" do
    changeset = SampleSchema.changeset(%{"name" => "", "count" => 1})

    formatted = ChangesetErrors.format(changeset)

    assert formatted =~ "name: can't be blank"
    assert formatted =~ "count: must be greater than 3"
  end

  test "supports list output with humanized fields" do
    changeset = SampleSchema.changeset(%{"name" => "", "count" => 1})

    formatted =
      ChangesetErrors.format(changeset,
        join: false,
        humanize_fields: true,
        field_separator: " "
      )

    assert "Name can't be blank" in formatted
    assert "Count must be greater than 3" in formatted
  end

  test "formats errors without field labels when requested" do
    changeset = SampleSchema.changeset(%{"name" => "Example", "count" => 1})

    assert ChangesetErrors.format(changeset, include_field: false, join: false) ==
             ["must be greater than 3"]
  end
end
