defmodule FreechatWeb.BrowserCase do
  @moduledoc """
  ExUnit case template for interactive browser tests powered by Wallaby and
  headless Chromium, sharing the SQLite sandbox across HTTP and LiveView.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      @moduletag :browser

      use Wallaby.DSL
      use FreechatWeb, :verified_routes

      alias Wallaby.Query
      import FreechatWeb.BrowserCase
    end
  end

  setup do
    Freechat.RateLimiter.reset!()

    {:ok, _} = Application.ensure_all_started(:wallaby)
    Application.put_env(:wallaby, :base_url, FreechatWeb.Endpoint.url())

    owner = Sandbox.start_owner!(Freechat.Repo, shared: false)
    metadata = Phoenix.Ecto.SQL.Sandbox.metadata_for(Freechat.Repo, owner)
    {:ok, session} = Wallaby.start_session(metadata: metadata)

    on_exit(fn ->
      try do
        Wallaby.end_session(session)
      after
        Sandbox.stop_owner(owner)
      end
    end)

    {:ok, session: session}
  end
end
