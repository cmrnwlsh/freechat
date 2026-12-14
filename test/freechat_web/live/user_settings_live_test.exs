defmodule FreechatWeb.UserSettingsLiveTest do
  use FreechatWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope

  defp generate_ed25519_openssh do
    {:ECPrivateKey, _, _priv, params, pub_bytes, _} =
      :public_key.generate_key({:namedCurve, :ed25519})

    pubkey = {{:ECPoint, pub_bytes}, params}

    [{pubkey, [{:comment, ~c"alice@macbook"}]}]
    |> :ssh_file.encode(:auth_keys)
    |> to_string()
    |> String.trim()
  end

  setup %{conn: conn} do
    {:ok, user} = Accounts.register_user(%{username: "alice", password: "supersecretpassword"})
    %{conn: log_in_user(conn, user), user: user}
  end

  test "displays SSH quickstart command and supports SSH key CRUD", %{conn: conn, user: user} do
    {:ok, lv, html} = live(conn, ~p"/settings")
    assert html =~ "ssh alice@localhost -p"

    openssh_pub = generate_ed25519_openssh()

    html =
      lv
      |> form("#ssh_key_form", ssh_key: %{title: "MacBook Pro", public_key: openssh_pub})
      |> render_submit()

    assert html =~ "MacBook Pro"
    assert html =~ "SHA256:"

    [key] = Accounts.list_user_ssh_keys(Scope.for_user(user))

    html =
      lv
      |> element("#ssh-key-#{key.id} button", "Delete")
      |> render_click()

    refute html =~ "MacBook Pro"
    assert Accounts.list_user_ssh_keys(Scope.for_user(user)) == []
  end

  test "renders the configured public SSH port", %{conn: conn} do
    prev = Application.get_env(:freechat, :ssh)
    on_exit(fn -> Application.put_env(:freechat, :ssh, prev) end)

    Application.put_env(:freechat, :ssh, Keyword.put(prev, :public_port, 22))
    {:ok, _lv, html} = live(conn, ~p"/settings")
    assert html =~ "ssh alice@localhost"
    refute html =~ "ssh alice@localhost -p 22"
    refute html =~ "-p 22"

    Application.put_env(
      :freechat,
      :ssh,
      prev |> Keyword.put(:public_port, 22) |> Keyword.put(:ipv6_only, true)
    )

    {:ok, _lv, html} = live(conn, ~p"/settings")
    assert html =~ "ssh -6 alice@localhost"
    refute html =~ "-p 22"

    Application.put_env(:freechat, :ssh, Keyword.put(prev, :public_port, 2202))
    {:ok, _lv, html} = live(conn, ~p"/settings")
    assert html =~ "ssh alice@localhost -p 2202"
  end

  test "rejects invalid SSH keys and validates password updates", %{conn: conn, user: user} do
    {:ok, lv, _html} = live(conn, ~p"/settings")

    bad_html =
      lv
      |> form("#ssh_key_form", ssh_key: %{title: "Bad Key", public_key: "not-an-ssh-key"})
      |> render_submit()

    assert bad_html =~ "must be a valid single OpenSSH public key"

    updated_html =
      lv
      |> form("#password_form",
        current_password: "supersecretpassword",
        user: %{password: "brandnewpassword123"}
      )
      |> render_submit()

    assert updated_html =~ "phx-trigger-action"
    assert Accounts.get_user_by_username_and_password(user.username, "brandnewpassword123")
  end

  test "toggles SSH password login off with a key and re-enables on last key deletion", %{
    conn: conn,
    user: user
  } do
    {:ok, lv, html} = live(conn, ~p"/settings")
    assert html =~ "Enabled"
    assert has_element?(lv, "#toggle-ssh-password-btn[disabled]")

    openssh_pub = generate_ed25519_openssh()

    lv
    |> form("#ssh_key_form", ssh_key: %{title: "Key One", public_key: openssh_pub})
    |> render_submit()

    refute has_element?(lv, "#toggle-ssh-password-btn[disabled]")

    html = lv |> element("#toggle-ssh-password-btn") |> render_click()
    assert html =~ "Key-only (password disabled)"
    refute Accounts.get_user!(user.id).ssh_password_enabled

    [key] = Accounts.list_user_ssh_keys(Scope.for_user(user))

    html = lv |> element("#ssh-key-#{key.id} button", "Delete") |> render_click()
    assert html =~ "Password authentication was re-enabled"
    assert Accounts.get_user!(user.id).ssh_password_enabled
    assert has_element?(lv, "#toggle-ssh-password-btn[disabled]")
  end
end
