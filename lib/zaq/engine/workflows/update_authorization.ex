defmodule Zaq.Engine.Workflows.UpdateAuthorization do
  @moduledoc """
  Authorizes updates at the workflow caller boundary.

  A verified Back Office administrator or a person with edit access to the
  target workflow can update its definition.
  """

  alias Jido.Action.Error
  alias Zaq.Accounts.{BOActor, People, Person}
  alias Zaq.Identity.ExecutionActor
  alias Zaq.Permissions

  def authorize(actor, workflow_id) do
    with {:ok, actor} <- ExecutionActor.validate(actor),
         true <- bo_admin?(actor) or edit_granted?(actor, workflow_id) do
      :ok
    else
      _ ->
        {:error,
         Error.execution_error("Workflow update is not authorized.", %{code: :unauthorized})}
    end
  end

  defp bo_admin?(%{kind: :bo_user, provider: "bo", user_id: id, subject: subject} = actor)
       when is_integer(id) and id > 0 do
    with true <- subject == Integer.to_string(id),
         {:ok, %{role: %{name: role}}} <- BOActor.current_user(actor) do
      role in ["admin", "super_admin"]
    else
      _ -> false
    end
  end

  defp bo_admin?(_actor), do: false

  defp edit_granted?(%{person: %{id: person_id}}, workflow_id) when is_binary(workflow_id) do
    with {:ok, id} <- Ecto.UUID.cast(workflow_id),
         %Person{} = person <- People.get_person(person_id) do
      Permissions.can?(person, :edit, {"workflow", id})
    else
      _ -> false
    end
  end

  defp edit_granted?(_actor, _workflow_id), do: false
end
