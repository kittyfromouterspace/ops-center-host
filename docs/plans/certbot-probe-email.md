# The certbot sudo probe uses the email it will issue with

## Problem
`Fusebox.Certbot.issue/2` first probes sudo (`sudo -n -l <issue argv>`). The
probe always used the placeholder email and port, while the real call uses the
installation's `:email` / `:http01_port`. The sudo rule pins `--email` to the
inventory's `haproxy_acme_email`, so on every install with a real email the
probe failed (`{:sudo_denied, ""}`) and certbot never ran, even though the real
command was allowed.

## Change
`available?/1` and the probe take the same options as `issue/2`;
`probe_args/1` builds `["-n", "-l" | issue_args("probe.invalid", port, email)]`
from them.

## Tests
`probe_args/1` matches the issue argv for the given email and port, and falls
back to the placeholders without options.
