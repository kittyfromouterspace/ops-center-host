# Guest PHP follows the project's pin (B-5158)

## Problem

B-5157 links `usr/bin/php -> php84` only. With B-5158 the build agent puts
the pinned PHP's packages (`php82`/`php83`/`php84`) into
`.fusebox-packages`, and start scripts should not hard-code `php-fpm84`.

## Change

`Fusebox.Image.link_php/1` links the installed version, whichever it is:

- `usr/bin/php -> phpNN` when no `php` exists (php83 ships its own `php`).
- `usr/sbin/php-fpm -> php-fpmNN` when no `php-fpm` exists, so a start
  script can run plain `php-fpm`.
- With several `phpNN` installed, the highest is linked.
- lstat only, relative links, a symlinked `usr/bin`/`usr/sbin` is left alone.

## Tests

- php83 only: both links point at the 83 binaries.
- php84 with php-fpm84: both links.
- Existing `php`/`php-fpm` kept; nothing without PHP; symlinked dirs ignored.
