defmodule FreechatWeb.ChatLiveTest do
  use FreechatWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat

  defp create_user!(username) do
    {:ok, user} =
      Accounts.register_user(%{
        username: username,
        display_name: String.capitalize(username),
        password: "supersecretpassword"
      })

    user
  end

  test "renders 3-column chat UI, sends messages, receives SSH messages live, and manages channels/DMs",
       %{
         conn: conn
       } do
    Chat.ensure_default_rooms!()
    alice = create_user!("alice")
    bob = create_user!("bob")
    bob_scope = Scope.for_user(bob)

    {:ok, lv, html} =
      conn
      |> log_in_user(alice)
      |> live(~p"/")

    assert html =~ "#general"
    assert html =~ "random"
    assert html =~ "@alice"
    assert html =~ "web"

    # Send message via web form
    lv
    |> form("#message-form", message: %{body: "hello from liveview"})
    |> render_submit()

    assert render(lv) =~ "hello from liveview"

    # Simulate Bob sending an SSH message into #general
    [general | _] = Chat.list_sidebar_rooms(bob_scope)
    {:ok, _ssh_msg} = Chat.send_message(bob_scope, general.id, "hi from ssh client", :ssh)

    rendered = render(lv)
    assert rendered =~ "hi from ssh client"
    assert rendered =~ "ssh"

    # Create a private channel via modal
    lv |> element("#new-channel-btn") |> render_click()

    lv
    |> form("#new-channel-form",
      channel: %{name: "vip-room", topic: "Private planning", kind: "private"}
    )
    |> render_submit()

    assert render(lv) =~ "vip-room"
    assert render(lv) =~ "private"

    # Invite Bob and start a DM with Bob
    lv |> element("#invite-member-btn") |> render_click()
    lv |> form("#invite-member-form", invite: %{username: "bob"}) |> render_submit()
    assert render(lv) =~ "Invited @bob"

    lv |> element("#new-dm-btn") |> render_click()
    lv |> form("#new-dm-form", dm: %{username: "bob"}) |> render_submit()
    assert render(lv) =~ "@bob"
  end
end
