defmodule Zaq.System.Actions.WriteSettingTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.System, as: Settings
  alias Zaq.System.Actions.WriteSetting

  property "malformed trusted prefixes deny writes instead of falling back" do
    key = "write-setting-" <> Ecto.UUID.generate()
    assert {:ok, _} = Settings.set_config(key, "original")
    params = %{key: key, value: "replacement", encrypted: false}

    check all(
            invalid_prefix <-
              one_of([
                constant(nil),
                boolean(),
                integer(-10..10),
                constant([]),
                constant(%{})
              ]),
            max_runs: 20
          ) do
      assert WriteSetting.run(params, %{settings_prefix: invalid_prefix}) ==
               {:error, :permission_denied}

      assert Settings.get_config(key) == "original"
    end
  end
end
