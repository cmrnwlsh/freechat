defmodule FreechatWeb.UserRegistrationLive do
  @moduledoc """
  LiveView for registering a new Freechat account usable across Web and SSH.
  """

  use FreechatWeb, :live_view

  alias Freechat.Accounts
  alias Freechat.Accounts.User
  alias Freechat.RateLimiter
  alias FreechatWeb.ClientIP

  @impl true
  def mount(_params, session, socket) do
    reg_cfg = Application.get_env(:freechat, :registration, [])
    registration_enabled = Keyword.get(reg_cfg, :enabled, true)
    invite_required = not is_nil(configured_invite_code(reg_cfg))
    changeset = Accounts.change_user_registration(%User{})

    {:ok,
     socket
     |> assign(:page_title, "Create Account")
     |> assign(:registration_enabled, registration_enabled)
     |> assign(:invite_required, invite_required)
     |> assign(:invite_code, "")
     |> assign(:invite_error, nil)
     |> assign(:trigger_submit, false)
     |> assign(:check_errors, false)
     |> assign(:rate_limit_key, ClientIP.from_live(socket, session))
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

          <div
            :if={!@registration_enabled}
            id="registration-closed-notice"
            class="rounded-xl border border-amber-500/30 bg-amber-950/30 p-5 text-center space-y-3"
          >
            <p class="text-sm font-medium text-amber-200">
              Registration is currently closed on this server.
            </p>
            <p class="text-xs text-zinc-400">
              Already have an account?
              <.link navigate={~p"/login"} class="font-semibold text-indigo-400 hover:text-indigo-300">
                Sign in instead
              </.link>
            </p>
          </div>

          <.form
            :if={@registration_enabled}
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

            <.input
              :if={@invite_required}
              name="invite_code"
              id="invite_code"
              type="password"
              label="Invite Code"
              value={@invite_code}
              placeholder="Enter server invite code"
              autocomplete="off"
              errors={List.wrap(@invite_error)}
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
  def handle_event("validate", %{"user" => user_params} = params, socket)
      when is_map(user_params) do
    if socket.assigns.registration_enabled and valid_utf8_params?(user_params) do
      changeset =
        %User{}
        |> Accounts.change_user_registration(user_params,
          validate_unique: not socket.assigns.invite_required
        )
        |> Map.put(:action, :validate)

      invite_code = safe_utf8_string(Map.get(params, "invite_code"), socket.assigns.invite_code)

      {:noreply,
       socket
       |> assign(:invite_code, invite_code)
       |> assign(:invite_error, nil)
       |> assign_form(changeset)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("save", %{"user" => user_params} = params, socket) when is_map(user_params) do
    if valid_utf8_params?(user_params) do
      do_save_registration(socket, user_params, params)
    else
      {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp do_save_registration(socket, user_params, params) do
    reg_cfg = Application.get_env(:freechat, :registration, [])

    if Keyword.get(reg_cfg, :enabled, true) do
      save_if_allowed(socket, user_params, params, reg_cfg)
    else
      {:noreply,
       socket
       |> assign(:registration_enabled, false)
       |> put_flash(:error, "Registration is currently closed.")}
    end
  end

  defp save_if_allowed(socket, user_params, params, reg_cfg) do
    key = socket.assigns[:rate_limit_key] || "web"
    raw_invite = Map.get(params, "invite_code", "")
    provided_code = safe_utf8_string(raw_invite, "")
    expected_code = configured_invite_code(reg_cfg)

    with :ok <- RateLimiter.check_rate(:web_register, key),
         :ok <- verify_invite_code(expected_code, raw_invite) do
      do_register_user(socket, user_params)
    else
      {:error, :rate_limited} ->
        {:noreply,
         put_flash(socket, :error, "Too many registration attempts. Please try again shortly.")}

      {:error, :invalid_invite} ->
        changeset =
          %User{}
          |> Accounts.change_user_registration(user_params)
          |> Map.put(:action, :validate)

        {:noreply,
         socket
         |> assign(:invite_code, provided_code)
         |> assign(:invite_error, "Invalid invite code.")
         |> assign(:check_errors, true)
         |> assign_form(changeset)}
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

  defp configured_invite_code(reg_cfg) do
    case Keyword.get(reg_cfg, :invite_code) do
      code when is_binary(code) ->
        case String.trim(code) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp verify_invite_code(nil, _provided), do: :ok

  defp verify_invite_code(expected, provided)
       when is_binary(expected) and is_binary(provided) do
    if String.valid?(provided) and Plug.Crypto.secure_compare(expected, String.trim(provided)) do
      :ok
    else
      {:error, :invalid_invite}
    end
  end

  defp verify_invite_code(_, _), do: {:error, :invalid_invite}

  defp safe_utf8_string(value, fallback) when is_binary(value) do
    if String.valid?(value), do: value, else: fallback
  end

  defp safe_utf8_string(_value, fallback), do: fallback

  defp valid_utf8_params?(value) when is_binary(value), do: String.valid?(value)

  defp valid_utf8_params?(value) when is_map(value) do
    Enum.all?(value, fn {k, v} -> valid_utf8_params?(k) and valid_utf8_params?(v) end)
  end

  defp valid_utf8_params?(value) when is_list(value) do
    Enum.all?(value, &valid_utf8_params?/1)
  end

  defp valid_utf8_params?(_value), do: true

  defp assign_form(socket, %Ecto.Changeset{} = changeset) do
    form = to_form(changeset, as: "user")

    if changeset.valid? do
      assign(socket, form: form, check_errors: false)
    else
      assign(socket, form: form)
    end
  end
end
