defmodule FreechatWeb.UserSettingsLive do
  @moduledoc """
  LiveView for managing user profile & preferences, SSH public keys,
  viewing SSH connection info, and updating the user's password.
  """

  use FreechatWeb, :live_view

  alias Freechat.Accounts
  alias Freechat.Accounts.{User, UserSSHKey}
  alias Freechat.Chat
  alias FreechatWeb.Presence
  alias FreechatWeb.SSHCommand
  alias Phoenix.PubSub

  @status_presets [
    %{id: "available", label: "Available", value: "Available"},
    %{id: "in-a-meeting", label: "In a meeting", value: "In a meeting"},
    %{id: "focusing", label: "Focusing", value: "Focusing"},
    %{id: "brb", label: "Be right back", value: "Be right back"},
    %{id: "afk", label: "AFK", value: "AFK"}
  ]

  @ssh_bell_mode_options [
    {"Mentions & DMs (default)", :mentions},
    {"All messages", :all},
    {"Off", :off}
  ]

  @profile_param_keys ~w(display_name status ssh_bell_mode)

  @impl true
  def mount(_params, session, socket) do
    scope = socket.assigns.current_scope
    user = scope.user

    if connected?(socket) do
      :ok = PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(user.id))
      _ = Presence.track_session(self(), user, :web)
    end

    profile_form =
      user
      |> Accounts.change_user_profile()
      |> to_form(as: "user")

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
     |> assign(:session_token, session["user_token"])
     |> assign(:session_live_socket_id, session["live_socket_id"])
     |> assign(:pending_self_disconnect, false)
     |> assign(:profile_form, profile_form)
     |> assign(:ssh_command, SSHCommand.format(user.username))
     |> assign(:ssh_keys, Accounts.list_user_ssh_keys(scope))
     |> assign(:ssh_key_form, ssh_key_form)
     |> assign(:password_form, password_form)
     |> assign(:current_password, nil)
     |> assign(:trigger_submit, false)}
  end

  @impl true
  def terminate(_reason, socket) do
    if socket.assigns[:pending_self_disconnect] and
         is_binary(socket.assigns[:session_live_socket_id]) do
      FreechatWeb.Endpoint.broadcast(socket.assigns.session_live_socket_id, "disconnect", %{})
    end

    :ok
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

        <.profile_section current_user={@current_user} profile_form={@profile_form} />

        <section class="rounded-2xl border border-emerald-500/30 bg-emerald-950/20 p-6 space-y-3">
          <div class="flex items-center gap-2 text-emerald-300 font-semibold">
            <.icon name="hero-command-line" class="size-5" />
            <h2>SSH Terminal UI Quickstart</h2>
          </div>
          <p class="text-sm text-zinc-300">
            Connect directly from any terminal with your SSH public key or password fallback:
          </p>
          <div class="rounded-xl border border-emerald-500/20 bg-zinc-950/90 px-4 py-3 font-mono text-sm text-emerald-300 select-all">
            {@ssh_command}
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

          <div class="border-t border-zinc-800 pt-5 flex flex-col sm:flex-row sm:items-center justify-between gap-4">
            <div class="space-y-1">
              <div class="flex items-center gap-2">
                <h3 class="text-sm font-semibold text-zinc-200">SSH Password Authentication</h3>
                <span class={[
                  "rounded-full px-2 py-0.5 text-[11px] font-semibold",
                  @current_user.ssh_password_enabled &&
                    "bg-amber-500/15 text-amber-300 border border-amber-500/30",
                  !@current_user.ssh_password_enabled &&
                    "bg-emerald-500/15 text-emerald-300 border border-emerald-500/30"
                ]}>
                  {if @current_user.ssh_password_enabled,
                    do: "Enabled",
                    else: "Key-only (password disabled)"}
                </span>
              </div>
              <p class="text-xs text-zinc-400">
                Disable SSH password login to require an OpenSSH public key when connecting over SSH.
                <span :if={@current_user.ssh_password_enabled and @ssh_keys == []}>
                  Add at least one SSH public key first so you cannot lock yourself out.
                </span>
              </p>
            </div>

            <.button
              type="button"
              id="toggle-ssh-password-btn"
              variant={if(@current_user.ssh_password_enabled, do: "secondary", else: "primary")}
              phx-click="toggle_ssh_password_auth"
              disabled={@current_user.ssh_password_enabled and @ssh_keys == []}
              class="shrink-0"
            >
              {if @current_user.ssh_password_enabled,
                do: "Disable Password SSH",
                else: "Enable Password SSH"}
            </.button>
          </div>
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
              errors={Enum.map(@password_form[:current_password].errors, &translate_error/1)}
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

  defp profile_section(assigns) do
    ~H"""
    <section class="rounded-2xl border border-zinc-800 bg-zinc-900/60 p-6 space-y-5">
      <div class="flex flex-col sm:flex-row sm:items-start justify-between gap-3">
        <div>
          <div class="flex items-center gap-2">
            <.icon name="hero-user-circle" class="size-5 text-indigo-400" />
            <h2 class="text-lg font-semibold text-white">Profile &amp; Preferences</h2>
          </div>
          <p class="text-sm text-zinc-400">
            Customize how you appear in chat and configure your default SSH notification bell.
          </p>
        </div>

        <div
          id="profile-preview"
          class={[
            "inline-flex items-center gap-1.5 rounded-full border border-zinc-800",
            "bg-zinc-950/70 px-3 py-1 text-xs text-zinc-300 shrink-0"
          ]}
        >
          <span class="font-medium text-white">{User.display_label(@current_user)}</span>
          <span :if={@current_user.status} class="text-zinc-500">·</span>
          <span :if={@current_user.status} class="text-zinc-300 truncate max-w-xs">
            {@current_user.status}
          </span>
        </div>
      </div>

      <.form
        for={@profile_form}
        id="profile_form"
        phx-change="validate_profile"
        phx-submit="update_profile"
        class="space-y-4"
      >
        <div class="space-y-1">
          <.input
            field={@profile_form[:display_name]}
            type="text"
            label="Display Name"
            placeholder="Alice Lovelace"
            autocomplete="name"
          />
          <div class="flex items-center justify-between text-xs">
            <span class="text-zinc-500">
              Optional. Leave blank to display @{@current_user.username}.
            </span>
            <span class={counter_class(field_length(@profile_form, :display_name), 40)}>
              {field_length(@profile_form, :display_name)}/40
            </span>
          </div>
        </div>

        <div class="space-y-2">
          <div class="space-y-1">
            <.input
              field={@profile_form[:status]}
              type="text"
              label="Status"
              placeholder="What are you up to? (e.g. Working from home)"
            />
            <div class="flex items-center justify-between text-xs">
              <span class="text-zinc-500">
                Optional. Shown next to your name in chat and online presence.
              </span>
              <span class={counter_class(field_length(@profile_form, :status), 80)}>
                {field_length(@profile_form, :status)}/80
              </span>
            </div>
          </div>

          <div class="flex flex-wrap items-center gap-2" aria-label="Quick status presets">
            <span class="text-xs font-medium text-zinc-400">Quick presets:</span>
            <button
              :for={preset <- status_presets()}
              type="button"
              id={"status-preset-#{preset.id}"}
              phx-click="set_status_preset"
              phx-value-status={preset.value}
              class={preset_button_class(@profile_form[:status].value, preset.value)}
            >
              {preset.label}
            </button>
            <button
              type="button"
              id="status-preset-clear"
              phx-click="set_status_preset"
              phx-value-status=""
              class={[
                "rounded-full border border-zinc-700/80 bg-zinc-950/60 px-2.5 py-1 text-xs",
                "font-medium text-zinc-400 hover:bg-zinc-800 hover:text-zinc-100",
                "transition-colors cursor-pointer"
              ]}
            >
              Clear
            </button>
          </div>
        </div>

        <div class="space-y-1">
          <.input
            field={@profile_form[:ssh_bell_mode]}
            type="select"
            label="SSH Terminal Bell Default"
            options={ssh_bell_mode_options()}
          />
          <p class="text-xs text-zinc-500">
            Controls when the SSH TUI rings the terminal bell (can also be toggled with <code class="text-zinc-300">/bell</code>).
          </p>
        </div>

        <.button type="submit" phx-disable-with="Saving...">
          Save Profile
        </.button>
      </.form>
    </section>
    """
  end

  @impl true
  def handle_event("validate_profile", %{"user" => user_params}, socket)
      when is_map(user_params) do
    if valid_profile_params?(user_params) do
      changeset =
        socket.assigns.current_user
        |> Accounts.change_user_profile(user_params)
        |> Map.put(:action, :validate)

      {:noreply, assign(socket, :profile_form, to_form(changeset, as: "user"))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("validate_profile", _params, socket), do: {:noreply, socket}

  def handle_event("set_status_preset", %{"status" => status}, socket) when is_binary(status) do
    if String.valid?(status) do
      user_params =
        socket.assigns.profile_form
        |> form_params()
        |> Map.delete("_unused_status")
        |> Map.put("status", status)

      changeset =
        socket.assigns.current_user
        |> Accounts.change_user_profile(user_params)
        |> Map.put(:action, :validate)

      {:noreply, assign(socket, :profile_form, to_form(changeset, as: "user"))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("set_status_preset", _params, socket), do: {:noreply, socket}

  def handle_event("update_profile", %{"user" => user_params}, socket)
      when is_map(user_params) do
    if valid_profile_params?(user_params) do
      save_profile(socket, user_params)
    else
      {:noreply, put_flash(socket, :error, "Invalid profile submission.")}
    end
  end

  def handle_event("update_profile", _params, socket) do
    {:noreply, put_flash(socket, :error, "Invalid profile submission.")}
  end

  def handle_event("validate_ssh_key", %{"ssh_key" => params}, socket) when is_map(params) do
    if valid_utf8_params?(params) do
      changeset =
        %UserSSHKey{}
        |> Accounts.change_user_ssh_key(params)
        |> Map.put(:action, :validate)

      {:noreply, assign(socket, :ssh_key_form, to_form(changeset, as: "ssh_key"))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("add_ssh_key", %{"ssh_key" => params}, socket) when is_map(params) do
    if valid_utf8_params?(params) do
      create_ssh_key(socket, params)
    else
      {:noreply, socket}
    end
  end

  def handle_event("delete_ssh_key", %{"id" => key_id}, socket) when is_binary(key_id) do
    if String.valid?(key_id) do
      delete_ssh_key(socket, key_id)
    else
      {:noreply, put_flash(socket, :error, "SSH key not found.")}
    end
  end

  def handle_event("toggle_ssh_password_auth", _params, socket) do
    scope = socket.assigns.current_scope
    user = socket.assigns.current_user

    case Accounts.update_ssh_password_enabled(scope, not user.ssh_password_enabled) do
      {:ok, updated_user} ->
        msg =
          if updated_user.ssh_password_enabled do
            "SSH password login enabled."
          else
            "SSH password login disabled (key-only mode)."
          end

        {:noreply,
         socket
         |> put_flash(:info, msg)
         |> assign(:current_user, updated_user)
         |> assign(:current_scope, %{scope | user: updated_user})}

      {:error, :requires_ssh_key} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Add at least one SSH public key before disabling SSH password login."
         )}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not update SSH authentication setting.")}
    end
  end

  def handle_event(
        "validate_password",
        %{"current_password" => curr, "user" => user_params},
        socket
      )
      when is_binary(curr) and is_map(user_params) do
    if String.valid?(curr) and valid_utf8_params?(user_params) do
      changeset =
        socket.assigns.current_user
        |> Accounts.change_user_password(user_params)
        |> Map.put(:action, :validate)

      {:noreply,
       socket
       |> assign(:current_password, curr)
       |> assign(:password_form, to_form(changeset, as: "user"))}
    else
      {:noreply, socket}
    end
  end

  def handle_event(
        "update_password",
        %{"current_password" => curr, "user" => user_params},
        socket
      )
      when is_binary(curr) and is_map(user_params) do
    if String.valid?(curr) and valid_utf8_params?(user_params) do
      do_update_password(socket, curr, user_params)
    else
      {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info(
        {:user_profile_updated, %User{id: user_id} = updated_user},
        %{assigns: %{current_user: %{id: user_id} = current_user}} = socket
      ) do
    if stale_user_update?(updated_user, current_user) do
      {:noreply, socket}
    else
      {:noreply, apply_user_profile_update(socket, updated_user, current_user)}
    end
  end

  def handle_info(:force_self_disconnect, socket) do
    if socket.assigns[:pending_self_disconnect] and
         is_binary(socket.assigns[:session_live_socket_id]) do
      FreechatWeb.Endpoint.broadcast(socket.assigns.session_live_socket_id, "disconnect", %{})
    end

    {:noreply, socket}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp save_profile(socket, user_params) do
    scope = socket.assigns.current_scope

    case Accounts.update_user_profile(scope, user_params) do
      {:ok, updated_user} ->
        _ = Presence.update_session(self(), updated_user, :web)

        fresh_form =
          updated_user
          |> Accounts.change_user_profile()
          |> to_form(as: "user")

        {:noreply,
         socket
         |> put_flash(:info, "Profile updated.")
         |> assign(:current_user, updated_user)
         |> assign(:current_scope, %{scope | user: updated_user})
         |> assign(:profile_form, fresh_form)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :profile_form, to_form(changeset, as: "user"))}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Could not update profile.")}
    end
  end

  defp apply_user_profile_update(socket, updated_user, current_user) do
    scope = socket.assigns.current_scope

    if updated_user != current_user do
      _ = Presence.update_session(self(), updated_user, :web)
    end

    profile_form = maybe_refresh_profile_form(socket.assigns.profile_form, updated_user)

    socket
    |> assign(:current_user, updated_user)
    |> assign(:current_scope, %{scope | user: updated_user})
    |> assign(:profile_form, profile_form)
  end

  defp stale_user_update?(%User{updated_at: incoming}, %User{updated_at: current})
       when not is_nil(incoming) and not is_nil(current) do
    DateTime.compare(incoming, current) == :lt
  end

  defp stale_user_update?(_incoming, _current), do: false

  defp create_ssh_key(socket, params) do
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

  defp delete_ssh_key(socket, key_id) do
    scope = socket.assigns.current_scope
    prev_user = socket.assigns.current_user

    case Accounts.delete_user_ssh_key(scope, key_id) do
      {:ok, _} ->
        updated_user = Accounts.get_user(prev_user.id) || prev_user

        msg =
          if not prev_user.ssh_password_enabled and updated_user.ssh_password_enabled do
            "SSH key deleted. Password authentication was re-enabled because no SSH keys remain."
          else
            "SSH key deleted."
          end

        {:noreply,
         socket
         |> put_flash(:info, msg)
         |> assign(:current_user, updated_user)
         |> assign(:current_scope, %{scope | user: updated_user})
         |> assign(:ssh_keys, Accounts.list_user_ssh_keys(scope))}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "SSH key not found.")}
    end
  end

  defp do_update_password(socket, curr, user_params) do
    user = socket.assigns.current_user

    case Freechat.RateLimiter.check_rate(:web_password_update, user.id) do
      :ok ->
        execute_password_update(socket, user, curr, user_params)

      {:error, :rate_limited} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Too many password change attempts. Please wait a minute and try again."
         )}
    end
  end

  defp execute_password_update(socket, user, curr, user_params) do
    scope = socket.assigns.current_scope
    opts = [exclude_token: socket.assigns[:session_token]]

    case Accounts.update_user_password(user, curr, user_params, opts) do
      {:ok, updated_user} ->
        Process.send_after(self(), :force_self_disconnect, 5_000)

        password_form =
          updated_user
          |> Accounts.change_user_password(user_params)
          |> to_form(as: "user")

        {:noreply,
         socket
         |> assign(:current_user, updated_user)
         |> assign(:current_scope, %{scope | user: updated_user})
         |> assign(:current_password, curr)
         |> assign(:pending_self_disconnect, true)
         |> assign(:trigger_submit, true)
         |> assign(:password_form, password_form)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> assign(:current_password, curr)
         |> assign(:password_form, to_form(changeset, as: "user"))}
    end
  end

  defp valid_profile_params?(params) when is_map(params) do
    valid_utf8_params?(params) and
      Enum.all?(@profile_param_keys, fn key ->
        case Map.fetch(params, key) do
          {:ok, value} -> (is_binary(value) and String.valid?(value)) or is_nil(value)
          :error -> true
        end
      end)
  end

  defp valid_utf8_params?(value) when is_binary(value), do: String.valid?(value)

  defp valid_utf8_params?(value) when is_map(value) do
    Enum.all?(value, fn {k, v} -> valid_utf8_params?(k) and valid_utf8_params?(v) end)
  end

  defp valid_utf8_params?(value) when is_list(value) do
    Enum.all?(value, &valid_utf8_params?/1)
  end

  defp valid_utf8_params?(_value), do: true

  defp form_params(%{params: params}) when is_map(params), do: params
  defp form_params(_form), do: %{}

  defp maybe_refresh_profile_form(%{params: params}, updated_user)
       when is_nil(params) or map_size(params) == 0 do
    updated_user
    |> Accounts.change_user_profile()
    |> to_form(as: "user")
  end

  defp maybe_refresh_profile_form(%{params: params, action: action}, updated_user)
       when is_map(params) do
    updated_user
    |> Accounts.change_user_profile(params)
    |> Map.put(:action, action)
    |> to_form(as: "user")
  end

  defp maybe_refresh_profile_form(form, _updated_user), do: form

  defp status_presets, do: @status_presets
  defp ssh_bell_mode_options, do: @ssh_bell_mode_options

  defp field_length(%{source: %Ecto.Changeset{} = changeset}, field) do
    changeset
    |> Ecto.Changeset.get_field(field)
    |> count_codepoints()
  end

  defp field_length(_form, _field), do: 0

  defp count_codepoints(value) when is_binary(value), do: do_count_codepoints(value, 0)
  defp count_codepoints(_value), do: 0

  defp do_count_codepoints(<<_::utf8, rest::binary>>, acc),
    do: do_count_codepoints(rest, acc + 1)

  defp do_count_codepoints(<<_, rest::binary>>, acc),
    do: do_count_codepoints(rest, acc + 1)

  defp do_count_codepoints(<<>>, acc), do: acc

  defp counter_class(len, max) when len > max, do: "text-rose-400 font-medium"
  defp counter_class(_len, _max), do: "text-zinc-500"

  defp preset_button_class(current_value, preset_value) when current_value == preset_value do
    "rounded-full border border-indigo-500/60 bg-indigo-500/20 px-2.5 py-1 text-xs " <>
      "font-medium text-indigo-200 transition-colors cursor-pointer"
  end

  defp preset_button_class(_current_value, _preset_value) do
    "rounded-full border border-zinc-700 bg-zinc-900/80 px-2.5 py-1 text-xs " <>
      "font-medium text-zinc-300 hover:bg-zinc-800 hover:text-white transition-colors cursor-pointer"
  end
end
