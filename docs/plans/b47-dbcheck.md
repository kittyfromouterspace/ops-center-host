# B-47: Fusebox.DbCheck — the host agent's view of the database failover checker

The control plane's reboot waves must move a MySQL primary and a Redis
master off a host before rebooting it, and wait for them to rejoin
afterwards. The control plane's guest cannot reach the mesh-only Sentinels or
the database check service; the host agent can, locally.

`Fusebox.DbCheck` talks to the database check service on
`http://127.0.0.1:8011` (configurable: `:dbcheck_url`), over loopback only:

- `health/0`: `GET /health`, the MySQL and Redis facts of this host.
- `sentinel/0`: `GET /redis/sentinel`, the local Sentinel's master and quorum.
- `promote_mysql/0`: `POST /mysql/promote`, make this member the primary.
- `failover_redis/0`: `POST /redis/failover`, a Sentinel failover.

Results: `{:ok, body}`; `{:error, :not_running}` when nothing listens (the
host runs no failover service); `{:error, {:http, status, body}}` for a
refusal; `{:error, reason}` otherwise. Telemetry
`[:fusebox, :db_check, <action>]`. No arguments arrive over RPC, so nothing
needs validating. Tests: `Req.Test` stub (`:dbcheck_req_options`).
