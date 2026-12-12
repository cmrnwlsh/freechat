defmodule FreechatWeb.HealthController do
  @moduledoc """
  Healthcheck endpoint reporting BEAM node identity, cluster DB mode, and SQLite readiness.
  """

  use FreechatWeb, :controller

  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def index(conn, _params) do
    db_healthy? = db_healthy?()

    conn
    |> put_status(if db_healthy?, do: :ok, else: :service_unavailable)
    |> json(%{
      status: if(db_healthy?, do: "ok", else: "error"),
      db_healthy: db_healthy?,
      node: Atom.to_string(node()),
      peers: Enum.map(Node.list(), &Atom.to_string/1),
      db_mode: Freechat.DB.mode(),
      db_role: Freechat.DB.db_role()
    })
  end

  defp db_healthy? do
    if Freechat.DB.local_repo?() do
      match?({:ok, _}, Ecto.Adapters.SQL.query(Freechat.Repo, "SELECT 1", []))
    else
      true
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end
end
