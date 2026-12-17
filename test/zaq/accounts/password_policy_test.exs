defmodule Zaq.Accounts.PasswordPolicyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ecto.Changeset
  alias StreamData
  alias Zaq.Accounts.PasswordPolicy

  test "publishes the password requirements in order" do
    assert PasswordPolicy.min_length() == 8
    assert PasswordPolicy.max_length() == 72

    assert PasswordPolicy.requirements() == [
             %{id: :min_length, label: "At least 8 characters"},
             %{id: :max_length, label: "No more than 72 characters"},
             %{id: :lowercase, label: "At least one lowercase letter"},
             %{id: :uppercase, label: "At least one uppercase letter"},
             %{id: :digit, label: "At least one number"},
             %{id: :symbol, label: "At least one special character"}
           ]
  end

  test "rejects nonbinary passwords" do
    refute PasswordPolicy.valid_password?(nil)
    refute PasswordPolicy.valid_password?(~c"StrongPass1!")
    assert PasswordPolicy.valid_password?("StrongPass1!")
  end

  property "rejects every generated nonbinary password" do
    check all(
            password <-
              StreamData.one_of([
                StreamData.boolean(),
                StreamData.integer(-1_000..1_000),
                StreamData.list_of(StreamData.integer(32..126), max_length: 16),
                StreamData.map_of(
                  StreamData.integer(0..10),
                  StreamData.integer(),
                  max_length: 5
                )
              ])
          ) do
      assert PasswordPolicy.valid_password?(password) === false
    end
  end

  test "validates length without applying character-mix errors to nonbinary changes" do
    changeset =
      Changeset.change({%{}, %{password: :map}}, %{password: %{sample: true}})
      |> PasswordPolicy.validate()

    assert Changeset.get_change(changeset, :password) == %{sample: true}
    refute changeset.valid?

    assert [
             password: {"should have at least %{count} item(s)", metadata}
           ] = changeset.errors

    assert metadata[:count] == 8
    assert metadata[:validation] == :length
    assert metadata[:kind] == :min
  end
end
