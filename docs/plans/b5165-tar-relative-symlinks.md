# B-5165: relative symlinks with ".." in a release tarball

## Problem

`Fusebox.Image` unpacks a release with `:erl_tar.extract/2` before it copies
the release into the VM image. For each symlink, erl_tar runs
`filelib:safe_relative_path(Target, Cwd)`, which reads the target as if it
were relative to the extract root rather than to the link's own directory. So
every target with `..` is refused, including targets that stay inside the
release. For example, Laravel's `public/media -> ../storage/app/public/media`
fails with `{:tar_extract_failed, {~c"../storage/app/public/media",
:unsafe_symlink}}`. The builder makes `..` links itself when it relativises
absolute links into the tree, so its own artifacts can be undeployable.

## Approach

A new module, `Fusebox.SafeTar`, unpacks the release instead of erl_tar. It
streams the tarball through zlib, reads the tar headers itself (ustar, GNU
long names, pax `path`/`linkpath`/`size`), and checks every member before it
writes anything for it.

- **Member paths:** relative only. `.` and empty parts are dropped. A path
  that is absolute or contains `..` is refused (`:unsafe_path`).
- **Symlinks:** the target is resolved from the link's own directory. It may
  not be absolute, may not climb above the root, and may not pass through
  another symlink of the archive on its way (the kernel would resolve that
  link first, which a check on the text alone cannot follow). A refused link
  gives `{"<link> -> <target>", :unsafe_symlink}`.
- **Hardlinks:** the target must be a regular file that was already unpacked
  inside the tree (`:unsafe_hardlink`).
- **Other types:** character and block devices, FIFOs and GNU sparse or volume
  members are refused (`:unsupported_member`).
- **Order:** symlinks are created after every other member, so no member can
  be written through a link that is in the same archive. A member at a path
  that is also a link fails with `:eexist`.
- **Modes:** files and directories keep their permission bits, masked to
  `0o777` (no setuid, setgid or sticky). Ownership and mtimes are not
  restored; the image bake does not use them.

Callers still get `{:error, {:tar_extract_failed, {path, reason}}}`.

`Fusebox.FS.extract_tarball/3` (the bare-metal path with strip_components)
already uses system tar, which handles these links. It is out of scope.

## Tests (first)

`test/fusebox/safe_tar_test.exs` builds tarballs with system tar:

- `a/b -> ../c` (inside) extracts, and so does the Laravel `public/media` case;
- `a -> ../../x` and `a -> /etc/passwd` are refused, and nothing is written
  outside the tree;
- `x -> y/..` is refused when `y` is itself a symlink;
- regular files, directories, modes and file contents are unchanged;
- an absolute or `..` member path is refused, and so is a FIFO;
- a hardlink within the tree extracts, and an escaping one is refused;
- both gzip-compressed and uncompressed archives are read.
