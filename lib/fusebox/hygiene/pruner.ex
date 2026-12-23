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
    {:ok, %{candidates: MapSet.new()}}
  end

  def handle_info(:prune, state) do
    candidates = do_prune(Map.get(state, :candidates, MapSet.new()))
    schedule_prune()
    {:noreply, %{state | candidates: candidates}}
  end

  defp schedule_prune do
    Process.send_after(self(), :prune, @interval_ms)
  end

  # B-5173: the VM scan and the tap scan are not atomic, and VM.Instance
  # creates a VM's tap before its VMM exists. A tick that scanned the VMs just
  # before a vm-start and the taps just after its tap-add deleted the new VM's
  # tap (seen 70 ms after creation): the VM booted with no eth0. So owners
  # include instances still configuring (VMInstanceRegistry), and a tap goes
  # only when it was unowned on two consecutive ticks.
  #
  # B-5177: a lookup that fails means "owners unknown", not "no owners". Such
  # a tick deletes nothing and keeps the candidates, so two failed lookups in
  # a row can't delete every tap, running VMs' included.
  defp do_prune(previous) do
    running = running_vm_names()
    registered = registered_vm_names()

    case lookup_error(running, registered) do
      nil ->
        {delete, candidates} = tick(running, registered, stale_taps(), previous)
        Enum.each(delete, &delete_tap/1)
        candidates

      reason ->
        Logger.warning("Hygiene.Pruner: skipping this tick, VM lookup failed: #{inspect(reason)}")
        :telemetry.execute([:fusebox, :pruner, :skipped], %{count: 1}, %{reason: reason})
        previous
    end
  end

  @doc false
  # `{taps to delete now, candidates}` from the two owner lookups
  # (`{:ok, names}` or `{:error, reason}`). A failed lookup deletes nothing and
  # carries the previous candidates over unchanged.
  @spec tick(
          {:ok, [String.t()]} | {:error, term()},
          {:ok, [String.t()]} | {:error, term()},
          [String.t()],
          MapSet.t(String.t())
        ) :: {[String.t()], MapSet.t(String.t())}
  def tick({:ok, running}, {:ok, registered}, taps, previous),
    do: plan(owners(running, registered), taps, previous)

  def tick(_running, _registered, _taps, previous), do: {[], previous}

  defp lookup_error({:ok, _}, {:ok, _}), do: nil
  defp lookup_error({:error, reason}, _), do: {:kernel_scan, reason}
  defp lookup_error(_, {:error, reason}), do: {:instance_registry, reason}

  @doc false
  # Pure core: `{taps to delete now, taps unowned this tick}`.
  @spec plan(MapSet.t(String.t()), [String.t()], MapSet.t(String.t())) ::
          {[String.t()], MapSet.t(String.t())}
  def plan(owners, taps, previous) do
    unowned = Enum.reject(taps, &tap_belongs_to_vm?(&1, owners))
    delete = Enum.filter(unowned, &MapSet.member?(previous, &1))
    {delete, MapSet.new(unowned -- delete)}
  end

  @doc false
  def owners(running, registered), do: MapSet.new(Enum.concat(running, registered))

  defp running_vm_names do
    with {:ok, entries} <- Fusebox.KernelTruth.scan_checked() do
      {:ok, Enum.map(entries, & &1.name)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp registered_vm_names do
    {:ok, Registry.select(Fusebox.VMInstanceRegistry, [{{:"$1", :_, :_}, [], [:"$1"]}])}
  rescue
    e -> {:error, Exception.message(e)}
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
      tap == tap_name(vm_name) or tap == cluster_tap_name(vm_name)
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

  @doc false
  # Same logic as Fusebox.VM.Instance.tap_name/1
  def tap_name(vm_name) do
    candidate = "tap-#{vm_name}"

    if byte_size(candidate) <= 15 do
      candidate
    else
      hash = vm_name |> :erlang.phash2() |> Integer.to_string(36) |> String.slice(0, 6)
      prefix = String.slice(vm_name, 0, 4)
      "t-#{prefix}-#{hash}"
    end
  end

  @doc false
  # Same logic as Fusebox.VM.Instance.cluster_tap_name/1
  def cluster_tap_name(vm_name) do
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
