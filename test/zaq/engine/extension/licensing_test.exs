defmodule Zaq.Engine.Extension.LicensingTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.{ActionProtocol, Licensing, Protocol}

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayHello,
    LicenseDetail,
    LicenseEntitlement,
    LicensePage,
    LicenseParameter,
    LicenseReply,
    LicenseSummary,
    UploadLicense
  }

  property "uploads carry exactly the bytes received, without interpreting the artifact" do
    check all(bytes <- binary(min_length: 1, max_length: 32_768)) do
      assert {:ok, request} = Licensing.request(:upload, %{artifact: bytes})
      assert {:upload, %UploadLicense{artifact: ^bytes}} = request.operation
      assert {:upload, %{}} = Licensing.correlation(request)
    end
  end

  test "enforces upload and pagination boundaries" do
    for bad <- [<<>>, String.duplicate("x", 32_769)] do
      assert {:error, :invalid_argument} = Licensing.request(:upload, %{artifact: bad})
    end

    assert {:error, :invalid_argument} = Licensing.request(:list, %{cursor: "next"})
    assert {:error, :invalid_argument} = Licensing.request(:activate, %{})

    items = Enum.map(1..20, fn _ -> summary(:SUPERSEDED) end)
    assert {:ok, %{items: items}} = list_reply(items)
    assert length(items) == 20
    assert {:error, :invalid_reply} = list_reply([summary(:EXPIRED) | items])
    assert {:error, :invalid_reply} = list_reply([summary(:ACTIVE), summary(:ACTIVE)])
    assert {:error, :invalid_reply} = list_reply([], "different snapshot")
  end

  test "inspect matches the exact identity and snapshot and preserves typed false" do
    item = summary(:SCHEDULED)

    entitlement = %LicenseEntitlement{
      version: 1,
      required: false,
      parameters: %{
        "enabled" => %LicenseParameter{value: {:boolean_value, false}},
        "count" => %LicenseParameter{value: {:integer_value, 2}},
        "region" => %LicenseParameter{value: {:string_value, "eu"}}
      }
    }

    reply = %LicenseReply{
      outcome:
        {:inspect,
         %LicenseDetail{snapshot: "one", item: item, entitlements: %{"example" => entitlement}}}
    }

    correlation = {:inspect, %{snapshot: "one", license_id: item.license_id}}

    assert {:ok,
            %{
              item: %{effective: false},
              entitlements: %{
                "example" => %{
                  required: false,
                  compatibility: :COMPATIBILITY_UNSPECIFIED,
                  parameters: %{"enabled" => false, "count" => 2, "region" => "eu"}
                }
              }
            }} = Licensing.reply(reply, correlation, [:base])

    assert {:error, :invalid_reply} =
             Licensing.reply(
               reply,
               {:inspect, %{snapshot: "other", license_id: item.license_id}},
               [:base]
             )

    assert {:error, :outcome_unknown} = Licensing.reply(reply, {:upload, %{}}, [:base])
  end

  test "Inspect preserves each compatibility result without changing active license state" do
    item = %{summary(:ACTIVE) | effective: true}

    entitlements = %{
      "gateway.offline" => %LicenseEntitlement{version: 1, compatibility: :SUPPORTED},
      "example.unknown" => %LicenseEntitlement{
        version: 2,
        required: true,
        compatibility: :UNKNOWN,
        parameters: %{
          "enabled" => %LicenseParameter{value: {:boolean_value, false}},
          "limit" => %LicenseParameter{value: {:integer_value, 0}},
          "ratio" => %LicenseParameter{value: {:number_value, 0.0}}
        }
      },
      "example.version" => %LicenseEntitlement{version: 5, compatibility: :UNSUPPORTED_VERSION},
      "example.parameters" => %LicenseEntitlement{version: 1, compatibility: :INVALID_PARAMETERS},
      "example.older_peer" => %LicenseEntitlement{version: 1}
    }

    reply = %LicenseReply{
      outcome: {:inspect, %LicenseDetail{snapshot: "one", item: item, entitlements: entitlements}}
    }

    decoded = reply |> LicenseReply.encode() |> LicenseReply.decode()
    correlation = {:inspect, %{snapshot: "one", license_id: item.license_id}}

    assert {:ok, %{item: %{state: :ACTIVE, effective: true}, entitlements: projected}} =
             Licensing.reply(decoded, correlation, [:base])

    assert projected === %{
             "gateway.offline" => %{
               version: 1,
               required: false,
               compatibility: :SUPPORTED,
               parameters: %{}
             },
             "example.unknown" => %{
               version: 2,
               required: true,
               compatibility: :UNKNOWN,
               parameters: %{"enabled" => false, "limit" => 0, "ratio" => 0.0}
             },
             "example.version" => %{
               version: 5,
               required: false,
               compatibility: :UNSUPPORTED_VERSION,
               parameters: %{}
             },
             "example.parameters" => %{
               version: 1,
               required: false,
               compatibility: :INVALID_PARAMETERS,
               parameters: %{}
             },
             "example.older_peer" => %{
               version: 1,
               required: false,
               compatibility: :COMPATIBILITY_UNSPECIFIED,
               parameters: %{}
             }
           }
  end

  test "fetch requires a larger complete reply budget, not just an artifact budget" do
    hello = %GatewayHello{
      capabilities:
        ~w(health.v1 actions.v1 actions.execution-timeout.v1 licensing.v1 licensing.fetch.v1)
    }

    assert [] == Protocol.licensing_features(hello, nil, 262_144)
    assert [] == Protocol.licensing_features(hello, ActionProtocol.offer(65_535), 65_535)
    assert [:base] == Protocol.licensing_features(hello, ActionProtocol.offer(65_536), 262_144)
    assert [:base] == Protocol.licensing_features(hello, ActionProtocol.offer(262_144), 65_536)

    assert [:base, :fetch] ==
             Protocol.licensing_features(hello, ActionProtocol.offer(98_304), 98_304)
  end

  defp list_reply(items, requested \\ nil) do
    reply = %LicenseReply{outcome: {:list, %LicensePage{snapshot: "one", items: items}}}
    Licensing.reply(reply, {:list, %{snapshot: requested}}, [:base])
  end

  defp summary(state) do
    %LicenseSummary{
      license_id: Ecto.UUID.generate(),
      state: state,
      not_before: 1_800_000_000,
      expires_at: 1_803_000_000
    }
  end
end
