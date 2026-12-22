# B-5157: a `php` command in PHP 8.4 guests

## Problem

On Alpine 3.21 the `php84` package installs only `/usr/bin/php84`; the
`php` command comes from `php83`. Laravel guests get `php84` through
`.fusebox-packages`, and their start scripts run `php artisan ...`, which
fails because no `php` exists in the image.

## Change

After a successful package install, `Fusebox.Image` creates
`usr/bin/php -> php84` (relative symlink, inside the image) when
`usr/bin/php84` exists and `usr/bin/php` does not. The check uses lstat on
the mount point, so nothing in the image is followed.

## Tests

- The link is made when only `usr/bin/php84` exists.
- Nothing changes when `usr/bin/php` already exists or there is no PHP.

The build VM gets the same link from the builder (ops-center-builder, same
ticket).
