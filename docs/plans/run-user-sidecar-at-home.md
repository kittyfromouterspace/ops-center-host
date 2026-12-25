# A sidecar mounted at the run user's HOME gets chowned (B-18)

## Problem

The non-root launch shim (B-367) chowns `/home/app` non-recursively, then
chowns each writable path (`SIDECAR_MOUNT`, `APP_WRITABLE_PATHS`) recursively,
but only when `stat %U` says the path itself is not owned by `APP_RUN_USER`.
When the sidecar is mounted AT `/home/app`, the first chown makes the mount
point app-owned, so the guard skips the recursive chown. Whatever a root-run
release wrote there stays root-owned: an agent that first ran as root left
`~/.asdf` root-owned, and as `app` it could not add asdf plugins.

## Change

The guard also chowns when any direct child of the path is not owned by the
run user (`find -mindepth 1 -maxdepth 1 ! -user`). A fully owned tree is
still not walked; only one directory level is listed. Without a `-user`
capable `find`, the check finds nothing and behaves as before.

## Tests

`nonroot_launch_shim_test.exs`: an app-owned mount point with a root-owned
child is chowned recursively; a fully owned one is not.
