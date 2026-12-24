defmodule Zaq.Repo.Migrations.AddExternalReplyToMessageIdToMessages do
  use Ecto.Migration

  def change do
    alter table(:messages) do
      add :external_reply_to_message_id, :text
    end
  end
end
