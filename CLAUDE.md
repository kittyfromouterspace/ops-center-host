# CLAUDE.md

Guidance for coding agents working in this repository. See also `AGENTS.md`
and `docs/security.md`.

## What this is

Fusebox is the host agent of the OpsCenter stack: a BEAM daemon that runs on
each bare-metal host, manages Firecracker micro-VMs, images, storage and the
edge proxy, and is driven by the control plane over Erlang distribution RPC.
It holds no desired state of its own.

## Principles

- **Argv, never a shell.** External programs run through `System.cmd/3` with
  explicit argument lists. Prefer native calls (`File`, `:ssh`, `:erl_tar`,
  `Req`) where they exist.
- **Validate at the boundary.** Names, domains, paths and hashes arriving
  over RPC go through `Fusebox.Validate` before they reach a path, a rendered
  config file or a command. The daemon is root-equivalent.
- **Tenant data is untrusted.** Release tarballs, package manifests, guest
  root filesystems and guest console output are attacker-controlled.
- **Secrets are written 0600 from the first byte** (`Fusebox.SecureFile`);
  scratch directories come from `Fusebox.TmpDir`.
- **Telemetry everywhere.** Operations emit `[:fusebox, <module>, <action>]`
  `:telemetry` events.
- **Never bind on public interfaces.** Distribution and HTTP bind to the
  management/bridge addresses only (see `docs/security.md`).

## Commands

```bash
mix deps.get
mix test                       # full suite
mix test path/to/test.exs:42   # one test
mix format
scripts/quality.sh gate        # merge guard
```

## Workflow

- Write a failing test before fixing a bug or adding behaviour.
- Keep deployment-specific values (addresses, ports, project names) in
  configuration, never in code or comments.

## Design reference

`docs/implementation.md` (API surface, telemetry events) and
`docs/SYSTEMD_PERMISSIONS.md` (required sudo rules).
