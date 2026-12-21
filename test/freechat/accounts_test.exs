defmodule Freechat.AccountsTest do
  use Freechat.DataCase, async: false

  alias Freechat.Accounts
  alias Freechat.Accounts.{Scope, User, UserSSHKey}
  alias Freechat.Chat
  alias FreechatWeb.Presence
  alias Phoenix.PubSub

  defp generate_ed25519_openssh(comment \\ "alice@laptop") do
    {:ECPrivateKey, _, _priv, params, pub_bytes, _} =
      :public_key.generate_key({:namedCurve, :ed25519})

    pubkey = {{:ECPoint, pub_bytes}, params}
    raw = :ssh_file.encode([{pubkey, [{:comment, String.to_charlist(comment)}]}], :auth_keys)
    {pubkey, String.trim(to_string(raw))}
  end

  defp generate_rsa_openssh(comment \\ "alice@workstation") do
    private_key = :public_key.generate_key({:rsa, 2048, 65_537})

    {:RSAPrivateKey, _, modulus, public_exp, _, _, _, _, _, _, _} = private_key
    pubkey = {:RSAPublicKey, modulus, public_exp}
    raw = :ssh_file.encode([{pubkey, [{:comment, String.to_charlist(comment)}]}], :auth_keys)
    {pubkey, String.trim(to_string(raw))}
  end

  describe "user registration and authentication" do
    test "registers user with normalized lowercase username and hashes password" do
      assert {:ok, %User{} = user} =
               Accounts.register_user(%{
                 username: "  Alice_01 ",
                 display_name: "Alice Lovelace",
                 password: "supersecretpassword"
               })

      assert user.username == "alice_01"
      assert user.display_name == "Alice Lovelace"
      assert is_binary(user.hashed_password)
      assert is_nil(user.password)

      assert %User{id: id} =
               Accounts.get_user_by_username_and_password("ALICE_01", "supersecretpassword")

      assert id == user.id
      assert is_nil(Accounts.get_user_by_username_and_password("alice_01", "wrongpassword"))
      assert is_nil(Accounts.get_user_by_username_and_password("nobody", "supersecretpassword"))
    end

    test "rejects invalid usernames and duplicate usernames" do
      assert {:error, changeset} =
               Accounts.register_user(%{username: "-bad", password: "supersecretpassword"})

      assert errors_on(changeset).username != []

      {:ok, _} = Accounts.register_user(%{username: "bob", password: "supersecretpassword"})

      assert {:error, dup_changeset} =
               Accounts.register_user(%{username: "BOB", password: "anotherpassword"})

      assert "has already been taken" in errors_on(dup_changeset).username
    end

    test "updates user password and revokes existing session tokens" do
      {:ok, user} = Accounts.register_user(%{username: "carol", password: "oldpassword123"})
      token = Accounts.generate_user_session_token(user)
      assert %User{id: _} = Accounts.get_user_by_session_token(token)

      assert {:error, _} =
               Accounts.update_user_password(user, "wrongcurrent", %{password: "newpassword123"})

      assert %User{} = Accounts.get_user_by_session_token(token)

      assert {:ok, updated} =
               Accounts.update_user_password(user, "oldpassword123", %{password: "newpassword123"})

      assert is_nil(Accounts.get_user_by_session_token(token))
      assert %User{} = Accounts.get_user_by_username_and_password("carol", "newpassword123")
      assert updated.id == user.id
    end
  end

  describe "OTP 28 SSH key management and authentication" do
    test "adds ed25519 and rsa keys, rejects invalid/duplicate keys, and authenticates incoming keys" do
      {:ok, alice} = Accounts.register_user(%{username: "alice", password: "supersecretpassword"})
      {:ok, bob} = Accounts.register_user(%{username: "bob", password: "supersecretpassword"})
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {ed_pub, ed_raw} = generate_ed25519_openssh()
      {rsa_pub, rsa_raw} = generate_rsa_openssh()

      assert {:ok, %UserSSHKey{} = ed_key} =
               Accounts.create_user_ssh_key(alice_scope, %{title: "Laptop", public_key: ed_raw})

      assert String.starts_with?(ed_key.fingerprint, "SHA256:")
      assert is_nil(ed_key.last_used_at)

      assert {:ok, %UserSSHKey{} = rsa_key} =
               Accounts.create_user_ssh_key(alice_scope, %{
                 title: "Workstation",
                 public_key: rsa_raw
               })

      assert String.starts_with?(rsa_key.fingerprint, "SHA256:")

      # Duplicate fingerprint rejected even for another user
      assert {:error, dup_cs} =
               Accounts.create_user_ssh_key(bob_scope, %{title: "Stolen", public_key: ed_raw})

      assert errors_on(dup_cs).fingerprint != []

      # Invalid and multi-key strings rejected
      assert {:error, bad_cs} =
               Accounts.create_user_ssh_key(alice_scope, %{
                 title: "Broken",
                 public_key: "ssh-ed25519 NOT_VALID_BASE64"
               })

      assert errors_on(bad_cs).public_key != []

      assert {:error, multi_cs} =
               Accounts.create_user_ssh_key(alice_scope, %{
                 title: "Multi",
                 public_key: ed_raw <> "\n" <> rsa_raw
               })

      assert errors_on(multi_cs).public_key != []

      # Authenticates Alice with both keys and updates last_used_at
      assert Accounts.authenticate_ssh_public_key("alice", ed_pub)
      assert Accounts.authenticate_ssh_public_key("ALICE", rsa_pub)
      refute Accounts.authenticate_ssh_public_key("bob", ed_pub)

      [first | _] = Accounts.list_user_ssh_keys(alice_scope)
      assert %DateTime{} = first.last_used_at

      # Scoped delete prevents Bob from deleting Alice's key
      assert {:error, :not_found} = Accounts.delete_user_ssh_key(bob_scope, ed_key.id)
      assert {:ok, _deleted} = Accounts.delete_user_ssh_key(alice_scope, ed_key.id)
      refute Accounts.authenticate_ssh_public_key("alice", ed_pub)
    end

    test "supports key-only SSH mode and auto-re-enables password auth when last key is deleted" do
      {:ok, alice} = Accounts.register_user(%{username: "alice", password: "supersecretpassword"})
      alice_scope = Scope.for_user(alice)
      assert alice.ssh_password_enabled

      assert {:error, :requires_ssh_key} =
               Accounts.update_ssh_password_enabled(alice_scope, false)

      {_ed_pub, ed_raw} = generate_ed25519_openssh()

      assert {:ok, key} =
               Accounts.create_user_ssh_key(alice_scope, %{title: "Laptop", public_key: ed_raw})

      assert {:ok, updated} = Accounts.update_ssh_password_enabled(alice_scope, false)
      refute updated.ssh_password_enabled

      assert is_nil(Accounts.authenticate_ssh_password("alice", "supersecretpassword"))
      assert %User{} = Accounts.get_user_by_username_and_password("alice", "supersecretpassword")

      assert {:ok, _} = Accounts.delete_user_ssh_key(alice_scope, key.id)
      reloaded = Accounts.get_user!(alice.id)
      assert reloaded.ssh_password_enabled
      assert %User{} = Accounts.authenticate_ssh_password("alice", "supersecretpassword")
    end
  end

  describe "profile updates, preferences, PubSub, and Presence sync" do
    test "defaults status to nil and ssh_bell_mode to :mentions on registration" do
      {:ok, user} =
        Accounts.register_user(%{username: "defaults_user", password: "supersecretpassword"})

      assert is_nil(user.status)
      assert user.ssh_bell_mode == :mentions
    end

    test "validates, sanitizes, partially updates, clears, and persists profile changes" do
      {:ok, user} =
        Accounts.register_user(%{
          username: "profile_alice",
          display_name: "Alice",
          password: "supersecretpassword"
        })

      scope = Scope.for_user(user)

      changeset = Accounts.change_user_profile(user, %{status: "  Working\nfrom\thome  "})
      assert changeset.valid?
      assert Ecto.Changeset.get_change(changeset, :status) == "Working from home"

      assert {:ok, updated} =
               Accounts.update_user_profile(scope, %{
                 display_name: "  Alice\r\n\tLovelace\x07\e ",
                 status: "  In a\r\nmeeting\t\x07\u009B ",
                 ssh_bell_mode: :all
               })

      assert updated.display_name == "Alice Lovelace"
      assert updated.status == "In a meeting"
      assert updated.ssh_bell_mode == :all
      refute String.contains?(updated.status, ["\r", "\n", "\t", "\a"])
      refute String.contains?(updated.display_name, ["\r", "\n", "\t", "\a", "\e"])

      reloaded = Accounts.get_user!(user.id)
      assert reloaded.display_name == "Alice Lovelace"
      assert reloaded.status == "In a meeting"
      assert reloaded.ssh_bell_mode == :all

      # Partial update preserves display_name and ssh_bell_mode
      assert {:ok, partial} = Accounts.update_user_profile(scope, %{status: "AFK"})
      assert partial.display_name == "Alice Lovelace"
      assert partial.status == "AFK"
      assert partial.ssh_bell_mode == :all

      # String-keyed form params (as submitted by LiveView) work identically
      assert {:ok, from_strings} =
               Accounts.update_user_profile(scope, %{
                 "display_name" => "Alice Str",
                 "status" => "Pairing",
                 "ssh_bell_mode" => "off"
               })

      assert from_strings.display_name == "Alice Str"
      assert from_strings.status == "Pairing"
      assert from_strings.ssh_bell_mode == :off

      # Clearing via empty or whitespace/control-only strings sets fields to nil
      assert {:ok, cleared_empty} =
               Accounts.update_user_profile(scope, %{display_name: "", status: ""})

      assert is_nil(cleared_empty.display_name)
      assert is_nil(cleared_empty.status)

      assert {:ok, reset_again} =
               Accounts.update_user_profile(scope, %{display_name: "Temp", status: "Busy"})

      assert reset_again.display_name == "Temp"
      assert reset_again.status == "Busy"

      assert {:ok, cleared_ws} =
               Accounts.update_user_profile(scope, %{
                 display_name: "  \r\n\t ",
                 status: "  \r\n\t\x07 "
               })

      assert is_nil(cleared_ws.display_name)
      assert is_nil(cleared_ws.status)

      # Exact length bounds succeed, +1 char fails
      status_80 = String.duplicate("a", 80)
      name_40 = String.duplicate("b", 40)

      assert {:ok, maxed} =
               Accounts.update_user_profile(scope, %{display_name: name_40, status: status_80})

      assert maxed.display_name == name_40
      assert maxed.status == status_80

      assert {:error, too_long_cs} =
               Accounts.update_user_profile(scope, %{
                 display_name: String.duplicate("b", 41),
                 status: String.duplicate("a", 81)
               })

      assert errors_on(too_long_cs).display_name != []
      assert errors_on(too_long_cs).status != []

      # Rejects invalid ssh_bell_mode values
      for invalid_mode <- ["loud", nil, ""] do
        assert {:error, bad_mode_cs} =
                 Accounts.update_user_profile(scope, %{ssh_bell_mode: invalid_mode})

        assert errors_on(bad_mode_cs).ssh_bell_mode != []
      end

      # Ignores mass-assignment of sensitive fields
      assert {:ok, safe} =
               Accounts.update_user_profile(scope, %{
                 username: "hijacked",
                 ssh_password_enabled: false,
                 hashed_password: "fake",
                 status: "Safe"
               })

      assert safe.username == "profile_alice"
      assert safe.ssh_password_enabled == true
      assert safe.hashed_password == user.hashed_password
      assert safe.status == "Safe"

      # Nonexistent user returns :not_found
      missing_scope = Scope.for_user(%User{id: Ecto.UUID.generate(), username: "ghost"})
      assert {:error, :not_found} = Accounts.update_user_profile(missing_scope, %{status: "Hi"})
    end

    test "broadcasts {:user_profile_updated, user} on both profiles and user_rooms topics" do
      {:ok, user} =
        Accounts.register_user(%{username: "pubsub_alice", password: "supersecretpassword"})

      scope = Scope.for_user(user)
      parent = self()

      # Separate subscriber proves global profiles topic fires independently
      profiles_watcher =
        spawn_link(fn ->
          :ok = PubSub.subscribe(Freechat.PubSub, Accounts.profiles_topic())
          send(parent, :profiles_subscribed)

          receive do
            {:user_profile_updated, received_user} ->
              send(parent, {:from_profiles_topic, received_user})
          after
            2_000 -> :timeout
          end
        end)

      watcher_ref = Process.monitor(profiles_watcher)

      assert_receive :profiles_subscribed
      :ok = PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(user.id))

      assert {:ok, updated} =
               Accounts.update_user_profile(scope, %{
                 display_name: "PubSub Alice",
                 status: "Online"
               })

      public_updated = %{
        updated
        | hashed_password: nil,
          ssh_password_enabled: true,
          ssh_bell_mode: :off
      }

      assert_receive {:user_profile_updated, ^updated}
      assert_receive {:from_profiles_topic, ^public_updated}

      # Failed validation broadcasts nothing on either topic
      :ok = PubSub.subscribe(Freechat.PubSub, Accounts.profiles_topic())

      assert {:error, _cs} =
               Accounts.update_user_profile(scope, %{status: String.duplicate("x", 81)})

      refute_receive {:user_profile_updated, _}
      assert_receive {:DOWN, ^watcher_ref, :process, ^profiles_watcher, :normal}, 1_000
    end

    test "updates ssh_bell_mode preference, persists, broadcasts to user topic only, and rejects invalid modes" do
      {:ok, user} =
        Accounts.register_user(%{username: "bell_alice", password: "supersecretpassword"})

      scope = Scope.for_user(user)
      parent = self()

      profiles_watcher =
        spawn_link(fn ->
          :ok = PubSub.subscribe(Freechat.PubSub, Accounts.profiles_topic())
          send(parent, :watcher_ready)

          receive do
            msg -> send(parent, {:unexpected_global, msg})
          after
            300 -> send(parent, :watcher_clean)
          end
        end)

      watcher_ref = Process.monitor(profiles_watcher)

      assert_receive :watcher_ready
      :ok = PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(user.id))

      assert {:ok, off_user} = Accounts.update_ssh_bell_mode(scope, :off)
      assert off_user.ssh_bell_mode == :off
      assert Accounts.get_user!(user.id).ssh_bell_mode == :off
      assert_receive {:user_profile_updated, ^off_user}

      assert {:ok, all_user} = Accounts.update_ssh_bell_mode(scope, "all")
      assert all_user.ssh_bell_mode == :all
      assert_receive {:user_profile_updated, ^all_user}

      assert {:ok, mentions_user} = Accounts.update_ssh_bell_mode(scope, "mentions")
      assert mentions_user.ssh_bell_mode == :mentions
      assert_receive {:user_profile_updated, ^mentions_user}

      for invalid <- [:loud, "bogus", nil, "", 123] do
        assert {:error, %Ecto.Changeset{} = cs} = Accounts.update_ssh_bell_mode(scope, invalid)
        assert errors_on(cs).ssh_bell_mode != []
      end

      refute_receive {:unexpected_global, _}
      assert_receive :watcher_clean, 1_000
      assert_receive {:DOWN, ^watcher_ref, :process, ^profiles_watcher, :normal}, 1_000
    end

    test "tracks status in Presence, supports plain maps, updates live session metadata, and cleans up" do
      {:ok, alice} =
        Accounts.register_user(%{
          username: "presence_alice",
          display_name: "Alice",
          password: "supersecretpassword"
        })

      scope = Scope.for_user(alice)
      map_user_id = Ecto.UUID.generate()

      pid_web = spawn(fn -> Process.sleep(:infinity) end)
      pid_ssh = spawn(fn -> Process.sleep(:infinity) end)
      pid_map = spawn(fn -> Process.sleep(:infinity) end)
      untracked_pid = spawn(fn -> Process.sleep(:infinity) end)

      on_exit(fn ->
        Presence.untrack(pid_web, Presence.topic(), alice.id)
        Presence.untrack(pid_ssh, Presence.topic(), alice.id)
        Presence.untrack(pid_map, Presence.topic(), map_user_id)

        for pid <- [pid_web, pid_ssh, pid_map, untracked_pid] do
          if Process.alive?(pid), do: Process.exit(pid, :kill)
        end
      end)

      assert {:ok, _} = Presence.track_session(pid_web, alice, :web)
      assert {:ok, _} = Presence.track_session(pid_ssh, alice, :ssh)

      assert {:ok, _} =
               Presence.track_session(pid_map, %{id: map_user_id, username: "mapuser"}, :web)

      online = Presence.list_online_users()
      alice_entry = Enum.find(online, &(&1.user_id == alice.id))
      map_entry = Enum.find(online, &(&1.user_id == map_user_id))

      assert alice_entry.display_name == "Alice"
      assert is_nil(alice_entry.status)
      assert alice_entry.transports == [:ssh, :web]

      assert map_entry.username == "mapuser"
      assert is_nil(map_entry.display_name)
      assert is_nil(map_entry.status)

      %{metas: initial_metas} = Presence.get_by_key(Presence.topic(), alice.id)
      ssh_meta_before = Enum.find(initial_metas, &(&1.transport == :ssh))

      assert {:ok, updated_alice} =
               Accounts.update_user_profile(scope, %{
                 display_name: "Alice New",
                 status: "Deep work"
               })

      # Update only the SSH session while the Web session still holds stale metadata
      assert {:ok, _} = Presence.update_session(pid_ssh, updated_alice, :ssh)

      updated_entry =
        Presence.list_online_users()
        |> Enum.find(&(&1.user_id == alice.id))

      assert updated_entry.display_name == "Alice New"
      assert updated_entry.status == "Deep work"
      assert updated_entry.transports == [:ssh, :web]

      %{metas: after_metas} = Presence.get_by_key(Presence.topic(), alice.id)
      ssh_meta_after = Enum.find(after_metas, &(&1.transport == :ssh))
      assert ssh_meta_after.online_at == ssh_meta_before.online_at

      # Updating an untracked pid returns {:error, :nopresence} cleanly
      assert {:error, :nopresence} = Presence.update_session(untracked_pid, updated_alice, :web)
    end

    test "rejects invalid UTF-8 cleanly and sanitizes Unicode separators and Bidi controls" do
      bad_utf8 = <<"Alice", 0xFF, 0xFE>>

      assert {:error, %Ecto.Changeset{} = reg_cs} =
               Accounts.register_user(%{
                 username: "utf8_alice",
                 display_name: bad_utf8,
                 password: "supersecretpassword"
               })

      assert "must be valid UTF-8" in errors_on(reg_cs).display_name

      {:ok, user} =
        Accounts.register_user(%{
          username: "utf8_alice",
          display_name: "Alice",
          password: "supersecretpassword"
        })

      scope = Scope.for_user(user)

      bad_name_cs = Accounts.change_user_profile(user, %{display_name: bad_utf8})
      refute bad_name_cs.valid?
      assert "must be valid UTF-8" in errors_on(bad_name_cs).display_name

      bad_status_cs = Accounts.change_user_profile(user, %{status: bad_utf8})
      refute bad_status_cs.valid?
      assert "must be valid UTF-8" in errors_on(bad_status_cs).status

      assert {:error, %Ecto.Changeset{} = upd_name_cs} =
               Accounts.update_user_profile(scope, %{display_name: bad_utf8})

      assert "must be valid UTF-8" in errors_on(upd_name_cs).display_name

      assert {:error, %Ecto.Changeset{} = upd_status_cs} =
               Accounts.update_user_profile(scope, %{status: <<0xFF, 0xFE>>})

      assert "must be valid UTF-8" in errors_on(upd_status_cs).status

      assert {:ok, sanitized} =
               Accounts.update_user_profile(scope, %{
                 display_name: "Al\u202Eice\u2028Bob\u2066\u2069",
                 status: "Line1\u2028Line2\u2029\u202ELine3\u2067"
               })

      assert sanitized.display_name == "Alice Bob"
      assert sanitized.status == "Line1 Line2 Line3"

      assert {:ok, cleared} =
               Accounts.update_user_profile(scope, %{
                 display_name: "\u2028\u2029\u202E",
                 status: "\u202A\u202E\u2066\u2069"
               })

      assert is_nil(cleared.display_name)
      assert is_nil(cleared.status)
    end

    test "resolves latest Presence metadata deterministically across rapid :web and :ssh bursts" do
      {:ok, alice} =
        Accounts.register_user(%{
          username: "burst_alice",
          display_name: "Initial",
          password: "supersecretpassword"
        })

      pid_web = spawn(fn -> Process.sleep(:infinity) end)
      pid_ssh = spawn(fn -> Process.sleep(:infinity) end)

      on_exit(fn ->
        Presence.untrack(pid_web, Presence.topic(), alice.id)
        Presence.untrack(pid_ssh, Presence.topic(), alice.id)

        for pid <- [pid_web, pid_ssh] do
          if Process.alive?(pid), do: Process.exit(pid, :kill)
        end
      end)

      assert {:ok, _} = Presence.track_session(pid_web, alice, :web)
      assert {:ok, _} = Presence.track_session(pid_ssh, alice, :ssh)

      # Burst multiple rapid updates on :web, then immediately update :ssh
      for idx <- 1..5 do
        assert {:ok, _} =
                 Presence.update_session(
                   pid_web,
                   %{alice | display_name: "WebBurst#{idx}", status: "Web#{idx}"},
                   :web
                 )
      end

      assert {:ok, _} =
               Presence.update_session(
                 pid_ssh,
                 %{alice | display_name: "SshLatest", status: "FromSSH"},
                 :ssh
               )

      latest =
        Presence.list_online_users()
        |> Enum.find(&(&1.user_id == alice.id))

      assert latest.display_name == "SshLatest"
      assert latest.status == "FromSSH"

      # Alternate rapid back-to-back updates across :web and :ssh
      for round <- 1..15 do
        assert {:ok, _} =
                 Presence.update_session(
                   pid_web,
                   %{alice | display_name: "WebR#{round}", status: "W#{round}"},
                   :web
                 )

        assert {:ok, _} =
                 Presence.update_session(
                   pid_ssh,
                   %{alice | display_name: "SshR#{round}", status: "S#{round}"},
                   :ssh
                 )

        entry = Presence.list_online_users() |> Enum.find(&(&1.user_id == alice.id))
        assert entry.display_name == "SshR#{round}"
        assert entry.status == "S#{round}"
      end
    end
  end

  describe "Tier-5 security, cluster, UTF-8, and presence hardening" do
    test "guards invalid UUIDs and non-binary IDs without raising Ecto.Query.CastError (T5-W3)" do
      {:ok, alice} =
        Accounts.register_user(%{username: "t5_uuid_alice", password: "supersecretpassword"})

      scope = Scope.for_user(alice)

      for bad_id <- ["bad-uuid", "channel_16_chars", "", nil, 123, %{}] do
        assert Accounts.get_user(bad_id) == nil
        assert {:error, :not_found} = Accounts.delete_user_ssh_key(scope, bad_id)
      end
    end

    test "registration_changeset skips unsafe_validate_unique when DB mode is :rpc :worker (T5-W10b)" do
      prev_db = Application.get_env(:freechat, Freechat.DB)

      on_exit(fn ->
        if is_nil(prev_db),
          do: Application.delete_env(:freechat, Freechat.DB),
          else: Application.put_env(:freechat, Freechat.DB, prev_db)
      end)

      handler_id = {:t5_rpc_reg_spy, make_ref()}
      parent = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:freechat, :repo, :query],
          fn _ev, _meas, meta, pid -> send(pid, {:repo_query, meta.query}) end,
          parent
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Application.put_env(:freechat, Freechat.DB, mode: :rpc, role: :worker)
      refute Freechat.DB.local_repo?()

      cs =
        Accounts.change_user_registration(%User{}, %{
          username: "rpc_worker_user",
          password: "supersecretpassword"
        })

      assert cs.valid?
      refute_received {:repo_query, _}
    end

    test "register_user/1 broadcasts {:room_members_updated, room_id} for newly joined default rooms (T5-W10c)" do
      [general, random] = Chat.ensure_default_rooms!()
      :ok = PubSub.subscribe(Freechat.PubSub, Chat.room_topic(general.id))
      :ok = PubSub.subscribe(Freechat.PubSub, Chat.room_topic(random.id))

      {:ok, _user} =
        Accounts.register_user(%{username: "t5_join_bcast", password: "supersecretpassword"})

      general_id = general.id
      random_id = random.id
      assert_received {:room_members_updated, ^general_id}
      assert_received {:room_members_updated, ^random_id}
    end

    test "User.password_changeset/3 and UserSSHKey.changeset/2 reject invalid UTF-8 (T5-W13)" do
      {:ok, alice} =
        Accounts.register_user(%{username: "t5_utf8_pw", password: "supersecretpassword"})

      {_pub, valid_openssh} = generate_ed25519_openssh()

      pw_cs =
        User.password_changeset(alice, %{password: <<0xFF, 0xFE, "12345678">>},
          hash_password: false
        )

      refute pw_cs.valid?
      assert "must be valid UTF-8" in errors_on(pw_cs).password

      key_title_cs =
        UserSSHKey.changeset(%UserSSHKey{}, %{title: <<0xFF, 0xFE>>, public_key: valid_openssh})

      refute key_title_cs.valid?
      assert "must be valid UTF-8" in errors_on(key_title_cs).title

      key_pub_cs =
        UserSSHKey.changeset(%UserSSHKey{}, %{title: "Laptop", public_key: <<0xFF, 0xFE>>})

      refute key_pub_cs.valid?
      assert "must be valid UTF-8" in errors_on(key_pub_cs).public_key
    end

    test "Presence prefers newer user.updated_at over stale meta tracked later and blocks regression (T5-W14)" do
      {:ok, alice} =
        Accounts.register_user(%{
          username: "t5_pres_alice",
          display_name: "Initial",
          password: "supersecretpassword"
        })

      now = DateTime.utc_now()
      newer = %{alice | display_name: "Fresh Name", status: "Fresh Status", updated_at: now}

      older = %{
        alice
        | display_name: "Stale Name",
          status: "Old Status",
          updated_at: DateTime.add(now, -60, :second)
      }

      pid1 = spawn(fn -> Process.sleep(:infinity) end)
      pid2 = spawn(fn -> Process.sleep(:infinity) end)

      on_exit(fn ->
        Presence.untrack(pid1, Presence.topic(), alice.id)
        Presence.untrack(pid2, Presence.topic(), alice.id)

        for pid <- [pid1, pid2] do
          if Process.alive?(pid), do: Process.exit(pid, :kill)
        end
      end)

      assert {:ok, _} = Presence.track_session(pid1, newer, :web)
      assert {:ok, _} = Presence.track_session(pid2, older, :ssh)

      entry = Enum.find(Presence.list_online_users(), &(&1.user_id == alice.id))
      assert entry.display_name == "Fresh Name"
      assert entry.status == "Fresh Status"

      # Attempting to regress pid1 with an older User struct is ignored
      assert {:ok, _} = Presence.update_session(pid1, older, :web)
      entry_after = Enum.find(Presence.list_online_users(), &(&1.user_id == alice.id))
      assert entry_after.display_name == "Fresh Name"
      assert entry_after.status == "Fresh Status"
    end

    test "authenticate_ssh_password/2 rejects key-only users with constant-time dummy bcrypt work (T5-S1)" do
      {:ok, alice} =
        Accounts.register_user(%{username: "t5_keyonly", password: "supersecretpassword"})

      scope = Scope.for_user(alice)
      {_pub, valid_openssh} = generate_ed25519_openssh()
      {:ok, _key} = Accounts.create_user_ssh_key(scope, %{title: "K", public_key: valid_openssh})
      {:ok, _updated} = Accounts.update_ssh_password_enabled(scope, false)

      # Key-only user rejects both valid and invalid passwords and invalid UTF-8 cleanly
      assert Accounts.authenticate_ssh_password("t5_keyonly", "supersecretpassword") == nil
      assert Accounts.authenticate_ssh_password("t5_keyonly", "wrongpassword") == nil
      assert Accounts.authenticate_ssh_password("t5_keyonly", <<0xFF, 0xFE>>) == nil
      assert Accounts.authenticate_ssh_password(<<0xFF, 0xFE>>, "supersecretpassword") == nil

      # Dummy bcrypt runs on key-only path just like unknown-user path (not sub-100us fast-return)
      {unknown_us, nil} =
        :timer.tc(fn ->
          for _ <- 1..5, do: Accounts.authenticate_ssh_password("t5_nonexistent", "wrong")
          nil
        end)

      {key_only_us, nil} =
        :timer.tc(fn ->
          for _ <- 1..5,
              do: Accounts.authenticate_ssh_password("t5_keyonly", "supersecretpassword")

          nil
        end)

      assert key_only_us >= div(unknown_us, 4)
    end
  end
end
