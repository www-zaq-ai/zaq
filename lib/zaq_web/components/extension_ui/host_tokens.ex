defmodule ZaqWeb.Components.ExtensionUI.HostTokens do
  @moduledoc "Resolves explicitly offered references to native Back Office resources."

  use ZaqWeb, :verified_routes

  def link("gateway.enrollment", true), do: ~p"/bo/gateway-enrollment"
  def link(_key, _authorized?), do: nil

  def value("product.name"), do: "ZAQ"
  def value(_key), do: nil
end
