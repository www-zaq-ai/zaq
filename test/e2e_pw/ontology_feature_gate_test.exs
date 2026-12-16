defmodule Zaq.E2EPw.OntologyFeatureGateTest do
  use Zaq.E2EPw.Case, async: true

  import Zaq.E2EPw.BO

  # Ontology feature gate
  test "shows add-on upsell when ontology feature is not loaded", %{page: page} do
    login_to_back_office(page)
    goto_back_office_live(page, "/bo/ontology")

    page |> Page.get_by_text("Feature Not Enabled") |> Expect.to_be_visible!()
    page |> Page.get_by_text(~r/ontology feature is not enabled/i) |> Expect.to_be_visible!()

    cta = Page.get_by_test_id(page, "addon-upsell-cta")
    Expect.to_be_visible!(cta)
    Expect.to_have_text!(cta, "View Add-ons")
    Expect.to_have_attribute!(cta, "href", "/bo/addons")
  end
end
