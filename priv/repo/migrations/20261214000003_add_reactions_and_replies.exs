defmodule Freechat.Repo.Migrations.AddReactionsAndReplies do
  use Ecto.Migration

  def change do
    alter table(:messages) do
      add :reply_to_id, references(:messages, type: :binary_id, on_delete: :nilify_all)
      add :reply_to_deleted, :boolean, null: false, default: false
    end

    create index(:messages, [:reply_to_id])

    create table(:message_reactions, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :message_id, references(:messages, type: :binary_id, on_delete: :delete_all),
        null: false

      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :emoji, :string, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:message_reactions, [:message_id, :user_id, :emoji])
    create index(:message_reactions, [:message_id, :inserted_at])
    create index(:message_reactions, [:user_id])
  end
end
