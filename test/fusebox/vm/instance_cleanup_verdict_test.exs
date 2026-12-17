defmodule Fusebox.VM.InstanceCleanupVerdictTest do
  @moduledoc """
  B-726 — an un-adoptable VM must not be destroyed.

  On 2026-07-24 a fusebox restart could not find chat-service's Firecracker API
  socket. The instance process stopped with `{:adopt_failed, :socket_not_found}`,
  fell into `terminate/2`'s catch-all, and stopped the systemd scope,
  `zfs destroy`d the instance dataset and deleted the tap — of a running,
  healthy, traffic-serving VM, which then sat dead for 44h with systemd still
  reporting its launcher unit `active`.

  Two things were wrong and both are asserted here:

    * adoption failure was treated as a reason to destroy;
    * destruction never consulted whether the VM was actually running, even
      though the kernel-truth scan that surfaced the VM two seconds earlier
      said it was.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM.Instance

  describe "cleanup_verdict/2 — the B-726 rule" do
    test "adoption failure NEVER destroys, even when the kernel says it is gone" do
      # The exact reason from the incident.
      assert Instance.cleanup_verdict({:adopt_failed, :socket_not_found}, false) == :leave_alone
      assert Instance.cleanup_verdict({:adopt_failed, :socket_not_found}, true) == :leave_alone

      # The sibling adoption failure from the same code path.
      assert Instance.cleanup_verdict({:adopt_failed, :scope_not_active}, false) == :leave_alone
      assert Instance.cleanup_verdict({:adopt_failed, :scope_not_active}, true) == :leave_alone
    end

    test "a running VM is never destroyed, whatever the exit reason" do
      # This is the load-bearing half: the process may be dying for any reason,
      # but if /proc still shows the firecracker process, the VM is fine and
      # tearing it down converts a bookkeeping problem into service loss.
      for reason <- [:some_crash, {:error, :boom}, :killed, {:shutdown, :whatever}] do
        assert Instance.cleanup_verdict(reason, true) == :leave_alone,
               "#{inspect(reason)} must not destroy a VM the kernel says is running"
      end
    end

    test "destroys only with positive evidence: abnormal exit AND kernel says gone" do
      assert Instance.cleanup_verdict(:some_crash, false) == :destroy
      assert Instance.cleanup_verdict({:error, :boom}, false) == :destroy
    end

    test "the incident's exact combination would no longer destroy" do
      # chat-service/host5, 2026-07-24 21:24:06 — adoption failed on a missing API
      # socket while the VM was very much alive (the HeartbeatPump kernel-only
      # scan had listed it two seconds earlier).
      assert Instance.cleanup_verdict({:adopt_failed, :socket_not_found}, true) == :leave_alone
    end
  end
end
