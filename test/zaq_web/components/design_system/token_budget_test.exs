defmodule ZaqWeb.Components.DesignSystem.TokenBudgetTest do
  use ZaqWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias ZaqWeb.Components.DesignSystem.TokenBudget

  defp render_budget(metadata, params, errors \\ %{}) do
    form = Phoenix.Component.to_form(params, as: :configured_agent)

    render_component(&TokenBudget.token_budget/1,
      id: "agent-token-budget",
      form: form,
      model: %{capabilities: metadata},
      errors: errors
    )
    |> LazyHTML.from_fragment()
  end

  defp attribute(html, selector, name),
    do: html |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp text(html, selector),
    do: html |> LazyHTML.query(selector) |> LazyHTML.text(separator: " ") |> normalize_text()

  defp normalize_text(value), do: String.replace(value, ~r/\s+/u, " ") |> String.trim()

  test "renders supported reasoning effort choices and preserves unavailable values" do
    metadata = %{
      reasoning: %{
        enabled: true,
        effort: %{supported: true, values: ~w(low medium high max)}
      }
    }

    html = render_budget(metadata, %{"reasoning_effort" => ""})

    assert attribute(html, ~s(label[for="configured_agent_reasoning_effort"]), "for") ==
             ["configured_agent_reasoning_effort"]

    assert attribute(html, "#configured_agent_reasoning_effort", "name") ==
             ["configured_agent[reasoning_effort]"]

    assert attribute(html, "#configured_agent_reasoning_effort", "id") ==
             ["configured_agent_reasoning_effort"]

    assert html
           |> LazyHTML.query("#configured_agent_reasoning_effort option")
           |> LazyHTML.text(separator: "|")
           |> String.replace(~r/\s*\|\s*/u, "|")
           |> normalize_text() ==
             "Provider default|Low|Medium|High|Max"

    assert attribute(html, "#configured_agent_reasoning_effort option", "value") ==
             ["", "low", "medium", "high", "max"]

    assert LazyHTML.query(html, "#configured_agent_reasoning_effort option[selected]")
           |> Enum.count() == 0

    selected =
      render_budget(metadata, %{"reasoning_effort" => "medium"})
      |> LazyHTML.query("#configured_agent_reasoning_effort option[selected]")

    assert LazyHTML.attribute(selected, "value") == ["medium"]

    unavailable =
      render_budget(
        metadata,
        %{"reasoning_effort" => "xhigh"},
        %{reasoning_effort: ["is not supported for this model and provider"]}
      )

    assert text(unavailable, "#configured_agent_reasoning_effort option[selected]") ==
             "xhigh (unavailable)"

    assert LazyHTML.query(unavailable, "#configured_agent_reasoning_effort option[value='low']")
           |> Enum.count() == 1

    assert attribute(unavailable, "#configured_agent_reasoning_effort option", "value") ==
             ["", "xhigh", "low", "medium", "high", "max"]

    assert text(unavailable, "#agent-token-budget") =~
             "is not supported for this model and provider"
  end

  test "bounds the reasoning budget only by advertised limits" do
    metadata = %{reasoning: %{enabled: true, token_budget: %{min: 2048, max: 8192}}}

    params = %{
      "model_max_context_tokens" => "16000",
      "generation_max_tokens" => "6000",
      "reasoning_budget_tokens" => "3000"
    }

    html = render_budget(metadata, params)
    number = "#configured_agent_reasoning_budget_tokens"
    slider = "#configured_agent_reasoning_budget_tokens-control input[type='range']"

    assert attribute(html, number, "name") ==
             ["configured_agent[reasoning_budget_tokens]"]

    assert attribute(html, number, "placeholder") == ["Provider default"]
    assert attribute(html, number, "min") == ["2048"]
    assert attribute(html, number, "max") == ["8192"]
    assert attribute(html, number, "value") == ["3000"]
    assert attribute(html, slider, "min") == ["2048"]
    assert attribute(html, slider, "max") == ["8192"]
    assert attribute(html, slider, "value") == ["3000"]
    assert text(html, "#agent-token-budget") =~ "input capacity"

    assert text(html, "#agent-token-budget") =~
             "A reasoning budget does not guarantee room for a final answer."

    roomy = render_budget(metadata, Map.put(params, "generation_max_tokens", "10000"))
    assert attribute(roomy, number, "max") == ["8192"]

    assert text(
             render_budget(metadata, params, %{reasoning_budget_tokens: ["is invalid"]}),
             "#configured_agent_reasoning_budget_tokens-control"
           ) =~ "is invalid"

    small_minimum =
      render_budget(%{reasoning: %{enabled: true, token_budget: 1}}, params)

    assert attribute(small_minimum, number, "min") == ["1"]
    assert attribute(small_minimum, number, "max") == []

    blank = render_budget(%{reasoning: %{enabled: true}}, %{"reasoning_budget_tokens" => ""})
    assert attribute(blank, number, "value") == [""]
    assert attribute(blank, number, "max") == []
    assert LazyHTML.query(blank, slider) |> Enum.count() == 0
  end

  test "allows unverified reasoning settings and hides explicitly unsupported controls" do
    number = "#configured_agent_reasoning_budget_tokens"
    effort = "#configured_agent_reasoning_effort"

    for metadata <- [nil, %{reasoning: %{enabled: true}}] do
      html =
        render_budget(metadata, %{
          "reasoning_effort" => "future",
          "reasoning_budget_tokens" => "3000"
        })

      assert attribute(html, "input#{number}", "value") == ["3000"]
      assert attribute(html, "input#{effort}", "value") == ["future"]
      assert text(html, "#agent-token-budget") =~ "Not verified by model metadata"
      refute text(html, "#agent-token-budget") =~ "unavailable"
    end

    disabled = render_budget(%{reasoning: %{enabled: false}}, %{})
    assert Enum.empty?(LazyHTML.query(disabled, number))
    assert Enum.empty?(LazyHTML.query(disabled, effort))

    assert text(disabled, "#agent-token-budget") =~
             "The model catalog reports no reasoning support."

    unsupported =
      render_budget(
        %{reasoning: %{enabled: false}},
        %{"reasoning_budget_tokens" => "3000"},
        %{reasoning_budget_tokens: ["is invalid"]}
      )

    assert attribute(unsupported, number, "value") == ["3000"]
    assert attribute(unsupported, number, "min") == ["1"]
    assert attribute(unsupported, number, "max") == []

    assert LazyHTML.query(unsupported, ~s(#agent-token-budget input[type="range"]))
           |> Enum.count() == 0

    assert text(unsupported, "#configured_agent_reasoning_budget_tokens-control") =~
             "is invalid"
  end
end
