defmodule Freechat.DBTest do
  use ExUnit.Case, async: false

  alias Freechat.DB

  defmodule SampleQueries do
    @moduledoc false
    def ping(val), do: {:local_pong, val, node()}
  end

  setup do
    original = Application.get_env(:freechat, DB)

    on_exit(fn ->
      if original do
        Application.put_env(:freechat, DB, original)
      else
        Application.delete_env(:freechat, DB)
      end
    end)

    :ok
  end

  describe "local_repo?/0 and writable_local_repo?/0" do
    test "reports expected repo ownership across cluster modes" do
      Application.put_env(:freechat, DB, mode: :single, role: :primary)
      assert DB.local_repo?()
      assert DB.writable_local_repo?()

      Application.put_env(:freechat, DB, mode: :rpc, role: :primary)
      assert DB.local_repo?()
      assert DB.writable_local_repo?()

      Application.put_env(:freechat, DB, mode: :rpc, role: :worker, primary_node: :primary@host)
      refute DB.local_repo?()
      refute DB.writable_local_repo?()
    end
  end

  describe "read/3 and write/3 routing" do
    test "runs locally in :single mode" do
      Application.put_env(:freechat, DB, mode: :single, role: :primary)
      assert {:local_pong, :ok, _node} = DB.read(SampleQueries, :ping, [:ok])
      assert {:local_pong, :write_ok, _node} = DB.write(SampleQueries, :ping, [:write_ok])
    end

    test "routes both reads and writes via :erpc MFA in :rpc worker mode" do
      test_pid = self()

      fake_rpc = fn target, mod, fun, args, timeout ->
        send(test_pid, {:erpc_called, target, mod, fun, args, timeout})
        {:rpc_ok, target, apply(mod, fun, args)}
      end

      Application.put_env(:freechat, DB,
        mode: :rpc,
        role: :worker,
        primary_node: :node1@localhost,
        rpc_timeout: 4_500,
        rpc_fn: fake_rpc
      )

      assert {:rpc_ok, :node1@localhost, {:local_pong, 123, _}} =
               DB.read(SampleQueries, :ping, [123])

      assert_received {:erpc_called, :node1@localhost, SampleQueries, :ping, [123], 4_500}

      assert {:rpc_ok, :node1@localhost, {:local_pong, 456, _}} =
               DB.write(SampleQueries, :ping, [456])

      assert_received {:erpc_called, :node1@localhost, SampleQueries, :ping, [456], 4_500}
    end

    test "returns error when :rpc worker has no primary_node configured" do
      Application.put_env(:freechat, DB, mode: :rpc, role: :worker, primary_node: nil)
      assert {:error, :primary_node_unconfigured} = DB.read(SampleQueries, :ping, [:x])
      assert {:error, :primary_node_unconfigured} = DB.write(SampleQueries, :ping, [:x])
    end

    test "resolves LiteFS .primary file for local reads vs forwarded writes" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "freechat_litefs_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      test_pid = self()

      fake_rpc = fn target, mod, fun, args, timeout ->
        send(test_pid, {:litefs_erpc, target, mod, fun, args, timeout})
        {:forwarded, target}
      end

      Application.put_env(:freechat, DB,
        mode: :litefs,
        role: :primary,
        litefs_dir: tmp_dir,
        primary_node: :fallback_primary@host,
        rpc_fn: fake_rpc
      )

      # Without .primary file, assumes current node is primary
      assert DB.writable_local_repo?()
      assert {:local_pong, :r, _} = DB.read(SampleQueries, :ping, [:r])
      assert {:local_pong, :w, _} = DB.write(SampleQueries, :ping, [:w])

      # With .primary matching another host, reads stay local and writes forward
      File.write!(Path.join(tmp_dir, ".primary"), "other-primary-host\n")
      refute DB.writable_local_repo?()
      assert {:local_pong, :local_read, _} = DB.read(SampleQueries, :ping, [:local_read])

      assert {:forwarded, :fallback_primary@host} =
               DB.write(SampleQueries, :ping, [:remote_write])

      assert_received {:litefs_erpc, :fallback_primary@host, SampleQueries, :ping,
                       [:remote_write], _}

      # With .primary matching current node string, writes execute locally
      local_str = Atom.to_string(node())
      File.write!(Path.join(tmp_dir, ".primary"), local_str)
      assert DB.writable_local_repo?()
      assert {:local_pong, :local_write, _} = DB.write(SampleQueries, :ping, [:local_write])
    end
  end
end
