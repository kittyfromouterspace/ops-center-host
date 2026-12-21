defmodule Fusebox.CertbotTest do
  use ExUnit.Case, async: true

  alias Fusebox.Certbot

  describe "issue/2 validation" do
    # Validation runs BEFORE anything touches the host, so these cases are
    # decided without certbot, sudo, or a filesystem.
    test "rejects wildcards and DNS-helper names — http-01 cannot validate them" do
      assert {:error, :http01_cannot_validate} = Certbot.issue("*.example.com")
      assert {:error, :http01_cannot_validate} = Certbot.issue("_acme-challenge.example.com")
    end

    test "rejects anything that is not a bare host name" do
      for bad <- [
            "",
            "   ",
            "example",
            "-lead.example.com",
            "trail-.example.com",
            "exa mple.com",
            "exa;mple.com",
            "exa\nmple.com",
            "$(id).example.com",
            "example.com -d evil.example.com",
            String.duplicate("a", 250) <> ".example.com"
          ] do
        assert {:error, reason} = Certbot.issue(bad),
               "expected #{inspect(bad)} to be refused"

        assert reason in [:invalid_domain, :http01_cannot_validate]
      end
    end
  end

  describe "revoke/1" do
    test "is a no-op :ok for a name that could never have been issued" do
      # Nothing was ever written for such a name, so there is nothing to undo —
      # and it must not reach certbot or reload HAProxy to discover that.
      assert :ok = Certbot.revoke("*.example.com")
      assert :ok = Certbot.revoke("not-a-host")
    end
  end

  describe "issue_args/3" do
    # This is the renewal contract. certbot copies these flags into
    # renewal/<domain>.conf, so the existing `certbot renew` cron reproduces
    # them verbatim. Drift from the Ansible task in
    # ops_center:infrastructure/roles/haproxy/tasks/main.yml and a runtime-issued
    # cert issues once and then quietly stops renewing.
    test "renders the canonical flag sequence" do
      assert Certbot.issue_args("fertil.pt", 8888, "admin@example.com") == [
               "/usr/bin/certbot",
               "certonly",
               "--standalone",
               "--http-01-port",
               "8888",
               "--non-interactive",
               "--agree-tos",
               "--keep-until-expiring",
               "--key-type",
               "ecdsa",
               "--email",
               "admin@example.com",
               "--deploy-hook",
               "/usr/local/bin/certbot-haproxy-deploy",
               "-d",
               "fertil.pt"
             ]
    end

    test "the domain is the last argument, so a sudoers wildcard binds only it" do
      args = Certbot.issue_args("fertil.pt", 8888, "admin@example.com")
      assert List.last(args) == "fertil.pt"
      assert Enum.at(args, -2) == "-d"
    end
  end

  describe "probe_args/1" do
    # The sudo rule pins --email and --http-01-port, so the preflight must ask
    # about exactly the command issue/2 will run, not the placeholders.
    test "probes the email and port the issue will use" do
      args = Certbot.probe_args(email: "certs@example.net", http01_port: 9999)
      assert args == ["-n", "-l" | Certbot.issue_args("probe.invalid", 9999, "certs@example.net")]
    end

    test "falls back to the placeholders without options" do
      assert Certbot.probe_args([]) ==
               ["-n", "-l" | Certbot.issue_args("probe.invalid", 8888, "admin@example.com")]
    end
  end
end
