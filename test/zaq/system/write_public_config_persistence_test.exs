defmodule Zaq.System.WritePublicConfigPersistenceTest do
  use Zaq.DataCase, async: false

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Repo
  alias Zaq.System, as: Settings
  alias Zaq.System.Actions.WritePublicConfig

  @extension %{extension: true, event_opts: [confidential: true]}

  test "returns persistence_failed and preserves the previous value after rollback" do
    assert {:ok, _} = Settings.set_config("outbound_http.enabled", "false")

    owner = self()
    telemetry_id = "write-public-config-#{System.unique_integer([:positive])}"
    result_ref = make_ref()

    assert :ok =
             :telemetry.attach(
               telemetry_id,
               [:zaq, :repo, :query],
               fn _event, _measurements, metadata, _config ->
                 matching_query? =
                   self() == owner and metadata.repo == Repo and
                     metadata.source == "system_configs" and
                     match?({:ok, _}, metadata.result) and
                     String.starts_with?(metadata.query, "INSERT") and
                     "outbound_http.enabled" in metadata.params

                 if matching_query? do
                   rollback_result =
                     Repo.transaction(fn ->
                       Repo.rollback(:injected_public_config_failure)
                     end)

                   send(owner, {result_ref, rollback_result})
                 end
               end,
               nil
             )

    on_exit(fn -> :telemetry.detach(telemetry_id) end)

    assert ActionContract.execute(
             WritePublicConfig,
             %{key: "outbound_http_enabled", value: true},
             @extension,
             timeout: 0
           ) == {:ok, %{error: :persistence_failed}}

    assert_received {^result_ref, {:error, :injected_public_config_failure}}
    :telemetry.detach(telemetry_id)

    assert Settings.get_config("outbound_http.enabled") == "false"
  end
end
