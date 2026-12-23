# B-5194: the server-state save writes only a real dump (host side)

B-5194 began as "reloads outside Fusebox skip the server-state save". The real
cause turned out to be in core: the role's handler and the certbot hook reloaded
a stale assembled `haproxy.cfg`. Core now reloads through
`assemble_and_reload` (`haproxy-reassemble`, core
`docs/plans/b5194-haproxy-reload-through-fusebox.md`), which saves first.

What remains here is a fix found on the way. The pre-reload save wrote any
non-empty answer from the Runtime API to the state file, so an error text
("Permission denied", "Unknown command") would replace it, and HAProxy would
load that.

## Change

- `Fusebox.HAProxy.save_server_state/0` replaces the private
  `dump_server_state/0`. It is public so it can be tested and called over
  `fusebox-ctl eval` during triage.
- It writes the file only when the answer starts with the version line `1`.
- It returns `:ok` or `{:error, reason}`, never raises, logs a warning on
  failure, and emits `[:fusebox, :haproxy, :server_state_saved |
  :server_state_failed]`.
- The static-edge merge (B-613) and the temp-file-then-rename are unchanged.
  `assemble_and_reload` still ignores the result, so a failed save never
  blocks a reload.

## Tests first

With a fake Runtime API socket:

- file model: the dump replaces the file;
- static edge: the dump is merged and the seed survives;
- no socket, an empty answer, or an answer that is not a dump: `{:error, _}`
  and the file is unchanged;
- telemetry is emitted for both outcomes.
