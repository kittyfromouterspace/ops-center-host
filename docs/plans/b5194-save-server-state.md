# B-5194: one server-state save for every HAProxy reload (host side)

HAProxy keeps its servers' check state across a reload only if `show servers
state` is written to the `server-state-file` just before the reload
(`load-server-state-from-file global`). Fusebox does that, but only in front of
the reloads it starts itself (`assemble_and_reload`). A reload from Ansible's
handler, from the certbot deploy hook or by hand skips it, and the reloaded
process starts every server DOWN until its checks pass (about 20 s seen on an
install).

The fix puts the save into the HAProxy unit's `ExecReload` (core's haproxy
role), so it runs whoever starts the reload. The save has to stay a single
implementation: under the static edge a raw dump would overwrite the
StaticEdgeCutover seed (B-613), so the save merges, and that logic lives here.
The unit therefore calls Fusebox:

    ExecReload=-… fusebox-ctl eval "Fusebox.HAProxy.save_server_state()"

## This repo

- `Fusebox.HAProxy.save_server_state/0`, public: today's private
  `dump_server_state/0` (Runtime API `show servers state`, merge under the
  static edge, `.tmp` then rename), returning `:ok` or `{:error, reason}`, with
  a warning and `[:fusebox, :haproxy, :server_state_saved | :server_state_failed]`
  telemetry. It must not go through any GenServer: the unit calls it over RPC
  while Fusebox's own `assemble_and_reload` is waiting on `systemctl reload`.
- `assemble_and_reload` keeps its own save before the reload, so hosts whose
  role has not been re-run yet keep today's behaviour. The second save in the
  unit is the same merge and changes nothing.
- A failed save never blocks a reload: the unit line carries `-`, and the
  function never raises.

## Tests first

With a fake Runtime API socket (a local Unix listener that answers one
command):

- file model: the live dump replaces the state file;
- static edge: the dump is merged with the existing file (a seeded slot
  survives);
- socket absent, or empty answer: `{:error, _}` and the existing file is left
  as it was, with no `.tmp` left behind.

## Core side

See core `docs/plans/b5194-haproxy-reload-saves-state.md`.
