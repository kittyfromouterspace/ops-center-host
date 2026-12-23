# Host agent security model

Fusebox runs on every fleet host and manages micro-VMs, images, storage and
the edge proxy. It runs as an unprivileged account; the privileged operations
it needs go through a root-owned helper with typed subcommands (see
"Privileged helper"). Treat a compromised agent as close to host compromise
anyway: the remaining residuals are listed below. This document lists what
protects it and what the operator must provide.

## Erlang distribution

The control plane, the build agent and peer hosts reach Fusebox over Erlang
distribution. Anyone who holds the cookie and can reach the port can run
arbitrary code as the Fusebox user.

- **Cookie.** Set `RELEASE_COOKIE` in `/etc/fusebox/env` to at least 32
  random characters (`openssl rand -base64 48`). The release refuses to start
  a daemon without it, or with a short or well-known value, instead of
  falling back to the build-time `releases/COOKIE` that ships in every
  tarball. Keep `/etc/fusebox/env` mode `0600`.
- **Listen address.** `rel/env.sh.eex` binds distribution and epmd to one
  address: `FUSEBOX_DIST_INTERFACE` (IPv4) if set, otherwise the host part of
  `RELEASE_NODE` when it is an IPv4 literal (e.g. `fusebox@10.0.0.1`).
- **Firewall.** Narrowing the listener is not authentication. Allow TCP
  4369 (epmd) and 9200–9210 (distribution) only from the management network
  (control plane, build agent, peer hosts). Never expose them to guests on
  the VM bridge or to the internet.
- **TLS (recommended on untrusted links).** Set `FUSEBOX_DIST_TLS_OPTFILE` to
  an `ssl_dist` options file to switch to `inet_tls`. Every peer — control
  plane, build agent, other hosts — must use TLS distribution as well;
  `fusebox-ctl` picks the setting up from the env file. See the OTP guide
  "Using TLS for Erlang Distribution" for the options file format and use
  mutual certificate verification (`verify_peer`,
  `fail_if_no_peer_cert`).
- **`fusebox-ctl`** passes the cookie through a `0600` args file, never on
  the command line.

### Trusted subnets

Distribution and the init HTTP endpoint trust only the WireGuard mesh
(`10.80.0.0/16` by default), each host's VM bridge (`172.20.N.0/24`)
and loopback. If you change the address plan (see the README), change the
firewall rules and `FUSEBOX_BRIDGE_*` together.

## Tenant input

Everything that comes from a tenant release is untrusted:

- **Package manifest** (`/opt/app/.fusebox-packages`): package names must
  match an Alpine-name allowlist and reach `apk` as argv, never a shell.
  `DOWNLOAD` lines need an `https` URL, a sha256 pin, an absolute destination
  without `..`, and a mode without setuid/setgid/sticky or world-write bits.
  Any invalid line rejects the manifest and fails the image assembly.
- **Release tarball**: `:erl_tar` refuses symlinks that leave the extraction
  directory; the env hooks only write a regular `env.sh`.
- **Names and domains** arriving over RPC are validated by
  `Fusebox.Validate` before they reach file paths, rendered proxy
  configuration or commands.

## Guest filesystems

A persistent VM reuses its root filesystem, so its contents are controlled
by the guest. Before boot the host mounts it with
`nosymfollow,nosuid,nodev` (Linux ≥ 5.10) and checks each write target for
symlinked components, so a symlink planted by the guest cannot redirect the
host's writes.

## SSH into guests

Each VM gets a fresh client keypair in its instance directory on every start.
Guest host keys are pinned trust-on-first-use for the VM's lifetime: the first
fingerprint is stored next to that keypair and a different key afterwards is
refused, so a guest that takes over another VM's IP cannot impersonate it.
Connections without a per-VM directory (legacy fleet key, bare-metal
targets) do not verify host keys; keep those on a trusted network.

## Scratch directories and secret files

Mount points and extraction directories under the system tmp dir get a fixed
prefix (matched by the privileged helper and the orphan sweep) plus 128 random bits,
and are created exclusively with mode `0700`. Env files and other secrets are
written to a `0600` temp file and renamed into place; a path whose components
below the allowed prefix include a symlink is refused.

Package checks inside an image use `chroot <mnt> apk …` as argv and binary
checks use plain `lstat` lookups; the host no longer needs a
`chroot /tmp/fusebox-mount-* /bin/sh -c *` sudo grant.

## Privileged helper

`priv/bin/fusebox-priv` is installed root-owned (`0755`) at
`/usr/local/sbin/fusebox-priv`, with its configuration in
`/etc/fusebox-priv.json` (root-owned, not group/world-writable). The sudoers
policy grants the agent `fusebox-priv *` instead of wildcard grants on
`mount`, `umount`, `chown`, `cp`, `mkdir`, `chmod`, `chroot`, `dd`, `zfs`,
`systemd-run`, `ip` and `bridge`. The helper is standard-library Python 3
started with `python3 -I` (environment and user site ignored); every
subcommand parses its arguments strictly and either executes one fixed argv
without a shell or does the work natively. Anything else exits 64 before
anything runs.

