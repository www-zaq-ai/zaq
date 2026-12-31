defmodule Zaq.ExtensionGateway.ValidationVectors do
  @moduledoc false

  def load do
    Path.join(__DIR__, "gateway-validation-v1-wire.txt")
    |> File.stream!()
    |> Map.new(fn line ->
      [name, hex] = String.split(line)
      {name, Base.decode16!(hex, case: :lower)}
    end)
  end
end
