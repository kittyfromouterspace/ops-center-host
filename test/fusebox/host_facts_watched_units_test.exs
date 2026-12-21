defmodule Fusebox.HostFactsWatchedUnitsTest do
  @moduledoc """
  B-824 — the watch-list comes from ops_center, with a fallback that must never
  be removed.

  The declaration of which host services matter belongs in the database, not
  compiled into this daemon. But the fallback is load-bearing: if ops_center is
  unreachable — precisely when a control-plane incident is underway — a host must
  still report its own core units. Falling back to *nothing* would blind both
  sides at once.
  """
  use ExUnit.Case, async: true

  alias Fusebox.HostFacts

  @built_in ~w(
    haproxy.service pgbouncer.service fusebox.service
    patroni.service pg-replica-proxy.service victorialogs.service
    unbound.service
  )

  describe "watched_units/1 precedence" do
    test "ops_center's declaration wins" do
      declared = ["meilisearch.service", "chat-vm.service"]
      assert HostFacts.watched_units(watched_units: declared) == declared
    end

    test "nil means COULD NOT ASK — falls back to the built-in set" do
      # This is the case that matters. An ops_center outage must not stop a host
      # reporting haproxy/patroni/fusebox, or the incident becomes invisible from
      # both directions simultaneously.
      units = HostFacts.watched_units(watched_units: nil)

      for u <- @built_in do
        assert u in units, "fallback must still include #{u}"
      end
    end

    test "no option at all also falls back" do
      units = HostFacts.watched_units([])
      assert "haproxy.service" in units
      assert "fusebox.service" in units
    end

    test "an EMPTY declared list ALSO falls back — the registry starts empty" do
      # Corrects the first cut of B-824, which honoured [] as "watch nothing".
      # That distinction is real in the type system and meaningless in practice:
      # an empty REGISTRY is indistinguishable from a deliberate empty
      # declaration, and empty is the state every environment starts in.
      #
      # It shipped that way: between fusebox picking up the change and the
      # registry being seeded ~33 minutes later, every host reported `units: {}`
      # and ControlPlaneUnitFailed was blind. Nobody wants to express "watch none
      # of the core units" — the built-in set is the six whose loss cuts VMs off
      # the control plane or the database path.
      units = HostFacts.watched_units(watched_units: [])

      assert "haproxy.service" in units
      assert "fusebox.service" in units
      assert Enum.sort(units) == Enum.sort(@built_in)
    end

    test "the built-in fallback is the pre-B-824 list, unchanged" do
      # Guards against someone 'tidying' the fallback away once the DB path
      # works. The whole point is that it survives an ops_center outage.
      assert Enum.sort(HostFacts.watched_units([])) == Enum.sort(@built_in)
    end
  end

  describe "B-1063: the fallback must be VISIBLE, not silent" do
    # The fallback above is correct and stays. What was wrong is that it was
    # invisible: a host that fell back reported a *smaller* `units` map with no
    # indication why, and ops_center read every missing declared unit as DOWN.
    # On the live fleet the declared-minus-built-in set was exactly
    # meilisearch.service + falco-modern-bpf.service, so one failed HTTP GET
    # produced a fleet-wide false "meili and falco are down" — flapping every
    # minute across three hosts on 2026-09-03, drowning a real outage.
    #
    # `collect/1` now reports the watch-list it actually used, so the consumer
    # can tell "not watched here" from "watched and dead".

    test "collect/1 reports the declared watch-list it used" do
      declared = ["meilisearch.service", "falco-modern-bpf.service"]
      facts = HostFacts.collect(watched_units: declared)

      assert get_in(facts, [:services, :watched_units]) == declared
    end

    test "collect/1 reports the BUILT-IN list when it had to fall back" do
      # The key property: a consumer can see that this report came from the
      # fallback, and therefore that a declared unit's absence proves nothing.
      facts = HostFacts.collect(watched_units: nil)
      reported = get_in(facts, [:services, :watched_units])

      for u <- @built_in do
        assert u in reported
      end

      refute "meilisearch.service" in reported
      refute "falco-modern-bpf.service" in reported
    end
  end
end
