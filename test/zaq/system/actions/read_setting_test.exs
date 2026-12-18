defmodule Zaq.System.Actions.ReadSettingTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.System, as: Settings
  alias Zaq.System.Actions.ReadSetting

  property "malformed trusted prefixes deny reads instead of falling back" do
    key = "system.settings_action_test.read-" <> Ecto.UUID.generate()
    assert {:ok, _} = Settings.set_config(key, "bare-value")
    params = %{key: key, decrypt: false}

    check all(
            prefix <-
              one_of([
                integer(),
                boolean(),
                constant(:invalid),
                constant(%{}),
                list_of(integer(), max_length: 3)
              ]),
            max_runs: 20
          ) do
      assert ReadSetting.run(params, %{settings_prefix: nil}) == {:error, :permission_denied}
      assert ReadSetting.run(params, %{settings_prefix: prefix}) == {:error, :permission_denied}
    end
  end
end
