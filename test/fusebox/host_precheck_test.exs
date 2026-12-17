defmodule Fusebox.HostPrecheckTest do
  use ExUnit.Case, async: false

  alias Fusebox.HostPrecheck

  setup do
    on_exit(fn -> Application.delete_env(:fusebox, HostPrecheck) end)
  end

  defp stub(result) do
    test_pid = self()

    Application.put_env(:fusebox, HostPrecheck,
      cmd: fn program, args ->
        send(test_pid, {:cmd, [program | args]})
        result
      end
    )
  end

  test "runs exactly the sudoers-granted argv and passes on exit 0" do
    stub({"", 0})
    assert {:ok, %{file: "/etc/nftables.conf"}} = HostPrecheck.nftables()
    assert_received {:cmd, ["sudo", "-n", "/usr/sbin/nft", "-c", "-f", "/etc/nftables.conf"]}
  end

  test "a ruleset that would not load is an error carrying nft's output" do
    stub({"/etc/nftables.conf:12:3-9: Error: No such file or directory", 1})
    assert {:error, {:nft_check_failed, 1, msg}} = HostPrecheck.nftables()
    assert msg =~ "Error"
  end
end
