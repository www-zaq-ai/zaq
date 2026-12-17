defmodule Zaq.Contracts.Record.ProvenanceTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance

  test "projects a plain permission map with only an ID as a loaded entry without rights" do
    plain_projection = Provenance.permission_projection([%{"id" => "permission-1"}])

    struct_projection =
      Provenance.permission_projection([
        %Record{id: "permission-1", kind: :permission, attributes: %{}}
      ])

    assert plain_projection == struct_projection

    assert %{
             "state" => "loaded",
             "entries" => [%{"permission_id" => "permission-1", "rights" => []}]
           } = plain_projection
  end

  property "canonicalizes equivalent permission representations" do
    check all(
            id <- string(:alphanumeric, min_length: 1, max_length: 20),
            principal <- string(:alphanumeric, min_length: 1, max_length: 20)
          ) do
      attributes = %{
        "principal_type" => "user",
        "principal_key" => "  #{String.upcase(principal)}  ",
        "role" => "reader",
        "access_rights" => ["write", " read ", "read"],
        "inherited" => "false"
      }

      string_keyed = %{
        "id" => id,
        "kind" => "permission",
        "name" => "Display only",
        "permissions" => [],
        "attributes" => attributes
      }

      atom_keyed = %{
        id: id,
        kind: :permission,
        name: "Display only",
        permissions: [],
        attributes: attributes
      }

      record = %Record{
        id: id,
        kind: :permission,
        name: "Display only",
        permissions: [],
        attributes: attributes
      }

      expected = %{
        "state" => "loaded",
        "entries" => [
          %{
            "permission_id" => id,
            "principal" => %{"type" => "user", "key" => String.downcase(principal)},
            "role" => "reader",
            "rights" => ["read", "write"],
            "inherited" => false
          }
        ]
      }

      for permission <- [string_keyed, atom_keyed, record] do
        assert Provenance.permission_projection([permission]) == expected
      end
    end
  end
end
