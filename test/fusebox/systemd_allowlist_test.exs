defmodule Fusebox.SystemdAllowlistTest do
  @moduledoc """
  Two fences, and they are not the same fence (B-850 + B-1049).

  * `candidate_services/0` — what fusebox is WILLING to drive. A policy statement
    about blast radius; `action/2` refuses anything absent from it.
  * `allowed_services/0` — what the host will ACTUALLY permit, probed from sudo.
    This is the answer ops_center consumes to decide `convergeable`.

  B-1049 is what happens when those two are conflated: `allowed_services/0` used
  to return the static list, which claimed haproxy/pgbouncer/victorialogs were
  restartable while sudoers denied all three. The converger believed it, tried,
  and failed three times per divergence — for two months, on the exact unit the
  epic was built to recover.
  """
  use ExUnit.Case, async: false

  alias Fusebox.Systemd

  describe "candidate_services/0 — the willingness fence" do
    test "every candidate is genuinely accepted by validate_service/1" do
      # A caller that trusts this answer must not then be refused. `:is_active` is
      # the read-only action, so this asserts VALIDATION without touching a unit.
      for svc <- Systemd.candidate_services() do
        refute match?({:error, {:service_not_allowed, _}}, Systemd.action(:is_active, svc)),
               "#{svc} is a candidate but rejected by validate_service/1"
      end
    end

    test "a service outside the fence is refused regardless of sudo" do
      assert {:error, {:service_not_allowed, _}} = Systemd.action(:restart, "sshd")
      assert {:error, {:service_not_allowed, _}} = Systemd.action(:stop, "postgresql")
    end

    test "an invalid ACTION is refused even for a candidate service" do
      assert {:error, {:invalid_action, :nuke}} = Systemd.action(:nuke, "haproxy")
    end

    test "the units ManagedUnit needs to converge are candidates" do
      for svc <- ~w(haproxy pgbouncer victorialogs meilisearch pg-replica-proxy) do
        assert svc in Systemd.candidate_services()
      end
    end

    test "retired technologies are gone" do
      # A name here for something that does not exist is a fence that has stopped
      # describing what it guards.
      for dead <- ~w(consul traefik vmagent firecracker-network) do
        refute dead in Systemd.candidate_services()
      end
    end

    test "B-1049: `build-vm` is gone — unreachable even in principle" do
      # The pre-rename alias of build-agent. No unit file on any host, no caller in
      # either repo, and the slug path could never reach it anyway:
      # `apply_version_bare_metal/3` restarts by SLUG, and slugs are underscored
      # (`build_agent`), which never matches a hyphenated entry.
      refute "build-vm" in Systemd.candidate_services()
    end

    test "B-1049: `prebake-images` is gone — a timer is not ours to fire" do
      # The units exist (timer enabled on every host), but systemd drives them, not
      # fusebox, and B-827 puts `:timer` deliberately out of scope: re-running a
      # failed periodic job automatically can mask a real fault. Alert on a stale
      # prebake; do not re-trigger it.
      refute "prebake-images" in Systemd.candidate_services()
    end

    test "`build-agent` stays — dormant, not dead" do
      # Distinct from the two above: it is the CANONICAL name, and the bare-metal
      # deploy mode that would use it is dormant rather than retired.
      assert "build-agent" in Systemd.candidate_services()
    end

    test "falco is deliberately NOT drivable by the control plane" do
      # Circularity: the security daemon that watches the control plane should not
      # be restartable by it.
      refute "falco-modern-bpf" in Systemd.candidate_services()
      refute "falco" in Systemd.candidate_services()
    end

    test "deployment-specific units are not built in" do
      refute Enum.any?(Systemd.candidate_services(), &String.contains?(&1, "tunnel"))
    end

    test "extra units come from config and are validated" do
      prev = Application.get_env(:fusebox, :extra_allowed_services)
      Application.put_env(:fusebox, :extra_allowed_services, ["site-tunnel", "bad unit;x"])

      try do
        assert "site-tunnel" in Systemd.candidate_services()
        refute "bad unit;x" in Systemd.candidate_services()
      after
        if prev,
          do: Application.put_env(:fusebox, :extra_allowed_services, prev),
          else: Application.delete_env(:fusebox, :extra_allowed_services)
      end
    end
  end

  describe "allowed_services/0 — probed, never asserted (B-1049)" do
    test "it is a SUBSET of the candidates — sudo can only ever narrow" do
      assert Enum.all?(Systemd.allowed_services(), &(&1 in Systemd.candidate_services()))
    end

    test "it never advertises a unit the willingness fence would refuse" do
      for svc <- Systemd.allowed_services() do
        refute match?({:error, {:service_not_allowed, _}}, Systemd.action(:is_active, svc))
      end
    end

    test "it does not raise where sudo is unavailable — it declines" do
      # On a dev machine with no fusebox sudoers, every probe fails and the answer
      # is []. That is the safe direction: ManagedUnit renders an unadvertised
      # unit as "down, and this converger may not act" rather than claiming it can
      # act and then failing. The old behaviour returned the full static list here.
      assert is_list(Systemd.allowed_services())
    end

    test "repeated calls are consistent (the TTL cache does not corrupt the answer)" do
      assert Systemd.allowed_services() == Systemd.allowed_services()
    end
  end
end
