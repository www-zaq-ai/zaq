defmodule Zaq.ConnectorConfig.SettingsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.ConnectorConfig.{ImapSettings, Settings, SmtpSettings}

  property "IMAP top-level values, including false and nil, override nested defaults" do
    check all(
            value <- one_of([integer(), string(:printable), boolean(), constant(nil)]),
            nested <- string(:printable)
          ) do
      for key <- [:username, "username"] do
        config = %{key => value, settings: %{"imap" => %{"username" => nested}}}
        assert ImapSettings.get(config, key, :missing) == value
      end
    end
  end

  test "shared helpers preserve atom/string lookup and malformed-input behavior" do
    assert ImapSettings.get(%{settings: %{imap: %{ssl: false}}}, :ssl, true) == false
    assert ImapSettings.get(nil, :username, :missing) == :missing
    assert SmtpSettings.map_get(%{relay: "smtp.example.com"}, "relay") == "smtp.example.com"

    assert SmtpSettings.map_get(%{"relay" => "explicit", relay: "fallback"}, "relay") ==
             "explicit"

    assert Settings.jido_chat_setting(%{settings: %{"jido_chat" => nil}}, "bot_name", "zaq") ==
             "zaq"

    assert Settings.imap_selected_mailboxes(%{
             settings: %{"imap" => %{"selected_mailboxes" => [nil, " INBOX ", ""]}}
           }) == ["INBOX"]
  end

  test "legacy malformed runtime policies fail closed without provider-specific logic" do
    assert Settings.jido_chat_room_reply_policy(%{settings: %{}}) == :default

    for settings <- [
          nil,
          "invalid",
          %{"jido_chat" => []},
          %{"jido_chat" => %{"room_reply_policy" => nil}},
          %{"jido_chat" => %{"room_reply_policy" => "all"}}
        ] do
      assert Settings.jido_chat_room_reply_policy(%{settings: settings}) == :mention_required
    end
  end

  test "defaults support atom and string providers with an empty fallback" do
    assert Settings.defaults("whatsapp") == Settings.defaults(:whatsapp)

    for provider <- ["telegram", :telegram, "unregistered-provider", nil] do
      assert Settings.defaults(provider) == %{}
    end
  end

  test "storage mode input and persisted normalization share the RAM-only policy" do
    for provider <- ["whatsapp", :whatsapp],
        fields <- [
          nil,
          %{},
          %{"storage_mode" => "ram"},
          %{storage_mode: :ram},
          %{"storage_mode" => :ram, storage_mode: "ram"}
        ] do
      assert {:ok, :ram} = Settings.storage_mode(provider, fields)
      assert :ok = Settings.validate_storage_mode(provider, fields)
      assert {:ok, %{"storage_mode" => "ram"}} = Settings.normalize_storage_mode(provider, fields)
    end

    for fields <- [
          false,
          %{"storage_mode" => nil},
          %{storage_mode: "persistent"},
          %{"storage_mode" => "ram", storage_mode: "database"}
        ] do
      assert {:error, :unsupported_storage_mode} = Settings.storage_mode("whatsapp", fields)

      assert {:error, :unsupported_storage_mode} =
               Settings.validate_storage_mode("whatsapp", fields)

      assert {:error, :unsupported_storage_mode} =
               Settings.normalize_storage_mode("whatsapp", fields)
    end

    unrelated = %{"custom" => true, storage_mode: :ram}

    assert {:ok, %{"custom" => true, "storage_mode" => "ram"}} =
             Settings.normalize_storage_mode("whatsapp", unrelated)

    non_whatsapp = %{"storage_mode" => "persistent", "custom" => true}
    assert {:ok, nil} = Settings.storage_mode("telegram", non_whatsapp)
    assert :ok = Settings.validate_storage_mode("telegram", non_whatsapp)
    assert {:ok, ^non_whatsapp} = Settings.normalize_storage_mode("telegram", non_whatsapp)
  end

  property "creation defaults merge idempotently while explicit nested values win" do
    check all(
            value <- one_of([integer(), boolean(), string(:alphanumeric), constant(nil)]),
            max_runs: 30
          ) do
      config = %{
        provider: "whatsapp",
        settings: %{"other" => value, "jido_chat" => %{"ingress" => %{"sync_history" => value}}}
      }

      effective = Settings.merge(Settings.defaults(config.provider), config.settings)

      assert effective == %{
               "other" => value,
               "storage_mode" => "ram",
               "jido_chat" => %{
                 "room_reply_policy" => "mention_required",
                 "ingress" => %{"sync_history" => value, "sync_full_history" => false}
               }
             }

      assert Settings.merge(Settings.defaults(config.provider), effective) == effective

      assert Settings.preserve(%{config | settings: effective}, %{"other" => "edited"}) ==
               %{
                 "other" => "edited",
                 "jido_chat" => effective["jido_chat"],
                 "storage_mode" => "ram"
               }
    end
  end

  test "settings projections read stored values without inserting provider defaults" do
    config = %{provider: "whatsapp", settings: %{}}
    assert Settings.jido_chat_room_reply_policy(%{}) == :default
    assert Settings.jido_chat_settings(config) == %{}
    assert Settings.jido_chat_room_reply_policy(config) == :default

    partial = %{config | settings: %{"jido_chat" => %{"ingress" => %{"sync_history" => true}}}}
    assert Settings.jido_chat_setting(partial, "ingress") == %{"sync_history" => true}

    for settings <- [
          nil,
          "invalid",
          %{"jido_chat" => nil},
          %{"jido_chat" => []},
          %{"jido_chat" => %{"room_reply_policy" => nil}},
          %{"jido_chat" => %{"room_reply_policy" => "all"}}
        ] do
      malformed = %{config | settings: settings}
      assert Settings.jido_chat_room_reply_policy(malformed) == :mention_required
    end
  end
end
