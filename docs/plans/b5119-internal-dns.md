# B-5119: `<project>.internal` names that follow the VMs

## Problem

Inside an installation nothing reaches a project by a stable name: a VM's
address is derived per artifact and changes on every deploy. Core needs one
for an add-on's API (the add-on's `base_url`).

Core's `unbound` role (same ticket) puts a resolver on every Firecracker
host's bridge gateway, answering `.internal` locally, with a control socket.
This side keeps the project names in it current.

## Design

- **Helper subcommands** (`priv/bin/fusebox-priv`, root via sudo), each one
  fixed `unbound-control -s <socket>` argv:
  - `dns-list`: `list_local_data`;
  - `dns-add NAME IP`: `local_data "NAME. 30 IN A IP"`; NAME must be
    `<label>.internal`, IP must be inside one of `dns_subnets` from the
    root-owned helper config (no subnets configured: every add is refused);
  - `dns-clear NAME`: `local_data_remove NAME`, same NAME rule.
  A compromised agent account can therefore only point `.internal` names at
  VM addresses: never another name, never an outside address.
- **`Fusebox.InternalDns`** (GenServer, 15 s tick):
  - desired: `BackendRepointer.cluster_web_ips_scan/0` (running default
    placement VMs of this host and every peer) → `%{"<slug, _ → ->.internal"
    => [ip]}`;
  - current: the TTL-30 `.internal` records from `dns-list`. TTL 30 marks the
    records this agent owns; Ansible's fixed names use 300 and are never
    touched;
  - changes: a name whose addresses differ is cleared and re-added; a name no
    longer desired is cleared, but only when every peer answered (a peer
    blip must not remove its projects' names);
  - off when the control socket does not exist (role not applied yet) or
    `FUSEBOX_INTERNAL_DNS=off`; it never crashes the agent.
- After an unbound restart the records are gone; the next tick restores them.

## Tests

- Helper: argv for each subcommand; refused names, addresses outside the
  subnets, missing subnets, wrong arity.
- `Fusebox.InternalDns`: desired-name mapping, `list_local_data` parsing (only
  TTL-30 `.internal` A records), the change plan (update, add, remove, keep on
  incomplete scan), and a tick against a fake helper.
