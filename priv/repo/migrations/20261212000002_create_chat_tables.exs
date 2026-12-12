defmodule Freechat.Repo.Migrations.CreateChatTables do
  use Ecto.Migration

  def change do
    create table(:rooms, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :topic, :string
      add :kind, :string, null: false
      add :dm_key, :string
      add :created_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:rooms, [:dm_key])

    create unique_index(:rooms, [:name],
             where: "kind IN ('public', 'private')",
             name: :rooms_channel_name_index
           )

    create table(:room_memberships, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :room_id, references(:rooms, type: :binary_id, on_delete: :delete_all), null: false
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :role, :string, null: false, default: "member"
      add :last_read_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:room_memberships, [:room_id, :user_id])
    create index(:room_memberships, [:user_id])

    create table(:messages, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :room_id, references(:rooms, type: :binary_id, on_delete: :delete_all), null: false
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :body, :text, null: false
      add :origin, :string, null: false, default: "web"

      timestamps(type: :utc_datetime_usec)
    end

    create index(:messages, [:room_id, :inserted_at])
  end
end
