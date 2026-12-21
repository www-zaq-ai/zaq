defmodule Zaq.Engine.Actions.ManageTeamResourceAccess do
  @moduledoc "Lists and changes Team-wide resource read grants from the Back Office."

  import Ecto.Query
  require Logger

  alias Zaq.Accounts.{BOAuthorization, People}
  alias Zaq.Engine.Resources.Registry
  alias Zaq.Permissions
  alias Zaq.Repo

  @id_schema Zoi.integer() |> Zoi.min(1) |> Zoi.max(9_223_372_036_854_775_807)
  @request_schema Zoi.union([
                    Zoi.object(%{op: Zoi.literal(:list)}),
                    Zoi.object(%{
                      op: Zoi.literal(:grant),
                      team_id: @id_schema,
                      resource_type: Zoi.string()
                    }),
                    Zoi.object(%{
                      op: Zoi.literal(:revoke),
                      team_id: @id_schema,
                      resource_type: Zoi.string(),
                      grant_id: @id_schema
                    })
                  ])

  use Jido.Action,
    name: "manage_team_resource_access",
    description: "Administer Team-wide read grants for resource queries",
    schema: Zoi.object(%{request: @request_schema}),
    output_schema: Zoi.object(%{result: Zoi.any()})

  @impl Jido.Action
  def run(%{request: request}, context) do
    with {:ok, user} <-
           BOAuthorization.authorize(Map.get(context, :actor), :manage_resource_access) do
      {:ok, %{result: execute(request, user.id)}}
    end
  end

  defp execute(%{op: :list}, _user_id) do
    teams =
      People.list_teams()
      |> Enum.reject(&(&1.system_key == "everyone"))
      |> Enum.map(&Map.take(&1, [:id, :name]))

    grants =
      Permissions.team_type_grants()
      |> select([grant], {grant.resource_type, {grant.team_id, grant.id}})
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    rows =
      Enum.map(Registry.team_read_types(), fn descriptor ->
        type = Registry.permission_type(descriptor)

        %{
          key: descriptor.key,
          label: descriptor.team_read_label,
          grants: grants |> Map.get(type, []) |> Map.new()
        }
      end)

    {:ok, %{teams: teams, rows: rows}}
  end

  defp execute(%{resource_type: key, team_id: team_id} = request, user_id) do
    with {:ok, %{team_read_label: _} = descriptor} <- Registry.get(key),
         {:ok, changed?} <- change_grant(request, Registry.permission_type(descriptor)) do
      if changed? do
        Logger.notice(
          "Team resource access: user #{user_id} performed #{request.op} for team #{team_id} on #{key}"
        )
      end

      {:ok, changed?}
    else
      _ -> {:error, :invalid_grant}
    end
  end

  defp change_grant(%{op: :grant, team_id: team_id}, resource_type),
    do: Permissions.grant_team_type(resource_type, team_id)

  defp change_grant(%{op: :revoke, team_id: team_id, grant_id: grant_id}, resource_type),
    do: Permissions.revoke_team_type(resource_type, team_id, grant_id)
end