| Subcommand | What it allows |
|---|---|
| `mount`, `umount`, `umount-lazy` | ext4 only; mount points must be the agent's private scratch directories (`<tmp>/fusebox-{mount,env,verify}-<id>`, not symlinks); options are fixed per kind (`nosymfollow,nosuid,nodev` for guest injection, `nosuid` for assembly, read-only for verification); sources are zvols under the configured prefixes, or regular files in the data root or owned by the caller |
| `chown-tree` | a mounted assembly scratch directory, to the caller or to root |
| `chown-path` | a path strictly inside a configured chown root (default: the data root and the release staging directory), to a named non-root user and group (`chown -R -P`) |
| `mkdir-in`, `install-file`, `chown-in` | writes inside a mounted guest injection directory, walked component by component with `O_NOFOLLOW`; traversal, absolute paths and symlinked components or targets are refused; modes from a fixed set |
| `apk` | `chroot <assembly mount> apk info [-e] <pkg>`, `apk update`, `apk add --no-cache <pkgs>` with validated package names |
| `dd-zvol`, `zfs-*` | datasets and zvols strictly below the configured prefixes; fixed flags per operation |
| `vm-start` | `systemd-run` with a fixed unit prefix, slice and description, an allowlist of properties (no `Exec*`, `User` only the VMM user, writable paths only below the instance directory), the pinned VMM binary and allowlisted VMM flags (no `--no-seccomp`, no custom seccomp filter) |
| `tap-add`, `tap-del`, `link-*`, `bridge-isolate`, `fdb-replace` | only agent-owned tap names (`tap-*`, `cl-*`, `t-*`) and configured bridge names |
| `dns-list`, `dns-add`, `dns-clear` | `unbound-control` on the configured control socket: list local data; add or remove a TTL-30 A record for a single-label `<label>.internal` name, pointing only at an address inside the configured `dns_subnets` (none configured: every add is refused). Used by `Fusebox.InternalDns` to keep `<project>.internal` on the running VMs |

`--dry-run` prints the argv and runs nothing. `--config` is honoured only
with `--dry-run` or when not running as root, so it cannot widen a sudo
call. The test suite drives the real helper (`test/fusebox/priv_helper_test.exs`).

`FUSEBOX_PRIV_HELPER=off` makes the agent use the previous direct `sudo`
argv (one release, for hosts whose sudoers policy is not migrated yet).

Residuals, stated plainly:

- **VMM as root.** Unless `vm_require_nonroot` is set (and the agent runs
  VMs with the dedicated user), the VMM runs as root, and the agent drives
  its API: it chooses which host files are attached as guest drives. Run
  VMs non-root to close this.
- **Package installation.** `apk add` runs maintainer scripts as root inside
  the assembly chroot, and a chroot is not a security boundary. Image
  contents (base image and package repositories) are a trust input.
- **Assembly mounts keep device nodes** (`nodev` would break package scripts
  that use `/dev/null`) while the tree is owned by the agent. Do not
  assemble from untrusted base images.
- Exact-argv grants stay in sudoers (named unit restarts, the reboot rung,
  `nft -c`, package updates, certificate issuance, search-index replication
  `zfs send|recv`); see `docs/SYSTEMD_PERMISSIONS.md`.

## Host outbound connections

The periodic security scan checks connections the host itself opened
(`ESTABLISHED`/`SYN_SENT` sockets whose local port is not a listener, so
clients of the edge proxy are not mistaken for outbound traffic). Loopback,
link-local and the internal ranges are skipped; everything else must match
the destination allowlist. Guest egress is NATed and is not seen here.

| Variable | Meaning |
|---|---|
| `FUSEBOX_OUTBOUND_CHECK` | `off`, `log` (default: log and telemetry only), `alert` (a `host_unexpected_outbound` warning per destination) |
| `FUSEBOX_OUTBOUND_ALLOWLIST` | comma-separated `cidr`, `cidr:port` or `[v6cidr]:port` (object storage, code host, ACME, package mirrors, …) |
| `FUSEBOX_OUTBOUND_INTERNAL_CIDRS` | comma-separated internal ranges to skip; default the guest bridge `/16` — add the mesh range |

Run `log` for a while and build the allowlist from what it reports before
switching to `alert`.

## Guest console output

Guest serial output stays on the host by default: it is written to the
VM's `serial.log`, readable on the host (`Fusebox.VM.logs`) and in the boot-failure
diagnostic. Reads are capped per poll and the file is truncated when it
grows past its limit, so a guest cannot exhaust host disk or memory.

The control plane sets a console mode per VM (deploy option `console_logs`,
default per stack, see the core repository's `docs/profiles.md`): `all`
forwards every line; `system` forwards everything except the app's own
logger lines (time + `[level]`), which apps that ship their own logs have
already sent, so kernel messages, start-script output and crash output still
arrive; `off` forwards nothing. `FUSEBOX_FORWARD_SERIAL_LOGS=on` forwards
every line of every VM on the host. Forwarded lines go to the log store.
They are stripped of ANSI codes and redacted first (values after
password/secret/token-style keys, `Authorization` headers, passwords in
URLs, common token shapes, key material), but redaction of free text is best
effort: an application that prints a secret with no recognisable key or
shape leaks it. Applications should ship their own logs and must not print
secrets to stdout/stderr.

## Operator checklist

- [ ] `fusebox-priv` installed root-owned with `/etc/fusebox-priv.json`
      (`data_root`, `scratch_roots`, `zfs_prefixes`, `firecracker_bin`)
      and the sudoers policy granting only `fusebox-priv *` for the covered
      operations
- [ ] `RELEASE_COOKIE` set, ≥ 32 random characters, env file `0600`
- [ ] Distribution and epmd ports firewalled to the management network
- [ ] TLS distribution configured where the management network is not
      private
- [ ] Linux ≥ 5.10 on hosts (for `nosymfollow`)
- [ ] Anti-spoofing on the VM bridge (each tap may only use its own MAC/IP)
