defmodule FreechatWeb.UserSettingsLive do
  @moduledoc """
  LiveView for managing SSH public keys, viewing SSH connection info,
  and updating the user's password.
  """

  use FreechatWeb, :live_view

  alias Freechat.Accounts
  alias Freechat.Accounts.UserSSHKey

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    user = scope.user
    ssh_cfg = Application.get_env(:freechat, :ssh, [])
    ssh_port = Keyword.get(ssh_cfg, :public_port) || Keyword.get(ssh_cfg, :port, 2222)
    host = FreechatWeb.Endpoint.config(:url)[:host] || "localhost"

    password_form =
      user
      |> Accounts.change_user_password()
      |> to_form(as: "user")

    ssh_key_form =
      %UserSSHKey{}
      |> Accounts.change_user_ssh_key()
      |> to_form(as: "ssh_key")

    {:ok,
     socket
     |> assign(:page_title, "Settings")
     |> assign(:current_user, user)
     |> assign(:ssh_host, host)
     |> assign(:ssh_port, ssh_port)
     |> assign(:ssh_keys, Accounts.list_user_ssh_keys(scope))
     |> assign(:ssh_key_form, ssh_key_form)
     |> assign(:password_form, password_form)
     |> assign(:current_password, nil)
     |> assign(:trigger_submit, false)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="mx-auto max-w-4xl px-4 py-8 sm:px-6 lg:px-8 space-y-8">
        <div class="flex items-center justify-between border-b border-zinc-800 pb-5">
          <div>
            <.link
              navigate={~p"/"}
              class="inline-flex items-center gap-1.5 text-sm font-medium text-zinc-400 hover:text-zinc-100 mb-2"
            >
              <.icon name="hero-arrow-left-mini" class="size-4" />
              <span>Back to Chat</span>
            </.link>
            <h1 class="text-2xl font-bold text-white">Account &amp; SSH Settings</h1>
            <p class="text-sm text-zinc-400">Signed in as @{@current_user.username}</p>
          </div>

          <.link
            href={~p"/logout"}
            method="delete"
            class="inline-flex items-center gap-1.5 rounded-lg border border-zinc-700 bg-zinc-900 px-3 py-2 text-xs font-semibold text-zinc-300 hover:bg-zinc-800 hover:text-white"
          >
            <.icon name="hero-arrow-right-on-rectangle-mini" class="size-4" />
            <span>Log out</span>
          </.link>
        </div>

        <section class="rounded-2xl border border-emerald-500/30 bg-emerald-950/20 p-6 space-y-3">
          <div class="flex items-center gap-2 text-emerald-300 font-semibold">
            <.icon name="hero-command-line" class="size-5" />
            <h2>SSH Terminal UI Quickstart</h2>
          </div>
          <p class="text-sm text-zinc-300">
            Connect directly from any terminal with your SSH public key or password fallback:
          </p>
          <div class="rounded-xl border border-emerald-500/20 bg-zinc-950/90 px-4 py-3 font-mono text-sm text-emerald-300 select-all">
            ssh {@current_user.username}@{@ssh_host} -p {@ssh_port}
          </div>
        </section>

        <section class="rounded-2xl border border-zinc-800 bg-zinc-900/60 p-6 space-y-6">
          <div>
            <h2 class="text-lg font-semibold text-white">SSH Public Keys</h2>
            <p class="text-sm text-zinc-400">
              Add your OpenSSH public keys (for example <code class="text-zinc-300">~/.ssh/id_ed25519.pub</code>) for passwordless TUI login.
            </p>
          </div>

          <div
            :if={@ssh_keys == []}
            class="rounded-xl border border-dashed border-zinc-700 p-6 text-center text-sm text-zinc-500"
          >
            No SSH public keys registered yet. You can still sign in with your password over SSH.
          </div>

          <div
            :if={@ssh_keys != []}
            class="divide-y divide-zinc-800 rounded-xl border border-zinc-800 bg-zinc-950/60"
          >
            <div
              :for={key <- @ssh_keys}
              id={"ssh-key-#{key.id}"}
              class="flex flex-col sm:flex-row sm:items-center justify-between gap-4 p-4"
            >
              <div class="space-y-1 min-w-0">
                <div class="flex items-center gap-2">
                  <.icon name="hero-key-mini" class="size-4 text-indigo-400 shrink-0" />
                  <span class="font-semibold text-sm text-white truncate">{key.title}</span>
                </div>
                <p class="font-mono text-xs text-zinc-400 break-all">{key.fingerprint}</p>
                <p class="text-xs text-zinc-500">
                  Added {Calendar.strftime(key.inserted_at, "%Y-%m-%d")} · {if key.last_used_at,
                    do: "Last used " <> Calendar.strftime(key.last_used_at, "%Y-%m-%d %H:%M UTC"),
                    else: "Never used"}
                </p>
              </div>

              <.button
                type="button"
                variant="danger"
                phx-click="delete_ssh_key"
                phx-value-id={key.id}
                class="shrink-0"
              >
                Delete
              </.button>
            </div>
          </div>

          <.form
            for={@ssh_key_form}
            id="ssh_key_form"
            phx-change="validate_ssh_key"
            phx-submit="add_ssh_key"
            class="space-y-4 border-t border-zinc-800 pt-5"
          >
            <h3 class="text-sm font-semibold text-zinc-200">Add a new SSH key</h3>
            <.input
              field={@ssh_key_form[:title]}
              type="text"
              label="Key Title"
              placeholder="Work Laptop (ed25519)"
              required
            />
            <.input
              field={@ssh_key_form[:public_key]}
              type="textarea"
              label="OpenSSH Public Key"
              placeholder="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI... user@host"
              rows="3"
              class="font-mono text-xs"
              required
            />
            <.button type="submit" phx-disable-with="Adding key...">
              Add SSH Key
            </.button>
          </.form>
        </section>

        <section class="rounded-2xl border border-zinc-800 bg-zinc-900/60 p-6 space-y-5">
          <div>
            <h2 class="text-lg font-semibold text-white">Change Password</h2>
            <p class="text-sm text-zinc-400">
              Updating your password applies to both Web and SSH password authentication.
            </p>
          </div>

          <.form
            for={@password_form}
            id="password_form"
            action={~p"/login?_action=password_updated"}
            method="post"
            phx-change="validate_password"
            phx-submit="update_password"
            phx-trigger-action={@trigger_submit}
            class="space-y-4"
          >
            <input type="hidden" name="user[username]" value={@current_user.username} />

            <.input
              name="current_password"
              id="current_password"
              type="password"
              label="Current Password"
              value={@current_password}
              autocomplete="current-password"
              required
            />
            <.input
              field={@password_form[:password]}
              type="password"
              label="New Password"
              autocomplete="new-password"
              required
            />

            <.button type="submit" phx-disable-with="Saving...">
              Update Password
            </.button>
          </.form>
        </section>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("validate_ssh_key", %{"ssh_key" => params}, socket) do
    changeset =
      %UserSSHKey{}
      |> Accounts.change_user_ssh_key(params)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :ssh_key_form, to_form(changeset, as: "ssh_key"))}
  end

  def handle_event("add_ssh_key", %{"ssh_key" => params}, socket) do
    scope = socket.assigns.current_scope

    case Accounts.create_user_ssh_key(scope, params) do
      {:ok, _key} ->
        fresh_form = %UserSSHKey{} |> Accounts.change_user_ssh_key() |> to_form(as: "ssh_key")

        {:noreply,
         socket
         |> put_flash(:info, "SSH public key added.")
         |> assign(:ssh_keys, Accounts.list_user_ssh_keys(scope))
         |> assign(:ssh_key_form, fresh_form)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :ssh_key_form, to_form(changeset, as: "ssh_key"))}
    end
  end

  def handle_event("delete_ssh_key", %{"id" => key_id}, socket) do
    scope = socket.assigns.current_scope

    case Accounts.delete_user_ssh_key(scope, key_id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "SSH key deleted.")
         |> assign(:ssh_keys, Accounts.list_user_ssh_keys(scope))}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "SSH key not found.")}
    end
  end

  def handle_event(
        "validate_password",
        %{"current_password" => curr, "user" => user_params},
        socket
      ) do
    changeset =
      socket.assigns.current_user
      |> Accounts.change_user_password(user_params)
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:current_password, curr)
     |> assign(:password_form, to_form(changeset, as: "user"))}
  end

  def handle_event(
        "update_password",
        %{"current_password" => curr, "user" => user_params},
        socket
      ) do
    user = socket.assigns.current_user

    case Accounts.update_user_password(user, curr, user_params) do
      {:ok, updated_user} ->
        password_form =
          updated_user
          |> Accounts.change_user_password(user_params)
          |> to_form(as: "user")

        {:noreply,
         socket
         |> assign(:current_password, curr)
         |> assign(:trigger_submit, true)
         |> assign(:password_form, password_form)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> assign(:current_password, curr)
         |> assign(:password_form, to_form(changeset, as: "user"))}
    end
  end
end
