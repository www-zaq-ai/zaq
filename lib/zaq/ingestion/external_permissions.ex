defmodule Zaq.Ingestion.ExternalPermissions do
  @moduledoc """
  Reconciles indexed document grants from canonical source permission projections.
  """

  alias Zaq.Accounts.People
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Permissions
  alias Zaq.Repo

  require Logger

  @document_rights ~w(read write update delete)

  @doc """
  Replaces indexed grants using a complete projection read from the owning source.
  Disk entries name ZAQ people and teams; external entries identify principals
  from the provider. Unsigned owners and raw provider fields are not grants.
  """
  @spec replace_from_source(struct(), String.t(), String.t(), [Record.t()]) ::
          {:ok, list()} | {:error, term()}
  def replace_from_source(document, provider, file_id, permissions) when is_list(permissions) do
    record = %Record{id: file_id, kind: :file, attributes: %{"provider" => provider}}

    Repo.transact(fn ->
      %{"entries" => entries} = Provenance.permission_projection(permissions)
      principals = Enum.map(entries, &signed_principal(&1, provider))

      grants =
        Enum.map(desired_permissions(record, principals), fn
          {:person, id, rights} -> %{person_id: id, access_rights: rights}
          {:team, id, rights} -> %{team_id: id, access_rights: rights}
        end)

      Permissions.replace(document, grants)
    end)
  end

  def replace_from_source(_document, _provider, _file_id, _permissions),
    do: {:error, :incomplete_permission_projection}

  defp signed_principal(entry, "disk") do
    principal = entry["principal"] || %{}

    %{
      "type" => principal["type"],
      "target_id" => principal["key"],
      "access_rights" => signed_rights(entry)
    }
  end

  defp signed_principal(entry, _provider) do
    principal = entry["principal"] || %{}

    %{
      "type" => principal["type"],
      "id" => entry["permission_id"],
      "email" => principal["key"],
      "access_rights" => signed_rights(entry)
    }
  end

  defp signed_rights(entry) do
    rights = entry["rights"] || []

    if "edit" in rights,
      do: ["read", "write"],
      else: Enum.filter(rights, &(&1 in @document_rights))
  end

  defp desired_permissions(record, principals) do
    principals
    |> Enum.flat_map(fn %{"access_rights" => rights} = principal ->
      with {:ok, target_type, target_id} <- ensure_target(record, principal),
           [_ | _] <- rights do
        [{target_type, to_string(target_id), rights}]
      else
        {:error, reason} ->
          log_skipped_principal(record, reason)
          []

        [] ->
          log_skipped_principal(record, :no_rights)
          []
      end
    end)
    |> Enum.group_by(
      fn {target_type, target_id, _rights} -> {target_type, target_id} end,
      fn {_target_type, _target_id, rights} -> rights end
    )
    |> Enum.map(fn {{target_type, target_id}, rights} ->
      {target_type, target_id, rights |> Enum.concat() |> Enum.uniq() |> Enum.sort()}
    end)
  end

  defp log_skipped_principal(%Record{} = record, reason) do
    Logger.warning(
      "Skipped external permission principal for record #{inspect(record.id)} " <>
        "from #{provider(record)}: #{inspect(reason)}"
    )
  end

  defp ensure_target(%Record{} = _record, %{"type" => "public"}) do
    {:ok, :team, Permissions.everyone_team_id()}
  end

  defp ensure_target(%Record{} = _record, %{"type" => "person", "target_id" => target_id})
       when is_binary(target_id) and target_id != "" do
    {:ok, :person, target_id}
  end

  defp ensure_target(%Record{} = _record, %{"type" => "team", "target_id" => target_id})
       when is_binary(target_id) and target_id != "" do
    {:ok, :team, target_id}
  end

  defp ensure_target(
         %Record{} = _record,
         %{"type" => type, "target_id" => target_id}
       )
       when is_binary(type) and type != "" and type not in ["person", "team"] and
              is_binary(target_id) and target_id != "" do
    {:error, :unsupported_target_type}
  end

  defp ensure_target(%Record{} = record, principal) do
    case principal_identity(record, principal) do
      {:ok, channel_provider, channel_id, display_name, attrs} ->
        with {:ok, person} <-
               ensure_contact_person(channel_provider, channel_id, display_name, attrs) do
          {:ok, :person, person.id}
        end

      :error ->
        {:error, :unmappable_principal}
    end
  end

  defp principal_identity(%Record{} = record, principal) do
    email = principal["email"]
    id = principal["id"]
    display_name = email || id

    email_identity(email, display_name) || id_identity(provider(record), id, display_name) ||
      :error
  end

  defp email_identity(email, display_name) when is_binary(email) do
    if String.contains?(email, "@"), do: {:ok, "email", email, display_name, %{"email" => email}}
  end

  defp email_identity(_email, _display_name), do: nil

  defp id_identity(provider, id, display_name) when is_binary(id) and id != "",
    do: {:ok, provider, id, display_name, %{}}

  defp id_identity(_provider, _id, _display_name), do: nil

  defp ensure_contact_person(provider, channel_id, display_name, extra_attrs) do
    attrs =
      extra_attrs |> Map.put("channel_id", channel_id) |> Map.put("display_name", display_name)

    People.find_or_create_from_channel(provider, attrs)
  end

  defp provider(%Record{attributes: attrs}) when is_map(attrs),
    do: attrs["provider"] || attrs[:provider]

  defp provider(_), do: "data_source"
end
