defmodule ZaqWebTest do
  use ExUnit.Case, async: true

  require ZaqWeb

  test "router role configures routing helpers and DSL imports" do
    expanded = expand_role(:router)

    assert directive?(expanded, :use, "Phoenix.Router", helpers: "false")
    assert directive?(expanded, :import, "Plug.Conn")
    assert directive?(expanded, :import, "Phoenix.Controller")
    assert directive?(expanded, :import, "Phoenix.LiveView.Router")
  end

  test "channel role uses Phoenix.Channel" do
    assert directive?(expand_role(:channel), :use, "Phoenix.Channel")
  end

  test "controller role configures formats, gettext, plug imports and verified routes" do
    expanded = expand_role(:controller)

    assert directive?(expanded, :use, "Phoenix.Controller", formats: "[:html, :json]")
    assert directive?(expanded, :use, "Gettext", backend: "ZaqWeb.Gettext")
    assert directive?(expanded, :import, "Plug.Conn")
    assert_verified_routes(expanded)
  end

  test "live_view role includes shared html directives" do
    expanded = expand_role(:live_view)

    assert directive?(expanded, :use, "Phoenix.LiveView")
    assert_html_directives(expanded)
  end

  test "live_component role includes shared html directives" do
    expanded = expand_role(:live_component)

    assert directive?(expanded, :use, "Phoenix.LiveComponent")
    assert_html_directives(expanded)
  end

  test "html role configures component use and limited controller imports" do
    expanded = expand_role(:html)

    assert directive?(expanded, :use, "Phoenix.Component")

    assert directive?(
             expanded,
             :import,
             "Phoenix.Controller",
             only: "[get_csrf_token: 0, view_module: 1, view_template: 1]"
           )

    assert_html_directives(expanded)
  end

  defp expand_role(role) do
    Macro.expand_once(quote(do: ZaqWeb.__using__(unquote(role))), __ENV__)
  end

  defp assert_html_directives(expanded) do
    assert directive?(expanded, :use, "Gettext", backend: "ZaqWeb.Gettext")
    assert directive?(expanded, :import, "Phoenix.HTML")
    assert directive?(expanded, :import, "ZaqWeb.CoreComponents")
    assert directive?(expanded, :import, "ZaqWeb.Helpers.DateFormat")
    assert directive?(expanded, :alias, "Phoenix.LiveView.JS")
    assert directive?(expanded, :alias, "ZaqWeb.Layouts")
    assert_verified_routes(expanded)
  end

  defp assert_verified_routes(expanded) do
    assert directive?(expanded, :use, "Phoenix.VerifiedRoutes",
             endpoint: "ZaqWeb.Endpoint",
             router: "ZaqWeb.Router",
             statics: "ZaqWeb.static_paths()"
           )
  end

  defp directive?(expanded, kind, module, options \\ []) do
    expanded
    |> Macro.prewalker()
    |> Enum.any?(fn
      {^kind, _, [directive_module]} ->
        Macro.to_string(directive_module) == module and options == []

      {^kind, _, [directive_module, directive_options]} ->
        Macro.to_string(directive_module) == module and
          normalize_options(directive_options) == Enum.sort(options)

      _ ->
        false
    end)
  end

  defp normalize_options(options) when is_list(options) do
    Enum.map(options, fn {key, value} -> {key, Macro.to_string(value)} end)
    |> Enum.sort()
  end

  defp normalize_options(_options), do: []
end
