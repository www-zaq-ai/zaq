defmodule Zaq.ResourcePolicies.NativeSourceRefTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.Repo
  alias Zaq.ResourcePolicies
  alias Zaq.ResourcePolicies.ResourceRef

  test "encodes native source coordinates without interpreting native IDs" do
    assert {:ok, {"data_source", "v1:12:google_drive2:123:a/b"} = ref} =
             ResourceRef.data_source("google_drive", 12, "a/b")

    assert ResourceRef.new(ref) == {:ok, ref}

    assert ResourceRef.decode_data_source(ref) ==
             {:ok, %{provider: "google_drive", config_id: "12", provider_record_id: "a/b"}}

    assert ResourceRef.target_schema(ref) == {:error, :unresolved_source}
    assert ResourceRef.new({"data_source", "12"}) == {:error, :invalid_resource}

    for native_id <- [" ", "a:b/c\n", "é/☃: ", String.duplicate("a", 2048)] do
      assert {:ok, native_ref} = ResourceRef.data_source("google_drive", "12", native_id)
      assert {:ok, %{provider_record_id: ^native_id}} = ResourceRef.decode_data_source(native_ref)
      assert ResourceRef.new(native_ref) == {:ok, native_ref}
    end

    assert ResourceRef.data_source("google_drive", 12, String.duplicate("a", 2049)) ==
             {:error, :invalid_resource}
  end

  test "rejects malformed scope and leaves Storage and unregistered maps unchanged" do
    for provider <- [
          "disk",
          "Disk",
          "google/drive",
          "",
          " google_drive",
          "google_drive\0",
          "GOOGLE_DRIVE",
          String.duplicate("g", 256)
        ] do
      assert ResourceRef.data_source(provider, 12, "x") == {:error, :invalid_resource}
    end

    for config <- [0, -1, "0", "01", "+1", " 1", "1 ", "9223372036854775808", 1.0] do
      assert ResourceRef.data_source("google_drive", config, "x") ==
               {:error, :invalid_resource}
    end

    for native_id <- ["", <<0>>, "a\0b", <<255>>, nil] do
      assert ResourceRef.data_source("google_drive", 12, native_id) ==
               {:error, :invalid_resource}
    end

    assert ResourceRef.new(%{provider: "google_drive", config_id: 12, provider_record_id: "x"}) ==
             {:error, :invalid_resource}

    assert ResourceRef.new({"storage_entry", "00000000-0000-4000-8000-000000000042"}) ==
             {:ok, {"storage_entry", "00000000-0000-4000-8000-000000000042"}}
  end

  test "rejects noncanonical encodings, invalid lengths and incomplete or extra fields" do
    for encoded <- [
          "v2:12:google_drive2:123:a/b",
          "v1:012:google_drive2:123:a/b",
          "v1:+12:google_drive2:123:a/b",
          "v1: 12:google_drive2:123:a/b",
          "v1:-1:a2:123:x",
          "v1:256:google_drive2:123:a/b",
          "v1:12:google_drive20:123:a/b",
          "v1:12:google_drive2:12049:x",
          "v1:12:google_drive2:123:a",
          "v1:12:google_drive2:123:a/bextra",
          "v1:12:google_drive2:123:a/",
          "v1:12:google_drive2:123:a\0b",
          "v1:4:disk2:121:x",
          "v1:12:google_drive2:001:x",
          "v1:12:google_drive2:013:a/b",
          "v1:12:google_drive2:123:\xFF/"
        ] do
      assert ResourceRef.new({"data_source", encoded}) == {:error, :invalid_resource}

      assert ResourceRef.decode_data_source({"data_source", encoded}) ==
               {:error, :invalid_resource}
    end

    assert ResourceRef.decode_data_source({"person", "12"}) == {:error, :invalid_resource}

    assert ResourceRef.decode_data_source("v1:12:google_drive2:123:a/b") ==
             {:error, :invalid_resource}
  end

  property "valid native UTF-8 bytes roundtrip and scoped tuples never collide" do
    native_id =
      list_of(
        one_of([
          member_of([?a, ?/, ?:, ?\s, ?\n]),
          integer(1..0xD7FF),
          integer(0xE000..0x10FFFF)
        ]),
        min_length: 1,
        max_length: 256
      )
      |> map(&List.to_string/1)

    check all(
            id <- native_id,
            suffix <- native_id,
            config <- integer(1..9_223_372_036_854_775_806)
          ) do
      assert {:ok, ref} = ResourceRef.data_source("google_drive", config, id)

      assert {:ok, %{provider: "google_drive", config_id: config_id, provider_record_id: ^id}} =
               ResourceRef.decode_data_source(ref)

      assert config_id == Integer.to_string(config)
      assert ResourceRef.new(ref) == {:ok, ref}

      assert {:ok, other_id} = ResourceRef.data_source("google_drive", config, id <> suffix)
      assert {:ok, other_config} = ResourceRef.data_source("google_drive", config + 1, id)
      assert {:ok, other_provider} = ResourceRef.data_source("sharepoint", config, id)
      assert ref != other_id
      assert ref != other_config
      assert ref != other_provider
    end
  end

  test "native IDs beyond 255 bytes persist and look up through the existing policy API" do
    native_id = String.duplicate("é", 512)

    assert {:ok, {"data_source", encoded_id} = ref} =
             ResourceRef.data_source("google_drive", 12, native_id)

    assert {:ok, nil} = ResourcePolicies.fetch(ref)

    policy =
      %ResourcePolicy{}
      |> ResourcePolicy.changeset(%{
        resource_type: "data_source",
        resource_id: encoded_id,
        classification_level: 0
      })
      |> Repo.insert!()

    assert {:ok, ^policy} = ResourcePolicies.fetch(ref)
    assert policy.resource_id == encoded_id

    assert {:ok, %{provider_record_id: ^native_id}} =
             ResourceRef.decode_data_source({policy.resource_type, policy.resource_id})
  end
end
