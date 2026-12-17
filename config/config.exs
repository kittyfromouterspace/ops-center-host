import Config

config :fusebox,
  generators: [timestamp_type: :utc_datetime]

# Fleet MTU anchor (B-655) — the single source of truth for every VM/bridge MTU.
# wg0 is the physical ceiling (WireGuard's built-in 1420 default = 1500 − 80B
# overhead). `Fusebox.Net` derives guest eth0 (= this) and eth1/VXLAN (= this −
# 50). Mirrors `wireguard_mtu` in the Ansible group_vars/all.yml. The host-side
# nftables MSS clamp reads wg0's live MTU via `rt mtu`, so it needs no constant.
config :fusebox, :wireguard_mtu, 1420

# Disable os_mon's external port programs. cpu_sup/memsup spawn helper binaries
# that die under heavy host load (a saturated CPU + page-cache spike during a VM
# rootfs copy starves them); os_mon then restart-escalates past its supervisor
# intensity and crashes the whole fusebox node — the 2026-06-05 build-pipeline
# crash-loop (fusebox restarted 16× in 30 min, blocking every swap).
# Fusebox.Telemetry reads host CPU/mem/disk/load from /proc directly, so these
# services are unused. See B-095.
config :os_mon,
  start_cpu_sup: false,
  start_memsup: false,
  start_disksup: false

# B-094: the snapshot publisher watches the host Meilisearch snapshot dir and
# content-addresses + distributes new snapshots to peers. Off by default (flip
# via MEILISEARCH_SNAPSHOT_PUBLISH_ENABLED in runtime.exs, or per-host config).
config :fusebox, :meilisearch_snapshot_publish_enabled, false

# B-087 (Phase 1): let Fusebox.BackendRepointer live-patch stale tenant backend
# server addresses to kernel-truth IPs via the HAProxy Runtime API (no file write,
# no reload) to close the reaped-IP-during-swap 503 window. Steady state is a
# no-op; runtime-only (no reload).
# The tick + swap nudge self-skip non-HAProxy hosts (build hosts) via haproxy_host?.
config :fusebox, :backend_repoint_enabled, true

# B-087 Phase 2: slugs whose HAProxy backend Fusebox authors as SOLE writer
# (Fusebox.TenantBackendAuthor). The control plane's HAProxy deriver must
# exclude the SAME set. Empty [] = the deriver authors and Fusebox only
# runtime-repoints. Per-slug cutover: add the slug here AND in the control plane
# config, deploy Fusebox first. Set per deployment (FUSEBOX_AUTHORED_BACKENDS).
config :fusebox, :fusebox_authored_backends, []

# B-634: after fusebox authors a tenant backend it VERIFIES the reload actually
# took — re-observes loaded HAProxy (`show servers state`) and confirms be_<slug>
# points at a live VM. Catches "register returned :ok but the reload didn't take /
# was clobbered by a concurrent writer" (a backend that loaded only reaped IPs →
# L4CON → 503 while the app was healthy at the new IPs, nothing re-checked). :shadow = log + telemetry only (ships dark); :authoritative
# = re-author on divergence (bounded) then escalate. Graduate per manifest §1.6.
config :fusebox, :tenant_backend_verify_mode, :shadow

# B-633: connection-aware reap. Before stopping the OLD VM on a swap, put its
# be_<slug> server into HAProxy `:drain` (stops NEW traffic, keeps existing) and
# wait up to this many ms for its in-flight sessions (`scur`) to reach 0 — so a
# long request finishes instead of being severed at reap. 0 = disabled (ships
# dark; stop_vm behaves exactly as before). When enabling, keep this BELOW the
# reconciler's stop_vm RPC budget (30s, manifest §3.4) — e.g. 15000–20000 —
# or the reap RPC times out. Host-local (drains this HAProxy's server for the
# old IP); reconnect-tolerant streams (LiveView/SSE) reconnect after the budget.
config :fusebox, :tenant_conn_drain_budget_ms, 0

# Logger configuration
config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:vm, :module, :peer, :action, :service]

# Add VictoriaLogs logger handler
config :fusebox, :logger, [
  {:handler, :victoria_logger, Fusebox.VictoriaLogs.Logger, %{}}
]

import_config "#{config_env()}.exs"
