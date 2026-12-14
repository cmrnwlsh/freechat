defmodule Freechat.AccountsTest do
  use Freechat.DataCase, async: false

  alias Freechat.Accounts
  alias Freechat.Accounts.{Scope, User, UserSSHKey}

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
end
