defmodule Fusebox.BackendRepointer do
  @moduledoc """
  B-087 (Phase 1, safe additive self-heal): repoint a tenant HAProxy backend's
  stale server addresses to live kernel-truth IPs via the **Runtime API only** —
  no snippet write, no reload.

  ## Why

  During a cross-host rolling swap, each host's `be_<slug>` learns the PEER
  host's new VM IP only through the slow chain `peer VM boots → in-VM heartbeat →
  OpsCenter ReplicaState.observed_ip → HAProxyDeriver → register_service RPC →
  this host`. The peer reaps its old VM before that chain repoints this host's
  peer slot, so the edge 503s for requests it load-balances to the peer while the
  app is healthy (the `HaproxyBackendStale` class — api.myapp.com 2026-07-11,
  forge.example.com 2026-07-10). `66d2615` closed the port-0 *amplifier*; this closes
  the reaped-IP *window* itself.

  `be_ops_center` avoids the window by having fusebox author it from cluster
  ground truth (`register_ops_center_cluster/0`). Doing the same for tenant
  backends as a second *file* writer is unsafe: the deriver and fusebox disagree
  during exactly this window (fresh kernel truth vs stale `observed_ip`), so they
  would fight over the snippet → reload storm. Instead this module leaves the
  snippet **files** to the deriver and only live-patches the running backend's
  server ADDRESS via the Runtime API — the automated form of the 2026-06-09
  `set server <b>/<s> addr` manual recovery. No file, no reload, no flip-flop.

  ## What it does

  Each tick (and on a swap nudge) it builds, from local + peer `KernelTruth.scan`,
  the set of currently-running **web** (default-placement) VM IPs per project,
  keyed by fc-bridge host. For every loaded server slot in `be_<slug>` whose
  address is NOT a currently-running web IP on that slot's host, it
  `set server addr`s the slot to the live IP. HAProxy's own health check still
  gates traffic, so repointing at a still-booting new VM is safe (and strictly
  better than pointing at a reaped, dead IP).

  ## Bounds & interaction with the deriver

  A repoint is a runtime-only change; an unrelated HAProxy *reload* (the deriver
  writing some other project's file) reloads every backend from disk and can
  revert the repoint to the file's (still-stale) address. The next tick
  re-applies it, so drift is bounded by the tick interval; the swap nudge applies
  it instantly on the peer. The durable single-writer end-state (fusebox authors
  the file, deriver stands down per slug) is Phase 2 — deliberately deferred.

  ## Safety

  Gated by `Application.get_env(:fusebox, :backend_repoint_enabled, false)` —
  OFF by default, so this ships dark and is enabled per observation. `ops_center`
  is excluded (its own pump owns `be_ops_center`). Crash-safe per tick.
  """

  use GenServer

  require Logger

  alias Fusebox.{HAProxyRuntime, HeartbeatPump, KernelTruth}

  @default_interval_ms :timer.seconds(15)

  # ---- lifecycle ----

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @default_interval_ms)
    schedule(interval)
    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_info(:tick, %{interval: interval} = state) do
    tick_safe()
    schedule(interval)
    {:noreply, state}
  end

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  # ---- public API ----

  @doc """
  This host's currently-running web (default-placement) VM IPs as
  `%{slug => [ip]}`. The **RPC target** each host answers from its OWN kernel
  truth + env files, so placement resolution never crosses a host boundary.
  Excludes `ops_center` (owned by its dedicated pump). Never raises.
  """
  @spec local_web_ips() :: %{optional(String.t()) => [String.t()]}
  def local_web_ips do
    KernelTruth.scan()
    |> Enum.map(&Map.put(&1, :start_ticks, start_ticks(Map.get(&1, :pid))))
    |> web_ips_newest_first()
  rescue
    _ -> %{}
  catch
    _, _ -> %{}
  end

  @doc false
  # Pure (public for testing): `%{slug => [ip]}` for the default-placement web
  # VMs among `vms`, each list NEWEST VM FIRST by `:start_ticks` (B-3511).
  #
  # The order is load-bearing. During a same-host swap the old and new web VM
  # share one HAProxy label (`s<N>`), and `Fusebox.HAProxy` keeps one per host:
  # the first that passes /health in THIS order. When both were healthy the
  # old one used to win (it came first in sorted order), every re-author, while
  # the reaper waited for the new one to take over: a deadlock that left half
  # of myapp.com on the old release (2026-12-08). Start ticks are per host,
  # and each host answers for its own VMs (the peer is asked over RPC), so both
  # edges see the same order. A VM with no readable start time sorts last.
  @spec web_ips_newest_first([map()]) :: %{String.t() => [String.t()]}
  def web_ips_newest_first(vms) do
    vms
    |> Enum.flat_map(fn vm ->
      ip = Map.get(vm, :ip)

      case {ip, HeartbeatPump.slug_and_placement_from_vm_name(Map.get(vm, :name, ""))} do
        {ip, {slug, "default"}} when is_binary(ip) and ip != "" and slug != "ops_center" ->
          [{slug, ip, Map.get(vm, :start_ticks)}]

        _ ->
          []
      end
    end)
    |> Enum.group_by(fn {slug, _, _} -> slug end, fn {_, ip, ticks} -> {ip, ticks} end)
    |> Map.new(fn {slug, ip_ticks} -> {slug, newest_first(ip_ticks)} end)
  end

  @doc """
  This host's running VM IPs for ONE slug (any placement's VM whose name maps to
  `slug`), newest VM first by process start time. The RPC target peers call to
  get this host's order, so `Fusebox.HAProxy` can pick one VM per host the same
  way on both edges (B-3511, generalised from tenant backends to be_ops_center).
  Never raises.
  """
  @spec local_ips_newest_first(String.t()) :: [String.t()]
  def local_ips_newest_first(slug) when is_binary(slug) do
    KernelTruth.scan()
    |> Enum.map(&Map.put(&1, :start_ticks, start_ticks(Map.get(&1, :pid))))
    |> slug_ips_newest_first(slug)
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc false
  # Pure (public for testing): the IPs of `vms` whose name maps to `slug`,
  # newest first by `:start_ticks` (missing sorts last; ties by IP).
  @spec slug_ips_newest_first([map()], String.t()) :: [String.t()]
  def slug_ips_newest_first(vms, slug) do
    vms
    |> Enum.filter(fn vm -> HeartbeatPump.slug_from_vm_name(Map.get(vm, :name, "")) == slug end)
    |> Enum.map(&{Map.get(&1, :ip), Map.get(&1, :start_ticks)})
    |> Enum.reject(fn {ip, _} -> ip in [nil, ""] end)
    |> newest_first()
  end

  # Newest first by start ticks; a VM with no readable start time sorts last.
  defp newest_first(ip_ticks) do
    ip_ticks
    |> Enum.sort_by(fn {ip, ticks} -> {-(ticks || -1), ip} end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
  end

  # Field 22 of /proc/<pid>/stat: the process start time in clock ticks since
  # boot. Monotonic per host, so a later-started VM has a larger value. The
  # command name (field 2) is parenthesised and may contain spaces, so split
  # after its closing paren. nil when unreadable (the VM then sorts last).
  @doc false
  @spec start_ticks(term()) :: non_neg_integer() | nil
  def start_ticks(pid) when is_integer(pid) do
    with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
         [_, rest] <- String.split(stat, ") ", parts: 2),
         fields = String.split(rest, " "),
         raw when is_binary(raw) <- Enum.at(fields, 19),
         {ticks, ""} <- Integer.parse(raw) do
      ticks
    else
      _ -> nil
    end
  end

  def start_ticks(_), do: nil

  @doc """
  Repoint one project's stale backend slots to live kernel-truth IPs. Called by
  the periodic tick and by `nudge_peers/1` (RPC) on the peer host after a swap.
  """
  @spec repoint_slug(String.t()) :: :ok
  def repoint_slug(slug) when is_binary(slug) do
    live = Map.get(cluster_web_ips(), slug, [])
    apply_repoints(slug, live)
  end

  @doc """
  Fire-and-forget nudge to every PEER fusebox to repoint `slug` NOW (the local
  host's own slot is handled by the swap's `haproxy_converge`). No-op when the
  feature is off. Non-blocking (`:rpc.cast`) so it never gates a swap.
  """
  @spec nudge_peers(String.t()) :: :ok
  def nudge_peers(slug) when is_binary(slug) do
    if enabled?() and slug != "ops_center" do
      for node <- peer_fusebox_nodes() do
        :rpc.cast(node, __MODULE__, :repoint_slug, [slug])
      end
    end

    :ok
  end

  # ---- tick ----

  defp tick_safe do
    if enabled?() and haproxy_host?() do
      cluster = cluster_web_ips()
      Enum.each(cluster, fn {slug, live} -> apply_repoints(slug, live) end)
    end

    :ok
  rescue
    e -> Logger.warning("BackendRepointer: tick crashed #{inspect(e)}")
  catch
    kind, reason -> Logger.warning("BackendRepointer: tick threw #{kind} #{inspect(reason)}")
  end

  @doc """
  Union of this host's + every peer fusebox's running web (default-placement) VM
  IPs, `%{slug => [ip]}`. Raw kernel truth — no health gating (HAProxy's own check
  gates traffic).
  """
  @spec cluster_web_ips() :: %{optional(String.t()) => [String.t()]}
  def cluster_web_ips, do: cluster_web_ips_scan().ips

  @doc """
  Like `cluster_web_ips/0` but also reports whether the scan was COMPLETE — i.e.
  every peer fusebox answered. The desired set for the B-603 static-edge slot
  sync.

  `complete?: false` means at least one peer fusebox RPC failed, so `ips` is
  MISSING that peer's VMs. A caller that RELEASES membership (the B-603 slot sync)
  must then PRESERVE existing slots rather than treat the missing peer IPs as
  gone — otherwise a transient peer blip blanks the peer's healthy backend on
  this edge (`plan_slots`' never-drop-last-UP guard only saves the LAST up slot,
  so in a healthy 2-host cluster the still-UP local slot leaves the peer slot
  free to be wrongly released). The legacy file path preserves peer entries the
  same way; this is the static-slot equivalent.
  """
  @spec cluster_web_ips_scan() :: %{
          ips: %{optional(String.t()) => [String.t()]},
          complete?: boolean()
        }
  def cluster_web_ips_scan do
    {peer, complete?} = peer_web_ips_scan()
    %{ips: merge_ip_maps(local_web_ips(), peer), complete?: complete?}
  end

  defp peer_web_ips_scan do
    peer_fusebox_nodes()
    |> Enum.reduce({%{}, true}, fn node, {acc, ok?} ->
      case :rpc.call(node, __MODULE__, :local_web_ips, [], 5_000) do
        m when is_map(m) -> {merge_ip_maps(acc, m), ok?}
        _ -> {acc, false}
      end
    end)
  end

  defp merge_ip_maps(a, b) do
    Map.merge(a, b, fn _slug, l, r -> Enum.uniq(l ++ r) end)
  end

  defp peer_fusebox_nodes do
    Node.list()
    |> Enum.filter(&(&1 |> Atom.to_string() |> String.starts_with?("fusebox@")))
  end

  # ---- repoint ----

  defp apply_repoints(_slug, []), do: :ok

  defp apply_repoints(slug, live_ips) do
    backend = "be_#{slug}"

    case HAProxyRuntime.list_servers(backend) do
      {:ok, servers} ->
        servers
        |> plan_repoints(live_ips)
        |> Enum.each(fn {name, from, to, port} ->
          case HAProxyRuntime.set_server_address(backend, name, to, port) do
            :ok ->
              Logger.info(
                "BackendRepointer: repointed #{backend}/#{name} #{from} -> #{to} (kernel truth)"
              )

            {:error, reason} ->
              Logger.warning(
                "BackendRepointer: repoint #{backend}/#{name} failed: #{inspect(reason)}"
              )
          end
        end)

        :ok

      _ ->
        :ok
    end
  end

  @doc false
  # Pure: given the loaded server slots and the live web IPs for a project, return
  # the repoint actions `[{server_name, current_addr, target_ip, port}]`.
  #
  # A slot is repointed iff it has a real port, its host (fc-bridge 3rd octet) has
  # at least one currently-running web IP, and its address is NOT already one of
  # them (i.e. it points at a reaped/dead IP). Slots with a transient/zero port
  # (mid-reconfigure `-`) are left alone. Deterministic: the target is the
  # lowest-sorted live IP on that host, so both edges converge identically.
  @spec plan_repoints([map()], [String.t()]) ::
          [{String.t(), String.t(), String.t(), pos_integer()}]
  def plan_repoints(servers, live_ips) do
    Enum.flat_map(servers, fn
      %{name: name, addr: addr, port: port}
      when is_binary(addr) and is_integer(port) and port > 0 ->
        octet = fc_octet(addr)
        host_live = live_ips |> Enum.filter(&(fc_octet(&1) == octet)) |> Enum.sort()

        cond do
          octet == nil -> []
          host_live == [] -> []
          addr in host_live -> []
          true -> [{name, addr, List.first(host_live), port}]
        end

      _ ->
        []
    end)
  end

  @doc false
  # fc-bridge address discriminator: the 3rd octet identifies the host
  # (offset + N; with the default plan 172.20.4.x = host4). nil for anything
  # that is not a fc-bridge /24 address.
  @spec fc_octet(String.t()) :: String.t() | nil
  def fc_octet(ip) when is_binary(ip) do
    {prefix, _offset} = Fusebox.Config.bridge_network()
    prefix_parts = String.split(prefix, ".")

    with parts when length(parts) == 4 <- String.split(ip, "."),
         {^prefix_parts, [third | _]} <- Enum.split(parts, length(prefix_parts)) do
      third
    else
      _ -> nil
    end
  end

  def fc_octet(_), do: nil

  defp enabled?, do: Application.get_env(:fusebox, :backend_repoint_enabled, false)

  # A host runs HAProxy iff /etc/haproxy exists (build_hosts have none). B-264.
  defp haproxy_host?, do: File.dir?("/etc/haproxy")
end
