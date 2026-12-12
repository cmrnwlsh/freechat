defmodule FreechatWeb.HealthController do
  @moduledoc """
  Healthcheck endpoint reporting BEAM node identity and cluster DB mode.
  """

  use FreechatWeb, :controller

  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def index(conn, _params) do
    json(conn, %{
      status: "ok",
      node: Atom.to_string(node()),
      peers: Enum.map(Node.list(), &Atom.to_string/1),
      db_mode: Freechat.DB.mode(),
      db_role: Freechat.DB.db_role()
    })
  end
end
