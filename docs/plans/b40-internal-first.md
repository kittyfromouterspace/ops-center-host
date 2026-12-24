# B-40: host agents reach OpsCenter over the mesh first

## Problem

Several fusebox callers post to `/api/internal/*` only through the
configured public URL (`OPS_CENTER_URL` / `OPS_CENTER_HEARTBEAT_URL`). The
call leaves the host over the internet and comes back to the edge with the
host's public address as source. That blocks the edge rule that serves
`/api/internal` only to internal sources. The callers:

- `HostFactsPump`: host facts and watched units (the configured endpoint and
  fallback only);
- `Security.Reporter`: security events and artifact inventory
  (`OPS_CENTER_URL` only);
- `TelemetryForwarder`: this host's own ops_center VMs first, but never the
  peers'. A host without an ops_center VM goes public.

The heartbeat pump already does the right thing (B-142, B-1314): this host's
ops_center VMs first, then the VMs that clustered fusebox peers see (reached
over the mesh), and only then the configured URLs.

## Fix

1. `Fusebox.OpsCenterUrls`:
   - `candidates(path, bases)`: internal URLs for `path`
     (`HeartbeatPump.any_ops_center_urls/1`: local VMs, else peers' VMs),
     then each configured base with `path`, blanks dropped, deduplicated;
   - `post_first(urls, fun)`: try each URL until one returns `:ok`, then
     return `:ok`, or the last error.

   The `:fusebox, :internal_ops_center_urls` setting (a function) replaces
   the lookup in tests.
2. `Security.Reporter.send_batch/1` and `send_inventory/1` post through
   `candidates/2`. A missing URL (no internal VM and no configured URL) still
   returns `{:error, :missing_url}`.
3. `HostFactsPump.endpoints/1` puts the internal host-facts URLs first.
   Watched units derive from the same list, so they follow.
4. `TelemetryForwarder` uses `any_ops_center_urls/1` instead of
   `direct_ops_center_urls/1`, so a host without its own ops_center VM asks
   its peers.

Deployment callbacks (`CallbackClient`) are out of scope. OpsCenter passes
their URL per deployment.

## Rollout (owner steps, in the mgmt repo)

1. Release, then roll out fusebox.
2. Watch the edge log for 24 h. It should show no `/api/internal` calls from
   the servers' public addresses.
3. Then set `haproxy_internal_api_sources` and turn
   `haproxy_internal_api_fleet_only` back on (B-40 steps 3 and 4).

## Tests (first, failing)

- `OpsCenterUrls.candidates/2`: internal first, then configured; blanks and
  duplicates dropped; trailing slash on a base handled; no internal and no base
  gives `[]`.
- `post_first/2`: stops at the first `:ok`; returns the last error when all
  fail.
- `HostFactsPump.endpoints/1`: the internal URL comes first, then the configured
  primary and fallback.
- `Security.Reporter`, with a local Bandit server as the internal URL and a dead
  port as the configured one: the batch and the inventory reach the internal
  server.
