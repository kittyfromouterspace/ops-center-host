# B-39 (host): fusebox presents its own grant

OpsCenter (core B-39) can seat one `host_observation` grant per server from
the SHA-256 of its token. Each host holds the plaintext. This change makes
fusebox send it when it's set, and keeps the shared bearer as the fallback
until it's retired.

- `Fusebox.InternalToken`: `OPS_CENTER_HOST_GRANT` first, then the existing
  chain (`:internal_api_token`, `OPS_CENTER_INTERNAL_TOKEN`,
  `INTERNAL_API_TOKEN`). That covers telemetry, security events and the
  artifact inventory.
- `HeartbeatPump` and `HostFactsPump`: the pump block's `token` reads
  `OPS_CENTER_HOST_GRANT` first, then `OPS_CENTER_INTERNAL_TOKEN`
  (`config/runtime.exs`).
- Deploy callbacks keep the token OpsCenter passes per deployment.

Tests: InternalToken picks the host grant over the shared bearer, skips a
blank one, and still falls back.

Rollout (owner): seat each host's hash in OpsCenter (`register_host_grant`),
deliver the token with the host role as `OPS_CENTER_HOST_GRANT`, then watch
OpsCenter's `internal shared bearer used` log for that host's address.
