defmodule Fusebox.KernelTruth do
  @moduledoc """
  Authoritative source of "what firecracker processes are actually running
  on this host" — by reading `/proc`, not by trusting Fusebox's in-memory
  bookkeeping.

  Background (the manifest §1.4 lesson, painfully relearned 2026-05-03):

    > "Self-reported observed state. Reality reports itself. The bare-metal
    >  Fusebox host scans its running VMs and POSTs heartbeats with the
    >  actual artifact hash..."

  Until this module landed, "scan" meant "ask `Fusebox.VMRegistry`," which
  is a Phoenix.PubSub-replicated ETS table maintained by VM lifecycle
  callbacks. When those callbacks miss an event (race during shutdown,
  systemd transient unit reset-failed, manual `kill -9`, fusebox restart
  with stale persisted state), the registry diverges from kernel reality.
  Twice on 2026-05-03 we observed `fusebox-ctl list` (which reads the
  registry) report VMs that were not in the kernel process table, AND
  vice-versa. Heartbeats reported phantom VMs as healthy, the OpsCenter
  reconciler converged on phantoms, and the actual outage was invisible.

  This module reads `/proc/*/cmdline` and matches `firecracker --id <name>`.
  That is the lowest available source of truth on Linux: if the kernel
  process table doesn't have a firecracker process with that `--id`, no
  amount of Fusebox bookkeeping can make it true.

  ## Contract

    * `scan/0` returns the *currently running* set, derived freshly each
      call. It is not cached. Cost is one `File.ls!/1` of `/proc` plus
      a `File.read/1` of each numeric subdir's `cmdline` file. On a
      busy host (~300 procs) this costs <5ms.
    * Every entry has at minimum `%{name: name, pid: pid}`. `image` and
      other metadata are *not* available from /proc — callers that need
      them should consult `Fusebox.VMRegistry` for matched names and
      treat any name in `scan/0` not in the registry as `image: nil`.
    * `divergence/0` returns `{kernel_only, registry_only, both}` so
      callers (HeartbeatPump, RegistryReconciler) can act on the gap.

  This module never raises. Failure modes:

    * `/proc` not readable: returns `[]` and logs at `:warning`.
    * A `cmdline` file disappears mid-read (process exited): silently
      skipped.
    * Garbled cmdline: skipped.
  """

  require Logger

  @firecracker_bin "firecracker"

  @typedoc "Name as parsed from `firecracker --id <name>`."
  @type vm_name :: String.t()

  @typedoc "Linux PID."
  @type pid_int :: pos_integer()

  @typedoc "One running firecracker process."
  @type entry :: %{name: vm_name(), pid: pid_int()}

  @doc """
  Scan `/proc` for running firecracker processes. Returns one entry per
  matched process, freshly derived from kernel state. Never cached.
  """
  @spec scan() :: [entry()]
  def scan do
    case scan_checked() do
      {:ok, entries} ->
        entries

      {:error, reason} ->
        Logger.warning("Fusebox.KernelTruth: cannot list /proc (#{inspect(reason)})")
        []
    end
  end

  @doc """
  Like `scan/0`, but an unreadable process table is `{:error, reason}`
  instead of `[]`. For callers that act on absence (B-5177: the tap pruner
  deletes what no VM owns), "cannot tell" must not look like "nothing runs".
  `proc_dir` is for tests.
  """
  @spec scan_checked(Path.t()) :: {:ok, [entry()]} | {:error, File.posix()}
  def scan_checked(proc_dir \\ "/proc") do
    with {:ok, entries} <- File.ls(proc_dir) do
      {:ok,
       entries
       |> Enum.filter(&numeric?/1)
       |> Enum.flat_map(&try_read_proc(proc_dir, &1))}
    end
  end

  @doc """
  Is a VM by this name running, according to the kernel?

  The canonical answer to that question, so there is exactly one (§4 invariant 1
  applied to a predicate rather than a column). Before B-1058 there were two:
  `DefaultAdapter.vm_running?/1` scanned `/proc`, while `Cleanup.vm_running?/1`
  asked the process registry — a different question ("is an Instance process
  tracking this name?") that reads identically at the call site. They disagreed
  for a day about six live VMs, and the disagreement was resolved in favour of
  `zfs destroy` and `File.rm_rf`.

  Anything deciding whether a VM exists calls THIS. A cache may enrich that
  answer; it may not replace it.
  """
  @spec running?(vm_name()) :: boolean()
  def running?(name) when is_binary(name), do: Enum.any?(scan(), &(&1.name == name))

  @doc """
  Compare kernel truth to registry truth. Returns `{kernel_only,
  registry_only, both}` as MapSets of VM names. Useful for the
  RegistryReconciler and for surfacing divergence on dashboards.

  `registry_names` is the caller's snapshot — pass `Fusebox.VMRegistry.list_on_node(node()) |> Enum.map(& &1.name)`
  or any equivalent list. Decoupled from the registry to keep this
  module testable without spinning one up.
  """
  @spec divergence([String.t()]) :: %{
          kernel_only: MapSet.t(),
          registry_only: MapSet.t(),
          both: MapSet.t()
        }
  def divergence(registry_names) when is_list(registry_names) do
    kernel = scan() |> Enum.map(& &1.name) |> MapSet.new()
    registry = MapSet.new(registry_names)

    %{
      kernel_only: MapSet.difference(kernel, registry),
      registry_only: MapSet.difference(registry, kernel),
      both: MapSet.intersection(kernel, registry)
    }
  end

  # --- Internals ---

  defp numeric?(name), do: String.match?(name, ~r/^\d+$/)

  defp try_read_proc(proc_dir, pid_str) do
    path = Path.join([proc_dir, pid_str, "cmdline"])

    case File.read(path) do
      {:ok, raw} ->
        raw
        |> parse_firecracker_cmdline(String.to_integer(pid_str))
        |> Enum.map(&enrich_from_recovery/1)

      {:error, _} ->
        # Process disappeared between ls and read — entirely normal,
        # skip silently.
        []
    end
  end

  # `/var/lib/firecracker/instances/<name>/recovery.json` is written by
  # `Fusebox.VM.start/2` at boot and survives Fusebox restarts. It carries
  # the image path, ip, cluster_ip, etc. Reading it gives us the artifact
  # hash without going through the in-memory registry — important when
  # KernelTruth is consulted *because* the registry is suspect.
  #
  # Falls back gracefully: if the file is missing, garbled, or the dir
  # doesn't exist, the entry just doesn't get the extra metadata. The
  # caller (HeartbeatPump) will then report observed_version=nil, which
  # the OpsCenter heartbeat controller treats as "leave alone, don't
  # clobber" per manifest §3.3.
  defp enrich_from_recovery(%{name: name} = entry) do
    path = Path.join(["/var/lib/firecracker/instances", name, "recovery.json"])

    case File.read(path) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{} = recovery} ->
            entry
            |> maybe_put(:image, recovery["image"])
            |> maybe_put(:ip, recovery["ip"])
            |> maybe_put(:cluster_ip, recovery["cluster_ip"])

          _ ->
            entry
        end

      {:error, _} ->
        entry
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Linux exposes /proc/PID/cmdline as NUL-separated argv. Match
  # `firecracker --id <name>`; we accept --id and --id=value forms.
  defp parse_firecracker_cmdline(raw, pid) when is_binary(raw) do
    args =
      raw
      |> :binary.split(<<0>>, [:global])
      |> Enum.reject(&(&1 == ""))

    case args do
      [bin | rest] ->
        if String.ends_with?(bin, @firecracker_bin) do
          case extract_id(rest) do
            nil -> []
            name -> [%{name: name, pid: pid}]
          end
        else
          []
        end

      _ ->
        []
    end
  end

  # `--id NAME` (two args) or `--id=NAME` (one arg).
  defp extract_id(["--id", name | _]) when is_binary(name) and name != "", do: name
  defp extract_id(["--id=" <> name | _]) when is_binary(name) and name != "", do: name
  defp extract_id([_other | rest]), do: extract_id(rest)
  defp extract_id([]), do: nil
end
