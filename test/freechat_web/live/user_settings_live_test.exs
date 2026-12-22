defmodule FreechatWeb.UserSettingsLiveTest do
  use FreechatWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias FreechatWeb.Presence
  alias Phoenix.PubSub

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

  describe "profile & preferences (#profile_form)" do
    test "renders current defaults and pre-populated profile fields", %{conn: conn, user: user} do
      {:ok, lv, html} = live(conn, ~p"/settings")

      assert has_element?(lv, "#profile_form")
      assert html =~ "Profile &amp; Preferences"
      assert has_element?(lv, "#profile-preview", "@alice")
      assert has_element?(lv, "#user_ssh_bell_mode option[value=\"mentions\"][selected]")

      {:ok, _updated} =
        Accounts.update_user_profile(Scope.for_user(user), %{
          display_name: "Alice Lovelace",
          status: "Deep work",
          ssh_bell_mode: :all
        })

      {:ok, lv2, _html2} = live(conn, ~p"/settings")

      assert has_element?(lv2, "#user_display_name[value=\"Alice Lovelace\"]")
      assert has_element?(lv2, "#user_status[value=\"Deep work\"]")
      assert has_element?(lv2, "#user_ssh_bell_mode option[value=\"all\"][selected]")
      assert has_element?(lv2, "#profile-preview", "Alice Lovelace (@alice)")
      assert has_element?(lv2, "#profile-preview", "Deep work")
    end

    test "updates display_name, status, and ssh_bell_mode with PubSub and Presence sync", %{
      conn: conn,
      user: user
    } do
      {:ok, lv, _html} = live(conn, ~p"/settings")

      :ok = PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(user.id))
      test_pid = self()

      watcher =
        spawn_link(fn ->
          :ok = PubSub.subscribe(Freechat.PubSub, Accounts.profiles_topic())
          send(test_pid, :profiles_subscribed)

          receive do
            {:user_profile_updated, updated} ->
              send(test_pid, {:from_profiles_topic, updated})
          end
        end)

      watcher_ref = Process.monitor(watcher)
      assert_receive :profiles_subscribed

      html =
        lv
        |> form("#profile_form",
          user: %{
            display_name: "  Alice\tLovelace  ",
            status: "  Shipping\nM2  ",
            ssh_bell_mode: "all"
          }
        )
        |> render_submit()

      assert html =~ "Profile updated."

      reloaded = Accounts.get_user!(user.id)
      assert reloaded.display_name == "Alice Lovelace"
      assert reloaded.status == "Shipping M2"
      assert reloaded.ssh_bell_mode == :all

      public_reloaded = %{
        reloaded
        | hashed_password: nil,
          ssh_password_enabled: true,
          ssh_bell_mode: :off
      }

      assert_receive {:user_profile_updated, ^reloaded}
      assert_receive {:from_profiles_topic, ^public_reloaded}
      assert_receive {:DOWN, ^watcher_ref, :process, ^watcher, :normal}

      assert has_element?(lv, "#user_display_name[value=\"Alice Lovelace\"]")
      assert has_element?(lv, "#user_status[value=\"Shipping M2\"]")
      assert has_element?(lv, "#user_ssh_bell_mode option[value=\"all\"][selected]")
      assert has_element?(lv, "#profile-preview", "Alice Lovelace (@alice)")
      assert has_element?(lv, "#profile-preview", "Shipping M2")

      online = Presence.list_online_users()
      alice_presence = Enum.find(online, &(&1.user_id == user.id))
      assert alice_presence.display_name == "Alice Lovelace"
      assert alice_presence.status == "Shipping M2"

      # Existing SSH key & password forms stay intact after profile save
      assert has_element?(lv, "#ssh_key_form")
      assert has_element?(lv, "#password_form")

      # Persisted across a fresh LiveView mount
      {:ok, lv_reloaded, _html} = live(conn, ~p"/settings")
      assert has_element?(lv_reloaded, "#user_display_name[value=\"Alice Lovelace\"]")
      assert has_element?(lv_reloaded, "#user_status[value=\"Shipping M2\"]")
      assert has_element?(lv_reloaded, "#user_ssh_bell_mode option[value=\"all\"][selected]")
    end

    test "quick status presets and clear button preserve unsaved display_name and ssh_bell_mode",
         %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/settings")

      lv
      |> form("#profile_form", user: %{display_name: "Draft Alice", ssh_bell_mode: "off"})
      |> render_change()

      lv |> element("#status-preset-in-a-meeting") |> render_click()

      assert has_element?(lv, "#user_status[value=\"In a meeting\"]")
      assert has_element?(lv, "#user_display_name[value=\"Draft Alice\"]")
      assert has_element?(lv, "#user_ssh_bell_mode option[value=\"off\"][selected]")
      assert is_nil(Accounts.get_user!(user.id).status)

      lv |> element("#status-preset-clear") |> render_click()

      refute has_element?(lv, "#user_status[value=\"In a meeting\"]")
      assert has_element?(lv, "#user_display_name[value=\"Draft Alice\"]")
      assert has_element?(lv, "#user_ssh_bell_mode option[value=\"off\"][selected]")

      lv |> element("#status-preset-focusing") |> render_click()
      assert has_element?(lv, "#user_status[value=\"Focusing\"]")

      lv |> form("#profile_form") |> render_submit()

      saved = Accounts.get_user!(user.id)
      assert saved.display_name == "Draft Alice"
      assert saved.status == "Focusing"
      assert saved.ssh_bell_mode == :off

      lv |> element("#status-preset-clear") |> render_click()
      lv |> form("#profile_form") |> render_submit()

      cleared = Accounts.get_user!(user.id)
      assert cleared.display_name == "Draft Alice"
      assert is_nil(cleared.status)
      assert cleared.ssh_bell_mode == :off
    end

    test "validates live phx-change errors and accepts exact boundary lengths", %{
      conn: conn,
      user: user
    } do
      {:ok, lv, _html} = live(conn, ~p"/settings")

      too_long_name_html =
        lv
        |> form("#profile_form", user: %{display_name: String.duplicate("a", 41), status: "ok"})
        |> render_change()

      assert too_long_name_html =~ "should be at most 40 character(s)"

      too_long_status_html =
        lv
        |> form("#profile_form",
          user: %{display_name: "Alice", status: String.duplicate("b", 81)}
        )
        |> render_change()

      assert too_long_status_html =~ "should be at most 80 character(s)"

      max_name = String.duplicate("n", 40)
      max_status = String.duplicate("s", 80)

      ok_change_html =
        lv
        |> form("#profile_form", user: %{display_name: max_name, status: max_status})
        |> render_change()

      refute ok_change_html =~ "should be at most"

      lv
      |> form("#profile_form", user: %{display_name: max_name, status: max_status})
      |> render_submit()

      saved = Accounts.get_user!(user.id)
      assert saved.display_name == max_name
      assert saved.status == max_status
    end

    test "rejects invalid submits atomically with zero DB mutation and zero broadcasts", %{
      conn: conn,
      user: user
    } do
      {:ok, _baseline} =
        Accounts.update_user_profile(Scope.for_user(user), %{
          display_name: "Baseline",
          status: "Ready",
          ssh_bell_mode: :mentions
        })

      {:ok, lv, _html} = live(conn, ~p"/settings")
      :ok = PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(user.id))
      :ok = PubSub.subscribe(Freechat.PubSub, Accounts.profiles_topic())

      # Case A: invalid display_name + valid changed ssh_bell_mode
      bad_name_html =
        lv
        |> form("#profile_form",
          user: %{
            display_name: String.duplicate("x", 41),
            status: "Changed",
            ssh_bell_mode: "all"
          }
        )
        |> render_submit()

      assert bad_name_html =~ "should be at most 40 character(s)"
      reloaded = Accounts.get_user!(user.id)
      assert reloaded.display_name == "Baseline"
      assert reloaded.status == "Ready"
      assert reloaded.ssh_bell_mode == :mentions
      refute_receive {:user_profile_updated, _}

      # Case B: tampered invalid ssh_bell_mode + valid changed display_name & status
      for bad_mode <- ["loud", ""] do
        bad_mode_html =
          lv
          |> form("#profile_form")
          |> render_submit(%{
            "user" => %{
              "display_name" => "Tampered",
              "status" => "Tampered",
              "ssh_bell_mode" => bad_mode
            }
          })

        assert bad_mode_html =~ "is invalid"
        reloaded = Accounts.get_user!(user.id)
        assert reloaded.display_name == "Baseline"
        assert reloaded.status == "Ready"
        assert reloaded.ssh_bell_mode == :mentions
        refute_receive {:user_profile_updated, _}
      end

      # Case C: invalid status + valid changed display_name & ssh_bell_mode
      bad_status_html =
        lv
        |> form("#profile_form",
          user: %{
            display_name: "NewName",
            status: String.duplicate("z", 81),
            ssh_bell_mode: "off"
          }
        )
        |> render_submit()

      assert bad_status_html =~ "should be at most 80 character(s)"
      reloaded = Accounts.get_user!(user.id)
      assert reloaded.display_name == "Baseline"
      assert reloaded.status == "Ready"
      assert reloaded.ssh_bell_mode == :mentions
      refute_receive {:user_profile_updated, _}
    end

    test "clears display_name and status to nil on empty or whitespace submission", %{
      conn: conn,
      user: user
    } do
      {:ok, _populated} =
        Accounts.update_user_profile(Scope.for_user(user), %{
          display_name: "Alice",
          status: "Online",
          ssh_bell_mode: :all
        })

      {:ok, lv, _html} = live(conn, ~p"/settings")

      lv
      |> form("#profile_form", user: %{display_name: "", status: ""})
      |> render_submit()

      empty_user = Accounts.get_user!(user.id)
      assert is_nil(empty_user.display_name)
      assert is_nil(empty_user.status)
      assert empty_user.ssh_bell_mode == :all

      {:ok, _populated_again} =
        Accounts.update_user_profile(Scope.for_user(user), %{
          display_name: "Alice",
          status: "Online",
          ssh_bell_mode: :all
        })

      lv
      |> form("#profile_form", user: %{display_name: "   \t  ", status: "   "})
      |> render_submit()

      ws_user = Accounts.get_user!(user.id)
      assert is_nil(ws_user.display_name)
      assert is_nil(ws_user.status)
      assert ws_user.ssh_bell_mode == :all
    end

    test "syncs external profile and bell updates via PubSub without clobbering active drafts", %{
      conn: conn,
      user: user
    } do
      {:ok, lv, _html} = live(conn, ~p"/settings")

      {:ok, _updated} =
        Accounts.update_user_profile(Scope.for_user(user), %{
          display_name: "From SSH",
          status: "Terminal",
          ssh_bell_mode: :off
        })

      _ = render(lv)
      assert has_element?(lv, "#user_display_name[value=\"From SSH\"]")
      assert has_element?(lv, "#user_status[value=\"Terminal\"]")
      assert has_element?(lv, "#user_ssh_bell_mode option[value=\"off\"][selected]")

      alice_presence = Enum.find(Presence.list_online_users(), &(&1.user_id == user.id))
      assert alice_presence.display_name == "From SSH"
      assert alice_presence.status == "Terminal"

      {:ok, _bell_updated} = Accounts.update_ssh_bell_mode(Scope.for_user(user), :all)
      _ = render(lv)
      assert has_element?(lv, "#user_ssh_bell_mode option[value=\"all\"][selected]")

      # Active unsaved draft should not be overwritten by external PubSub updates
      lv
      |> form("#profile_form", user: %{display_name: "Local Draft"})
      |> render_change()

      {:ok, _bell_again} = Accounts.update_ssh_bell_mode(Scope.for_user(user), :off)
      _ = render(lv)
      assert has_element?(lv, "#user_display_name[value=\"Local Draft\"]")

      # Unrelated room notifications on user_rooms_topic must not crash LiveView
      send(lv.pid, {:room_activity, Ecto.UUID.generate(), DateTime.utc_now()})
      assert render(lv) =~ "Profile &amp; Preferences"
    end

    test "counts codepoints matching Ecto validation for multi-codepoint Unicode and padded whitespace",
         %{conn: conn, user: user} do
      {:ok, _populated} =
        Accounts.update_user_profile(Scope.for_user(user), %{
          display_name: "Alice",
          status: nil,
          ssh_bell_mode: :mentions
        })

      {:ok, lv, _html} = live(conn, ~p"/settings")

      # Trailing whitespace sanitizes back to existing "Alice" (5 codepoints, valid)
      padded_html =
        lv
        |> form("#profile_form", user: %{display_name: "Alice" <> String.duplicate(" ", 36)})
        |> render_change()

      refute padded_html =~ "should be at most"
      assert has_element?(lv, "span.text-zinc-500", "5/40")
      refute has_element?(lv, "span.text-rose-400")

      # Multi-codepoint graphemes exceeding 40 codepoints in display_name
      for over_name <- [
            String.duplicate("👨‍👩‍👧‍👦", 6),
            String.duplicate("❤️", 21),
            String.duplicate("e\u0301", 21)
          ] do
        over_html =
          lv
          |> form("#profile_form", user: %{display_name: over_name})
          |> render_change()

        assert over_html =~ "should be at most 40 character(s)"
        assert has_element?(lv, "span.text-rose-400", "42/40")
      end

      # Multi-codepoint graphemes exceeding 80 codepoints in status
      over_status_html =
        lv
        |> form("#profile_form",
          user: %{display_name: "Alice", status: String.duplicate("👨‍👩‍👧‍👦", 12)}
        )
        |> render_change()

      assert over_status_html =~ "should be at most 80 character(s)"
      assert has_element?(lv, "span.text-rose-400", "84/80")

      # Exact 40-codepoint multi-codepoint value is grey and saves cleanly
      exact_40 = String.duplicate("👨‍👩‍👧‍👦", 5) <> "12345"

      exact_html =
        lv
        |> form("#profile_form", user: %{display_name: exact_40, status: ""})
        |> render_change()

      refute exact_html =~ "should be at most"
      assert has_element?(lv, "span.text-zinc-500", "40/40")
      refute has_element?(lv, "span.text-rose-400")

      lv |> form("#profile_form") |> render_submit()
      assert Accounts.get_user!(user.id).display_name == exact_40
    end

    test "survives nested-map form inputs and malformed raw events without crashing or mutating DB",
         %{conn: conn, user: user} do
      {:ok, _baseline} =
        Accounts.update_user_profile(Scope.for_user(user), %{
          display_name: "Baseline",
          status: "Ready",
          ssh_bell_mode: :mentions
        })

      {:ok, lv, _html} = live(conn, ~p"/settings")
      :ok = PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(user.id))
      :ok = PubSub.subscribe(Freechat.PubSub, Accounts.profiles_topic())

      nested_payloads = [
        %{"user" => %{"display_name" => %{"a" => "b"}}},
        %{"user" => %{"status" => %{"a" => "b"}}},
        %{"user" => %{"ssh_bell_mode" => %{"a" => "b"}}},
        %{"user" => %{"display_name" => "Attempt", "ssh_bell_mode" => %{"a" => "b"}}}
      ]

      for payload <- nested_payloads do
        _ = lv |> form("#profile_form") |> render_change(payload)
        assert Process.alive?(lv.pid)

        submit_html = lv |> form("#profile_form") |> render_submit(payload)
        assert Process.alive?(lv.pid)
        assert submit_html =~ "Invalid profile submission."
      end

      for payload <- [
            %{},
            %{"user" => "not-a-map"},
            %{"user" => nil},
            %{"user" => %{"display_name" => ["a"]}}
          ] do
        _ = render_hook(lv, "validate_profile", payload)
        assert Process.alive?(lv.pid)

        submit_html = render_hook(lv, "update_profile", payload)
        assert Process.alive?(lv.pid)
        assert submit_html =~ "Invalid profile submission."
      end

      for payload <- [%{}, %{"status" => %{"a" => "b"}}, %{"status" => nil}, %{"status" => ["a"]}] do
        _ = render_hook(lv, "set_status_preset", payload)
        assert Process.alive?(lv.pid)
      end

      reloaded = Accounts.get_user!(user.id)
      assert reloaded.display_name == "Baseline"
      assert reloaded.status == "Ready"
      assert reloaded.ssh_bell_mode == :mentions
      refute_receive {:user_profile_updated, _}

      # Session stays healthy for subsequent legitimate submits
      ok_html =
        lv
        |> form("#profile_form", user: %{display_name: "Recovered"})
        |> render_submit()

      assert ok_html =~ "Profile updated."
      assert Accounts.get_user!(user.id).display_name == "Recovered"
    end

    test "ignores stale out-of-order :user_profile_updated broadcasts after newer account updates",
         %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/settings")

      openssh_pub = generate_ed25519_openssh()

      lv
      |> form("#ssh_key_form", ssh_key: %{title: "Laptop Key", public_key: openssh_pub})
      |> render_submit()

      disabled_html = lv |> element("#toggle-ssh-password-btn") |> render_click()
      assert disabled_html =~ "Key-only (password disabled)"
      assert disabled_html =~ "Enable Password SSH"

      current = Accounts.get_user!(user.id)
      refute current.ssh_password_enabled

      older_user = %{
        current
        | ssh_password_enabled: true,
          display_name: "Stale Name",
          status: "Stale Status",
          updated_at: DateTime.add(current.updated_at, -5, :second)
      }

      send(lv.pid, {:user_profile_updated, older_user})
      html = render(lv)

      assert html =~ "Key-only (password disabled)"
      assert html =~ "Enable Password SSH"
      refute html =~ "Disable Password SSH"
      refute html =~ "Stale Name"
      refute html =~ "Stale Status"

      alice_presence = Enum.find(Presence.list_online_users(), &(&1.user_id == user.id))
      refute alice_presence.display_name == "Stale Name"
    end

    test "refreshes untouched fields on external :user_profile_updated while preserving status preset draft",
         %{conn: conn, user: user} do
      {:ok, _initial} =
        Accounts.update_user_profile(Scope.for_user(user), %{
          display_name: "Initial",
          status: "Initial status",
          ssh_bell_mode: :mentions
        })

      {:ok, lv, _html} = live(conn, ~p"/settings")

      # Click a status preset without touching display_name or ssh_bell_mode
      lv |> element("#status-preset-focusing") |> render_click()
      assert has_element?(lv, "#user_status[value=\"Focusing\"]")

      {:ok, _external} =
        Accounts.update_user_profile(Scope.for_user(user), %{
          display_name: "From SSH",
          status: "SSH Status",
          ssh_bell_mode: :all
        })

      _ = render(lv)

      # Partial preset draft stays intact while untouched fields refresh from newer user
      assert has_element?(lv, "#user_status[value=\"Focusing\"]")
      assert has_element?(lv, "#user_display_name[value=\"From SSH\"]")
      assert has_element?(lv, "#user_ssh_bell_mode option[value=\"all\"][selected]")
      assert has_element?(lv, "#profile-preview", "From SSH (@alice)")
      assert has_element?(lv, "#profile-preview", "SSH Status")

      # Submitting keeps both the refreshed untouched fields and the preset draft
      lv |> form("#profile_form") |> render_submit()

      saved = Accounts.get_user!(user.id)
      assert saved.display_name == "From SSH"
      assert saved.status == "Focusing"
      assert saved.ssh_bell_mode == :all
    end
  end

  describe "Tier-5 password session disconnect and LiveView event resilience (T5-W1, T5-W3)" do
    test "password update disconnects other active LiveViews immediately and disconnects own session on terminate (T5-W1)",
         %{user: user} do
      Chat.ensure_default_rooms!()

      conn_a =
        post(build_conn(), ~p"/login", %{
          "user" => %{"username" => user.username, "password" => "supersecretpassword"}
        })

      conn_b =
        post(build_conn(), ~p"/login", %{
          "user" => %{"username" => user.username, "password" => "supersecretpassword"}
        })

      socket_id_a = get_session(conn_a, :live_socket_id)
      socket_id_b = get_session(conn_b, :live_socket_id)
      assert is_binary(socket_id_a) and is_binary(socket_id_b) and socket_id_a != socket_id_b

      :ok = PubSub.subscribe(Freechat.PubSub, socket_id_a)
      :ok = PubSub.subscribe(Freechat.PubSub, socket_id_b)

      {:ok, lv_settings, _html} = live(recycle(conn_a), ~p"/settings")
      {:ok, lv_chat_b, _html} = live(recycle(conn_b), ~p"/")
      assert Process.alive?(lv_chat_b.pid)

      lv_settings
      |> form("#password_form",
        current_password: "supersecretpassword",
        user: %{password: "brandnewpassword123"}
      )
      |> render_submit()

      # Session B is disconnected immediately; Session A is excluded while phx-trigger-action runs
      assert_receive %Phoenix.Socket.Broadcast{topic: ^socket_id_b, event: "disconnect"}
      refute_receive %Phoenix.Socket.Broadcast{topic: ^socket_id_a, event: "disconnect"}

      # If Session A abandons phx-trigger-action and closes, terminate/2 disconnects Session A too
      GenServer.stop(lv_settings.pid)
      assert_receive %Phoenix.Socket.Broadcast{topic: ^socket_id_a, event: "disconnect"}
    end

    test "Settings, Registration, and Login LiveViews survive malformed, invalid-UTF-8, and unknown events (T5-W3)",
         %{conn: conn} do
      {:ok, lv_settings, _html} = live(conn, ~p"/settings")

      settings_fuzz = [
        {"delete_ssh_key", %{"id" => "not-a-uuid"}},
        {"delete_ssh_key", %{"id" => nil}},
        {"delete_ssh_key", %{"id" => <<0xFF, 0xFE>>}},
        {"validate_ssh_key", %{"ssh_key" => "bad"}},
        {"validate_ssh_key", %{"ssh_key" => %{"title" => <<0xFF, 0xFE>>}}},
        {"add_ssh_key", %{"ssh_key" => "bad"}},
        {"add_ssh_key", %{"ssh_key" => %{"title" => <<0xFF, 0xFE>>, "public_key" => "x"}}},
        {"validate_password", %{"current_password" => 123, "user" => "bad"}},
        {"validate_password", %{"current_password" => <<0xFF>>, "user" => %{}}},
        {"update_password", %{"current_password" => "x", "user" => "bad"}},
        {"update_password", %{"current_password" => "x", "user" => %{"password" => <<0xFF>>}}},
        {"set_status_preset", %{"status" => <<0xFF, 0xFE>>}},
        {"unknown_t5_event", %{"foo" => "bar"}}
      ]

      for {event, payload} <- settings_fuzz do
        _ = render_hook(lv_settings, event, payload)
        assert Process.alive?(lv_settings.pid)
      end

      {:ok, lv_reg, _html} = live(build_conn(), ~p"/register")

      reg_fuzz = [
        {"validate", %{"user" => "bad"}},
        {"validate", %{"user" => %{"username" => <<0xFF, 0xFE>>}}},
        {"validate", %{"user" => %{}, "invite_code" => 123}},
        {"save", %{"user" => "bad"}},
        {"save", %{"user" => %{"username" => <<0xFF, 0xFE>>}}},
        {"save",
         %{"user" => %{"username" => "okname", "password" => "short"}, "invite_code" => <<0xFF>>}},
        {"unknown_t5_event", %{}}
      ]

      for {event, payload} <- reg_fuzz do
        _ = render_hook(lv_reg, event, payload)
        assert Process.alive?(lv_reg.pid)
      end

      {:ok, lv_login, _html} = live(build_conn(), ~p"/login")
      _ = render_hook(lv_login, "unknown_t5_event", %{"x" => 1})
      assert Process.alive?(lv_login.pid)
    end
  end
end
