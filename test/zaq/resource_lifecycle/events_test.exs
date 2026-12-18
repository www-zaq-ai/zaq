defmodule Zaq.ResourceLifecycle.EventsTest do
  use ExUnit.Case, async: true

  alias Zaq.ResourceLifecycle.Events
  require Events

  test "is_action guard recognizes resource lifecycle actions" do
    # Expand the guard during the test so coverage instrumentation sees its macro expansion.
    quoted =
      quote do
        fn
          action when Events.is_action(action) -> true
          _ -> false
        end
      end

    {is_lifecycle_action, _binding} = Code.eval_quoted(quoted, [], __ENV__)

    for action <- [
          :register_resource,
          :release_resource,
          :finish_resource_holder,
          :settle_resource_use,
          :close_resource_attachment
        ] do
      assert is_lifecycle_action.(action)
    end

    refute is_lifecycle_action.(:extension_health)
    refute is_lifecycle_action.("register_resource")
    refute is_lifecycle_action.(nil)
  end
end
