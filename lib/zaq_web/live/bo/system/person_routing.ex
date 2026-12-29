defmodule ZaqWeb.Live.BO.System.PersonRouting do
  @moduledoc "Presentation helpers for finding connector scopes on saved Person channels."

  alias Zaq.Accounts.PersonChannel
  alias ZaqWeb.Live.BO.EngineDispatch

  @doc "Loads the management catalog once; channel form validation uses the cached entries."
  def routing_targets do
    case EngineDispatch.dispatch(:people_command, %{op: :channel_routing_targets, params: %{}}) do
      {:ok, targets} -> targets
      _ -> []
    end
  end

  def person_channel_routing_configs(
        %PersonChannel{platform: platform, channel_config_id: id},
        targets
      ),
      do: Enum.filter(targets, &(&1.platform == platform and &1.config.id == id and &1.incoming?))

  def person_channel_routing_configs(_, _), do: []

  def routing_configs_for_platform(platform, targets),
    do: Enum.filter(targets, &(&1.platform == platform))
end
