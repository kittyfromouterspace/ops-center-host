import Config

# B-605 static edge: per-host toggle for the static-config + runtime-state HAProxy
# model. Compile default is false (config.exs); this lets Ansible flip it PER HOST
# via /etc/fusebox/env at the canary cutover without a rebuild. When on, fusebox
# manages tenant `be_<slug>` server-template slots over the socket (no snippet
# file, no reload) instead of authoring services.d files. MUST agree with the
# host's `haproxy_static_edge` (the Ansible static config) — see the runbook
# static-edge-cutover.md.
config :fusebox, :fusebox_static_edge, System.get_env("FUSEBOX_STATIC_EDGE") == "true"

# B-634 (graduated to :authoritative in prod 2026-07-15): after authoring a tenant
# backend, fusebox re-observes loaded HAProxy and, if be_<slug> points at NO live
# VM (the 2026-07-15 myapp 503 class — a reload that returned :ok but did not
# take), re-authors (bounded) then escalates. The compile default (config.exs) is
# :shadow so tests/dev stay observe-only; prod runs authoritative. Off-switch:
# TENANT_BACKEND_VERIFY_MODE=shadow (log only) or =disabled.
tenant_backend_verify_mode =
  case String.downcase(System.get_env("TENANT_BACKEND_VERIFY_MODE") || "authoritative") do
    "shadow" -> :shadow
    "disabled" -> :disabled
    _ -> :authoritative
  end

# B-633 stays OFF (budget 0) until separately graduated; env-flippable here.
tenant_conn_drain_budget_ms =
  String.to_integer(System.get_env("TENANT_CONN_DRAIN_BUDGET_MS") || "0")

config :fusebox,
  tenant_backend_verify_mode: tenant_backend_verify_mode,
  tenant_conn_drain_budget_ms: tenant_conn_drain_budget_ms

