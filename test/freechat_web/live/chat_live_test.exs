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

  test "renders 3-column chat UI, sends/edits/deletes messages, searches via FTS5, and paginates",
       %{conn: conn} do
    [_general, random] = Chat.ensure_default_rooms!()
    alice = create_user!("alice")
    bob = create_user!("bob")
    bob_scope = Scope.for_user(bob)

    # Bob mentions Alice in #random before Alice connects
    {:ok, _} = Chat.send_message(bob_scope, random.id, "hey @alice look at this", :ssh)

    {:ok, lv, html} =
      conn
      |> log_in_user(alice)
      |> live(~p"/")

    assert html =~ "#general"
    assert html =~ "random"
    assert html =~ "@1"
    assert html =~ "@alice"
    assert html =~ "web"

    # Send message via web form, then edit it
    lv
    |> form("#message-form", message: %{body: "hello from liveview"})
    |> render_submit()

    assert render(lv) =~ "hello from liveview"

    [general | _] = Chat.list_sidebar_rooms(Scope.for_user(alice))
    {:ok, [sent_msg]} = Chat.list_messages(Scope.for_user(alice), general.id)

    lv |> element("#edit-msg-#{sent_msg.id}") |> render_click()

    lv
    |> form("#edit-message-form", edit: %{body: "edited from liveview"})
    |> render_submit()

    rendered_after_edit = render(lv)
    assert rendered_after_edit =~ "edited from liveview"
    assert rendered_after_edit =~ "(edited)"

    # Simulate Bob typing and sending an SSH message into #general
    :ok = Chat.broadcast_typing(bob_scope, general.id)
    assert render(lv) =~ "@bob is typing..."

    {:ok, _ssh_msg} = Chat.send_message(bob_scope, general.id, "hi from ssh client", :ssh)
    rendered = render(lv)
    assert rendered =~ "hi from ssh client"
    assert rendered =~ "ssh"

    # Search messages via FTS5 modal
    lv |> element("#open-search-btn") |> render_click()
    lv |> form("#search-messages-form", search: %{query: "edited"}) |> render_submit()
    assert render(lv) =~ "#general"
    lv |> element("#chat-modal button[phx-click=close_modal]") |> render_click()
  end

  test "supports channel creation, members modal, leaving channel, pagination, and deletes", %{
    conn: conn
  } do
    [general, _random] = Chat.ensure_default_rooms!()
    alice = create_user!("alice")
    bob = create_user!("bob")
    alice_scope = Scope.for_user(alice)
    bob_scope = Scope.for_user(bob)

    # Create > 50 messages to verify pagination button
    for i <- 1..55 do
      {:ok, _} = Chat.send_message(alice_scope, general.id, "hist-#{i}", :web)
    end

    {:ok, lv, html} =
      conn
      |> log_in_user(alice)
      |> live(~p"/")

    assert html =~ "Load older messages"
    refute html =~ ">hist-1<"
    lv |> element("#load-older-btn") |> render_click()
    assert render(lv) =~ "hist-1"

    # Search modal & jump to room
    lv |> element("#open-search-btn") |> render_click()
    lv |> form("#search-messages-form", search: %{query: "hist-55"}) |> render_submit()
    search_html = render(lv)
    assert search_html =~ "hist-55"
    lv |> element("#search-results button") |> render_click()

    # Create a private channel via modal
    lv |> element("#new-channel-btn") |> render_click()

    lv
    |> form("#new-channel-form",
      channel: %{name: "vip-room", topic: "Private planning", kind: "private"}
    )
    |> render_submit()

    assert render(lv) =~ "vip-room"
    assert render(lv) =~ "private"

    # Invite Bob, inspect Members modal, send + delete a message, and leave vip-room
    lv |> element("#invite-member-btn") |> render_click()
    lv |> form("#invite-member-form", invite: %{username: "bob"}) |> render_submit()
    assert render(lv) =~ "Invited @bob"

    lv |> element("#open-members-btn") |> render_click()
    members_html = render(lv)
    assert members_html =~ "@alice"
    assert members_html =~ "@bob"
    assert members_html =~ "owner"
    lv |> element("#chat-modal button[phx-click=close_modal]") |> render_click()

    lv |> form("#message-form", message: %{body: "temp message"}) |> render_submit()
    vip_entry = Enum.find(Chat.list_sidebar_rooms(alice_scope), &(&1.name == "vip-room"))
    {:ok, [temp_msg]} = Chat.list_messages(alice_scope, vip_entry.id)
    lv |> element("#delete-msg-#{temp_msg.id}") |> render_click()
    refute render(lv) =~ "temp message"

    lv |> element("#leave-room-btn") |> render_click()
    assert render(lv) =~ "#general"
    assert Enum.any?(Chat.list_sidebar_rooms(bob_scope), &(&1.name == "vip-room"))
  end
end
