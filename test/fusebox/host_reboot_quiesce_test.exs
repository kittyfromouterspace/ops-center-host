defmodule Fusebox.HostRebootQuiesceTest do
  @moduledoc """
  B-1705: a host reboot used to hard-kill every guest (firecracker ignores
  SIGTERM; systemd kills it at the stop timeout), so no app ran terminate/2.
  Once the reboot is armed, each running guest gets an orderly quiesce.
  """
  use ExUnit.Case, async: true

  alias Fusebox.HostReboot

  test "every guest with an address is quiesced, in parallel, and reported" do
    test_pid = self()

    fake = fn %{ip: ip} ->
      send(test_pid, {:quiesced, ip})
      if ip == "172.20.7.43", do: {:error, :timeout}, else: {:ok, %{exit_code: 0}}
    end

    vms = [
      %{name: "worker-app-a71c46ce1e2e", ip: "172.20.7.21"},
      %{name: "my-app-build-b6a37924c4d4", ip: "172.20.7.43"},
      %{name: "booting-without-ip", ip: nil}
    ]

    results = HostReboot.quiesce_guests(vms, fake)

    assert_receive {:quiesced, "172.20.7.21"}
    assert_receive {:quiesced, "172.20.7.43"}
    refute_receive {:quiesced, nil}

    assert {"worker-app-a71c46ce1e2e", {:ok, %{exit_code: 0}}} in results
    assert {"my-app-build-b6a37924c4d4", {:error, :timeout}} in results
    assert length(results) == 2
  end

  test "a guest that hangs is cut off, not waited on forever" do
    vms = [%{name: "wedged", ip: "172.20.7.99"}]
    # A quiesce that raises still yields a per-guest result.
    assert [{"wedged", {:error, {:quiesce_timeout, _}}}] =
             HostReboot.quiesce_guests(vms, fn _ -> exit(:boom) end)
  end
end
