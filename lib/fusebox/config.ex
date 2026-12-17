defmodule Fusebox.Config do
  @moduledoc """
  Runtime configuration access for Fusebox.

  Reads from Application.get_env(:fusebox, ...) which is populated
  by config/runtime.exs from environment variables.
  """

  @doc "Server role: :build_server or :compute"
  @spec role() :: :build_server | :compute
  def role, do: Application.get_env(:fusebox, :role, :compute)

  @doc "Cluster name: :ops_center or :default"
  @spec cluster() :: atom()
  def cluster, do: Application.get_env(:fusebox, :cluster, :default)

  @doc "HTTP bind IP for VM init script endpoints."
  @spec http_bind_ip() :: String.t()
  def http_bind_ip, do: Application.get_env(:fusebox, :http_bind_ip, "127.0.0.1")

  @doc """
  The VM bridge addressing scheme: host N's bridge is
  `<prefix>.(host_offset + N).0/24`. Default `{"172.20", 0}` — the same
  plan as OpsCenter.Topology
  (`FUSEBOX_BRIDGE_PREFIX`, `FUSEBOX_BRIDGE_HOST_OFFSET`).
  """
  @spec bridge_network() :: {String.t(), non_neg_integer()}
  def bridge_network do
    conf = Application.get_env(:fusebox, :bridge_network, [])
    {Keyword.get(conf, :prefix, "172.20"), Keyword.get(conf, :host_offset, 0)}
  end

  @doc "Admin SSH port on fleet hosts (replication pipe, listener scan). Default 22."
  @spec host_ssh_port() :: pos_integer()
  def host_ssh_port, do: Application.get_env(:fusebox, :host_ssh_port, 22)

  @doc "HTTP port for VM init script endpoints."
  @spec http_port() :: pos_integer()
  def http_port, do: Application.get_env(:fusebox, :http_port, 9090)

  @doc "Directory for VM instance data."
  @spec instance_dir() :: String.t()
  def instance_dir,
    do: Application.get_env(:fusebox, :instance_dir, "/var/lib/firecracker/instances")

  @doc "Directory for VM images."
  @spec image_dir() :: String.t()
  def image_dir, do: Application.get_env(:fusebox, :image_dir, "/var/lib/firecracker/images")

  @doc "Root of the firecracker store (the dataset/mount holding images, instances, golden zvols)."
  @spec firecracker_root() :: String.t()
  def firecracker_root,
    do: Application.get_env(:fusebox, :firecracker_root, "/var/lib/firecracker")

  @doc "Directory for release tarballs."
  @spec release_dir() :: String.t()
  def release_dir,
    do: Application.get_env(:fusebox, :release_dir, "/var/lib/firecracker/releases")

  @doc """
  Budget for the orderly guest app stop before a VM is destroyed (B-1004).

  `0` disables it and restores the pre-B-1004 behaviour (destroy immediately).
  Default 20 s: long enough for a healthy BEAM to run its supervision tree's
  `terminate/2` callbacks and close its DB pool, short enough that it cannot
  meaningfully lengthen a swap. The stop is fail-open, so this is a ceiling on
  the delay, not on the reap.
  """
  @spec app_stop_budget_ms() :: non_neg_integer()
  def app_stop_budget_ms, do: Application.get_env(:fusebox, :app_stop_budget_ms, 20_000)

  @doc "Directory for environment files."
  @spec env_dir() :: String.t()
  def env_dir, do: Application.get_env(:fusebox, :env_dir, "/etc/firecracker")

  @doc """
  Minimum pool `available` bytes that must REMAIN after baking a golden zvol
  (B-448). A bake that would leave less headroom first escalates golden GC and,
  if still short, is refused — a deferred deploy is strictly better than the
  colocated PostgreSQL PANICking on ENOSPC (2026-07-02 host4). Default 20 GiB.
  """
  @spec golden_headroom_floor_bytes() :: non_neg_integer()
  def golden_headroom_floor_bytes,
    do: Application.get_env(:fusebox, :golden_headroom_floor_bytes, 20 * 1024 * 1024 * 1024)

  @doc """
  B-622: pool-available floor below which the meili transport REFUSES to create a
  new `@meili-<hwm>` snapshot — failing loud instead of feeding the disk-full
  self-reinforcing wedge (2026-07-15: the transport kept snapshotting a nearly-full
  rpool → ENOSPC → VictoriaLogs down). The base-aware per-cycle GC + the B-630
  host-storage backstop reclaim; a new snapshot must wait for headroom. Reads the
  same post-reservation `available` as `pool_reservation_pressure` (B-204). Default
  15 GiB (above the 10 GiB reservation-pressure warning, well above the 3 GiB
  critical, so the transport backs off while there is still room for GC to work).
  """
  @spec meili_transport_pool_floor_bytes() :: non_neg_integer()
  def meili_transport_pool_floor_bytes,
    do: Application.get_env(:fusebox, :meili_transport_pool_floor_bytes, 15 * 1024 * 1024 * 1024)

  @doc """
  Minimum pool `available` bytes that must REMAIN on the RECEIVING host after a
  meili `zfs recv` lands (B-767). The sibling of `golden_headroom_floor_bytes/0`,
  for the other writer that can fill a serving host's pool.

  `meili_transport_pool_floor_bytes/0` guards the SENDER's pool (B-622); nothing
  guarded the receiver's, and on a `compute` host that pool also holds
  PostgreSQL's WAL. On 2026-07-28 a ~40 GiB incremental landed on a host4 whose
  post-reservation `available` was ~25 GiB: the `recv` filled rpool, PG hit
  `PANIC: could not write to WAL segment … No space left on device`, and Patroni's
  raft tick thread died — dropping host4 out of the DCS for 3 h (the leader
  never created its replication slot, so it could never resume streaming). The
  storage alerts self-resolved at 03:38; the HA loss did not.

  20 GiB, matching the golden-bake floor: both exist to keep a colocated database
  alive, so they answer the same question and should not drift apart.
  """
  @spec meili_recv_floor_bytes() :: non_neg_integer()
  def meili_recv_floor_bytes,
    do: Application.get_env(:fusebox, :meili_recv_floor_bytes, 20 * 1024 * 1024 * 1024)

  @doc """
  B-2716: which VMs start under the firecracker systemd sandbox
  (`Fusebox.Systemd.Run.sandbox_properties/1`). `:off` (default), `:all`, or
  `{:prefixes, [vm-name prefix, ...]}`. From `FUSEBOX_VM_SANDBOX`.
  """
  @spec vm_sandbox() :: :off | :all | {:prefixes, [String.t()]}
  def vm_sandbox, do: Application.get_env(:fusebox, :vm_sandbox, :off)

  @doc """
  B-2753: which SANDBOXED VMs run the VMM as the dedicated `firecracker` user
  instead of uid 0. Same value shapes as `vm_sandbox/0`, from
  `FUSEBOX_VM_SANDBOX_UID`. Requires the B-2716 sandbox for that VM — dropping
  uid without the filesystem/device lockdown would trade "host root" for
  "uid 9xx with a raw disk group", which is not the boundary this closes.
  """
  @spec vm_sandbox_uid() :: :off | :all | {:prefixes, [String.t()]}
  def vm_sandbox_uid, do: Application.get_env(:fusebox, :vm_sandbox_uid, :off)

  @doc "Allowed path prefixes for filesystem operations."
  @spec allowed_path_prefixes() :: [String.t()]
  def allowed_path_prefixes do
    Application.get_env(:fusebox, :allowed_path_prefixes, [
      "/var/lib/firecracker/",
      "/etc/firecracker/",
      "/etc/traefik/",
      "/etc/haproxy/",
      "/opt/"
    ])
  end

  @doc "Whether the pool feature is enabled (has non-empty pool sizes)."
  @spec pool_enabled?() :: boolean()
  def pool_enabled? do
    pool_config = Application.get_env(:fusebox, Fusebox.Pool, [])
    sizes = Keyword.get(pool_config, :sizes, %{})
    map_size(sizes) > 0
  end

  @doc """
  Build agent BEAM node name (`FUSEBOX_BUILD_AGENT_NODE`); `nil` when not
  configured.
  """
  @spec build_agent_node() :: atom() | nil
  def build_agent_node,
    do: Application.get_env(:fusebox, :build_agent_node)

  @doc "Scheduler configuration."
  @spec scheduler_config() :: keyword()
  def scheduler_config, do: Application.get_env(:fusebox, Fusebox.Scheduler, [])

  @doc "Pool configuration."
  @spec pool_config() :: keyword()
  def pool_config, do: Application.get_env(:fusebox, Fusebox.Pool, [])

  @doc "Path to the HAProxy Runtime API Unix socket."
  @spec haproxy_runtime_socket() :: String.t()
  def haproxy_runtime_socket,
    do: Application.get_env(:fusebox, :haproxy_runtime_socket, "/var/run/haproxy.sock")
end
