# Fusebox

> BEAM-native host daemon for Firecracker VM orchestration

Fusebox replaces `fc-hostd` (a Python HTTP daemon) and `firecracker-ctl` (a bash script) with a single Elixir OTP application that runs on bare metal, joins the distributed Erlang cluster, and exposes a typed API to OpsCenter and Build Agent via standard BEAM distribution.

## Guiding Principles

1. **Native BEAM calls everywhere.** No shelling out to system binaries. File operations use Elixir's `File` module. Network operations use Erlang's `:ssh`, `:gen_tcp`, `:httpc`, or `Req`. Process management uses Erlang ports and `px`. Calling external binaries is a security risk and makes error handling unreliable.

2. **Use solid libraries.** The [`seanmor5/firecracker`](https://github.com/seanmor5/firecracker) Elixir library provides a complete, production-tested SDK for the Firecracker REST API over Unix sockets. We use it instead of wrapping our own shell script.

3. **Telemetry from day one.** Every operation emits `:telemetry` events. Logs ship to VictoriaLogs via the same logger handler pattern used in OpsCenter. Metrics export to VictoriaMetrics via the existing vmagent scrape infrastructure.

## Why

fc-hostd has accumulated structural problems that can't be fixed within its current architecture:

1. **`host/exec` is an escape hatch.** Callers construct arbitrary shell commands and send them over HTTP. The regex allowlist (`^scp\s+`, `^curl\s+`, `^cp\s+`) is broad enough to be nearly useless as a security boundary. Every new deploy step requires either adding a regex or working around the allowlist.

2. **Python's concurrency model doesn't fit.** `ThreadingHTTPServer` spawns a thread per request, but the GIL serializes CPU work. Long-running handlers (image-inject: 180s, wait-ready: 120s, file-pull: 300s) tie up threads. Concurrent deploys to the same server queue and timeout.

3. **No operation locking.** Two simultaneous deploys can race on the same image file, VM name, or release directory. There's no coordination mechanism in the Python process.

4. **Self-deploy is destructive.** Deploying fc-hostd through fc-hostd (`host/exec systemctl restart fc-hostd`) kills in-flight HTTP connections. This is a known issue with no clean fix in the current architecture.

5. **`ProtectSystem=strict` fights itself.** The systemd security hardening restricts the filesystem, but `host/exec` commands need to write outside `ReadWritePaths`. This has caused repeated production issues.

6. **HTTP serialization overhead.** Every operation round-trips through JSON encode/decode, HTTP request/response, bearer token validation. For high-frequency operations during deploys (10+ calls per server), this adds up.

7. **Build agent proxy is unnecessary complexity.** fc-hostd on host2 proxies build-agent requests over WireGuard to fc-hostd on host1, which forwards to the build VM. With BEAM distribution, the build agent can be called directly.

Fusebox solves all of these by design: typed function calls replace `host/exec`, BEAM processes handle concurrency natively, GenServer state enables operation locking, hot code upgrades eliminate restart-based deploys, and distributed Erlang replaces HTTP+proxy.

## Architecture

### Overview

Fusebox runs on every bare-metal server. Servers are grouped into **clusters** — isolated failure and security domains. Fusebox nodes within a cluster form a full Erlang mesh and coordinate VM placement, capacity tracking, and file transfers. Cross-cluster communication is restricted to deployment operations initiated by OpsCenter.

```
  OpsCenter Cluster (cookie: ops_cookie)         Tenant Cluster (cookie: tenant_cookie)
  ==========================================     ==========================================

  +------------------+     +------------------+
  | ops_center@      |     | build_agent@     |
  | 10.10.1.1        |     | 10.10.1.11       |  deploys via
  | (VM on host1)  |     | (VM on host1)  |  Node.set_cookie/2
  +--------+---------+     +--------+---------+  - - - - - - - - - - +
           |  :rpc.call             |  :rpc.call                     |
           v                        v                                v
  +------------------+     +------------------+  +------------------+     +------------------+
  | fusebox@         |     | fusebox@         |  | fusebox@         |     | fusebox@         |
  | 10.80.1.1       |<--->| 10.80.2.1       |  | 10.80.3.1       |<--->| 10.80.4.1       |
  | (host1)        |     | (host2)        |  | (tenant1)    |     | (tenant2)    |
  | ROLE=build_server|     | ROLE=compute     |  | ROLE=compute     |     | ROLE=compute     |
  +--------+---------+     +--------+---------+  +--------+---------+     +--------+---------+
           |                        |                 ^    |                    ^    |
     Firecracker lib          Firecracker lib         |  Firecracker lib       |  Firecracker lib
     (Unix socket)            (Unix socket)           |  (Unix socket)         |  (Unix socket)
                                                      |                        |
                                                 tenant@              tenant@
                                                 (local frontend,         (local frontend,
                                                  same host)              same host)
                                                 always calls             always calls
                                                 local fusebox            local fusebox
```

Each bare-metal server runs one Fusebox node. The node name uses the server's WireGuard IP, making it routable from all VMs and across the WireGuard mesh.

### Cluster Isolation & Security

The two server groups run **separate Erlang cookies**:

| Cluster | Servers | Cookie | Cluster Members | External Callers |
|---------|---------|--------|-----------------|------------------|
| `ops_center` | host1, host2 | `OPS_COOKIE` | Fusebox nodes, OpsCenter, Build Agent | — |
| `tenant` | tenant1, tenant2 | `TENANT_COOKIE` | Fusebox nodes, Tenant frontends | OpsCenter (deploy only) |

**Build Agent joins the ops_center cluster.** It gets a node name (e.g., `build_agent@10.10.1.11`), shares `OPS_COOKIE`, and calls Fusebox directly via `:rpc.call` — no HTTP proxy needed. This eliminates the fc-hostd proxy chain entirely.

**Tenant frontend is a cluster member.** Each Tenant server runs both a Fusebox node and a Tenant frontend instance. The frontend always talks to its **local** Fusebox node. That local Fusebox acts as the coordinator for placing the requested VM — it checks its own pool/capacity first, then queries peers if needed.

**Why separate cookies:** A compromised Tenant VM must not be able to reach OpsCenter infrastructure. With separate cookies, even if an attacker gains shell access inside a Tenant user VM and discovers the Tenant cluster cookie, they cannot connect to OpsCenter's Fusebox nodes or any OpsCenter service.

**OpsCenter cross-cluster access:** OpsCenter is the control plane for both clusters. When deploying to Tenant servers, OpsCenter uses `Node.set_cookie(target_node, tenant_cookie)` before connecting. OpsCenter knows both cookies via its environment configuration. This is the only authorized cross-cluster path.

**Fusebox self-deploy:** OpsCenter can deploy new Fusebox releases to any cluster. It connects to each target Fusebox node (using the appropriate cookie), transfers the release via BEAM distribution, then triggers a rolling restart.

### Deployment Topology

| Server | WireGuard IP | Fusebox Node | Cluster | Role | Special Processes |
|--------|-------------|--------------|---------|------|-------------------|
| host1 | 10.80.1.1 | `fusebox@10.80.1.1` | `ops_center` | `build_server` | `Fusebox.BuildServer`, `Fusebox.Scheduler` |
| host2 | 10.80.2.1 | `fusebox@10.80.2.1` | `ops_center` | `compute` | `Fusebox.Scheduler` |
| tenant1 | 10.80.3.1 | `fusebox@10.80.3.1` | `tenant` | `compute` | `Fusebox.Scheduler`, `Fusebox.Pool` |
| tenant2 | 10.80.4.1 | `fusebox@10.80.4.1` | `tenant` | `compute` | `Fusebox.Scheduler`, `Fusebox.Pool` |

### Authentication

Distributed Erlang authenticates via cookie. Within a cluster, all nodes share the same cookie. Cross-cluster connections require the caller to set the target cookie explicitly via `Node.set_cookie/2`.

The Erlang distribution port range (9200-9210) is firewalled to trusted subnets only (fc-bridge, WireGuard, localhost).

### Networking

Fusebox **never binds on public interfaces**. Erlang distribution uses a **multi-homed** approach, binding to both the WireGuard IP and the fc-bridge gateway IP:

```elixir
# rel/vm.args.eex
# Multi-homed: bind to all local/private interfaces, never public
-kernel inet_dist_listen_min 9200
-kernel inet_dist_listen_max 9210
```

Distribution is reachable from:
- Peer Fusebox nodes within the same cluster (via WireGuard, `10.0.x.x`)
- OpsCenter / Tenant frontend (via WireGuard or VXLAN overlay)
- Build Agent (via fc-bridge, `172.20.1.x`)

Firewall rules restrict distribution ports (9200-9210) to trusted subnets only: WireGuard (`10.80.0.0/16`), fc-bridge (`172.20.1.0/24`, `172.20.2.0/24`, … one /24 per host), and localhost. Public interfaces are blocked at the firewall level.

The Bandit HTTP server (port 9090) binds to the fc-bridge gateway IP only (e.g., `172.20.1.1`), since its only clients are VM init scripts on the local bridge network.

EPMD runs on port 4369 as standard. Distribution ports: 9200-9210 (separate range from OpsCenter's 9100-9155 to avoid conflicts on the same host).

## Orchestration & Placement

Fusebox is not just a per-host daemon — it coordinates across nodes within a cluster to place VMs on the right servers. This serves two different use cases:

### Use Case 1: OpsCenter Deploys (Declarative)

OpsCenter tells Fusebox: "deploy project X with N VMs across N different servers." Today, OpsCenter's `target_servers` field is an explicit list of server names. With Fusebox orchestration, this becomes:

```elixir
# OpsCenter calls any Fusebox node in the ops_center cluster:
Fusebox.Client.call(any_ops_node, Fusebox.Scheduler, :deploy, [
  "my-app",
  %{
    count: 2,                    # number of VMs
    image: "/path/to/image.ext4",
    memory: 512,
    cpu: 1,
    anti_affinity: true,         # spread across different servers (default)
    env_file: "/etc/firecracker/my-app.env",
    health: [port: 4000, path: "/health"]
  }
], 300_000)

# Returns:
{:ok, %{
  instances: [
    %{server: :"fusebox@10.80.1.1", name: "my-app-v42-a", ip: "172.20.1.5"},
    %{server: :"fusebox@10.80.2.1", name: "my-app-v42-b", ip: "172.20.1.5"}
  ]
}}
```

The receiving Fusebox node acts as coordinator:
1. Queries all peer nodes for capacity via `Fusebox.Scheduler.capacity/0`
2. Selects servers based on anti-affinity (different servers) and available resources
3. Sends `Fusebox.VM.start/2` to each selected peer
4. Waits for all VMs to reach ready state
5. Returns the full instance list

### Use Case 2: Tenant User VMs (Dynamic, Capacity-Based)

Tenant needs a VM for a user session. Each Tenant frontend always talks to its **local** Fusebox node — the one running on the same bare-metal host. That local Fusebox is the leader for placing this VM:

```elixir
# Tenant frontend calls its LOCAL Fusebox node (same host):
Fusebox.Client.call(:local, Fusebox.Scheduler, :place_one, [
  "tenant-base-#{user_id}",
  %{
    image: "/path/to/base-image.ext4",
    memory: 1024,
    cpu: 2,
    pool: :base     # try to claim from cluster pool first
  }
], 60_000)

# Returns:
{:ok, %{server: :"fusebox@10.80.3.1", name: "tenant-base-42", ip: "172.20.1.5"}}
```

The local Fusebox node acts as coordinator:
1. Checks the cluster-wide pool first (via `Fusebox.Pool`) — queries all nodes for available pre-booted VMs
2. If a pool VM is available (local or remote), claims and returns it
3. If no pool VM available, queries all peers for `Fusebox.Scheduler.capacity/0`
4. Picks the node with the most free capacity
5. If that node is a peer, sends `Fusebox.VM.start/2` to it
6. If that node is self, starts locally

The local-first pattern means network partitions degrade gracefully: if a Fusebox node loses contact with its peers, the local frontend can still place VMs on the local host (assuming capacity is available).

### Fusebox.Scheduler

Each Fusebox node runs a `Fusebox.Scheduler` GenServer that tracks local capacity and coordinates placement:

```elixir
defmodule Fusebox.Scheduler do
  @doc "Report this node's current capacity."
  @spec capacity() :: %{
    total_memory_mb: integer(),
    used_memory_mb: integer(),
    total_cpu: integer(),
    used_cpu: integer(),
    vm_count: integer(),
    max_vms: integer()
  }
  def capacity()

  @doc "Deploy N VMs across the cluster with anti-affinity."
  @spec deploy(project :: String.t(), opts :: map()) ::
    {:ok, %{instances: [map()]}} | {:error, term()}
  def deploy(project, opts)
    # Telemetry: [:fusebox, :scheduler, :deploy] with %{project: name, count: n, duration: μs}

  @doc "Place a single VM on the best available node in the cluster."
  @spec place_one(name :: String.t(), opts :: map()) ::
    {:ok, map()} | {:error, term()}
  def place_one(name, opts)
    # Telemetry: [:fusebox, :scheduler, :place_one] with %{name: name, server: node, duration: μs}

  @doc "Query capacity across all nodes in the cluster."
  @spec cluster_capacity() :: [%{node: atom(), capacity: map()}]
  def cluster_capacity()
end
```

Capacity is computed from:
- `max_vms` config (per-host limit, e.g., 100 on tenant servers)
- Sum of `memory` and `cpu` allocated to running VMs vs total available
- The scheduler does **not** over-commit — if a placement would exceed capacity, it returns `{:error, :insufficient_capacity}`

### Fusebox.Pool (Cluster-Wide)

Pre-booted VM pool for fast user session startup. Each node maintains its own local pool of warm VMs, but the pool is **queryable cluster-wide** — a claim request on any node can claim a VM from any peer's pool.

```elixir
defmodule Fusebox.Pool do
  @doc "Claim a ready VM from the cluster pool. Checks local first, then peers."
  @spec claim(image_type :: atom(), timeout :: pos_integer()) ::
    {:ok, %{name: String.t(), ip: String.t(), server: atom()}} | {:error, :empty}
  def claim(image_type, timeout \\ 15_000)

  @doc "Return a VM to the pool (e.g., user session ended, VM still healthy)."
  @spec release(name :: String.t()) :: :ok
  def release(name)

  @doc "Current pool status across the cluster."
  @spec cluster_status() :: %{atom() => %{node: atom(), ready: integer(), booting: integer()}}
  def cluster_status()

  @doc "Local pool status only."
  @spec local_status() :: %{atom() => %{ready: integer(), booting: integer()}}
  def local_status()

  @doc """
  Claim a pool VM and configure it with a new name and environment variables.

  Combines claim + rename + env injection into a single operation.
  Optionally performs a health check after env injection.
  If any step fails, the VM is cleaned up.
  """
  @spec claim_and_configure(image_type :: atom(), timeout :: pos_integer(), opts :: keyword()) ::
    {:ok, %{name: String.t(), ip: String.t(), server: atom()}} | {:error, term()}
  def claim_and_configure(image_type, timeout \\ 15_000, opts)
    # opts: rename_to (required), env (map, default: %{}),
    #       health_port, health_path, health_timeout (60_000)
end
```

Pool configuration per image type:
```elixir
config :fusebox, Fusebox.Pool,
  sizes: %{base: 2},          # keep 2 warm base VMs per node
  max_age: :timer.hours(1),   # destroy stale pool VMs after 1h
  snapshot_restore: true       # use snapshot restore for fast boot (~400ms vs ~15s)
```

When a VM is claimed from the pool, the owning node's pool asynchronously boots a replacement. Snapshot-based restore uses the firecracker library's `Firecracker.snapshot/2` and `Firecracker.load/2`.

Claim priority: local pool → remote pool (lowest latency peer) → fresh boot on best-capacity node.

## Supervision Tree

```
Fusebox.Application
  |
  +-- Fusebox.Telemetry               Supervisor
  |     TelemetryPoller (10s interval): BEAM VM metrics, host metrics via :os_mon.
  |     Attaches telemetry handlers for all Fusebox.* event prefixes.
  |
  +-- Fusebox.VictoriaLogs.LogShipper  GenServer
  |     Batching log shipper (100 entries / 1s flush).
  |     Ships to local VictoriaLogs instance via Req.
  |     Same pattern as OpsCenter.VictoriaLogs.LogShipper.
  |
  +-- {Phoenix.PubSub, name: Fusebox.PubSub}
  |     PubSub transport for VMRegistry presence replication.
  |
  +-- Fusebox.VMRegistry               Phoenix.Presence
  |     Cluster-wide VM state via delta-CRDTs.
  |     Each VM tracked as a presence entry with node, IP, status, resources.
  |     Survives rolling restarts — peers hold the full cluster map.
  |
  +-- Fusebox.ClusterConnector         GenServer
  |     Maintains connections to peer Fusebox nodes within the same cluster.
  |     Reads CLUSTER_NODES env var. Reconnects every 15s.
  |     Only connects to nodes sharing the same cookie (same cluster).
  |
  +-- Fusebox.Scheduler                GenServer
  |     Tracks local capacity (memory, CPU, VM count).
  |     Coordinates cross-node VM placement within the cluster.
  |     Handles deploy/2 (multi-VM anti-affinity) and place_one/2 (best-fit).
  |     Queries peer Fusebox.Scheduler processes for capacity.
  |
  +-- Fusebox.LockManager              GenServer
  |     Named operation locks (per VM name, per image path, per deploy).
  |     Monitor-based auto-release: if the caller crashes, the lock is freed.
  |     Prevents concurrent deploys from racing on shared resources.
  |
  +-- {Registry, name: Fusebox.LogStreamerRegistry}
  |     Registry for per-VM log streamer lookup by name.
  |
  +-- Fusebox.VM.Supervisor            DynamicSupervisor
  |     |
  |     +-- Fusebox.VM.Instance        GenServer (one per running VM)
  |     |     Owns the Firecracker struct from the firecracker library.
  |     |     Manages full VM lifecycle: configure → start → boot → monitor → stop.
  |     |     Tracks: Firecracker PID (via px), IP, state, readiness.
  |     |     Detects VM crashes via process monitoring.
  |     |     Reports resource usage to Scheduler on state changes.
  |     |     Emits telemetry on every state transition.
  |     |     Broadcasts lifecycle events via PubSub (state_changed, crashed, stopped, app_ready).
  |     |
  |     +-- Fusebox.VM.LogStreamer     GenServer (one per streaming VM, temporary)
  |           Tails serial.log, sends {:vm_log, name, line} to subscribers.
  |           Polls every 500ms, tracks file position.
  |           Auto-stops when all subscribers disconnect.
  |
  +-- Fusebox.Pool                     GenServer (conditional, enabled via config)
  |     Pre-booted VM pool for fast session startup (Tenant use case).
  |     Maintains warm VMs per image type. Snapshot-based restore.
  |     Async replenishment on claim. Stale VM cleanup.
  |     Not started unless pool_sizes configured.
  |
  +-- Fusebox.ReadinessServer          GenServer
  |     Manages FIFO-based readiness signals for VM boot.
  |     Spawns an Erlang Port per FIFO for non-blocking reads.
  |     Notifies waiting callers when VMs signal ready.
  |
  +-- Fusebox.FileTransfer             GenServer
  |     Coordinates cross-node file operations.
  |     Large files: chunked binary streaming over BEAM distribution.
  |     Small files: direct binary message passing.
  |     No SCP — all transfers stay within the BEAM.
  |
  +-- Fusebox.BuildServer              GenServer (only on ROLE=build_server)
  |     Manages build-VM-specific operations.
  |     Uses Erlang :ssh to connect to build VM (172.20.1.11).
  |     File pulls from build VM via :ssh_sftp.
  |     Not started on compute-only nodes.
  |
  +-- {Task.Supervisor, name: Fusebox.TaskSupervisor}
  |     For async operations: background image-inject, cleanup, etc.
  |
  +-- {Bandit, plug: Fusebox.HttpRouter, port: 9090}
        Minimal HTTP server for VM init scripts only.
        Endpoints: /ready, /app-ready, /ping, /metrics
        No auth on VM endpoints (init scripts can't do BEAM distribution).
        /metrics endpoint for vmagent Prometheus scrape.
```

## Firecracker Integration

### Library Usage

The `seanmor5/firecracker` library manages the entire Firecracker lifecycle via Unix socket API. No shell scripts involved.

```elixir
# VM creation and configuration (builder pattern)
vm =
  Firecracker.new(id: vm_name, firecracker_path: firecracker_bin())
  |> Firecracker.configure(:boot_source, %{
    kernel_image_path: kernel_path,
    boot_args: boot_args(ip, gateway)
  })
  |> Firecracker.configure(:machine_config, %{
    vcpu_count: opts[:cpu] || 1,
    mem_size_mib: opts[:memory] || 512
  })
  |> Firecracker.add(:drive, "rootfs", %{
    path_on_host: image_path,
    is_root_device: true,
    is_read_only: false
  })
  |> Firecracker.add(:network_interface, "eth0", %{
    host_dev_name: tap_device,
    guest_mac: mac_address
  })
  |> Firecracker.configure(:serial, %{output_path: serial_log_path(vm_name)})

# Lifecycle
{:ok, vm} = Firecracker.start(vm)    # Start Firecracker process
{:ok, vm} = Firecracker.boot(vm)     # Boot the microVM
{:ok, vm} = Firecracker.pause(vm)    # Pause
{:ok, vm} = Firecracker.resume(vm)   # Resume
{:ok, vm} = Firecracker.stop(vm)     # Stop and cleanup

# Snapshots
{:ok, vm} = Firecracker.snapshot(vm, snapshot_type: :full, snapshot_path: path)
{:ok, vm} = Firecracker.load(vm, snapshot)

# Runtime inspection
{:ok, config} = Firecracker.describe(vm)
{:ok, machine} = Firecracker.describe(vm, :machine_config)
```

### TAP Device and Network Setup

TAP devices and bridge attachment are managed natively via Erlang ports and the Linux `ioctl` interface, or via Erlang's `:os.cmd` only where no native alternative exists (e.g., `ip link`). Network namespace isolation uses the jailer:

```elixir
vm =
  Firecracker.new(id: vm_name)
  |> Firecracker.jail(uid: 1000, gid: 1000, netns: "/var/run/netns/#{vm_name}")
```

### Image Management

Image operations (mount, inject, resize) use native BEAM file operations:

- **File copy/move**: `File.cp/2`, `File.rename/2`
- **Directory creation**: `File.mkdir_p/1`
- **File existence**: `File.exists?/1`
- **Symlinks**: `File.ln_s/2`
- **Remove**: `File.rm_rf/1`
- **Permissions**: `File.chmod/2`, `File.chown/2` (via `:file.change_owner/2`)
- **Read/Write**: `File.read/1`, `File.write/2`
- **Tarball extraction**: `:erl_tar.extract/2` (Erlang's built-in tar support)
- **Image resize**: Sparse file creation via `:file.pwrite/3` to extend, or `File.open` with positional writes

For image injection (mounting a rootfs image, copying files in, unmounting), we use Linux mount namespaces. The mount/unmount operations are the one area where we need to interact with the kernel — this is done via a minimal **Erlang port** (a tiny C program compiled with the release) that calls `mount(2)` / `umount(2)` directly, avoiding shell invocation. The port is preferred over a NIF because it's crash-safe — a segfault in the port program doesn't take down the BEAM.

## Public API

All functions are called via `:rpc.call(node, module, function, args, timeout)` from OpsCenter or Build Agent. Every function returns `{:ok, result}` or `{:error, reason}`. Every function emits telemetry events.

### Fusebox.VM — VM Lifecycle

```elixir
@doc "Start a Firecracker VM. Acquires a lock on the VM name."
@spec start(name :: String.t(), opts :: keyword()) :: {:ok, %{ip: String.t()}} | {:error, term()}
def start(name, opts \\ [])
  # opts: image, memory, cpu, ip, persistent, cluster_bridge, cluster_ip
  # Telemetry: [:fusebox, :vm, :start] with %{name: name, duration: μs}

@doc "Stop a running VM."
@spec stop(name :: String.t(), opts :: keyword()) :: :ok | {:error, term()}
def stop(name, opts \\ [])
  # opts: force (boolean, default false)
  # Telemetry: [:fusebox, :vm, :stop] with %{name: name, duration: μs}

@doc "List all VMs on this host."
@spec list() :: {:ok, [%{name: String.t(), status: atom(), ip: String.t() | nil, ...}]}
def list()

@doc "Get status of a specific VM."
@spec status(name :: String.t()) :: {:ok, map()} | {:error, :not_found}
def status(name)

@doc "Get a VM's IP address."
@spec ip(name :: String.t()) :: {:ok, String.t()} | {:error, term()}
def ip(name)

@doc "Get VM logs (serial console output)."
@spec logs(name :: String.t(), lines :: pos_integer()) :: {:ok, String.t()} | {:error, term()}
def logs(name, lines \\ 100)

@doc "Wait for a VM to reach ready state."
@spec wait_ready(name :: String.t(), timeout :: pos_integer()) :: :ok | {:error, :timeout}
def wait_ready(name, timeout \\ 120_000)
  # Telemetry: [:fusebox, :vm, :wait_ready] with %{name: name, duration: μs}

@doc """
Start a VM with environment variables pre-injected, waiting for app readiness.

Combines VM start, env push, and health check into a single atomic operation.
Returns only after the application inside the VM is healthy.
On failure after VM start, the VM is automatically stopped.
"""
@spec start_with_env(name :: String.t(), opts :: keyword(), env :: map()) ::
  {:ok, %{ip: String.t()}} | {:error, term()}
def start_with_env(name, opts \\ [], env)
  # opts: all start/2 opts plus :health_port (4000), :health_path ("/health"),
  #       :health_timeout (120_000), :health_interval (2_000)
  # Telemetry: [:fusebox, :vm, :start_with_env] with %{name, image, env_keys, health_port, duration}

@doc "Subscribe to lifecycle events for a specific VM."
@spec subscribe(name :: String.t()) :: :ok | {:error, term()}
def subscribe(name)
  # Caller receives:
  #   {:vm_event, name, :state_changed, %{from: old_state, to: new_state}}
  #   {:vm_event, name, :crashed, %{reason: reason}}
  #   {:vm_event, name, :stopped, %{}}
  #   {:vm_event, name, :app_ready, %{}}
  # Works across BEAM distribution via PubSub.

@doc "Unsubscribe from VM lifecycle events."
@spec unsubscribe(name :: String.t()) :: :ok
def unsubscribe(name)

@doc """
Start streaming serial console logs for a VM.

The caller receives {:vm_log, name, line} messages for each new line.
Optionally sends a backlog of existing lines first.
Streaming stops when all subscribers disconnect or stop_streaming/1 is called.
"""
@spec stream_logs(name :: String.t(), opts :: keyword()) :: {:ok, pid()} | {:error, term()}
def stream_logs(name, opts \\ [])
  # opts: caller (PID, default: self()), backlog (integer, default: 50)

@doc "Stop streaming logs for a VM."
@spec stop_streaming(name :: String.t()) :: :ok
def stop_streaming(name)
```

### Fusebox.SSH — Execute Commands in VMs

Uses Erlang's built-in `:ssh` and `:ssh_connection` modules. No shelling out to the `ssh` binary.

```elixir
@doc "Execute a command inside a running VM via SSH."
@spec exec(vm_name :: String.t(), command :: String.t(), opts :: keyword()) ::
  {:ok, %{stdout: String.t(), stderr: String.t(), exit_code: integer()}} | {:error, term()}
def exec(vm_name, command, opts \\ [])
  # opts: timeout (default 120_000)
  # Telemetry: [:fusebox, :ssh, :exec] with %{vm: vm_name, command: command, duration: μs, exit_code: int}

@doc """
Execute a command with streaming output sent to the caller process.

The caller receives messages directly via `send/2` over BEAM distribution:
  - `{:fusebox_output, ref, :stdout, line}` — each line of stdout
  - `{:fusebox_output, ref, :stderr, line}` — each line of stderr
  - `{:fusebox_output, ref, :complete, %{exit_code: integer()}}` — command finished

The caller PID is captured from the RPC context (`self()` inside the :rpc.call).
This avoids coupling callers to Fusebox's internal PubSub — messages flow directly
over distributed Erlang to whatever process initiated the call (e.g., a LiveView).

Multiple processes can subscribe by having the caller forward messages, or by
wrapping the call in a GenServer that fans out.
"""
@spec exec_streaming(vm_name :: String.t(), command :: String.t(), opts :: keyword()) ::
  {:ok, %{ref: String.t()}} | {:error, term()}
def exec_streaming(vm_name, command, opts \\ [])
  # opts: ref (caller-provided or auto-generated), timeout (default 120_000), caller (default self())
  # Telemetry: [:fusebox, :ssh, :exec_streaming] with %{vm: vm_name, command: command, ref: ref}
```

### Fusebox.Image — Image Management

All file operations use `File.*` and `:erl_tar`. Mount operations use a native port.

```elixir
@doc "Inject a release tarball into a base image to create a deploy image."
@spec inject(opts :: keyword()) :: {:ok, %{output_image: String.t()}} | {:error, term()}
def inject(opts)
  # Required: base_image, tarball, output_image
  # Optional: fallback_base_image, env_file, packages_file, size_mb
  # Telemetry: [:fusebox, :image, :inject] with %{base: path, output: path, duration: μs, size_bytes: int}

@doc "Pre-bake an image with packages (for faster deploys)."
@spec prebake(opts :: keyword()) :: {:ok, %{output_image: String.t()}} | {:error, term()}
def prebake(opts)
  # Required: base_image, output_image, packages_file
  # Optional: size_mb
  # Telemetry: [:fusebox, :image, :prebake] with %{base: path, output: path, duration: μs}
```

### Fusebox.FS — Filesystem Operations

All operations use Elixir's `File` module and Erlang's `:file` module. No shell commands.

All path arguments are validated against allowed prefixes (`/var/lib/firecracker/`, `/etc/firecracker/`, `/opt/`). Invalid paths return `{:error, :invalid_path}`.

```elixir
@spec ensure_dir(path :: String.t()) :: :ok | {:error, term()}
  # File.mkdir_p/1

@spec symlink(source :: String.t(), dest :: String.t()) :: :ok | {:error, term()}
  # File.ln_s/2

@spec copy(source :: String.t(), dest :: String.t()) :: :ok | {:error, term()}
  # File.cp/2

@spec chown(path :: String.t(), uid :: integer(), gid :: integer()) :: :ok | {:error, term()}
  # :file.change_owner/3

@spec extract_tarball(tarball :: String.t(), dest :: String.t(), opts :: keyword()) :: :ok | {:error, term()}
  # :erl_tar.extract/2

@spec exists?(path :: String.t()) :: boolean()
  # File.exists?/1

@spec rm_rf(path :: String.t()) :: :ok | {:error, term()}
  # File.rm_rf/1

@spec write_file(path :: String.t(), content :: binary()) :: :ok | {:error, term()}
  # File.write/2

@spec read_file(path :: String.t()) :: {:ok, binary()} | {:error, term()}
  # File.read/1

@spec list_dir(path :: String.t()) :: {:ok, [String.t()]} | {:error, term()}
  # File.ls/1
```

### Fusebox.Env — Environment File Management

```elixir
@doc "Write an env file for a project. Creates /etc/firecracker/{slug}.env with mode 0600."
@spec write(slug :: String.t(), content :: String.t()) :: {:ok, %{path: String.t()}} | {:error, term()}
def write(slug, content)
  # File.write/2 + File.chmod/2

@doc "Push an env file to a running VM via SSH."
@spec push_to_vm(vm_name :: String.t(), env_file_path :: String.t()) :: :ok | {:error, term()}
def push_to_vm(vm_name, env_file_path)
  # Uses :ssh_sftp to transfer the file
```

### Fusebox.Systemd — Service Management

The one exception to the "no shell" rule. `systemctl` is the only supported interface for systemd. We call it via `System.cmd/3` with explicit argument lists (no shell interpolation).

```elixir
@doc "Manage a systemd service on the host."
@spec action(action :: :start | :stop | :restart | :is_active, service :: String.t()) ::
  :ok | {:ok, :active | :inactive} | {:error, term()}
def action(action, service)
  # System.cmd("systemctl", [to_string(action), service])
  # Service names validated against allowlist.
  # Telemetry: [:fusebox, :systemd, :action] with %{action: atom, service: string}
```

### Fusebox.Health — Health Checks

Uses `Req` for HTTP checks. No shelling out to `curl`.

```elixir
@doc "HTTP health check against a VM's application."
@spec vm_health(vm_name :: String.t(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
def vm_health(vm_name, opts \\ [])
  # opts: port (default 4000), path (default "/health")
  # Telemetry: [:fusebox, :health, :check] with %{vm: name, status: int, duration: μs}

@doc "HTTP health check against an arbitrary URL (from the host network)."
@spec http_check(url :: String.t(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
def http_check(url, opts \\ [])
```

### Fusebox.FileTransfer — Cross-Server File Operations

All transfers use BEAM distribution. No SCP.

```elixir
@doc "Pull a file from a peer Fusebox node. Streams chunks over BEAM distribution."
@spec pull_from_peer(peer_node :: atom(), remote_path :: String.t(), local_path :: String.t()) ::
  {:ok, %{size: integer()}} | {:error, term()}
def pull_from_peer(peer_node, remote_path, local_path)
  # Telemetry: [:fusebox, :file_transfer, :pull] with %{peer: node, size: bytes, duration: μs}

@doc "Send a local file to a peer Fusebox node."
@spec send_to_peer(peer_node :: atom(), local_path :: String.t(), remote_path :: String.t()) ::
  {:ok, %{size: integer()}} | {:error, term()}
def send_to_peer(peer_node, local_path, remote_path)
  # Telemetry: [:fusebox, :file_transfer, :send] with %{peer: node, size: bytes, duration: μs}
```

For large files (release tarballs, images), transfers are chunked to avoid loading the entire file into memory:

```elixir
# Sender reads in 1MB chunks, sends each via :erpc.call to receiver
# Receiver writes chunks to a temp file, then renames atomically
@chunk_size 1_048_576  # 1MB
```

### Fusebox.BuildServer — Build VM Operations (host1 only)

Uses Erlang `:ssh` and `:ssh_sftp` to communicate with the build VM. No SCP binary.

```elixir
@doc "Copy a file from the build VM to the host. Only available on build_server role."
@spec fetch_from_build_vm(remote_path :: String.t(), local_path :: String.t()) ::
  :ok | {:error, term()}
def fetch_from_build_vm(remote_path, local_path)
  # :ssh_sftp.read_file/2 for small files
  # :ssh_sftp chunked read for large files
  # Telemetry: [:fusebox, :build_server, :fetch] with %{remote: path, size: bytes, duration: μs}

@doc "Execute a command inside the build VM."
@spec exec_in_build_vm(command :: String.t(), opts :: keyword()) ::
  {:ok, %{stdout: String.t(), stderr: String.t(), exit_code: integer()}} | {:error, term()}
def exec_in_build_vm(command, opts \\ [])
  # :ssh_connection.exec/4
  # Telemetry: [:fusebox, :build_server, :exec] with %{command: cmd, duration: μs, exit_code: int}
```

### Fusebox.BuildTrigger — Build Dispatch (any node)

Routes build requests from OpsCenter to the correct build agent via RPC. Any Fusebox node can receive the request — if it's not the `build_server`, it forwards to `fusebox@10.80.1.1` (host1). The build_server node routes to the appropriate build agent based on deploy mode.

```
OpsCenter → RPC → any Fusebox → (forward if needed) → build_server Fusebox
  → RPC → build_agent@172.20.1.11 (musl, for VM apps)
  → RPC → build_agent_glibc@172.20.1.13 (glibc, for bare-metal services)
```

This replaces the old HTTP POST pattern where OpsCenter called build agents directly. The BEAM mesh makes builds dispatchable from any server.

```elixir
@doc "Trigger a build on the appropriate build agent."
@spec trigger(build_params :: map()) :: {:ok, build_id :: String.t()} | {:error, term()}
def trigger(build_params)
  # Routing: deploy_mode == "bare_metal" → glibc agent, else → musl agent
  # Calls BuildAgent.BuildTracker.create_build/1 + BuildAgent.BuildPipeline.run/1 via RPC
  # Telemetry: (via build agent's own telemetry)
```

Config (env vars with defaults):
- `FUSEBOX_BUILD_AGENT_MUSL_NODE` → `build_agent@172.20.1.11`
- `FUSEBOX_BUILD_AGENT_GLIBC_NODE` → `build_agent_glibc@172.20.1.13`

### Fusebox.Cleanup — Housekeeping

```elixir
@doc "Remove old images and dead VM instances."
@spec run(opts :: keyword()) :: {:ok, map()} | {:error, term()}
def run(opts \\ [])
  # opts: keep (integer, default 5)
  # Uses File.rm_rf/1, File.ls/1, File.stat/1 for age-based cleanup
  # Telemetry: [:fusebox, :cleanup, :run] with %{removed_images: int, removed_instances: int}
```

### Fusebox.LockManager — Operation Locking

```elixir
@doc "Acquire a named lock. Blocks until available or timeout."
@spec acquire(name :: term(), timeout :: pos_integer()) :: {:ok, ref()} | {:error, :timeout}
def acquire(name, timeout \\ 30_000)

@doc "Release a previously acquired lock."
@spec release(ref :: reference()) :: :ok
def release(ref)

@doc "Execute a function while holding a named lock."
@spec with_lock(name :: term(), timeout :: pos_integer(), fun :: (() -> term())) :: term()
def with_lock(name, timeout \\ 30_000, fun)
```

Lock names:
```
{:vm, "my-app-v123"}        — VM lifecycle operations (start/stop)
{:image, "/path/to/img"}    — Image inject/prebake
{:deploy, "my-app"}         — Entire deploy pipeline for a project
```

Locks are held by a caller PID and monitored. If the caller crashes (or the remote node disconnects), the lock is automatically released.

### Fusebox.Deploy — Post-Deploy Orchestration

Single-call deploy pipeline that replaces the multi-step image inject + pool refresh dance.

```elixir
@doc """
Execute a full deploy sequence for a project.

Steps: inject release into image → drain stale pool VMs → replenish pool.
Acquires a {:deploy, project} lock (10min timeout).
"""
@spec run(project :: String.t(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
def run(project, opts)
  # opts: base_image (required), tarball (required), output_image (required),
  #       env_file, fallback_base_image, pool_types ([:base]),
  #       drain_timeout (60_000), skip_pool_refresh (false)
  # Returns: {:ok, %{image: path, pool_refreshed: boolean}}
  # Telemetry: [:fusebox, :deploy, :run] with %{project, image, duration}

@doc """
Execute deploy across all nodes in the cluster.

Runs run/2 on every Fusebox node (sequential by default, parallel with :parallel opt).
Each node injects its own image copy and refreshes its local pool.
"""
@spec run_cluster(project :: String.t(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
def run_cluster(project, opts)
  # opts: same as run/2 plus :parallel (boolean, default: false)
  # Returns: {:ok, %{nodes: %{node => result}}}
```

### Fusebox.VM.LogStreamer — Serial Console Streaming

GenServer that tails a VM's serial console log file and streams new lines to subscribers.

```elixir
# Subscribers receive:
#   {:vm_log, vm_name, line} — for each new line in the serial console

# Start streaming (via Fusebox.VM.stream_logs/2):
{:ok, pid} = Fusebox.VM.stream_logs("my-vm", caller: self(), backlog: 50)

# Stop streaming:
Fusebox.VM.stop_streaming("my-vm")
```

Also exposed as an SSE HTTP endpoint for browser consumption:

```
GET /logs/:name/stream

Content-Type: text/event-stream
event: log
data: [2026-04-02 10:00:01] Starting init...

event: log
data: [2026-04-02 10:00:02] Network configured

: keepalive (every 30s)
```

The LogStreamer polls the serial log file every 500ms for new content, tracks file position, and auto-stops when all subscribers disconnect.

## Telemetry & Observability

### Telemetry Events

Every Fusebox operation emits telemetry events following the `[:fusebox, <module>, <action>]` convention:

| Event | Measurements | Metadata |
|-------|-------------|----------|
| `[:fusebox, :vm, :start]` | `duration` | `name`, `image`, `memory`, `cpu` |
| `[:fusebox, :vm, :stop]` | `duration` | `name`, `force` |
| `[:fusebox, :vm, :state_change]` | — | `name`, `from`, `to` |
| `[:fusebox, :vm, :wait_ready]` | `duration` | `name` |
| `[:fusebox, :vm, :crash]` | — | `name`, `reason` |
| `[:fusebox, :ssh, :exec]` | `duration` | `vm`, `command`, `exit_code` |
| `[:fusebox, :ssh, :exec_streaming]` | `duration` | `vm`, `command`, `exit_code`, `ref` |
| `[:fusebox, :image, :inject]` | `duration`, `size_bytes` | `base`, `output` |
| `[:fusebox, :image, :prebake]` | `duration` | `base`, `output` |
| `[:fusebox, :fs, :operation]` | `duration` | `op`, `path` |
| `[:fusebox, :file_transfer, :pull]` | `duration`, `size` | `peer` |
| `[:fusebox, :file_transfer, :send]` | `duration`, `size` | `peer` |
| `[:fusebox, :build_server, :fetch]` | `duration`, `size` | `remote` |
| `[:fusebox, :build_server, :exec]` | `duration` | `command`, `exit_code` |
| `[:fusebox, :health, :check]` | `duration` | `vm`, `status` |
| `[:fusebox, :systemd, :action]` | `duration` | `action`, `service` |
| `[:fusebox, :cleanup, :run]` | `duration` | `removed_images`, `removed_instances` |
| `[:fusebox, :lock, :acquire]` | `wait_time` | `name` |
| `[:fusebox, :lock, :timeout]` | — | `name` |
| `[:fusebox, :scheduler, :deploy]` | `duration` | `project`, `count`, `servers` |
| `[:fusebox, :scheduler, :place_one]` | `duration` | `name`, `server` |
| `[:fusebox, :scheduler, :insufficient_capacity]` | — | `requested_memory`, `requested_cpu` |
| `[:fusebox, :pool, :claim]` | `duration` | `image_type`, `source` (`:pool` or `:fresh`) |
| `[:fusebox, :pool, :replenish]` | `duration` | `image_type` |
| `[:fusebox, :pool, :stale_cleanup]` | — | `count` |
| `[:fusebox, :vm, :start_with_env]` | `duration` | `name`, `image`, `env_keys`, `health_port` |
| `[:fusebox, :deploy, :run]` | `duration` | `project`, `image` |

### VictoriaLogs Integration

Same architecture as OpsCenter — three modules:

1. **`Fusebox.VictoriaLogs.Client`** — HTTP client for VictoriaLogs ingest/query via `Req`. Connects to local VictoriaLogs instance. Suppresses repeated connection errors via `:persistent_term`.

2. **`Fusebox.VictoriaLogs.Logger`** — Erlang `:logger_handler` that captures info+ logs, enriches with `service: "fusebox"`, `host: <node_hostname>`, `module: <mfa>`, and ships to LogShipper. Includes recursion guard via `Process.get(:victoria_logs_shipping)`.

3. **`Fusebox.VictoriaLogs.LogShipper`** — GenServer that batches entries (max 100 or 1s flush interval) and ships via `Task.start/1`. Silently drops on VictoriaLogs unreachable.

Configuration:

```elixir
# config/config.exs
config :fusebox, :logger, [
  {:handler, :victoria_logger, Fusebox.VictoriaLogs.Logger, %{}}
]

# config/runtime.exs
config :fusebox, Fusebox.VictoriaLogs.Client,
  url: System.get_env("VICTORIALOGS_URL") || "http://127.0.0.1:9428"

config :fusebox, Fusebox.VictoriaLogs.Logger, level: :info
```

### Metrics

`Fusebox.Telemetry` supervisor runs a `TelemetryPoller` (10s interval) collecting:

- BEAM VM metrics: memory, run queue lengths, process count
- Host metrics via `:os_mon`: CPU, memory, disk
- Fusebox-specific: active VMs, active locks, pending file transfers

These are exposed via a `/metrics` endpoint in Prometheus exposition format for vmagent to scrape on the existing 15s interval.

### Structured Logging

All operations log structured messages at appropriate levels:

```elixir
# VM lifecycle
Logger.info("VM started", vm: name, ip: ip, image: image, duration_ms: dur)
Logger.info("VM stopped", vm: name, force: force)
Logger.warning("VM crashed", vm: name, reason: reason)

# Operations
Logger.info("Image injected", base: base, output: output, size_mb: size, duration_s: dur)
Logger.info("File transferred", peer: peer, path: path, size_mb: size, duration_s: dur)
Logger.warning("Lock timeout", name: lock_name, waited_ms: timeout)
```

## Client Module

A shared client module provides the caller-side abstraction. Included as a dependency in OpsCenter, Build Agent, and Tenant.

```elixir
defmodule Fusebox.Client do
  @moduledoc """
  Client for calling Fusebox nodes from OpsCenter, Build Agent, or Tenant.
  Resolves server names to node names and wraps :rpc.call with error handling.

  For cross-cluster calls (e.g., OpsCenter deploying to Tenant servers),
  the caller must set the target cluster's cookie before connecting:

      Fusebox.Client.connect(server, cookie: tenant_cookie)
      Fusebox.Client.call(server, Fusebox.Scheduler, :deploy, [project, opts])
  """

  @type server :: atom() | String.t()

  @doc "Call a function on the Fusebox node for a given server."
  @spec call(server(), module(), atom(), list(), timeout()) :: {:ok, term()} | {:error, term()}
  def call(server, module, function, args, timeout \\ 30_000) do
    node = resolve_node(server)
    case :rpc.call(node, module, function, args, timeout) do
      {:badrpc, reason} -> {:error, {:rpc_failed, node, reason}}
      result -> result
    end
  end

  @doc """
  Connect to a Fusebox node, optionally with a different cookie for cross-cluster access.
  """
  @spec connect(server(), keyword()) :: :ok | {:error, term()}
  def connect(server, opts \\ []) do
    node = resolve_node(server)
    if cookie = opts[:cookie], do: Node.set_cookie(node, cookie)
    case Node.connect(node) do
      true -> :ok
      false -> {:error, {:connect_failed, node}}
      :ignored -> {:error, :distribution_not_started}
    end
  end

  @doc "Resolve a server identifier to a Fusebox node name."
  @spec resolve_node(server()) :: atom()
  def resolve_node(server)

  @doc "Check if a Fusebox node is reachable."
  @spec ping(server()) :: :pong | :pang
  def ping(server)

  @doc "Call any node in a cluster. Picks the first reachable node."
  @spec call_cluster(cluster_nodes :: [server()], module(), atom(), list(), timeout()) ::
    {:ok, term()} | {:error, term()}
  def call_cluster(cluster_nodes, module, function, args, timeout \\ 30_000)
end
```

### Caller Migration Example

Before (Build Agent, HTTP):
```elixir
# e2e final 1775317254
HostDaemonClient.post("/api/v1/host/exec", %{command: "mkdir -p #{releases_dir}"}, opts)
HostDaemonClient.post("/api/v1/host/exec", %{command: "scp -i #{key} root@#{build_ip}:#{src} #{dst}"}, opts)
HostDaemonClient.post("/api/v1/images/inject", %{base_image: base, tarball: tarball, ...}, opts)
HostDaemonClient.start_vm(%{name: name, image: image, memory: 512, ...}, opts)
HostDaemonClient.vm_exec(name, "/opt/app/bin/app eval 'App.Release.migrate()'", opts)
HostDaemonClient.get("/api/v1/vms/#{name}/health?port=4000&path=/health", opts)
HostDaemonClient.delete("/api/v1/vms/#{old_name}?force=true", opts)
HostDaemonClient.host_exec("ln -sfn #{image_path} #{current_link}", opts)
```

After (Build Agent, distributed Erlang):
```elixir
# e2e final 1775317254
server = target.host_daemon_node  # e.g., :"fusebox@10.80.1.1"

Fusebox.Client.call(server, Fusebox.FS, :ensure_dir, [releases_dir])
Fusebox.Client.call(server, Fusebox.BuildServer, :fetch_from_build_vm, [src, dst])
Fusebox.Client.call(server, Fusebox.Image, :inject, [[base_image: base, tarball: tarball, ...]], 300_000)
Fusebox.Client.call(server, Fusebox.VM, :start, [name, [image: image, memory: 512, ...]], 180_000)
Fusebox.Client.call(server, Fusebox.SSH, :exec, [name, "/opt/app/bin/app eval 'App.Release.migrate()'"], 120_000)
Fusebox.Client.call(server, Fusebox.Health, :vm_health, [name, [port: 4000, path: "/health"]])
Fusebox.Client.call(server, Fusebox.VM, :stop, [old_name, [force: true]])
Fusebox.Client.call(server, Fusebox.FS, :symlink, [image_path, current_link])
```

## fc-hostd Replacement Map

Every endpoint in the current fc-hostd Python daemon maps to a Fusebox function:

| fc-hostd Endpoint | HTTP | Fusebox Module.Function | Notes |
|---|---|---|---|
| `/api/v1/ping` | GET | `Fusebox.Health.ping/0` | Also kept as HTTP endpoint |
| `/api/v1/vms` | GET | `Fusebox.VM.list/0` | |
| `/api/v1/vms` | POST | `Fusebox.VM.start/2` | With lock acquisition |
| `/api/v1/vms/:name` | GET | `Fusebox.VM.status/1` | |
| `/api/v1/vms/:name` | DELETE | `Fusebox.VM.stop/2` | |
| `/api/v1/vms/:name/exec` | POST | `Fusebox.SSH.exec/3` or `exec_streaming/3` | Via Erlang `:ssh`. Streaming variant sends output lines directly to caller PID over distribution — replaces OpsCenter's `ssh_streaming`. |
| `/api/v1/vms/:name/push-env` | POST | `Fusebox.Env.push_to_vm/2` | Via `:ssh_sftp` |
| `/api/v1/vms/:name/health` | GET | `Fusebox.Health.vm_health/2` | Via `Req` |
| `/api/v1/vms/:name/logs` | GET | `Fusebox.VM.logs/2` | Serial log via `File.read` |
| `/api/v1/vms/:name/ready` | POST | HTTP kept (VM init script) | Translates to `Fusebox.ReadinessServer` |
| `/api/v1/vms/:name/app-ready` | POST | HTTP kept (VM init script) | Translates to `Fusebox.ReadinessServer` |
| `/api/v1/vms/:name/wait-ready` | GET | `Fusebox.VM.wait_ready/2` | Async via ReadinessServer |
| `/api/v1/images/inject` | POST | `Fusebox.Image.inject/1` | Native file ops + `:erl_tar` |
| `/api/v1/images/prebake` | POST | `Fusebox.Image.prebake/1` | Native file ops |
| `/api/v1/host/exec` | POST | **Eliminated.** Split into typed calls. | See host/exec elimination below |
| `/api/v1/env/:slug` | POST | `Fusebox.Env.write/2` | `File.write` + `File.chmod` |
| `/api/v1/cleanup` | POST | `Fusebox.Cleanup.run/1` | `File.rm_rf` + `File.ls` |
| `/api/v1/files` | GET | `Fusebox.FileTransfer.send_to_peer/3` | BEAM distribution |
| `/api/v1/files/pull` | POST | `Fusebox.FileTransfer.pull_from_peer/3` | BEAM distribution |
| `/api/v1/proxy/build-agent/*` | * | **Eliminated.** Direct calls via cluster. | |

## host/exec Elimination

The `host/exec` endpoint currently accepts 14 regex patterns. Each becomes a dedicated function using native BEAM operations:

| Regex Pattern | Shell Command Example | Fusebox Replacement | Implementation |
|---|---|---|---|
| `^ln\s+-sfn\s+\S+\s+\S+$` | `ln -sfn /path/a /path/b` | `Fusebox.FS.symlink/2` | `File.ln_s/2` |
| `^test\s+-[fedsrwxLk]+\s+\S+$` | `test -f /path/file` | `Fusebox.FS.exists?/1` | `File.exists?/1` |
| `^mkdir\s+-p\s+\S+$` | `mkdir -p /path/dir` | `Fusebox.FS.ensure_dir/1` | `File.mkdir_p/1` |
| `^ls\s+` | `ls /path` | `Fusebox.FS.list_dir/1` | `File.ls/1` |
| `^scp\s+` | `scp -i key user@vm:/src /dst` | `Fusebox.BuildServer.fetch_from_build_vm/2` | `:ssh_sftp` |
| `^curl\s+` | `curl -sf http://...` | `Fusebox.Health.http_check/2` | `Req.get/2` |
| `^tar\s+` | `tar -xzf file.tar.gz -C /dst` | `Fusebox.FS.extract_tarball/2` | `:erl_tar.extract/2` |
| `^base64\s+(--decode\|-d)\s+` | `base64 --decode < input` | `Fusebox.FS.decode_base64_file/2` | `Base.decode64/1` + `File.write/2` |
| `^echo\s+` | `echo "content" > file` | `Fusebox.FS.write_file/2` | `File.write/2` |
| `^systemctl\s+` | `systemctl restart service` | `Fusebox.Systemd.action/2` | `System.cmd("systemctl", ...)` |
| `^chown\s+` | `chown user:group /path` | `Fusebox.FS.chown/3` | `:file.change_owner/3` |
| `^rm\s+-rf\s+/opt/\S+$` | `rm -rf /opt/app` | `Fusebox.FS.rm_rf/1` | `File.rm_rf/1` |
| `^cp\s+` | `cp /src /dst` | `Fusebox.FS.copy/2` | `File.cp/2` |

## Concurrency Model

### Operation Locking

`Fusebox.LockManager` provides named locks to prevent concurrent operations from conflicting. Locks are held by a caller PID and monitored. If the caller crashes (or the remote node disconnects), the lock is automatically released. This prevents deadlocks from failed deploys.

### Task Supervision

Long-running operations (image-inject, file transfer) run under `Fusebox.TaskSupervisor`. This provides:
- Isolation: a crashed image-inject doesn't take down the supervisor
- Concurrency: multiple independent operations run in parallel
- Cancellation: callers can cancel tasks via the supervisor

### VM Instance Management

Each running VM gets a `Fusebox.VM.Instance` GenServer that:
- Owns the `%Firecracker{}` struct from the firecracker library
- Manages the full lifecycle via the library's API (configure → start → boot → monitor → stop)
- Tracks readiness state (booting → ssh_ready → app_ready)
- Monitors the Firecracker OS process via `px`
- Emits telemetry events on every state transition
- Cleans up resources (socket files, FIFO, tap device) on termination

### VM State Registry (Cluster-Wide)

VM state is tracked in a **cluster-wide CRDT registry** using the same pattern as Phoenix Presence. Each Fusebox node tracks its local VMs and replicates state to all peers via the Presence protocol (delta-CRDTs over distributed Erlang).

```elixir
defmodule Fusebox.VMRegistry do
  use Phoenix.Presence, otp_app: :fusebox, pubsub_server: Fusebox.PubSub

  # Each VM is tracked as a presence entry:
  # topic: "vms"
  # key: vm_name
  # meta: %{node: node(), ip: ip, status: :running, memory: 512, cpu: 1, image: path, ...}
end
```

This solves two critical problems:

1. **Cold restart recovery.** When a Fusebox node restarts (cold deploy), it has no local GenServer state. But its peers still have the full cluster VM map via the registry. The restarting node:
   - Scans `/var/lib/firecracker/instances/` to discover locally running VMs
   - Creates `VM.Instance` GenServers for each
   - Re-registers them in the VMRegistry
   - Peers detect the node rejoin and the CRDT converges

2. **Rolling deploys preserve state.** In a 2-node cluster, rolling deploy means restarting one node at a time. The surviving node always holds the complete cluster VM map. The restarting node recovers its own VMs from disk scan, and receives the peer's VM state via CRDT replication.

The Scheduler and Pool use the VMRegistry as their source of truth for capacity calculations and pool availability — they never rely solely on local GenServer state.

**Dependency:** `{:phoenix_pubsub, "~> 2.0"}` for PubSub transport and Presence.

## Dependencies

```elixir
defp deps do
  [
    # Firecracker VM management
    {:firecracker, github: "seanmor5/firecracker"},

    # HTTP
    {:req, "~> 0.5"},
    {:bandit, "~> 1.5"},

    # Cluster state (VM registry, presence-based CRDT)
    {:phoenix_pubsub, "~> 2.0"},

    # Telemetry & observability
    {:telemetry, "~> 1.0"},
    {:telemetry_metrics, "~> 1.0"},
    {:telemetry_poller, "~> 1.0"},

    # Serialization
    {:jason, "~> 1.2"},

    # Validation
    {:nimble_options, "~> 1.0"},
  ]
end
```

Extra applications: `:logger`, `:runtime_tools`, `:os_mon`, `:ssh`, `:inets`.

## Configuration

### Environment Variables

```bash
# Node identity
RELEASE_NODE=fusebox@10.80.1.1
RELEASE_COOKIE=ops_secret_cookie      # cluster-specific cookie
RELEASE_DISTRIBUTION=name

# Network binding (never bind on public interfaces)
FUSEBOX_HTTP_BIND_IP=172.20.1.1    # fc-bridge gateway IP for VM init script HTTP

# Clustering (only nodes within the same cluster)
CLUSTER_NODES=fusebox@10.80.1.1,fusebox@10.80.2.1

# Server role
FUSEBOX_ROLE=build_server  # or "compute"
FUSEBOX_CLUSTER=ops_center # or "tenant"

# Capacity limits
FUSEBOX_MAX_VMS=50                    # max VMs on this host
FUSEBOX_TOTAL_MEMORY_MB=32768         # total memory budget for VMs
FUSEBOX_TOTAL_CPU=16                  # total vCPU budget for VMs

# VM Pool (tenant only)
FUSEBOX_POOL_SIZES=base:2             # format: "type:count,type:count"
FUSEBOX_POOL_SNAPSHOT_RESTORE=true

# Build VM (only on build_server role)
FUSEBOX_BUILD_VM_IP=172.20.1.11

# Paths
FUSEBOX_INSTANCE_DIR=/var/lib/firecracker/instances
FUSEBOX_IMAGE_DIR=/var/lib/firecracker/images
FUSEBOX_RELEASE_DIR=/var/lib/firecracker/releases
FUSEBOX_ENV_DIR=/etc/firecracker

# HTTP (for VM init scripts + metrics)
FUSEBOX_HTTP_PORT=9090

# Observability
VICTORIALOGS_URL=http://127.0.0.1:9428
```

### runtime.exs

```elixir
import Config

config :fusebox,
  role: String.to_atom(System.get_env("FUSEBOX_ROLE") || "compute"),
  cluster: String.to_atom(System.get_env("FUSEBOX_CLUSTER") || "default"),
  http_bind_ip: System.get_env("FUSEBOX_HTTP_BIND_IP") || "127.0.0.1",
  build_vm_ip: System.get_env("FUSEBOX_BUILD_VM_IP") || "172.20.1.11",
  instance_dir: System.get_env("FUSEBOX_INSTANCE_DIR") || "/var/lib/firecracker/instances",
  image_dir: System.get_env("FUSEBOX_IMAGE_DIR") || "/var/lib/firecracker/images",
  release_dir: System.get_env("FUSEBOX_RELEASE_DIR") || "/var/lib/firecracker/releases",
  env_dir: System.get_env("FUSEBOX_ENV_DIR") || "/etc/firecracker",
  http_port: String.to_integer(System.get_env("FUSEBOX_HTTP_PORT") || "9090"),
  allowed_path_prefixes: ["/var/lib/firecracker/", "/etc/firecracker/", "/opt/"]

config :fusebox, Fusebox.Scheduler,
  max_vms: String.to_integer(System.get_env("FUSEBOX_MAX_VMS") || "50"),
  total_memory_mb: String.to_integer(System.get_env("FUSEBOX_TOTAL_MEMORY_MB") || "32768"),
  total_cpu: String.to_integer(System.get_env("FUSEBOX_TOTAL_CPU") || "16")

pool_sizes =
  case System.get_env("FUSEBOX_POOL_SIZES") do
    nil -> %{}
    sizes ->
      sizes
      |> String.split(",", trim: true)
      |> Enum.map(fn entry ->
        [type, count] = String.split(entry, ":", parts: 2)
        {String.to_atom(type), String.to_integer(count)}
      end)
      |> Map.new()
  end

config :fusebox, Fusebox.Pool,
  sizes: pool_sizes,
  max_age: :timer.hours(1),
  snapshot_restore: System.get_env("FUSEBOX_POOL_SNAPSHOT_RESTORE") == "true"

config :fusebox, Fusebox.VictoriaLogs.Client,
  url: System.get_env("VICTORIALOGS_URL") || "http://127.0.0.1:9428"

config :fusebox, Fusebox.VictoriaLogs.Logger, level: :info
```

## File Structure

```
fusebox/
  mix.exs
  config/
    config.exs
    runtime.exs
  lib/
    fusebox.ex                       # Top-level module, version, doc
    fusebox/
      application.ex                 # Supervision tree
      telemetry.ex                   # Telemetry supervisor, poller, handlers
      victoria_logs/
        client.ex                    # VictoriaLogs HTTP client (Req)
        logger.ex                    # Erlang :logger_handler → LogShipper
        log_shipper.ex               # Batching GenServer → Client.ingest
      cluster_connector.ex           # Cluster membership
      vm_registry.ex                 # Cluster-wide VM state (Phoenix Presence CRDT)
      config.ex                      # Runtime configuration access
      scheduler.ex                   # Cluster-wide capacity tracking and VM placement
      lock_manager.ex                # Named operation locks
      pool.ex                        # Cluster-wide pre-booted VM pool
      vm.ex                          # VM lifecycle (start/stop/list/status/logs)
      vm/
        instance.ex                  # Per-VM GenServer, owns Firecracker struct
        supervisor.ex                # DynamicSupervisor for VM instances
        log_streamer.ex              # Serial console log tailing + subscriber streaming
      deploy.ex                      # Post-deploy orchestration (inject + pool refresh)
      ssh.ex                         # Execute commands in VMs via :ssh
      image.ex                       # Image inject/prebake (File + :erl_tar)
      mount.ex                       # Native mount/umount via Port
      readiness.ex                   # FIFO readiness signal handling
      fs.ex                          # Filesystem operations (File module)
      env.ex                         # Env file management
      systemd.ex                     # systemctl operations (only System.cmd)
      health.ex                      # HTTP health checks (Req)
      file_transfer.ex               # Cross-node file ops (BEAM distribution)
      build_server.ex                # Build-VM-specific ops (:ssh/:ssh_sftp)
      cleanup.ex                     # Old image/VM cleanup
      client.ex                      # Caller-side client (for OpsCenter/BuildAgent)
      http_router.ex                 # Minimal HTTP for VM init scripts (Bandit)
  rel/
    env.sh.eex                       # Release env (node name, cookie)
    vm.args.eex                      # BEAM VM args (distribution ports, etc.)
  test/
    fusebox/
      vm_test.exs
      fs_test.exs
      image_test.exs
      lock_manager_test.exs
      file_transfer_test.exs
      ...
  docs/
    implementation.md                # This document
```

## Deployment (Ansible)

```
infrastructure/roles/fusebox/
  tasks/main.yml
  files/fusebox.service
  templates/env.j2
  defaults/main.yml
  handlers/main.yml
```

### Systemd Unit

```ini
[Unit]
Description=Fusebox - Firecracker Host Daemon
After=network.target firecracker-network.service
Wants=firecracker-network.service

[Service]
Type=exec
ExecStart=/opt/fusebox/bin/fusebox start
ExecStop=/opt/fusebox/bin/fusebox stop
EnvironmentFile=/etc/fusebox/env
Restart=always
RestartSec=5
LimitNOFILE=65535
# NO ProtectSystem=strict -- we need full host access

[Install]
WantedBy=multi-user.target
```

Security comes from the typed API surface (no arbitrary command execution), BEAM cookie authentication, firewall-restricted distribution ports (WireGuard + fc-bridge subnets only), and path validation on all filesystem operations.

## Migration Strategy

### Phase 1: Parallel Operation
- Deploy Fusebox alongside fc-hostd on all 4 servers
- Both services run simultaneously on different ports/mechanisms
- Fusebox on BEAM distribution, fc-hostd on HTTP port 9090
- Fusebox takes over HTTP port 9090 for the VM readiness endpoints
- Configure separate cookies: `OPS_COOKIE` for host1/host2, `TENANT_COOKIE` for tenant1/tenant2
- Configure `CLUSTER_NODES` per cluster (ops-center nodes only see each other, same for tenant)

### Phase 2: Feature Flag
- Add `use_fusebox` flag to OpsCenter config (default false)
- `FirecrackerManager` and `BuildAgentClient` check the flag
- When true, route through `Fusebox.Client` instead of HTTP
- When false, keep using fc-hostd as before
- OpsCenter configured with both cluster cookies for cross-cluster deployment

### Phase 3: Incremental Migration — OpsCenter Cluster
- Enable Fusebox on host1 first (has build VM for most complex testing)
- Run several deploy cycles, verify full pipeline
- Enable on host2
- Monitor for regressions via VictoriaLogs and VictoriaMetrics dashboards

### Phase 4: Incremental Migration — Tenant Cluster
- Enable Fusebox on tenant1
- Migrate Tenant `FirecrackerManager` and `VmPool` to use `Fusebox.Client`
- Verify user VM lifecycle: pool claim → session → teardown
- Enable on tenant2
- Verify cross-node placement (Scheduler picks server with more capacity)

### Phase 5: Fusebox Self-Deploy via Build Agent
- Add `deploy_strategy: :fusebox_update` to Build Agent's `DeployPipeline`
- Build Agent compiles Fusebox release, SCPs to hosts via direct SSH, restarts via `systemctl`
- Rolling deploy: one host at a time, wait for node rejoin + VMRegistry convergence before next
- Register `fusebox` as a project in OpsCenter (targets: all 4 servers, strategy: `:fusebox_update`)
- Verify: push Fusebox code change → OpsCenter triggers build → Build Agent deploys → all nodes rejoin

### Phase 6: Cutover
- Remove fc-hostd.py from all servers
- Remove `infrastructure/roles/host_daemon/` Ansible role
- Remove `BuildAgent.HostDaemonClient` HTTP module
- Remove Tenant `HostDaemonClient` HTTP module
- Remove `host_daemon_url` and `host_daemon_token` configuration
- Remove `host/exec` allowlist and proxy code
- Remove `firecracker-ctl` bash script from all servers

## Decided

These questions from earlier revisions have been resolved:

1. **Build Agent joins the cluster.** Build Agent gets a node name, shares `OPS_COOKIE`, and calls Fusebox directly via `:rpc.call`. No HTTP proxy needed.

2. **Multi-homed binding, not public.** Fusebox binds distribution to WireGuard + fc-bridge interfaces. Public interfaces blocked at the firewall. This lets Build Agent connect via fc-bridge without routing complexity.

3. **Standard EPMD for now.** All Erlang/Elixir services in the system rely on EPMD. Epmdless is a future enhancement that requires coordinated changes across all services.

4. **Port for mount, not NIF.** The mount/umount port is crash-safe and simpler. Can revisit NIF later if performance matters.

5. **Rolling deploys with CRDT state.** VM state is tracked in `Fusebox.VMRegistry` (Phoenix Presence). Rolling restarts within a cluster preserve full VM state — the surviving node holds the cluster map, and the restarting node recovers local VMs from disk + receives peer state via CRDT replication. ClusterConnector's 15s reconnect loop acts as the heartbeat for CRDT convergence.

6. **Pool is cluster-wide.** Each node maintains a local pool, but claims are routed cluster-wide. Local pool checked first, then peers. This gives fast-path performance with global availability.

7. **Tenant frontend talks to local Fusebox.** Each host runs both. The local Fusebox is the coordinator for that frontend's VM requests. Degrades gracefully on partition — local placement still works.

8. **Cross-cluster deploys go through Fusebox placement.** OpsCenter calls `Fusebox.Scheduler.deploy/2` on a target cluster node and lets Fusebox handle placement.

9. **Fusebox self-deploy via Build Agent.** Build Agent deploys Fusebox releases directly — no self-deploy issue. The Build Agent runs on a separate VM (172.20.1.11) and uses direct SSH to the bare-metal hosts (not through Fusebox) for the deploy steps. This eliminates the chicken-and-egg problem entirely because the deployer is a completely separate process unaffected by Fusebox restarts.

   **Deploy flow:**
   1. OpsCenter detects Fusebox code changes, triggers Build Agent with `deploy_strategy: :fusebox_update`
   2. Build Agent compiles the Fusebox release on the build VM
   3. For each target host (rolling, one at a time):
      a. SCP the release tarball to the host via direct SSH (Build Agent → host over fc-bridge)
      b. SSH to host: extract release to `/opt/fusebox/`
      c. SSH to host: `systemctl restart fusebox`
      d. Wait for the Fusebox node to rejoin the Erlang cluster (poll `Node.ping/1` on the expected node name)
      e. Verify VMRegistry convergence (peer holds cluster state, restarting node recovers from disk + CRDT replication)
      f. Proceed to next host only after the restarted node is fully converged
   4. Callback to OpsCenter with deploy result

   **Why Build Agent and not OpsCenter:** Build Agent already owns the build pipeline and has SSH access to hosts via the fc-bridge network. OpsCenter orchestrates *what* to deploy; Build Agent handles *how*. This is consistent with the existing separation of concerns. Build Agent uses SSH (not Fusebox) for these specific operations, so Fusebox restarts don't break in-flight connections.

## Production Deployment Status (2026-04-04)

Fusebox is deployed and running on host1 and host2 (manually deployed glibc build). Tenant servers (h1, h2) are currently unreachable via WireGuard. The OpsCenter deploy pipeline (GitHub push → build → deploy to host1+host2) is fully functional end-to-end. The Fusebox deploy pipeline (bare_metal strategy) requires the glibc build agent and was manually deployed due to bootstrap issues (see issues #10-#13).

### What works end-to-end

1. **GitHub webhook → OpsCenter** — push events received and dispatched (both servers have current code)
2. **OpsCenter → Fusebox.BuildTrigger** — RPC via BEAM mesh with cookie auth
3. **BuildTrigger → Build Agent** — routes musl/glibc based on deploy_mode
4. **Build pipeline** — clone, compile, release, tarball (incremental, ~20s for no-change builds)
5. **Tarball distribution** — copied to all target servers via `Fusebox.FileTransfer.pull_from_peer` (with `atomic_move!` for cross-filesystem safety)
6. **Image injection** — `Fusebox.Image.inject` bakes release + env file into VM image (chown mount + cp_r for cross-filesystem)
7. **VM lifecycle** — stop old VM, start new VM via systemd transient service, correct hyphenated names
8. **Autostart recovery** — systemd scope adoption (instant), recovery.json with staleness + image validation
9. **Cluster connectivity** — ops_center cluster (host1↔host2), build agents on host1
10. **Container bindings** — secrets resolved, env files written to all target servers via Fusebox.Env.write RPC
11. **Runtime env push** — `Fusebox.VM.restart_app/2` pushes fresh env and restarts app in running VMs
12. **OpsCenter self-deploy** — full pipeline: build on musl VM → image-inject → VM swap on both servers (~155-287s)

### Issues found and fixed during integration

| # | Issue | Root Cause | Fix |
|---|-------|-----------|-----|
| 1 | FUSEBOX_COOKIE missing from OpsCenter env | ops-center.env.j2 never had FUSEBOX_COOKIE | Added to Ansible template |
| 2 | Erlang `global` disconnects nodes mid-deploy | Build agent connects to both Fusebox nodes; `global` detects partial mesh and forces disconnect | Added `-connect_all false` to build agent vm.args |
| 3 | Firecracker rejects VM IDs with underscores | `vm_name` used `project_slug` directly (e.g., `ops_center`) | Replace `_` with `-` in vm_name |
| 4 | Image-inject `:eacces` on root-owned mount | Fusebox runs as non-root `fusebox` user; mounted ext4 is root-owned | `sudo chown -R fusebox:fusebox` after mount, restore root before umount |
| 5 | Image contents empty after inject | `File.rename` fails silently across filesystems (EXDEV: host tmpfs → loop-mounted ext4) | Use `File.cp_r!` instead of `File.rename` |
| 6 | BuildServer SSH `:success` MatchError | `:ssh_connection.exec/4` returns `:success` not `:ok` in some OTP versions | Pattern match both `:ok` and `:success` |
| 7 | Autostart resurrects stale VMs | Old recovery.json files from previous deploys trigger fresh VM starts | Validate recovery.json age (<1h) and image file existence |
| 8 | Fusebox SSH auth fails to VMs | SSH key dir defaults to `/root/.ssh`, inaccessible to fusebox user | Set `FUSEBOX_SSH_KEY_DIR=/var/lib/firecracker/ssh` in env |
| 9 | `start_with_env` overwrites baked env file | Deploy pipeline passed metadata (health_port, env_file path) as the env map — `push_env_to_vm` wrote it to `/etc/app.env`, overwriting the baked app env | Deploy pipeline now passes `%{}` (empty env map, skipped by guard clause) and health config in `vm_opts` where it belongs. Added `Fusebox.VM.restart_app/2` for runtime env pushes. |
| 10 | FileTransfer cross-filesystem rename fails | `File.rename!` returns EXDEV when tmp file and destination are on different filesystems (same class as #5) | Replaced all `File.rename!` in `FileTransfer` with `atomic_move!/2` (tries rename, falls back to cp + rm) |
| 11 | Fusebox SSH auth fails on host2 | Erlang `:ssh` expects keys named `id_ed25519` in the `user_dir`; host2 only had `exec_key` (no symlink) | Created symlink `id_ed25519 → exec_key` in `/var/lib/firecracker/ssh/`. Needs Ansible task. |
| 12 | Fusebox bare_metal deploy produces musl binary | Webhook hit host2's old OpsCenter (HTTP path) → routed to musl build agent instead of glibc | Fixed by deploying new OpsCenter to both servers (RPC path routes correctly). Fusebox manually deployed with glibc build from 172.20.1.13. |
| 13 | `build_agent_update` strategy broken | References fc-hostd (`host/exec`) which no longer exists | Build agent rebuilt manually via `/build/redeploy-build-agent.sh`. Strategy needs rewrite to use Fusebox RPC. |

### Remaining issues

#### Critical: Fusebox deploy pipeline not self-hosting yet

Fusebox uses the `bare_metal` deploy strategy which builds on the glibc VM and deploys directly to bare-metal hosts. The automated pipeline works (build succeeds, tarball created) but has two bootstrap issues:

1. **FileTransfer was broken** (fixed in code, but the fix must be deployed to take effect — chicken-and-egg). Initial deploy must be manual.
2. **SSH key symlink** must exist on all servers (`id_ed25519 → exec_key` in `/var/lib/firecracker/ssh/`). Missing on host2 until manually added. Needs Ansible task in the fusebox role.

**Current workaround:** Build manually on glibc VM, SCP to servers, `systemctl restart fusebox`. Once the fixed Fusebox is running on all servers, subsequent deploys should work automatically.

#### Critical: `build_agent_update` strategy broken

The `build_agent_update` deploy strategy in OpsCenter still calls fc-hostd (`host/exec`) which no longer exists. Build agent must be rebuilt manually via SSH to the build VM: `ssh root@172.20.1.11 'bash /build/redeploy-build-agent.sh'`. Needs rewrite to use Fusebox RPC or a direct SSH-based rebuild.

#### Medium: Glibc build agent `mix` not found

The glibc build VM (172.20.1.13) has `asdf` installed but the build agent's `System.cmd("mix", ...)` fails with `:enoent` because `mix` isn't in the PATH when the build agent spawns shell commands. The musl build agent works because it uses the redeploy script which properly sources asdf. The glibc agent needs the same PATH setup in its runtime environment.

#### Medium: fusebox-ctl uses SSH RPC, not Fusebox SSH

`fusebox-ctl ssh <vm> <cmd>` sends an RPC to `Fusebox.SSH.exec/2` which uses Erlang `:ssh` with the configured `ssh_key_dir`. When `FUSEBOX_SSH_KEY_DIR` isn't set, it falls back to `/root/.ssh` (inaccessible to fusebox user). The fix is deployed via env var, but the default should be `/var/lib/firecracker/ssh` in `Fusebox.SSH.ssh_key_opts/0`.

#### Medium: Stale OpsCenter VMs accumulating on servers

Each deploy creates a new VM but old VMs are not cleaned up. Host1 has 5 OpsCenter VMs, host2 has 4. The deploy pipeline stops the "current" VM but doesn't remove old ones. Need a cleanup step or garbage collection for VMs older than N deploys.

#### Low: Tenant servers unreachable via WireGuard

Servers h1 (10.80.3.1) and h2 (10.80.4.1) are not reachable from host1 via WireGuard. Fusebox could not be deployed to them. Needs WireGuard tunnel debugging.

#### Low: Cluster bridge (VXLAN) NIC not created

Fusebox's `--cluster-bridge` option is accepted but doesn't create a second NIC on the VM. VMs that need Erlang clustering use a workaround: `RELEASE_NODE` is set to the fc-bridge IP instead of the VXLAN overlay IP. This works but means no network isolation between cluster traffic and VM traffic.

### Deployment topology (current, 2026-04-04)

```
host1 (10.80.1.1) — ROLE=build_server — Fusebox: manual glibc deploy
  fusebox@10.80.1.1 (BEAM mesh: host2, build_agent, build_agent_glibc)
  ├── ops-center-20260404134514 (172.20.1.12) — OpsCenter (auto-deployed)
  ├── ops-center-vfinal (172.20.1.12) — OpsCenter (legacy, stale)
  ├── build-vm (172.20.1.11) — musl build agent
  └── build-vm-glibc (172.20.1.13) — glibc build agent

host2 (10.80.2.1) — ROLE=compute — Fusebox: manual glibc deploy
  fusebox@10.80.2.1 (BEAM mesh: host1)
  ├── ops-center-20260404134514 (172.20.1.12) — OpsCenter (auto-deployed)
  └── ops-center-vfinal (172.20.1.12) — OpsCenter (legacy, stale)

tenant1 (10.80.3.1) — ROLE=compute, CLUSTER=tenant — UNREACHABLE
  fusebox@10.80.3.1 (BEAM mesh: tenant2)
  └── tenant (172.20.1.5) — Tenant app

tenant2 (10.80.4.1) — ROLE=compute, CLUSTER=tenant — UNREACHABLE
  fusebox@10.80.4.1 (BEAM mesh: tenant1)
  └── tenant (172.20.2.5) — Tenant app
```

**Note:** Multiple stale OpsCenter VMs exist on both servers from previous deploys. Only the latest (`20260404134514`) is registered in Consul and receiving traffic.

### Key configuration (env vars)

| Variable | Purpose | Default |
|----------|---------|---------|
| `FUSEBOX_ROLE` | `build_server` or `compute` | `compute` |
| `FUSEBOX_CLUSTER` | `ops_center` or `tenant` | `default` |
| `FUSEBOX_SSH_KEY_DIR` | SSH key directory for VM access | (none — falls back to priv/ssh or /root/.ssh) |
| `FUSEBOX_BUILD_VM_IP` | Build VM IP for SCP | `172.20.1.11` |
| `CLUSTER_NODES` | Comma-separated peer node names | (required) |
| `RELEASE_COOKIE` | Erlang distribution cookie | (required) |

## Open Questions

1. **VMRegistry convergence on rejoin.** Phoenix Presence works locally when no peers are connected and converges when peers join. The `ClusterConnector` reconnect loop (every 15s) should act as the heartbeat that triggers CRDT replication. Need to verify that Presence delta replication activates on `Node.connect/1` without additional setup. If not, ClusterConnector may need to explicitly notify PubSub of new peer connections.

## Future Enhancements

1. **Epmdless distribution.** All Erlang/Elixir services in the system currently rely on EPMD. Moving to epmdless (`-epmd_module` with static port resolution) would eliminate EPMD as a dependency and reduce attack surface by one port per host. This requires coordinated changes across OpsCenter, Build Agent, Tenant, and Fusebox — not worth doing for the initial rollout. When we do it, all nodes use a fixed distribution port (e.g., 9200) and a custom `:erl_epmd` implementation that returns the static port.

2. **Move Build VM to WireGuard.** Currently Build Agent connects via fc-bridge (`172.20.1.x`). Moving it to the WireGuard mesh would simplify networking — Fusebox could bind distribution to WireGuard only instead of multi-homed. This is a broader infrastructure change.

3. **Count + affinity replaces target_servers.** OpsCenter currently stores an explicit `target_servers` list per project. Future: store just a VM count and affinity rules, let `Fusebox.Scheduler` pick servers. Migration: keep `target_servers` as a constraint during transition, eventually deprecate.
# e2e final test 1775315592
# retry deploy 1775315988
# e2e final 1775317254
