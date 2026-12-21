defmodule Fusebox.Certbot do
  @moduledoc """
  B-1495: issue or remove ONE Let's Encrypt certificate on this host.

  ops_center owns the *decision* — which domain, and which host is the ACME
  authority. This module owns the *invocation*. The two used to be joined by
  `ssh` from inside the ops_center Firecracker VM, which could never work: that
  VM has no ssh client, no `/root/.ssh/host_key`, and `host4` resolves there
  only to a link-local address. Every runtime-added community domain was routed
  by HAProxy and then served the fleet's default certificate, because routing
  travels over Fusebox RPC and issuance did not. Now both do.

  ## The flags are deliberately identical to Ansible's

  `infrastructure/roles/haproxy/tasks/main.yml` issues the fleet's certs with
  this exact invocation. Matching it is not cosmetic: certbot records the flags
  in the lineage's `renewal/<domain>.conf`, so a cert issued here is renewed by
  the existing `certbot renew` cron exactly like an Ansible-issued one, with
  nothing on the host aware that ops_center asked for it. Drift the flags and
  you get a cert that issues once and then quietly stops renewing.

  The deploy hook (`/usr/local/bin/certbot-haproxy-deploy`) does everything
  after issuance — concatenates fullchain + privkey into
  `/etc/haproxy/certs/<domain>.pem`, reloads the local HAProxy, and streams the
  pem to peer edges via `Fusebox.HAProxy.distribute_cert/1`.

  ## Fences

  http-01 only, one concrete host name per call. Wildcards and `_`-prefixed DNS
  helper names are rejected for the same reason the Ansible loop rejects them:
  http-01 cannot validate a literal `*.` name, and a TXT helper has no listener.

  The domain is validated against `@domain_regex` before it reaches an argv, and
  the command is built as an argv list for `System.cmd/3` — never a shell string.
  This is the third validation on the same value (shop's
  `CommunityDomains.normalize/1` and ops_center's `CertIssuer.normalize_domain/1`
  are the first two), and the one that matters here, because the sudoers grant
  ends in a wildcard and sudo wildcards match across argument boundaries.
  """

  require Logger

  @certbot "/usr/bin/certbot"
  @deploy_hook "/usr/local/bin/certbot-haproxy-deploy"
  @certs_dir "/etc/haproxy/certs"

  # Mirror `haproxy_acme_http01_port` / `haproxy_acme_email` in
  # `infrastructure/roles/haproxy/defaults/main.yml`, and the sudoers grant in
  # `roles/fusebox/templates/sudoers.j2` — all four must agree or sudo refuses.
  # The email default is an RFC 2606 placeholder: real installs set
  # `haproxy_acme_email` in Ansible.
  @default_http01_port 8888
  @default_acme_email "admin@example.com"

  # certbot's http-01 round trip for a single name is seconds; 120s is slack for
  # a slow LE validation. Bounded so a wedged certbot cannot pin the calling
  # process until the RPC's own timeout — ops_center sets that higher still, so
  # a timeout comes back as a structured error rather than `{:badrpc, :timeout}`.
  @exec_timeout 120_000

  # One or more dot-separated labels: alphanumeric, inner hyphens allowed.
  # Excludes `*`, `_`, and every shell metacharacter.
  @domain_regex ~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+\z/

  @doc """
  Issue (or keep current) a Let's Encrypt certificate for `domain` on THIS host.

  Idempotent: `--keep-until-expiring` makes certbot a no-op when a valid lineage
  already exists, so a re-POST of a domain an admin already added costs nothing
  and burns no rate limit.

  Options: `:http01_port`, `:email` — both default to the Ansible values and
  exist so a test (or a future second authority) can vary them without editing
  the module.

  Returns `:ok`, or `{:error, reason}` where reason is one of
  `:invalid_domain`, `:http01_cannot_validate`, `{:certbot_missing, path}`,
  `:timeout`, or `{exit_code, output}`.
  """
  @spec issue(String.t(), keyword()) :: :ok | {:error, term()}
  def issue(domain, opts \\ []) when is_binary(domain) do
    with {:ok, d} <- validate(domain),
         {:ok, _certbot} <- available?(opts) do
      port = Keyword.get(opts, :http01_port, @default_http01_port)
      email = Keyword.get(opts, :email, @default_acme_email)

      Logger.info("Certbot: issuing #{d} (http-01 port #{port})")

      case run(issue_args(d, port, email)) do
        {:ok, output} ->
          Logger.info("Certbot: issued #{d}#{summarize(output)}")
          :ok

        {:error, reason} = err ->
          Logger.warning("Certbot: issuance failed for #{d}: #{describe(reason)}")
          err
      end
    end
  end

  @doc """
  Remove `domain`'s certificate from THIS host: delete the LE lineage, drop the
  HAProxy pem, reload.

  Best-effort by design, and the two steps are independent. A host that never
  had the lineage (every edge except the authority) still has the pem, because
  `distribute_cert/1` put it there — so `certbot delete` failing is the NORMAL
  case off the authority and must not stop the pem removal. What this guarantees
  is only that we stop *presenting* a certificate for a name we no longer host;
  removing the routing is the caller's job.
  """
  @spec revoke(String.t()) :: :ok
  def revoke(domain) when is_binary(domain) do
    case validate(domain) do
      {:ok, d} ->
        delete_lineage(d)
        drop_pem(d)
        reload_haproxy()
        Logger.info("Certbot: revoked #{d} locally")
        :ok

      {:error, reason} ->
        # A name we would never have issued cannot have left anything behind.
        Logger.info("Certbot: revoke skipped for #{inspect(domain)} (#{inspect(reason)})")
        :ok
    end
  end

  @doc """
  Can this host actually issue? `{:ok, path}` or `{:error, reason}`.

  `issue/2`'s preflight, and B-1049's lesson applied here: probe sudo, don't
  assert. The two ways this host cannot issue — certbot not installed, or the
  sudoers grant not yet applied by an Ansible run — otherwise reach the caller
  as a bare non-zero exit with `sudo: a password is required` buried in the
  output, indistinguishable from a domain that simply failed validation. This
  bug hid for as long as it did because a broken transport reported itself as a
  generic error; the replacement should not repeat that.
  """
  @spec available?(keyword()) :: {:ok, String.t()} | {:error, term()}
  def available?(opts \\ []) do
    with :ok <- ensure_certbot(),
         :ok <- ensure_sudo(opts) do
      {:ok, @certbot}
    end
  end

  # ── Internals ──────────────────────────────────────────────────────────

  defp validate(domain) do
    candidate = domain |> String.trim() |> String.downcase() |> String.trim_trailing(".")

    cond do
      String.starts_with?(candidate, "*.") or String.starts_with?(candidate, "_") ->
        {:error, :http01_cannot_validate}

      byte_size(candidate) > 253 ->
        {:error, :invalid_domain}

      Regex.match?(@domain_regex, candidate) ->
        {:ok, candidate}

      true ->
        {:error, :invalid_domain}
    end
  end

  @doc false
  # Public only so a test can assert flag parity with the Ansible task and the
  # sudoers grant — the three must agree or a runtime-issued cert either fails
  # sudo or issues once and never renews.
  def issue_args(domain, port, email) do
    [
      @certbot,
      "certonly",
      "--standalone",
      "--http-01-port",
      to_string(port),
      "--non-interactive",
      "--agree-tos",
      "--keep-until-expiring",
      "--key-type",
      "ecdsa",
      "--email",
      email,
      "--deploy-hook",
      @deploy_hook,
      "-d",
      domain
    ]
  end

  @doc false
  # Public only so a test can assert the probe asks about the same command
  # issue/2 runs: the sudo rule pins --email and --http-01-port, so probing the
  # placeholders fails on every install that set real ones.
  def probe_args(opts) do
    port = Keyword.get(opts, :http01_port, @default_http01_port)
    email = Keyword.get(opts, :email, @default_acme_email)
    ["-n", "-l" | issue_args("probe.invalid", port, email)]
  end

  defp ensure_certbot do
    if File.exists?(@certbot), do: :ok, else: {:error, {:certbot_missing, @certbot}}
  end

  # `sudo -n -l <cmd>` exits 0 iff this user may run exactly that command with
  # no password. `-n` guarantees it never blocks on a prompt. The probe uses the
  # issue argv with a placeholder name so it tests the REAL grant, wildcard and
  # all, rather than a shape we hope matches it.
  defp ensure_sudo(opts) do
    case System.cmd("sudo", probe_args(opts), stderr_to_stdout: true) do
      {_, 0} -> :ok
      {output, _} -> {:error, {:sudo_denied, String.trim(output)}}
    end
  rescue
    e -> {:error, {:sudo_probe_failed, Exception.message(e)}}
  end

  defp delete_lineage(domain) do
    case run([@certbot, "delete", "--cert-name", domain, "--non-interactive"]) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        # Expected on every edge that is not the ACME authority.
        Logger.debug("Certbot: delete #{domain} — #{describe(reason)}")
        :ok
    end
  end

  defp drop_pem(domain) do
    path = Path.join(@certs_dir, "#{domain}.pem")

    case File.rm(path) do
      :ok -> Logger.info("Certbot: removed #{path}")
      {:error, :enoent} -> :ok
      {:error, reason} -> Logger.warning("Certbot: could not remove #{path}: #{inspect(reason)}")
    end
  end

  defp reload_haproxy do
    # `force: true` for the same reason `distribute_cert/1` passes it: the pem
    # file changed and the config text did not, so the B-617 diff-guard would
    # otherwise skip the reload and HAProxy would keep serving the removed cert
    # from memory.
    case Fusebox.HAProxy.assemble_and_reload(force: true) do
      :ok -> :ok
      other -> Logger.warning("Certbot: HAProxy reload after revoke → #{inspect(other)}")
    end
  rescue
    e -> Logger.warning("Certbot: HAProxy reload after revoke raised: #{Exception.message(e)}")
  end

  # Run under sudo as an argv list. No shell, so nothing in `args` is ever
  # interpreted; `sudo` is resolved from PATH exactly as Fusebox.Systemd does.
  defp run(args) do
    task = Task.async(fn -> System.cmd("sudo", args, stderr_to_stdout: true) end)

    case Task.yield(task, @exec_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, 0}} -> {:ok, output}
      {:ok, {output, code}} -> {:error, {code, String.trim(output)}}
      nil -> {:error, :timeout}
      {:exit, reason} -> {:error, {:exec_failed, reason}}
    end
  end

  # certbot is chatty on success; keep the useful line, drop the rest.
  defp summarize(output) do
    case Regex.run(~r/^.*(Successfully received certificate|not yet due for renewal).*$/m, output) do
      [line | _] -> " — " <> String.trim(line)
      _ -> ""
    end
  end

  defp describe({code, output}) when is_integer(code), do: "exit #{code}: #{output}"
  defp describe(reason), do: inspect(reason)
end
