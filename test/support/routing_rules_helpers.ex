defmodule ZaqWeb.RoutingRulesHelpers do
  @moduledoc false

  import Phoenix.LiveViewTest

  def routing_editor(view, id) do
    view |> element("##{id}-manage") |> render_click()
    with_target(view, "##{id}")
  end

  def add_always(editor, destination \\ :none) do
    render_click(editor, "new_rule")
    change_rule(editor, ["mode"], %{"mode" => "always"})
    change_rule(editor, ["destination"], %{"destination" => to_string(destination)})
    render_submit(editor, "apply_rule")
  end

  def change_rule(editor, target, params) do
    render_change(editor, "change_rule", Map.put(params, "_target", target))
  end
end