config :fusebox,
  role: String.to_atom(System.get_env("FUSEBOX_ROLE") || "compute"),
  cluster: String.to_atom(System.get_env("FUSEBOX_CLUSTER") || "default"),
  http_bind_ip: System.get_env("FUSEBOX_HTTP_BIND_IP") || "127.0.0.1",
  http_port: String.to_integer(System.get_env("FUSEBOX_HTTP_PORT") || "9090"),
  instance_dir: System.get_env("FUSEBOX_INSTANCE_DIR") || "/var/lib/firecracker/instances",
  image_dir: System.get_env("FUSEBOX_IMAGE_DIR") || "/var/lib/firecracker/images",
  release_dir: System.get_env("FUSEBOX_RELEASE_DIR") || "/var/lib/firecracker/releases",
  env_dir: System.get_env("FUSEBOX_ENV_DIR") || "/etc/firecracker",
  ssh_key_dir: System.get_env("FUSEBOX_SSH_KEY_DIR"),
  # B-5179: guest serial console lines leave the host only when "on"
  # (stripped and redacted, best effort). Default: they stay in serial.log.
  forward_serial_logs: System.get_env("FUSEBOX_FORWARD_SERIAL_LOGS") in ["on", "true", "1"],
  # Typed privileged helper (docs/security.md). "off" = previous direct-sudo
  # argv, for hosts whose sudoers policy has not been migrated yet.
  priv_helper:
    if(System.get_env("FUSEBOX_PRIV_HELPER") in ["off", "false", "0"], do: :direct, else: :helper),
  priv_helper_path: System.get_env("FUSEBOX_PRIV_HELPER_PATH") || "/usr/local/sbin/fusebox-priv",
  # B-5119: <project>.internal names in the host's unbound (needs the helper
  # and the control socket the control plane's `unbound` role creates).
  internal_dns_enabled: System.get_env("FUSEBOX_INTERNAL_DNS") not in ["off", "false", "0"],
  internal_dns_socket: System.get_env("FUSEBOX_INTERNAL_DNS_SOCKET") || "/run/unbound.ctl",
  # Host outbound-connection check (docs/security.md). Lists are comma-separated.
  outbound_check:
    [
      mode:
        case System.get_env("FUSEBOX_OUTBOUND_CHECK", "log") do
          "off" -> :off
          "alert" -> :alert
          _ -> :log
        end,
      allowlist:
        System.get_env("FUSEBOX_OUTBOUND_ALLOWLIST", "")
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
    ] ++
      (case System.get_env("FUSEBOX_OUTBOUND_INTERNAL_CIDRS") do
         nil -> []
         v -> [internal_cidrs: v |> String.split(",", trim: true) |> Enum.map(&String.trim/1)]
       end),
  # B-099 deploy load gate: defer a fusebox self-restart when
  # loadavg_1m > deploy_load_factor × cpu_count (default 1.5 → load 12 on 8
  # cores). FUSEBOX_DEPLOY_LOAD_GATE_DISABLED=true forces deploys regardless.
  deploy_load_factor: String.to_float(System.get_env("FUSEBOX_DEPLOY_LOAD_FACTOR") || "1.5"),
  deploy_load_gate_disabled: System.get_env("FUSEBOX_DEPLOY_LOAD_GATE_DISABLED") == "true",
  # B-094: enable the snapshot publisher (detect + distribute Meilisearch
  # snapshots to peers). Off by default; flip MEILISEARCH_SNAPSHOT_PUBLISH_ENABLED.
  meilisearch_snapshot_publish_enabled:
    System.get_env("MEILISEARCH_SNAPSHOT_PUBLISH_ENABLED", "false") == "true",
  # B-2685: optional full receive-base name when it deliberately lives on a
  # different pool from the serving clone (e.g. hot/meili_recvbase).
  meili_recvbase_dataset: System.get_env("MEILI_RECVBASE_DATASET"),
  # Index-writer quiesce around search snapshots (project specific; unset =
  # quiesced snapshots disabled). See Fusebox.ControlPlane.meili_source_settings/1.
  # Extra systemd units the control plane may drive on this host (comma
  # separated), on top of the built-in allowlist in Fusebox.Systemd.
  extra_allowed_services:
    (System.get_env("FUSEBOX_EXTRA_ALLOWED_SERVICES") || "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1),
  meili_snapshot_source: [
    slug: System.get_env("FUSEBOX_MEILI_SOURCE_SLUG"),
    quiesce_command: System.get_env("FUSEBOX_MEILI_QUIESCE_COMMAND"),
    resume_command: System.get_env("FUSEBOX_MEILI_RESUME_COMMAND")
  ],
  allowed_path_prefixes:
    [
      "/var/lib/firecracker/",
      "/etc/firecracker/",
      "/etc/traefik/",
      "/etc/haproxy/",
      "/opt/"
      # B-712 image tests assemble fixture images under the system tmp dir;
      # allow it in the test env ONLY (prod's path fence is unchanged).
    ] ++ if(config_env() == :test, do: ["/tmp/"], else: []),
  # Tenant backends Fusebox authors as sole HAProxy writer (comma separated).
  fusebox_authored_backends:
    (System.get_env("FUSEBOX_AUTHORED_BACKENDS") || "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1),
  bridge_network: [
    prefix: System.get_env("FUSEBOX_BRIDGE_PREFIX") || "172.20",
    host_offset: String.to_integer(System.get_env("FUSEBOX_BRIDGE_HOST_OFFSET") || "0")
  ],
  host_ssh_port: String.to_integer(System.get_env("FUSEBOX_HOST_SSH_PORT") || "22"),
  expected_listener_ports_extra:
    (System.get_env("FUSEBOX_EXPECTED_LISTENER_PORTS") || "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.to_integer(String.trim(&1))),
  # Topology: all optional, no built-in addresses.
  control_plane_vm_ip: System.get_env("FUSEBOX_CONTROL_PLANE_VM_IP"),
  # Public domain of the control plane (Fusebox.Net.ops_center_domain/0: the
  # HAProxy ops_center route, the guest /etc/hosts hairpin, the edge probe).
  # Defaults to the host of OPS_CENTER_URL, which every install already sets.
  ops_center_domain:
    (case System.get_env("FUSEBOX_OPS_CENTER_DOMAIN") do
       v when v in [nil, ""] ->
         case System.get_env("OPS_CENTER_URL") do
           u when u in [nil, ""] -> nil
           u -> URI.parse(u).host
         end

       v ->
         v
     end),
  build_agent_node:
    (case System.get_env("FUSEBOX_BUILD_AGENT_NODE") do
       v when v in [nil, ""] -> nil
       v -> String.to_atom(v)
     end),
  build_server_node:
    (case System.get_env("FUSEBOX_BUILD_SERVER_NODE") do
       v when v in [nil, ""] -> nil
       v -> String.to_atom(v)
     end),
  # `name=fusebox@addr,…` (same format as Fusebox.Client.parse_node_map/1).
  node_map:
    (System.get_env("FUSEBOX_NODE_MAP") || "")
    |> String.split(",", trim: true)
    |> Enum.flat_map(fn pair ->
      case String.split(pair, "=", parts: 2) do
        [name, node] -> [{String.trim(name), String.to_atom(String.trim(node))}]
        _ -> []
      end
    end)
    |> Map.new(),
  host_node_pattern:
    (case {System.get_env("FUSEBOX_HOST_NODE_PREFIX"),
           System.get_env("FUSEBOX_HOST_NODE_TEMPLATE")} do
       {p, t} when is_binary(p) and is_binary(t) -> [prefix: p, template: t]
       _ -> nil
     end)

config :fusebox, Fusebox.Scheduler,
  max_vms: String.to_integer(System.get_env("FUSEBOX_MAX_VMS") || "50"),
  total_memory_mb: String.to_integer(System.get_env("FUSEBOX_TOTAL_MEMORY_MB") || "32768"),
  total_cpu: String.to_integer(System.get_env("FUSEBOX_TOTAL_CPU") || "16")

pool_sizes =
  case System.get_env("FUSEBOX_POOL_SIZES") do
    nil ->
      %{}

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

# Cluster topologies — libcluster handles discovery, connection, and self-healing
cluster_nodes =
  case System.get_env("CLUSTER_NODES") do
    nil ->
      []

    "" ->
      []

    nodes ->
      nodes
      |> String.split(",", trim: true)
      |> Enum.map(&(&1 |> String.trim() |> String.to_atom()))
  end

config :libcluster,
  topologies: [
    fusebox_peers: [
      strategy: Fusebox.ClusterStrategy.StaticNodes,
      config: [nodes: cluster_nodes, polling_interval: 15_000]
    ]
  ]

config :fusebox, Fusebox.VictoriaLogs.Client,
  url: System.get_env("VICTORIALOGS_URL") || "http://127.0.0.1:9428"

config :fusebox, Fusebox.VictoriaLogs.Logger, level: :info

# HeartbeatPump — Fusebox posts a heartbeat to OpsCenter every 10s for
# every VM running on this host. See `Fusebox.HeartbeatPump` for the
# slug-derivation rules and `docs/future-architecture.md` (§2.3).
# Primary endpoint: OpsCenter VM via fc-bridge (bypasses HAProxy).
# Fallback endpoint: public HAProxy URL (used when local OpsCenter is down).
config :fusebox, Fusebox.HeartbeatPump,
  endpoint: System.get_env("OPS_CENTER_HEARTBEAT_URL"),
  fallback_endpoint: System.get_env("OPS_CENTER_HEARTBEAT_FALLBACK_URL"),
  # B-39: the host's own grant when set, else the shared bearer.
  token:
    (case String.trim(System.get_env("OPS_CENTER_HOST_GRANT") || "") do
       "" -> System.get_env("OPS_CENTER_INTERNAL_TOKEN")
       grant -> grant
     end),
  server_name: System.get_env("SERVER_NAME"),
  interval_ms: String.to_integer(System.get_env("HEARTBEAT_INTERVAL_MS") || "10000")

# B-187 (build-agent-zfs-native): slugs whose rootfs is a `zfs clone` of a
# golden zvol snapshot instead of a per-instance sparse `cp`. Ships empty
# (path dark); enable per slug — build_agent first — once proven, by setting
# ZFS_CLONE_ROOTFS_SLUGS (comma-separated) in fusebox.env and restarting fusebox.
config :fusebox,
       :zfs_clone_rootfs_slugs,
       System.get_env("ZFS_CLONE_ROOTFS_SLUGS", "") |> String.split(",", trim: true)

# B-2716: systemd sandbox for firecracker VMMs (ops_center epic B-2709, H4).
# Dark by default. FUSEBOX_VM_SANDBOX in fusebox.env:
#   unset / "off"                  → no sandbox (today's behaviour)
#   "all"                          → every VM
#   "my-app-compute,other-app-"    → VMs whose name starts with a listed prefix
# Takes effect on the next VM start; running VMs are untouched.
config :fusebox,
       :vm_sandbox,
       (case String.trim(System.get_env("FUSEBOX_VM_SANDBOX", "")) do
          "" -> :off
          "off" -> :off
          "all" -> :all
          list -> {:prefixes, String.split(list, ",", trim: true) |> Enum.map(&String.trim/1)}
        end)

# B-2753: run the (sandboxed) firecracker VMM as the dedicated `firecracker`
# user instead of uid 0 — the "drop uid 0" jailer step of B-2716. Dark by
# default. FUSEBOX_VM_SANDBOX_UID in fusebox.env, same value shapes as
# FUSEBOX_VM_SANDBOX:
#   unset / "off"                  → VMM stays root (today's behaviour)
#   "all"                          → every SANDBOXED VM (uid drop requires the
#                                    B-2716 sandbox; without it this is ignored)
#   "reports,..."  → VMs whose name starts with a listed prefix
# Takes effect on the next VM start. Requires the `firecracker` user to carry
# the `disk` group (clone rootfs + sidecar zvols are root:disk 0660) — the
# firecracker Ansible role grants it, so the VMM needs an EMPTY capability set:
# taps are pre-created owned by this user (`ip tuntap add ... user firecracker`)
# and every device it opens is group-accessible.
config :fusebox,
       :vm_sandbox_uid,
       (case String.trim(System.get_env("FUSEBOX_VM_SANDBOX_UID", "")) do
          "" -> :off
          "off" -> :off
          "all" -> :all
          list -> {:prefixes, String.split(list, ",", trim: true) |> Enum.map(&String.trim/1)}
        end)
