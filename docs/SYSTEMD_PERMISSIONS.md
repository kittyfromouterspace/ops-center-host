# Systemd Permissions for Fusebox

Fusebox uses **systemd transient service units** to run Firecracker VM processes
independently of the BEAM process tree. This allows VMs to survive fusebox
restarts and upgrades without interruption.

## Trust model

The wildcard grants this document used to list (`systemd-run
--unit=fusebox-vm-* *`, `chown *`, `cp *`, `mount … *`, `zfs … *`, `ip … *`,
`bridge … *`) made the `fusebox` user root-equivalent. They are replaced by a
single grant for the typed privileged helper:

```
fusebox ALL=(root) NOPASSWD: /usr/local/sbin/fusebox-priv *
```

The trailing `*` is safe here because the helper, not sudo, parses the
arguments. See "Privileged helper" in `docs/security.md` for the subcommands
and the residuals. The exact-argv `systemctl` grants below are unchanged.

## Why systemd transient services?

Previously, Firecracker processes were spawned via `Px.spawn!()` which sets
`PR_SET_PDEATHSIG(SIGKILL)` — the kernel kills all VMs when the BEAM exits.
By spawning via `systemd-run` (transient services), processes are owned by
systemd's PID 1 and persist across fusebox restarts.

We use transient services (not scopes) because `systemd-run --scope` blocks
until the command exits, while transient services return immediately.

## Unit naming convention

All VM service units follow the pattern: `fusebox-vm-{name}.service`

For example: `fusebox-vm-pool-base-1.service`, `fusebox-vm-ws-user-workspace.service`

## Required permissions

The fusebox service user needs `sudo` access for the following operations.
Add these to `/etc/sudoers.d/fusebox`:

```sudoers
# =============================================================================
# Fusebox VM management permissions
# =============================================================================

# --- Typed privileged helper: VM start (systemd-run), taps, mounts, ZFS ---
fusebox ALL=(root) NOPASSWD: /usr/local/sbin/fusebox-priv *

# --- Systemd transient service management ---

# Stop VM services (sends SIGTERM to main process)
fusebox ALL=(root) NOPASSWD: /usr/bin/systemctl stop fusebox-vm-*.service

# Query service status (used for process monitoring and adoption)
fusebox ALL=(root) NOPASSWD: /usr/bin/systemctl is-active fusebox-vm-*.service
fusebox ALL=(root) NOPASSWD: /usr/bin/systemctl show -p MainPID --value fusebox-vm-*.service

# List active VM services (used during startup recovery)
fusebox ALL=(root) NOPASSWD: /usr/bin/systemctl list-units --type=service --state=active --plain --no-legend fusebox-vm-*
```

## How it works

### VM startup

```
fusebox (BEAM) → sudo -n fusebox-priv vm-start myvm <properties> -- /usr/bin/firecracker ...
              → systemd-run --unit=fusebox-vm-myvm --slice=firecracker.slice ...
```

`systemd-run` (without `--scope`) creates a transient service:
1. Tells systemd to start the process as a service unit
2. Returns immediately after systemd acknowledges the request
3. The process runs under systemd's PID 1, fully detached from the BEAM

### VM monitoring

Fusebox polls `systemctl is-active fusebox-vm-{name}.service` every 5 seconds
to detect VM crashes. If the service goes inactive while the VM should be
running, fusebox treats it as a crash and broadcasts the appropriate events.

### Graceful fusebox restart

1. Fusebox saves `recovery.json` for each VM (includes IP, image, systemd unit name)
2. BEAM exits — Firecracker processes continue running in their systemd services
3. Fusebox restarts, calls `Fusebox.Systemd.Run.list_vm_services()`
4. For each active service, fusebox **adopts** the running VM (reconnects via API socket)
5. No VM downtime, no re-provisioning

### VM stop

```
fusebox (BEAM) → sudo systemctl stop fusebox-vm-myvm.service
```

systemd sends SIGTERM to the main process, waits `TimeoutStopSec=30`,
then SIGKILL if still running.

## Service properties

Each transient service is created with these systemd properties:

| Property | Value | Purpose |
|----------|-------|---------|
| `Type` | `exec` | Process is the main service process |
| `KillSignal` | `SIGTERM` | Graceful shutdown signal |
| `TimeoutStopSec` | `30` | Seconds before SIGKILL escalation |
| `Restart` | `no` | Fusebox manages restarts, not systemd |
| `MemoryMax` | `{memory}M` | Memory limit matching VM allocation |

## Troubleshooting

### List all fusebox VM services
```bash
sudo systemctl list-units --type=service --state=active 'fusebox-vm-*'
```

### Check a specific VM's service
```bash
sudo systemctl status fusebox-vm-myvm.service
```

### Get the Firecracker PID
```bash
sudo systemctl show -p MainPID --value fusebox-vm-myvm.service
```

### Force-kill a stuck VM
```bash
sudo systemctl kill -s SIGKILL fusebox-vm-myvm.service
```

### Clean up failed services
```bash
sudo systemctl reset-failed 'fusebox-vm-*'
```

## Alternative: polkit instead of sudoers

If you prefer polkit over sudoers, create `/etc/polkit-1/rules.d/50-fusebox.rules`:

```javascript
polkit.addRule(function(action, subject) {
    if (action.id == "org.freedesktop.systemd1.manage-units" &&
        action.lookup("unit").indexOf("fusebox-vm-") == 0 &&
        subject.user == "fusebox") {
        return polkit.Result.YES;
    }
});
```

This is more granular but adds complexity. The sudoers approach is recommended
for consistency with the existing TAP device permission model.
