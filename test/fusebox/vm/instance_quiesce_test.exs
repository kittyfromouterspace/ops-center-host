defmodule Fusebox.VM.InstanceQuiesceTest do
  @moduledoc """
  2026-10-04: the B-700 graceful guest stop resolved the VM by name from
  inside the Instance's own stop call (a GenServer.call to self), so it never
  ran. It must go straight to the IP the Instance already holds.
  """
  use ExUnit.Case, async: false

  alias Fusebox.VM.Instance

  test "the quiesce script goes to the instance's own IP, without a registry lookup" do
    test_pid = self()

    ssh = fn ip, cmd, opts ->
      send(test_pid, {:ssh, ip, cmd, opts})
      {:ok, %{exit_code: 0, stdout: "", stderr: ""}}
    end

    assert {:ok, %{exit_code: 0}} =
             Instance.quiesce_exec(%{name: "no-such-vm-in-any-registry", ip: "192.0.2.7"}, ssh)

    assert_receive {:ssh, "192.0.2.7", cmd, opts}
    assert cmd =~ "pkill -9 -x heart"
    assert cmd =~ "stop"
    assert cmd =~ "poweroff"
    assert opts[:timeout] > 0
  end

  test "no IP: no SSH attempt, a plain error (falls through to the hard stop)" do
    ssh = fn _, _, _ -> flunk("must not SSH without an IP") end

    assert {:error, :no_ip} = Instance.quiesce_exec(%{name: "vm", ip: nil}, ssh)
  end

  test "the quiesce authenticates with THIS VM's per-VM key dir (B-2848 follow-up, B-3321)" do
    test_pid = self()

    ssh = fn _ip, _cmd, opts ->
      send(test_pid, {:ssh, opts})
      {:ok, %{exit_code: 0, stdout: "", stderr: ""}}
    end

    tmp = Path.join(System.tmp_dir!(), "fusebox_b3321_#{System.unique_integer([:positive])}")
    vm = "vm-with-own-key"
    key_dir = Path.join([tmp, vm, "ssh"])
    File.mkdir_p!(key_dir)
    File.write!(Path.join(key_dir, "id_ed25519"), "per-vm-key")

    prev = Application.get_env(:fusebox, :instance_dir)

    Application.put_env(:fusebox, :instance_dir, tmp)

    on_exit(fn ->
      if is_binary(prev),
        do: Application.put_env(:fusebox, :instance_dir, prev),
        else: Application.delete_env(:fusebox, :instance_dir)

      File.rm_rf!(tmp)
    end)

    assert {:ok, %{exit_code: 0}} = Instance.quiesce_exec(%{name: vm, ip: "192.0.2.9"}, ssh)

    assert_receive {:ssh, opts}
    # The PER-VM key dir, not the fleet exec_key fallback — this opt is what
    # keeps a graceful stop from degrading to a hard kill (B-2848/B-3321).
    assert opts[:key_user_dir] == key_dir
  end

  test "a VM without its own key still passes the key_user_dir opt (nil -> legacy fallback)" do
    test_pid = self()

    ssh = fn _ip, _cmd, opts ->
      send(test_pid, {:ssh, opts})
      {:ok, %{exit_code: 0, stdout: "", stderr: ""}}
    end

    name = "no-such-vm-in-any-registry"

    assert {:ok, %{exit_code: 0}} = Instance.quiesce_exec(%{name: name, ip: "192.0.2.8"}, ssh)

    assert_receive {:ssh, opts}
    assert opts[:key_user_dir] == Fusebox.SSH.key_user_dir(name)
  end
end
