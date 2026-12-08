defmodule ZaqWeb.DesignSystemColorTokensTest do
  use ExUnit.Case, async: true

  @foundations Path.expand("../../assets/css/foundations.css", __DIR__)
  @semantics Path.expand("../../assets/css/semantics.css", __DIR__)
  @external_resource @foundations
  @external_resource @semantics

  @palette [
    {"neon-start", "#0aadca", "#0aadca"},
    {"neon-mid", "#3dd5ee", "#3dd5ee"},
    {"neon-end", "#00d492", "#00d492"},
    {"blue-400", "#027589", "#0aadca"},
    {"blue-300", "#03b6d4", "#3dd5ee"},
    {"blue-200", "#cdf0f6", "#083d52"},
    {"blue-100", "#e6f8fb", "#031d2a"},
    {"black-400", "#0c1324", "#f3f5f7"},
    {"black-300", "#293442", "#d8e2ef"},
    {"black-200", "#43536d", "#a0b2c8"},
    {"black-100", "#69778a", "#72879f"},
    {"neutral-400", "#acb3bd", "#1f2b35"},
    {"neutral-300", "#e2e8f0", "#0d141c"},
    {"neutral-200", "#fafafa", "#091015"},
    {"neutral-100", "#ffffff", "#040b12"},
    {"system-red-strong", "#b70030", "#ff6b82"},
    {"system-red", "#ea003e", "#7f1d2f"},
    {"system-red-100", "#fffafa", "#200d12"},
    {"system-green-strong", "#007c6b", "#34d99a"},
    {"system-green", "#00baa6", "#0f4a2f"},
    {"system-green-100", "#effffd", "#0a2118"},
    {"system-orange-strong", "#843f00", "#ffaa4d"},
    {"system-orange", "#df6f00", "#7a3d00"},
    {"system-orange-100", "#fffbf0", "#1e1208"},
    {"system-blue", "#2a7eff", "#5b9fff"}
  ]

  @semantic_colors [
    {"surface-color-base", "neutral-200", "neutral-100"},
    {"surface-color-raised", "neutral-100", "neutral-300"},
    {"surface-color-elevated", "neutral-300", "neutral-400"},
    {"surface-color-accent", "blue-100", "blue-100"},
    {"surface-color-danger", "system-red-100", "system-red-100"},
    {"surface-color-danger-strong", "system-red-strong", "system-red-strong"},
    {"surface-color-success", "system-green-100", "system-green-100"},
    {"surface-color-warning", "system-orange-100", "system-orange-100"},
    {"border-color-default", "neutral-300", "neutral-400"},
    {"border-color-strong", "neutral-400", "neutral-400"},
    {"border-color-accent", "blue-300", "blue-300"},
    {"border-color-danger", "system-red", "system-red"},
    {"border-color-success", "system-green", "system-green"},
    {"border-color-warning", "system-orange", "system-orange"},
    {"text-color-body-default", "black-400", "black-400"},
    {"text-color-body-secondary", "black-300", "black-300"},
    {"text-color-body-tertiary", "black-200", "black-200"},
    {"text-color-body-invert", "neutral-100", "neutral-100"},
    {"text-color-body-accent", "blue-400", "blue-400"},
    {"text-color-body-danger", "system-red-strong", "system-red-strong"},
    {"text-color-body-success", "system-green-strong", "system-green-strong"},
    {"text-color-body-warning", "system-orange-strong", "system-orange-strong"},
    {"icon-color-default", "black-200", "black-200"},
    {"icon-color-accent", "blue-400", "blue-400"},
    {"icon-color-danger", "system-red", "system-red"},
    {"icon-color-success", "system-green", "system-green"},
    {"neon-gradient-stop-deep", "neon-start", "neon-start"},
    {"neon-gradient-stop-bright", "neon-mid", "neon-mid"},
    {"neon-gradient-stop-accent", "neon-end", "neon-end"},
    {"glow-interactive-inner", "blue-300", "blue-300"},
    {"glow-interactive-outer", "neon-end", "neon-end"},
    {"glow-interactive-diffuse", "blue-400", "blue-400"}
  ]

  for {theme, value_index} <- [{"light", 1}, {"dark", 2}] do
    test "foundation colors retain approved values in #{theme} mode" do
      actual =
        @foundations
        |> declarations_for_theme(unquote(theme))
        |> Map.filter(fn {name, _value} -> String.starts_with?(name, "--zaq-color-") end)

      expected =
        Map.new(@palette, fn entry ->
          {"--zaq-color-#{elem(entry, 0)}", elem(entry, unquote(value_index))}
        end)

      assert actual == expected
    end

    test "semantic colors retain approved palette mappings in #{theme} mode" do
      actual =
        @semantics
        |> declarations_for_theme(unquote(theme))
        |> Map.filter(fn {name, _value} ->
          String.contains?(name, ["-color-", "-gradient-", "-glow-", "-loading-"])
        end)

      expected =
        @semantic_colors
        |> Map.new(fn entry ->
          {"--zaq-#{elem(entry, 0)}", "var(--zaq-color-#{elem(entry, unquote(value_index))})"}
        end)
        |> Map.merge(%{
          "--zaq-border-gradient-interactive" => "var(--zaq-gradient-neon)",
          "--zaq-bg-loading-default" => "var(--zaq-gradient-neon)"
        })

      assert actual == expected
    end

    test "neon gradient retains its stops and angle in #{theme} mode" do
      actual = declarations_for_theme(@foundations, unquote(theme))

      assert actual["--zaq-gradient-neon"] ==
               "linear-gradient(135deg, var(--zaq-color-neon-start) 0%, var(--zaq-color-neon-mid) 50%, var(--zaq-color-neon-end) 100%)"
    end
  end

  defp declarations_for_theme(path, theme) do
    css = path |> File.read!() |> String.replace(~r{/\*.*?\*/}s, "")
    selectors = if theme == "dark", do: [":root", ~s([data-zaq-theme="dark"])], else: [":root"]

    ~r/([^{}]+)\{([^{}]*)\}/
    |> Regex.scan(css, capture: :all_but_first)
    |> Enum.filter(fn [selector, _body] -> String.trim(selector) in selectors end)
    |> Enum.reduce(%{}, fn [_selector, body], declarations ->
      ~r/(--zaq-[\w-]+)\s*:\s*([^;]+);/
      |> Regex.scan(body, capture: :all_but_first)
      |> Enum.reduce(declarations, fn [name, value], acc ->
        Map.put(acc, name, value |> String.trim() |> String.downcase())
      end)
    end)
  end
end
