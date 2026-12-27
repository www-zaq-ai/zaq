defmodule Zaq.ConnectorConfig.SettingsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.ConnectorConfig.{ImapSettings, Settings, SmtpSettings}

  test "only WhatsApp defaults both history flags to false" do
    defaults = %{"sync_history" => false, "sync_full_history" => false}
    assert Settings.jido_chat_ingress(%{provider: "whatsapp"}) == defaults

    malformed = %{"jido_chat" => %{"ingress" => nil}}
    assert Settings.jido_chat_ingress(%{provider: :whatsapp, settings: malformed}) == defaults
    assert Settings.jido_chat_ingress(%{provider: "telegram", settings: malformed}) == %{}
  end

  property "explicit WhatsApp ingress settings override only the supplied defaults" do
    check all(history <- member_of([nil, true, false]), full <- member_of([nil, true, false])) do
      ingress =
        %{"sync_history" => history, "sync_full_history" => full, "sync_app_state" => true}
        |> Map.reject(fn {_, value} -> is_nil(value) end)

      config = %{provider: "whatsapp", settings: %{"jido_chat" => %{"ingress" => ingress}}}

      assert Settings.jido_chat_ingress(config) == %{
               "sync_history" => history == true,
               "sync_full_history" => full == true,
               "sync_app_state" => true
             }

      assert Settings.jido_chat_setting(config, "ingress") == ingress
    end
  end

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
end
