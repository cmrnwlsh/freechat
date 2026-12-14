defmodule Freechat.Repo.Migrations.AddSshPasswordEnabledToUsers do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :ssh_password_enabled, :boolean, null: false, default: true
    end
  end
end
