defmodule Zaq.Engine.Extension.HttpCredentials.ContractTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ecto.Changeset
  alias Zaq.Engine.Extension.HttpCredentials.Contract

  test "execution access includes the shared and Extension scopes" do
    assert Contract.execution_access() == [access_scopes: ["shared", "extension"]]
  end

  test "an ID error takes priority over encryption and unique-name errors" do
    changeset =
      changeset()
      |> Changeset.add_error(:id, "not found")
      |> Changeset.add_error(:api_key, "could not be encrypted", validation: :encryption)
      |> Changeset.add_error(:name, "has already been taken", constraint: :unique)

    assert Contract.result({:error, changeset}, &project/1) ==
             {:ok, %{error: :not_found}}
  end

  test "an API-key encryption error takes priority over a duplicate name" do
    changeset =
      changeset()
      |> Changeset.add_error(:api_key, "could not be encrypted", validation: :encryption)
      |> Changeset.add_error(:name, "has already been taken", constraint: :unique)

    assert Contract.result({:error, changeset}, &project/1) ==
             {:ok, %{error: :encryption_failed}}
  end

  test "a unique name conflict is classified as name_taken" do
    changeset =
      Changeset.add_error(changeset(), :name, "has already been taken", constraint: :unique)

    assert Contract.result({:error, changeset}, &project/1) == {:ok, %{error: :name_taken}}
  end

  test "ordinary API-key and name validation is invalid configuration" do
    changeset =
      changeset()
      |> Changeset.add_error(:api_key, "is required", validation: :required)
      |> Changeset.add_error(:name, "should be at least 2 character(s)",
        validation: :length,
        kind: :min,
        count: 2
      )

    assert Contract.result({:error, changeset}, &project/1) ==
             {:ok, %{error: :invalid_configuration}}
  end

  test "unrelated provider validation is invalid configuration" do
    changeset =
      Changeset.add_error(changeset(), :authorization_scheme, "is invalid",
        validation: :inclusion
      )

    assert Contract.result({:error, changeset}, &project/1) ==
             {:ok, %{error: :invalid_configuration}}
  end

  property "backend diagnostics never escape persistence failure results" do
    check all(diagnostic <- StreamData.string(32..126, min_length: 1, max_length: 48)) do
      assert Contract.result({:error, {:storage_failed, diagnostic}}, &project/1) ==
               {:ok, %{error: :persistence_failed}}
    end
  end

  defp changeset do
    Changeset.change(
      {%{}, %{id: :integer, name: :string, api_key: :string, authorization_scheme: :string}},
      %{}
    )
  end

  defp project(_record), do: flunk("failure result invoked the success projector")
end
