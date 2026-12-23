defmodule Zaq.TestSupport.CredentialCleanup do
  @moduledoc """
  Removes committed credential test fixtures and their mutation notifications.
  Callers own the sandbox or unboxed connection boundary.
  """

  import Ecto.Query

  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Connect.Credential
  alias Zaq.Repo

  def delete_connector_document(binding) do
    Repo.delete_all(from c in ChannelConfig, where: c.id == ^binding.channel_config_id)
    delete_credential(binding.credential_id)
  end

  def delete_credential(credential_id) do
    Repo.delete_all(from c in Credential, where: c.id == ^credential_id)
    Repo.delete_all(notification_jobs(credential_id))
  end

  def notification_jobs(credential_id) do
    from j in Oban.Job,
      where:
        j.queue == "connect_credential_notifications" and
          fragment("args->>'credential_id' = ?", ^to_string(credential_id))
  end
end
