# B-5299 (host): control-plane locks are not force-released mid-operation

## Problem

`Fusebox.LockManager` force-releases every lock held longer than 120 s
(checked every 30 s). That guard exists for hung remote RPCs and missed
`:DOWN` messages. But `ControlPlane.apply_config`, `apply_version`,
`apply_version_bare_metal` and `start_vm_for_version` hold
`{:control_plane, slug}` for their whole run: env write, VM restart,
migrations, health gate. Those legitimately take several minutes. On a
rollout on 2026-12-24 every attempt of one project's `apply_config` (about
5 min each) had its lock force-released ~135 s in. That opened the project
to a second control-plane operation while its VM was still restarting.

## Change

- A lock carries its own stale TTL: `acquire/3` and `with_lock/4` take
  `stale_after_ms:`. The default stays 120 s, so every other lock behaves as
  before. `lock_info/1` reports the TTL.
- The four control-plane operations take `{:control_plane, slug}` with a
  15-minute TTL, above their worst case. A crashed holder is still released at
  once through its monitor; the TTL only bounds a hung one.

## Tests first

- A lock with a short `stale_after_ms` is force-released by the stale check,
  and one with a long TTL is kept.
- A lock taken without the option still reports the 120 s default.
- `apply_config` holds `{:control_plane, slug}` with a TTL above 300 s (an
  adapter stub reads `lock_info` during the restart).

## Decisions during the build

- **An explicit option, not a rule by lock name.** `with_lock/4` and
  `acquire/3` take `stale_after_ms:`, so each caller states what it needs and
  every lock that doesn't still gets the 120 s default.
- **15 minutes for the four `{:control_plane, slug}` uses.** Core gives up on
  the RPC after 300 s, but the host keeps going and must stay fenced until it
  finishes.
- **Fixed in passing:** the force-release warning logged `held_since` (a
  monotonic timestamp) as `held_ms`. It now logs the real held time and the
  TTL.
- **Left alone:** `{:distribute, …}` and the `{:meili_*}` locks can also run
  long under the 120 s default. They don't fence a VM restart, so they're a
  follow-up rather than part of this fix.

## Added: a config apply that cannot hang past the caller

Evidence from the same rollout: two of three `apply_config` attempts on a
generic-stack (non-BEAM) project hung right after the env push, until the
control plane's 300 s RPC gave up. The host's restart allowed 600 s.

- **Generic restart script:** `bin/migrate` (480 s), `bin/prestart` (240 s)
  and `bin/<release> daemon` (60 s) run under `timeout`. The daemon gets
  `</dev/null` and its output goes to `$RELEASE_TMP/daemon.log`, so a child
  that keeps the exec's stdout/stderr open no longer holds the SSH exec open
  (BEAM's `run_erl` detaches, which is why the Elixir path never hit this). The
  test reproduces the hang: a daemon whose child sleeps 6 s held the script
  6 s before the fix.
- **`apply_config` restarts within 240 s** unless the caller passes its own
  `:timeout`. A longer restart then fails on the host, the env rollback runs,
  and the control plane gets the real error instead of a bare `:timeout`.
- **`DefaultAdapter.restart_vm` forwards `:run_migrations` and `:timeout`**
  through a public `restart_opts/1`. Before, it dropped both, so every config
  apply ran migrate and prestart. Whether core asks to skip migrations is B-51
  (ops-center session), which builds on this forwarding.
