defmodule FreechatWeb.UserRegistrationLive do
  @moduledoc """
  LiveView for registering a new Freechat account usable across Web and SSH.
  """

  use FreechatWeb, :live_view

  alias Freechat.Accounts
  alias Freechat.Accounts.User
  alias Freechat.RateLimiter

  @impl true
  def mount(_params, _session, socket) do
    changeset = Accounts.change_user_registration(%User{})

    {:ok,
     socket
     |> assign(:page_title, "Create Account")
     |> assign(:trigger_submit, false)
     |> assign(:check_errors, false)
     |> assign(:rate_limit_key, resolve_rate_limit_key(socket))
     |> assign_form(changeset)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="min-h-screen flex items-center justify-center px-4 py-12">
        <div class="w-full max-w-md space-y-6 rounded-2xl border border-zinc-800 bg-zinc-900/80 p-8 shadow-2xl">
          <div class="space-y-2 text-center">
            <div class="mx-auto inline-flex items-center gap-2 rounded-full border border-indigo-500/30 bg-indigo-500/10 px-3 py-1 text-xs font-medium text-indigo-300">
              <.icon name="hero-command-line-mini" class="size-4" />
              <span>Web + SSH Unified Account</span>
            </div>
            <h1 class="text-2xl font-bold tracking-tight text-white">Join Freechat</h1>
            <p class="text-sm text-zinc-400">
              Already registered?
              <.link navigate={~p"/login"} class="font-semibold text-indigo-400 hover:text-indigo-300">
                Sign in
              </.link>
            </p>
          </div>

          <.form
            for={@form}
            id="registration_form"
            phx-submit="save"
            phx-change="validate"
            phx-trigger-action={@trigger_submit}
            action={~p"/login?_action=registered"}
            method="post"
            class="space-y-4"
          >
            <div
              :if={@check_errors}
              class="rounded-lg border border-rose-500/40 bg-rose-950/60 p-3 text-xs text-rose-200"
            >
              Please correct the highlighted fields below.
            </div>

            <.input
              field={@form[:username]}
              type="text"
              label="Username"
              placeholder="alice"
              autocomplete="username"
              required
            />

            <.input
              field={@form[:display_name]}
              type="text"
              label="Display Name (optional)"
              placeholder="Alice Lovelace"
            />

            <.input
              field={@form[:password]}
              type="password"
              label="Password"
              placeholder="Minimum 8 characters"
              autocomplete="new-password"
              required
            />

            <.button type="submit" phx-disable-with="Creating account..." class="w-full">
              Create account
            </.button>
          </.form>
        </div>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("validate", %{"user" => user_params}, socket) do
    changeset =
      %User{}
      |> Accounts.change_user_registration(user_params)
      |> Map.put(:action, :validate)

    {:noreply, assign_form(socket, changeset)}
  end

  def handle_event("save", %{"user" => user_params}, socket) do
    key = socket.assigns[:rate_limit_key] || "web"

    case RateLimiter.check_rate(:web_register, key) do
      :ok ->
        do_register_user(socket, user_params)

      {:error, :rate_limited} ->
        {:noreply,
         put_flash(socket, :error, "Too many registration attempts. Please try again shortly.")}
    end
  end

  defp do_register_user(socket, user_params) do
    case Accounts.register_user(user_params) do
      {:ok, user} ->
        changeset =
          Accounts.change_user_registration(user, %{
            "username" => user.username,
            "password" => Map.get(user_params, "password", "")
          })

        {:noreply,
         socket
         |> assign(:trigger_submit, true)
         |> assign_form(changeset)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> assign(:check_errors, true)
         |> assign_form(changeset)}
    end
  end

  defp resolve_rate_limit_key(socket) do
    peer_data = if connected?(socket), do: get_connect_info(socket, :peer_data)

    case peer_data do
      %{address: ip} -> ip |> :inet.ntoa() |> to_string()
      _ -> "web"
    end
  end

  defp assign_form(socket, %Ecto.Changeset{} = changeset) do
    form = to_form(changeset, as: "user")

    if changeset.valid? do
      assign(socket, form: form, check_errors: false)
    else
      assign(socket, form: form)
    end
  end
end
