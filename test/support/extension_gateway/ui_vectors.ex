defmodule Zaq.ExtensionGateway.UIVectors do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{GatewayEnvelope, ZaqEnvelope}

  @fixture "test/support/extension_gateway/ui-wire-24.json"

  def load(names) do
    @fixture
    |> File.read!()
    |> Jason.decode!()
    |> Map.fetch!("vectors")
    |> Map.new(&{&1["name"], &1})
    |> Map.take(names)
    |> Map.new(fn {name, %{"direction" => direction, "wire" => segments}} ->
      codec = if direction == "zaq", do: ZaqEnvelope, else: GatewayEnvelope
      bytes = segments |> Enum.map(&decode_segment/1) |> IO.iodata_to_binary()
      {name, codec.decode(bytes)}
    end)
  end

  defp decode_segment(%{"repeat_hex" => hex, "times" => times}),
    do: :binary.copy(decode_segment(hex), times)

  defp decode_segment(hex), do: Base.decode16!(hex, case: :lower)
end
