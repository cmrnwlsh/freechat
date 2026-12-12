defmodule Freechat.Repo do
  @moduledoc """
  Ecto SQLite3 repository for Freechat.
  """

  use Ecto.Repo,
    otp_app: :freechat,
    adapter: Ecto.Adapters.SQLite3
end
