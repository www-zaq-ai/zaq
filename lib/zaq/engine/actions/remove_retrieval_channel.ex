defmodule Zaq.Engine.Actions.RemoveRetrievalChannel do
  @moduledoc "Removes a retrieval channel and its routing rules in the same transaction."

  use Jido.Action,
    name: "remove_retrieval_channel",
    description: "Remove a retrieval channel from its connector",
    schema: Zoi.object(%{event: Zoi.struct(Zaq.Event)}),
    output_schema: Zoi.object(%{result: Zoi.any()})

  import Ecto.Query

  alias Zaq.Accounts.BOActor
  alias Zaq.Channels.RetrievalChannel
  alias Zaq.Engine.{ChannelConfig, IncomingMessageRouting, RoutingWorkflowReferences}
  alias Zaq.{Event, Repo}

  @impl Jido.Action
  def run(%{event: %Event{} = event}, _context), do: {:ok, %{result: remove(event)}}

  defp remove(%Event{actor: %{provider: "bo"} = actor, opts: opts, request: request}) do
    with true <- opts[:confidential] == true,
         {:ok, %{role: %{name: role}}} when role in ["admin", "super_admin"] <-
           BOActor.current_user(actor) do
      remove_scoped_channel(request)
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp remove(_event), do: {:error, :unauthorized}

  defp remove_scoped_channel(%{channel_config_id: config_id, retrieval_channel_id: channel_id})
       when config_id in 1..9_223_372_036_854_775_807 and
              channel_id in 1..9_223_372_036_854_775_807 do
    RoutingWorkflowReferences.transact(fn ->
      with %RetrievalChannel{} = channel <- get_channel(config_id, channel_id),
           {:ok, _} <- IncomingMessageRouting.delete_retrieval_channel_rules(channel.id),
           {:ok, _} <- Repo.delete(channel) do
        {:ok, %{channel_name: channel.channel_name}}
      else
        nil -> {:error, :retrieval_channel_not_found}
        {:error, _} = error -> error
      end
    end)
  end

  defp remove_scoped_channel(_request), do: {:error, :invalid_request}

  defp get_channel(config_id, channel_id) do
    Repo.one(
      from channel in RetrievalChannel,
        join: config in ChannelConfig,
        on: config.id == channel.channel_config_id,
        where: channel.id == ^channel_id and config.id == ^config_id,
        where: config.kind == "retrieval" and is_nil(config.archived_at),
        lock: "FOR UPDATE"
    )
  end
end
