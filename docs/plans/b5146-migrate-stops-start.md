# Plan: a failed migrate stops the start (B-5146)

## Bug

In the BEAM restart script (`elixir_restart_cmd`, phoenix/otp), a failed
`bin/migrate` only writes the tail of migrate.log to stderr. The script then
emits `migrated` and starts the daemon anyway. `start_app` returns `:ok`,
and the new version goes live and counts as healthy on a schema that was
never migrated. Seen with an add-on whose baseline migration failed on
every start; only a lagging-migrations alert hinted at it.

The generic (shim) script already stops: `exit 1` before the daemon.

## Change

- Both scripts exit with **86** when `bin/migrate` fails, before the daemon
  starts.
- The BEAM script first runs its existing heart/beam sweep after migrate:
  a failed migrate's BEAM must not be left behind. It then exits.
- `restart_app` maps exit 86 to `{:error, {:migrate_failed, stderr}}`. The
  stderr carries the migrate.log tail. A swap then fails like any failed
  start: the new version does not go live, and the old VM stays.
- Unchanged:
  - the transcript is still shipped (B-315);
  - without `bin/migrate`, nothing changes;
  - with migrations skipped (B-445: a peer is already healthy on this
    version), nothing changes.

## Tests first (`test/fusebox/vm/migrate_failure_test.exs`)

The real scripts run under `sh`, with `/opt/app` and `/tmp/app` pointed at a
temp dir and the process tools (`pkill`, `pgrep`, `sleep`, `timeout`)
stubbed on PATH:
- BEAM and generic: a failing migrate exits 86 and never calls the daemon;
  a passing migrate reaches the daemon.
- BEAM: the heart/beam sweep still runs after a failed migrate.
- No `bin/migrate`: the daemon starts.
- Skip variant: migrate never runs, the daemon starts.
- `restart_result/1`: exit 86 becomes `{:migrate_failed, _}`; other codes
  stay `{:restart_failed, _}`.
