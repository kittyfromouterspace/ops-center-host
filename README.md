# Fusebox (ops-center-host)

Fusebox is the host agent of the OpsCenter stack. It runs on each bare-metal
host and owns:

- **Firecracker micro-VM lifecycle**: start, stop, adopt across restarts,
  pre-booted pools
- **Image assembly**: base images, per-project prebakes, release injection
- **Artifact placement**: release tarballs, env files, bare-metal releases
- **Edge proxy rendering**: HAProxy (or Traefik) backends and routes
- **Storage**: ZFS clones and replication of search-index snapshots

The control plane (`ops-center`) holds desired state and drives Fusebox over
Erlang distribution RPC. Fusebox holds no desired state of its own.

> **Security.** Fusebox is root-equivalent on its host. Read
> [docs/security.md](docs/security.md) before deploying: it covers the
> distribution cookie, firewalling, TLS distribution and the operator
> checklist.

## Requirements

- Linux 5.10 or later (for the `nosymfollow` mount option), x86_64, KVM
- Firecracker, plus the sudo rules in
  [docs/SYSTEMD_PERMISSIONS.md](docs/SYSTEMD_PERMISSIONS.md)
- Erlang/OTP and Elixir as pinned in `.tool-versions`
- Optional: ZFS (clone-based rootfs, replication), HAProxy, Meilisearch

## Build and test

```sh
mix deps.get
mix test
scripts/quality.sh gate   # format, compile, static checks, full suite
MIX_ENV=prod mix release
```

## Configuration

Runtime configuration is read from environment variables, which a release
host normally provides in `/etc/fusebox/env` (mode `0600`). Everything
specific to a deployment is configured here; nothing is built in.

| Variable | Purpose |
|---|---|
| `RELEASE_NODE`, `RELEASE_COOKIE` | Node name (`fusebox@<mgmt-ip>`) and distribution cookie (32 characters or more, **required**) |
| `FUSEBOX_DIST_INTERFACE`, `FUSEBOX_DIST_TLS_OPTFILE` | Distribution listen address; optional TLS distribution |
| `CLUSTER_NODES` | Comma-separated peer nodes |
| `FUSEBOX_ROLE`, `FUSEBOX_CLUSTER` | Host role (e.g. `compute`, `build_server`) and cluster name |
| `FUSEBOX_NODE_MAP` | `name=fusebox@addr,…` host-name → node map |
| `FUSEBOX_HOST_NODE_PREFIX`, `FUSEBOX_HOST_NODE_TEMPLATE` | Optional ordinal naming, e.g. `host` + `fusebox@10.0.{n}.1` |
| `FUSEBOX_BUILD_SERVER_NODE`, `FUSEBOX_BUILD_AGENT_NODE` | Where builds are forwarded and run |
| `FUSEBOX_CONTROL_PLANE_VM_IP` | This host's control-plane VM address (watchdog recovery) |
| `FUSEBOX_BRIDGE_PREFIX`, `FUSEBOX_BRIDGE_HOST_OFFSET` | VM bridge scheme: host N uses `<prefix>.(offset+N).0/24` (default `172.20`, `0`) |
| `FUSEBOX_HTTP_BIND_IP`, `FUSEBOX_HTTP_PORT` | Bridge-side HTTP endpoint for guest readiness and metrics |
| `FUSEBOX_HOST_SSH_PORT` | Admin SSH port on hosts (default 22) |
| `FUSEBOX_EXPECTED_LISTENER_PORTS` | Extra listening ports the security scanner should accept |
| `FUSEBOX_EXTRA_ALLOWED_SERVICES` | Extra systemd units the control plane may drive |
| `FUSEBOX_AUTHORED_BACKENDS` | Tenant backends Fusebox authors as sole HAProxy writer |
| `FUSEBOX_MEILI_SOURCE_SLUG`, `FUSEBOX_MEILI_QUIESCE_COMMAND`, `FUSEBOX_MEILI_RESUME_COMMAND` | Optional index-writer quiesce around search snapshots |
| `FUSEBOX_IMAGE_DIR`, `FUSEBOX_INSTANCE_DIR`, `FUSEBOX_RELEASE_DIR`, `FUSEBOX_ENV_DIR` | On-disk layout |
| `FUSEBOX_MAX_VMS`, `FUSEBOX_TOTAL_MEMORY_MB`, `FUSEBOX_TOTAL_CPU` | Scheduler capacity |
| `OPS_CENTER_HEARTBEAT_URL`, `OPS_CENTER_INTERNAL_TOKEN` | Control-plane heartbeat endpoint and token |
| `VICTORIALOGS_URL` | Log shipping target |

`config/runtime.exs` holds the complete list, including the feature flags.

### Default address plan

Fusebox and OpsCenter share one default plan (OpsCenter: `OpsCenter.Topology`).
Host N (the trailing digits of its name, e.g. `server3`) gets:

| Purpose | Address |
|---|---|
| WireGuard mesh / fusebox node | `10.80.N.1` (`fusebox@10.80.N.1`) |
| VM bridge subnet | `172.20.N.0/24` |
| Bridge gateway (PgBouncer, syslog, init endpoints) | `172.20.N.1` |
| Build-agent VM | `172.20.N.11` |
| Control-plane VM | `172.20.N.12` |

Override the bridge with `FUSEBOX_BRIDGE_PREFIX` / `FUSEBOX_BRIDGE_HOST_OFFSET`
and the mesh with OpsCenter's `:topology` config; keep both sides identical.

## Operating

`scripts/fusebox-ctl` wraps common operations, including `rpc` into the
running node. It reads the cookie from the env file and never puts it on the
command line.

## Documentation

- [docs/security.md](docs/security.md): security model and operator checklist
- [docs/implementation.md](docs/implementation.md): API surface and telemetry events
- [docs/SYSTEMD_PERMISSIONS.md](docs/SYSTEMD_PERMISSIONS.md): required sudo rules

## License

See [LICENSE](LICENSE) and [NOTICE](NOTICE).
