defmodule FreechatWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by tests that require setting up a connection.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint FreechatWeb.Endpoint

      use FreechatWeb, :verified_routes

      import Plug.Conn
      import Phoenix.ConnTest
      import FreechatWeb.ConnCase
    end
  end

  setup tags do
    Freechat.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc """
  Logs the given `user` into the `conn`.
  """
  def log_in_user(conn, user) do
    token = Freechat.Accounts.generate_user_session_token(user)

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_token, token)
  end
end
