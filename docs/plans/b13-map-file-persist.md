# B-13 (host part): runtime maps survive a reload

## Problem
`HAProxyRuntime.sync_domain_map/2` changes a map only in HAProxy's memory, over
the stats socket. On the file-model edge HAProxy reloads on every deploy and
then reads the map **file**, which still holds only Ansible's header. An add-on
path mount therefore disappears on each reload until ops_center's next sync
(up to 30 s), and requests to it reach core in the meantime.

## Change
`sync_domain_map/2` first writes the desired entries to the map file through
`Fusebox.FS.write_file/2`, the same in-place write used for `haproxy.cfg`.
Fusebox owns the map files (the role deploys them `fusebox:fusebox`), while
`/etc/haproxy` itself belongs to root. Then it applies the runtime add/set/del
as before. The file is written even when the socket is down, so the next reload
loads the right map. It is only rewritten when its content changes.

## Tests
- The file holds the sorted desired entries after a sync, even with no socket.
- An unchanged map does not rewrite the file (mtime kept).
- A path outside the allowed prefixes is refused and leaves no file behind.
