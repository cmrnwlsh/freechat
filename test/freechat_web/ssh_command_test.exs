defmodule FreechatWeb.SSHCommandTest do
  use ExUnit.Case, async: false

  alias FreechatWeb.SSHCommand

  describe "format/3" do
    test "omits -p when port is 22" do
      assert SSHCommand.format("alice", "freechat.fly.dev", 22) == "ssh alice@freechat.fly.dev"

      assert SSHCommand.format("<username>", "freechat.fly.dev", 22) ==
               "ssh <username>@freechat.fly.dev"
    end

    test "includes -p when port is not 22" do
      assert SSHCommand.format("alice", "localhost", 2222) == "ssh alice@localhost -p 2222"
      assert SSHCommand.format("alice", "localhost", 2202) == "ssh alice@localhost -p 2202"
    end
  end

  describe "format/1" do
    setup do
      prev = Application.get_env(:freechat, :ssh)
      on_exit(fn -> Application.put_env(:freechat, :ssh, prev) end)
      %{prev: prev}
    end

    test "respects :public_port and omits -p 22", %{prev: prev} do
      Application.put_env(:freechat, :ssh, Keyword.put(prev, :public_port, 22))
      assert SSHCommand.format("alice") == "ssh alice@localhost"

      Application.put_env(:freechat, :ssh, Keyword.put(prev, :public_port, 2202))
      assert SSHCommand.format("alice") == "ssh alice@localhost -p 2202"
    end

    test "falls back to :port when :public_port is nil", %{prev: prev} do
      updated =
        prev
        |> Keyword.put(:public_port, nil)
        |> Keyword.put(:port, 22)

      Application.put_env(:freechat, :ssh, updated)
      assert SSHCommand.format("alice") == "ssh alice@localhost"

      Application.put_env(:freechat, :ssh, Keyword.put(updated, :port, 2223))
      assert SSHCommand.format("alice") == "ssh alice@localhost -p 2223"
    end
  end
end
