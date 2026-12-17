defmodule Fusebox.HostRebootTest do
  @moduledoc """
  B-1539 slice 4b — the reboot actuator: scheduled (never immediate), exactly
  once, with the exact argv the sudoers grant permits, and returning the boot_id
  that later proves the reboot happened.
  """
  use ExUnit.Case, async: false

  alias Fusebox.HostReboot

  setup do
    previous = Application.get_env(:fusebox, HostReboot)

    Application.put_env(:fusebox, HostReboot,
      read: fn
        "/proc/sys/kernel/random/boot_id" -> {:ok, "boot-aaa"}
        "/proc/sys/kernel/osrelease" -> {:ok, "7.0.0-31-generic"}
        "/proc/uptime" -> {:ok, "1234.5 999.0"}
      end
    )

    on_exit(fn -> Application.put_env(:fusebox, HostReboot, previous || []) end)
    :ok
  end

  defp script(list_units_out) do
    test_pid = self()

    cmd = fn program, args ->
      send(test_pid, {:cmd, program, args})

      case {program, args} do
        {"systemctl", ["list-units" | _]} -> {list_units_out, 0}
        {"sudo", _} -> {"Running timer as unit: fusebox-host-reboot.timer", 0}
      end
    end

    Application.put_env(
      :fusebox,
      HostReboot,
      Keyword.put(Application.get_env(:fusebox, HostReboot), :cmd, cmd)
    )
  end

  test "boot_facts reads the boot id, kernel and uptime" do
    assert {:ok, %{boot_id: "boot-aaa", kernel_release: "7.0.0-31-generic", uptime_s: 1234.5}} =
             HostReboot.boot_facts()
  end

  test "schedule runs EXACTLY the argv the sudoers grant permits and returns the pre-reboot boot id" do
    script("")
    assert {:ok, %{boot_id: "boot-aaa", delay_s: 60}} = HostReboot.schedule()

    assert_received {:cmd, "sudo",
                     [
                       "systemd-run",
                       "--on-active=60",
                       "--unit=fusebox-host-reboot",
                       "systemctl",
                       "reboot"
                     ]}
  end

  test "a reboot already pending is refused, never scheduled twice" do
    script("fusebox-host-reboot.timer loaded active waiting /usr/bin/systemctl reboot")
    assert {:error, :reboot_already_pending} = HostReboot.schedule()
    refute_received {:cmd, "sudo", _}
  end
end
