defmodule Freechat.Repo.Migrations.AddProfileAndPreferencesToUsers do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :status, :string
      add :ssh_bell_mode, :string, null: false, default: "mentions"
    end
  end
end
