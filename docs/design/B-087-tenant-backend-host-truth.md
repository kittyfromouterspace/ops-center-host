# B-087 — Fusebox self-heals tenant HAProxy backends from its own ground truth

**Status:** Phase 1 implemented (additive runtime self-heal, flag OFF by default).
Phase 2 (fusebox becomes sole *file* writer, deriver stands down per slug) deferred.
**Repo:** fusebox. No ops_center change in Phase 1.

## The residual problem (2026-07-11)

`66d2615` fixed the port-0 *amplifier* (a portless `server … :0` line made HAProxy
reject the whole config as fatal → every reload on the host failed → all backends
went stale). Deployed fleet-wide 2026-07-10 07:47 UTC. Yet `HaproxyBackendStale`
503s persist after it — `forge.example.com` 2026-07-10 14:43, `api.myapp.com`
2026-07-11 06:13 — "app healthy, edge 503" during a rolling swap.

Residual root: for **tenant** backends, each host's `be_<slug>` learns the PEER
host's new VM IP only through `peer VM boots → in-VM heartbeat →
ReplicaState.observed_ip → HAProxyDeriver → register_service RPC → this host`.
The peer reaps its old VM before that chain repoints this host's peer slot, so the
edge 503s for requests it load-balances to the peer.

## Why not just have fusebox author the backend (like `be_ops_center`)?

`be_ops_center` is fusebox-authored from cluster ground truth and has no such
window. But making fusebox a second **file** writer of a tenant `be_<slug>` is
unsafe: during the swap window fusebox (fresh kernel truth) and the deriver
(stale `observed_ip`) **disagree**, so they fight over the snippet → HAProxy
reload storm (itself a historical 503 cause). Two file writers of one backend can
only coexist if they always agree — which is exactly false in the window we care
about. So Phase 1 does **not** write files.

## Phase 1 — runtime-only self-heal (what shipped)

`Fusebox.BackendRepointer` (GenServer, 15 s tick + swap nudge). Leaves the snippet
**files** to the deriver; only live-patches the running backend's server ADDRESS
via the HAProxy **Runtime API** (`set server <b>/<s> addr <ip> port <p>`) — the
automated form of the 2026-06-09 manual `set server addr` recovery. No file write,
no reload, no flip-flop.

Each tick it builds, from local + peer `KernelTruth.scan` (RPC), the currently-
running **web** VM IPs per project (`slug_and_placement_from_vm_name == {slug,
"default"}` — excludes heartbeat-only ingest/build/parse and `ops_center`),
keyed by fc-bridge host (3rd octet). For each loaded slot in `be_<slug>` whose
address is **not** a currently-running web IP on that slot's host, it repoints the
slot to the live IP. HAProxy's own health check still gates traffic, so pointing
at a still-booting new VM is safe — and strictly better than a reaped, dead IP.

**Decision rule** (pure `plan_repoints/2`, unit-tested): repoint a slot iff it has
a real port, its host has ≥1 running web IP, and its address is not already one of
them; target = lowest-sorted live IP on that host (deterministic → both edges
converge). Slots with a transient `-`/0 port are left alone.

**Swap nudge:** `start_vm_for_version` (new web VM up) and `stop_vm_for_version`
(old VM reaped) `:rpc.cast` every PEER fusebox to `repoint_slug/1` immediately, so
the peer edge repoints within the swap rather than at the next tick.

### Membership rule

Web role ⟺ `default` placement: the web VM is `<slug>-<hash>`; co-located non-HTTP
roles are `<slug>-<role>-<hash>` (heartbeat, no listener).
`HeartbeatPump.slug_and_placement_from_vm_name/1` inverts the name via env-file
existence. Holds for the whole current fleet; a heartbeat-only sibling is never
pulled into an HTTP backend.

## Safety / bounds

- **OFF by default** (`config :fusebox, :backend_repoint_enabled, false`) — ships
  dark, enabled per observation. `ops_center` excluded (own pump). Non-HAProxy
  (build) hosts skipped. Crash-safe per tick.
- **Runtime-only ⇒ no flip-flop.** The deriver keeps owning the file; a repoint is
  a live patch. An *unrelated* HAProxy reload (deriver writing some other
  project's file) reloads every backend from disk and can revert a repoint to the
  file's stale address — the next tick (≤15 s) re-applies it, and the swap nudge
  applies it instantly. Drift is bounded, self-correcting; it never storms.
- Never empties a backend or removes a slot; only repoints an existing slot's
  address to a *running* IP. If a host has no running web VM, the slot is left for
  HAProxy's health check (no repoint-to-nothing).

## Acceptance (Phase 1)

- Flag off → zero behaviour change.
- Flag on → a peer swap's stale slot is repointed to the live web VM within one
  tick (≤15 s), instantly via the swap nudge — no file write, no reload, sourced
  from kernel truth not `observed_ip`.
- Never repoints into a heartbeat-only sibling; never repoints to a non-running
  IP; deterministic target across edges. Pure decision unit-tested (11 cases).

## Phase 2 — the durable single-writer end-state (machinery shipped dark 2026-07-11)

Fusebox authors the tenant `be_<slug>` **file** from its own cluster ground truth
(generalizing the proven `be_ops_center` path) and the OpsCenter `HAProxyDeriver`
stands down for that slug — **exactly one writer per backend**, so none of the
Phase-1 flip-flop hazard. Per-slug rollout.

### The two hard questions, resolved

1. **Domain ownership.** Domains/port/health-path are OpsCenter routing facts.
   Fusebox reads them from the **existing on-disk snippet** (`# ROUTE:` comments,
   `server` ports, `option httpchk`): seeded by the deriver's last write *before*
   cutover, then self-perpetuating (fusebox reads back its own lines).
   `register_tenant_cluster/1` **no-ops until routing is established** (no snippet
   / no domains), so a cutover can never blank a backend. Domain *changes* after
   cutover are a follow-up (rare; a one-shot deriver→fusebox push).
2. **Writer-set coordination.** A config allowlist, `:fusebox_authored_backends`,
   set identically in **both** repos (default `[]`). Fusebox authors the slugs in
   its list (`Fusebox.TenantBackendAuthor`, 30 s pump + start/reap hook); the
   deriver's `syncable?/1` excludes the slugs in *its* list. Same set → one writer.

### Components (all shipped dark — empty allowlist ⇒ no behavior change)

- **fusebox** `Fusebox.HAProxy.register_tenant_cluster/1` — full-config render
  (cookie affinity + `check` + all healthy web replicas across both hosts) via
  `register_service/1` under the single id `slug`; servers from local + peer
  `BackendRepointer.local_web_ips` (the `{slug,"default"}` web filter); domains/
  port/health from the snippet; peer-RPC failure preserves peer entries.
- **fusebox** `Fusebox.TenantBackendAuthor` — pump + `maybe_author/1` swap hook,
  gated by `:fusebox_authored_backends`.
- **ops_center** `HAProxyDeriver.syncable?/1` — excludes `:fusebox_authored_backends`.

### Per-slug cutover (a config flip, watched)

1. Add the slug to `:fusebox_authored_backends` in **both** repos.
2. **Deploy fusebox first** — it starts authoring `be_<slug>` from the deriver's
   still-live routing (both now write the same content → converge, low churn).
3. **Deploy ops_center** — the deriver stops authoring the slug. One writer.
4. Verify + soak (a swap holds all domains, 0 × `HaproxyBackendStale`), then next
   slug. Order: **wiki** (low traffic) → soak → `my_app` → … → retire the
   deriver's tenant authoring entirely.

Rollback = remove the slug from both allowlists + redeploy (deriver resumes).
