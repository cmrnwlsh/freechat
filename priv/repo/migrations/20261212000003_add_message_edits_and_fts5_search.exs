defmodule Freechat.Repo.Migrations.AddMessageEditsAndFts5Search do
  use Ecto.Migration

  def up do
    alter table(:messages) do
      add :edited_at, :utc_datetime_usec
    end

    execute """
    CREATE VIRTUAL TABLE messages_fts USING fts5(
      message_id UNINDEXED,
      room_id UNINDEXED,
      body,
      tokenize = 'unicode61'
    );
    """

    execute """
    INSERT INTO messages_fts(message_id, room_id, body)
    SELECT id, room_id, body FROM messages;
    """

    execute """
    CREATE TRIGGER messages_ai_fts AFTER INSERT ON messages BEGIN
      INSERT INTO messages_fts(message_id, room_id, body)
      VALUES (NEW.id, NEW.room_id, NEW.body);
    END;
    """

    execute """
    CREATE TRIGGER messages_au_fts AFTER UPDATE OF body ON messages BEGIN
      DELETE FROM messages_fts WHERE message_id = OLD.id;
      INSERT INTO messages_fts(message_id, room_id, body)
      VALUES (NEW.id, NEW.room_id, NEW.body);
    END;
    """

    execute """
    CREATE TRIGGER messages_ad_fts AFTER DELETE ON messages BEGIN
      DELETE FROM messages_fts WHERE message_id = OLD.id;
    END;
    """
  end

  def down do
    execute "DROP TRIGGER IF EXISTS messages_ad_fts;"
    execute "DROP TRIGGER IF EXISTS messages_au_fts;"
    execute "DROP TRIGGER IF EXISTS messages_ai_fts;"
    execute "DROP TABLE IF EXISTS messages_fts;"

    alter table(:messages) do
      remove :edited_at
    end
  end
end
