defmodule Fusebox.OpsCenterWatchdogTest do
  @moduledoc """
  The control-plane VM's recovery address is host configuration
  (`config :fusebox, :control_plane_vm_ip`), not derived from a host-name
  convention; without it (and without a recovery.json) the watchdog does not
  invent one.
  """
  use ExUnit.Case, async: false

  alias Fusebox.OpsCenterWatchdog

  setup do
    prev = Application.get_env(:fusebox, :control_plane_vm_ip)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:fusebox, :control_plane_vm_ip, prev),
        else: Application.delete_env(:fusebox, :control_plane_vm_ip)
    end)
  end

  test "uses the configured address" do
    Application.put_env(:fusebox, :control_plane_vm_ip, "10.0.1.12")
    assert OpsCenterWatchdog.compute_vm_ip("any-host") == "10.0.1.12"
  end

  test "returns nil when not configured" do
    Application.delete_env(:fusebox, :control_plane_vm_ip)
    assert OpsCenterWatchdog.compute_vm_ip("any-host") == nil
  end
end
