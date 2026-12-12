defmodule FreechatWeb.UserLoginLive do
  @moduledoc """
  LiveView for signing into Freechat with username and password.
  """

  use FreechatWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    username = Phoenix.Flash.get(socket.assigns.flash, :username)
    form = to_form(%{"username" => username}, as: "user")
    ssh_cfg = Application.get_env(:freechat, :ssh, [])
    ssh_port = Keyword.get(ssh_cfg, :public_port) || Keyword.get(ssh_cfg, :port, 2222)
    ssh_host = FreechatWeb.Endpoint.config(:url)[:host] || "localhost"

    {:ok,
     socket
     |> assign(:page_title, "Sign In")
     |> assign(:ssh_port, ssh_port)
     |> assign(:ssh_host, ssh_host)
     |> assign(:form, form), temporary_assigns: [form: form]}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="min-h-screen flex items-center justify-center px-4 py-12">
        <div class="w-full max-w-md space-y-6 rounded-2xl border border-zinc-800 bg-zinc-900/80 p-8 shadow-2xl">
          <div class="space-y-2 text-center">
            <h1 class="text-2xl font-bold tracking-tight text-white">Sign in to Freechat</h1>
            <p class="text-sm text-zinc-400">
              Don&apos;t have an account?
              <.link
                navigate={~p"/register"}
                class="font-semibold text-indigo-400 hover:text-indigo-300"
              >
                Create one
              </.link>
            </p>
          </div>

          <.form for={@form} id="login_form" action={~p"/login"} phx-update="ignore" class="space-y-4">
            <.input
              field={@form[:username]}
              type="text"
              label="Username"
              placeholder="alice"
              autocomplete="username"
              required
            />
            <.input
              field={@form[:password]}
              type="password"
              label="Password"
              placeholder="••••••••"
              autocomplete="current-password"
              required
            />
            <.input field={@form[:remember_me]} type="checkbox" label="Keep me signed in" />

            <.button type="submit" phx-disable-with="Signing in..." class="w-full">
              Sign in
            </.button>
          </.form>

          <div class="rounded-xl border border-zinc-800 bg-zinc-950/70 p-4 text-xs text-zinc-400 space-y-1.5">
            <p class="font-semibold text-zinc-200 flex items-center gap-1.5">
              <.icon name="hero-command-line-mini" class="size-4 text-emerald-400" />
              Prefer your terminal?
            </p>
            <p class="font-mono text-emerald-300">
              ssh &lt;username&gt;@{@ssh_host} -p {@ssh_port}
            </p>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
