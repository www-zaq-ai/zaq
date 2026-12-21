defmodule Zaq.ConnectorConfig.SettingsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.ConnectorConfig.{ImapSettings, Settings, SmtpSettings}

  alias Zaq.ConnectorConfig.FileSettings

  describe "file settings" do
    property "explicit whole-map clearing removes every stored limit and policy without defaults" do
      check all(
              bytes <- integer(1..100_000_000_000),
              policy <- boolean(),
              clear <- member_of([true, "true"])
            ) do
        existing = %{"max_attachment_bytes" => bytes, "send_on_file_failure" => policy}
        form = Map.put(FileSettings.form_values(existing), "clear_stored", clear)
        assert FileSettings.normalize_form(form) == {:ok, %{}}
        assert FileSettings.merge_form(existing, form) == {:ok, %{}}
        assert {:ok, ^existing} = FileSettings.merge_form(existing, %{"clear_stored" => "false"})
        assert {:ok, ^existing} = FileSettings.merge_form(existing, %{})
      end
    end

    test "draft validation attaches file-local errors to the caller's field" do
      snapshot = %{
        resolved: %{file: :native},
        file_delivery: %{
          transfer_mode: :unresolved,
          supports_attachment_edits: false,
          limits: %{
            max_attachment_bytes: %{
              type: :integer,
              unit: :bytes,
              value: :unresolved,
              configurable: true,
              required: true
            }
          }
        }
      }

      changeset = Ecto.Changeset.change({%{}, %{settings: :map, file_delivery: :map}})

      for field <- [:settings, :file_delivery] do
        invalid = FileSettings.validate_changeset(changeset, %{}, field, snapshot)

        assert [{^field, {"Required for file delivery", [file_field: "max_attachment_bytes"]}}] =
                 invalid.errors

        assert FileSettings.validate_changeset(
                 changeset,
                 %{"max_attachment_bytes" => 1_000},
                 field,
                 snapshot
               ) == changeset
      end
    end

    test "file error enrichment preserves caller messages and optional capability results" do
      ordinary = %{settings: ["Connection invalid"], name: ["Required"]}
      changeset = Ecto.Changeset.change({%{}, %{settings: :map}})
      assert FileSettings.enrich_errors(ordinary, changeset) == ordinary

      snapshot = %{resolved: %{file: :native}}

      for capabilities <- [nil, {:ok, snapshot}, {:error, :unavailable}] do
        invalid =
          FileSettings.add_errors(
            changeset,
            :settings,
            %{"max_attachment_mb" => "Above transport ceiling"},
            capabilities: capabilities
          )

        errors = FileSettings.enrich_errors(ordinary, invalid)
        assert errors.settings == ["Connection invalid"]
        assert errors.name == ["Required"]
        assert errors.file_delivery == %{"max_attachment_mb" => "Above transport ceiling"}

        if is_nil(capabilities),
          do: refute(Map.has_key?(errors, :capabilities)),
          else: assert(errors.capabilities == capabilities)
      end
    end

    test "string-keyed file support enforces required limits just like atom-keyed support" do
      for key <- ["file", :file] do
        snapshot = %{
          kind: :communication,
          resolved: %{key => true},
          file_delivery: %{
            transfer_mode: :unresolved,
            supports_attachment_edits: false,
            limits: %{
              max_attachment_bytes: %{
                type: :integer,
                unit: :bytes,
                value: :unresolved,
                configurable: true,
                required: true
              }
            }
          }
        }

        assert FileSettings.validate(%{}, snapshot) ==
                 {:error, %{"max_attachment_bytes" => "Required for file delivery"}}

        assert :ok = FileSettings.validate(%{"max_attachment_bytes" => 1_000}, snapshot)
      end
    end

    test "string-keyed capabilities keep the existing support values and data-source exclusion" do
      for support <- [:native, :fallback, true] do
        assert FileSettings.supported?(%{resolved: %{"file" => support}}, :file)
      end

      for support <- [:unsupported, false, nil, "native", "true"] do
        refute FileSettings.supported?(%{resolved: %{"file" => support}}, :file)
      end

      refute FileSettings.supported?(%{resolved: %{"file" => true, file: false}}, :file)
      refute FileSettings.supported?(%{kind: :data_source, resolved: %{"file" => true}}, :file)
    end

    test "declared numeric rules validate effective values for every shared consumer" do
      snapshot = %{
        resolved: %{file: :native},
        file_delivery: %{
          transfer_mode: :unresolved,
          supports_attachment_edits: false,
          limits: %{
            max_attachment_bytes: %{
              value: :unresolved,
              configurable: true,
              required: true,
              type: :integer,
              unit: :bytes,
              validation: %{greater_than: 10, less_than_or_equal_to: 100}
            }
          }
        }
      }

      assert :ok = FileSettings.validate(%{"max_attachment_bytes" => 11}, snapshot)
      assert :ok = FileSettings.validate(%{"max_attachment_bytes" => 100}, snapshot)

      for value <- [10, 101, "11", 11.0, false, nil, " "] do
        assert {:error, %{"max_attachment_bytes" => _}} =
                 FileSettings.validate(%{"max_attachment_bytes" => value}, snapshot)
      end

      assert {:error, %{"max_attachment_bytes" => "Required for file delivery"}} =
               FileSettings.validate(%{}, snapshot)

      fixed = put_in(snapshot, [:file_delivery, :limits, :max_attachment_bytes, :value], 50)
      assert :ok = FileSettings.validate(%{}, fixed)
      unsupported = put_in(snapshot, [:resolved, :file], :unsupported)
      assert :ok = FileSettings.validate(%{}, unsupported)
      assert :ok = FileSettings.validate(%{"send_on_file_failure" => false}, unsupported)
    end

    property "declared numeric bounds cannot be exceeded even with an unresolved transport ceiling" do
      check all(ceiling <- integer(1..1_000_000), excess <- integer(1..1000)) do
        snapshot = %{
          resolved: %{file: :native},
          file_delivery: %{
            transfer_mode: :unresolved,
            supports_attachment_edits: false,
            limits: %{
              max_attachment_bytes: %{
                type: :integer,
                unit: :bytes,
                value: :unresolved,
                configurable: true,
                required: false,
                validation: %{less_than_or_equal_to: ceiling}
              }
            }
          }
        }

        assert :ok = FileSettings.validate(%{"max_attachment_bytes" => ceiling}, snapshot)

        assert {:error, %{"max_attachment_bytes" => _}} =
                 FileSettings.validate(%{"max_attachment_bytes" => ceiling + excess}, snapshot)
      end
    end

    test "typed declarations survive normalization without granting file support" do
      definition = %{
        value: :unresolved,
        configurable: true,
        required: true,
        type: :integer,
        unit: :bytes,
        validation: %{greater_than: 0, less_than_or_equal_to: 5_000_000}
      }

      snapshot = %{
        file_delivery: %{
          transfer_mode: :unresolved,
          supports_attachment_edits: false,
          limits: %{max_attachment_bytes: definition}
        }
      }

      assert FileSettings.metadata(snapshot).limits.max_attachment_bytes == definition
      assert FileSettings.limit(snapshot, :max_attachment_bytes) == definition
      refute FileSettings.supported?(snapshot, :file)

      for invalid <- [
            %{type: :string},
            %{unit: :count},
            %{validation: %{unknown_rule: 1}},
            %{validation: %{greater_than: "0"}},
            %{validation: [:greater_than]},
            %{validation: %{greater_than: fn -> 0 end}}
          ] do
        malformed =
          put_in(
            snapshot,
            [:file_delivery, :limits, :max_attachment_bytes],
            Map.merge(definition, invalid)
          )

        assert FileSettings.metadata(malformed) == nil
      end
    end

    test "undeclared limits retain the safe fallback when metadata is present or absent" do
      fallback = %{value: :unresolved, configurable: false, required: false}

      definition = %{
        type: :integer,
        unit: :bytes,
        value: 1_000,
        configurable: false,
        required: true
      }

      metadata = %{
        transfer_mode: :unresolved,
        supports_attachment_edits: false,
        limits: %{max_attachment_bytes: definition}
      }

      assert FileSettings.metadata(%{}) == nil
      assert FileSettings.limit(%{}, :max_attachment_bytes) == fallback
      assert FileSettings.metadata(%{file_delivery: metadata}) == metadata
      assert FileSettings.limit(%{file_delivery: metadata}, :max_attachment_bytes) == definition

      assert FileSettings.limit(%{file_delivery: metadata}, :max_attachments_per_message) ==
               fallback
    end

    property "normalizing declared numeric bounds is idempotent" do
      check all(ceiling <- integer(1..100_000_000)) do
        snapshot = %{
          file_delivery: %{
            transfer_mode: :unresolved,
            supports_attachment_edits: false,
            limits: %{
              max_attachment_bytes: %{
                value: ceiling,
                configurable: true,
                required: false,
                type: :integer,
                unit: :bytes,
                validation: %{greater_than: 0, less_than_or_equal_to: ceiling}
              }
            }
          }
        }

        normalized = FileSettings.metadata(snapshot)
        assert normalized == FileSettings.metadata(%{file_delivery: normalized})
        assert normalized.limits.max_attachment_bytes.value == ceiling
      end
    end

    test "data-source capabilities cannot enable message file delivery" do
      for kind <- [:data_source, "data_source"] do
        snapshot = %{
          kind: kind,
          resolved: %{file: :native},
          file_delivery: %{
            transfer_mode: :unresolved,
            supports_attachment_edits: false,
            limits: %{
              max_attachment_bytes: %{
                type: :integer,
                unit: :bytes,
                required: false,
                value: 1000,
                configurable: true
              }
            }
          }
        }

        refute FileSettings.visible?(snapshot)
        refute FileSettings.supported?(snapshot, :file)
        assert FileSettings.metadata(snapshot) == nil
        assert {:error, _} = FileSettings.validate(%{"send_on_file_failure" => true}, snapshot)
      end
    end

    test "decimal MB conversion is exact, including a single byte" do
      assert {:ok, settings} =
               FileSettings.normalize_form(%{
                 "max_attachment_mb" => "1.000001",
                 "max_encoded_message_mb" => "0.000001",
                 "max_attachments_per_message" => "3",
                 "send_on_file_failure" => "false"
               })

      assert settings == %{
               "max_attachment_bytes" => 1_000_001,
               "max_encoded_message_bytes" => 1,
               "max_attachments_per_message" => 3,
               "send_on_file_failure" => false
             }

      assert FileSettings.form_values(settings)["max_attachment_mb"] == "1.000001"
      assert FileSettings.form_values(settings)["send_on_file_failure"] == false
    end

    test "blank limits remove overrides and malformed values produce field errors" do
      assert {:ok, %{}} =
               FileSettings.normalize_form(%{
                 "max_attachment_mb" => " ",
                 "max_attachments_per_message" => ""
               })

      for value <- ["0", "-1", "1e3", "0.0000001", "1.1234567", "NaN", 1.5] do
        assert {:error, %{"max_attachment_mb" => _}} =
                 FileSettings.normalize_form(%{"max_attachment_mb" => value})
      end

      for value <- ["1.5", "0", "bad", false] do
        assert {:error, %{"max_attachments_per_message" => _}} =
                 FileSettings.normalize_form(%{"max_attachments_per_message" => value})
      end

      assert {:error, %{"send_on_file_failure" => _}} =
               FileSettings.normalize_form(%{"send_on_file_failure" => "sometimes"})
    end

    test "declared aggregate and upload constraints use the shared decimal MB conversion" do
      assert {:ok,
              %{
                "max_attachment_bytes_per_message" => 20_000_001,
                "max_upload_request_bytes" => 8_000_001
              }} =
               FileSettings.normalize_form(%{
                 "max_attachment_total_mb" => "20.000001",
                 "max_upload_request_mb" => "8.000001"
               })
    end

    property "every positive byte count survives decimal MB presentation and normalization" do
      check all(bytes <- integer(1..100_000_000_000)) do
        form = FileSettings.form_values(%{"max_attachment_bytes" => bytes})
        assert {:ok, %{"max_attachment_bytes" => ^bytes}} = FileSettings.normalize_form(form)
      end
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
