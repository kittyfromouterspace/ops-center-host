defmodule Fusebox.Hygiene.Pruner do
  @moduledoc """
  Periodic cleanup of stale tap interfaces.

  VMs that die without proper cleanup (kill -9, kernel panic, BEAM crash
  during stop_vm) leave behind tap devices that clutter `ip link` output,
  pollute ARP tables, and waste kernel resources. This GenServer scans
  every `@interval_ms` for tap devices with no matching running VM and
  deletes them.

  Added as part of the network migration to the perfect-world stack
  (docs/network-perfect-world.md).
  """

  use GenServer

  require Logger

  @interval_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def init(_opts) do
    schedule_prune()
    {:ok, %{}}
  end

  def handle_info(:prune, state) do
    do_prune()
    schedule_prune()
    {:noreply, state}
  end

  defp schedule_prune do
    Process.send_after(self(), :prune, @interval_ms)
  end

  defp do_prune do
    running = running_vm_names()

    stale_taps()
    |> Enum.reject(fn tap -> tap_belongs_to_vm?(tap, running) end)
    |> Enum.each(&delete_tap/1)
  end

  defp running_vm_names do
    Fusebox.KernelTruth.scan()
    |> Enum.map(& &1.name)
    |> MapSet.new()
  rescue
    _ -> MapSet.new()
  end

  defp stale_taps do
    case System.cmd("ip", ["link", "show"]) do
      {output, 0} ->
        output
        |> String.split("\n")
        |> Enum.filter(&String.match?(&1, ~r/^\d+:\s+t-/))
        |> Enum.map(fn line ->
          Regex.run(~r/^\d+:\s+([^:@]+)/, line)
          |> case do
            [_, name] -> String.trim(name)
            _ -> nil
          end
        end)
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  # A tap belongs to a running VM if the VM name appears in the tap name.
  # TAP naming convention: tap-<vm_name> or t-<prefix>-<hash> for long names.
  defp tap_belongs_to_vm?(tap, running) do
    Enum.any?(running, fn vm_name ->
      tap == tap_name(vm_name) or tap == short_tap_name(vm_name)
    end)
  end

  defp delete_tap(tap) do
    Logger.info("Hygiene.Pruner: deleting stale tap #{tap}")

    case Fusebox.Priv.cmd("tap-del", [tap]) do
      {_, 0} ->
        :ok

      {output, code} ->
        Logger.warning("Hygiene.Pruner: failed to delete #{tap}: #{code} #{output}")
    end
  end

  # Same logic as Fusebox.VM.Instance.tap_name/1
  defp tap_name(vm_name) do
    candidate = "tap-#{vm_name}"

    if byte_size(candidate) <= 15 do
      candidate
    else
      hash = vm_name |> :erlang.phash2() |> Integer.to_string(36) |> String.slice(0, 6)
      prefix = String.slice(vm_name, 0, 4)
      "t-#{prefix}-#{hash}"
    end
  end

  # Same logic as Fusebox.VM.Instance.cluster_tap_name/1
  defp short_tap_name(vm_name) do
    candidate = "cl-#{vm_name}"

    if byte_size(candidate) <= 15 do
      candidate
    else
      hash = vm_name |> :erlang.phash2() |> Integer.to_string(36) |> String.slice(0, 6)
      prefix = String.slice(vm_name, 0, 4)
      "c-#{prefix}-#{hash}"
    end
  end
end
