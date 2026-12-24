# B-46: background process supervisor (host side)

Core declares background processes per project; the full design is in the
core repo, `docs/plans/b46-background-processes.md`. This repo adds:

- `priv/procsup/procsup.sh`: a POSIX-sh supervisor pushed into each VM as
  `/run/ops/procsup`. Per instance: restart loop, failed-run accounting (exit
  non-zero or shorter than `start_seconds`), flapping after 5 failures in
  600 s with a backoff up to 60 s, state files, output to /dev/null, graceful
  `stop`/`stop-all` (`stop_signal`, `stop_seconds`, then SIGKILL).
- `Fusebox.Processes`: validates a spec again (argv list only, name pattern,
  bounds, signal allowlist, `root` refused), renders launchers with every argv
  item single-quoted, pushes them, starts or reloads `procsup`, removes
  `replicas: one` processes from sibling VMs of the project first, and reads
  state.
- `Fusebox.ControlPlane.apply_processes/2`: the RPC entry point.
- `Fusebox.ProcessPump`: posts process state to core every 30 s.
- `Fusebox.VM.stop_app/2`: runs `procsup stop-all` before the shim's `stop`.
