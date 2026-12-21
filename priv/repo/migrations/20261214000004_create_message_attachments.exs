defmodule Freechat.Repo.Migrations.CreateMessageAttachments do
  use Ecto.Migration

  def change do
    create table(:message_attachments, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :message_id, references(:messages, type: :binary_id, on_delete: :delete_all),
        null: false

      add :room_id, references(:rooms, type: :binary_id, on_delete: :delete_all), null: false
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :filename, :string, null: false
      add :content_type, :string, null: false
      add :byte_size, :integer, null: false
      add :width, :integer, null: false
      add :height, :integer, null: false
      add :sha256, :string, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:message_attachments, [:message_id, :inserted_at])
    create index(:message_attachments, [:room_id])
    create index(:message_attachments, [:user_id])

    create table(:attachment_blobs, primary_key: false) do
      add :attachment_id,
          references(:message_attachments, type: :binary_id, on_delete: :delete_all),
          primary_key: true,
          null: false

      add :data, :binary, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end
  end
end
