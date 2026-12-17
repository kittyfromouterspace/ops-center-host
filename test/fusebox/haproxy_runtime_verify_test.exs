defmodule Fusebox.HAProxyRuntimeVerifyTest do
  @moduledoc """
  B-979: fusebox must not report success for an HAProxy write the running process
  did not take.

  Two independent silences produced the 2026-08-07 blackout, and both are
  reproduced here as pure cases:

    1. `plan_sync/2`'s never-drop-last-UP guard DEFERRED both in-place flips in
       one tick and the empty op list came back as `:ok` — indistinguishable from
       "already converged".
    2. The verifier's reference was the snippet FILE, which the same call had
       just written, so file-vs-running-process divergence — the only divergence
       that actually occurred — was structurally invisible to it.
  """
  use ExUnit.Case, async: true

  alias Fusebox.HAProxy
  alias Fusebox.HAProxyRuntime, as: RT

  defp have(name, addr, state), do: %{name: name, addr: addr, port: 4000, state: state}
  defp want(name, addr), do: %{name: name, address: addr, port: 4000}

  describe "plan_sync_deferred/2 — a deferral is not a convergence" do
    test "converged: no ops, nothing held" do
      existing = [have("s4", "10.1.4.10", :up), have("s5", "10.1.5.10", :up)]
      desired = [want("s4", "10.1.4.10"), want("s5", "10.1.5.10")]

      assert {[], []} = RT.plan_sync_deferred(existing, desired)
    end

    test "the 2026-08-07 host5 tick: BOTH slots need a flip, both are UP, both held" do
      # 10:03:43 on host5. Its runtime carried the two OUTGOING VMs; the pump
      # had just derived the two incoming ones. Flipping either alone is fine;
      # flipping both in one tick leaves no untouched UP survivor, so the guard
      # (correctly) held both — and `sync_servers` then returned a bare `:ok`.
      existing = [have("s4", "10.1.4.87", :up), have("s5", "10.1.5.103", :up)]
      desired = [want("s4", "10.1.4.93"), want("s5", "10.1.5.109")]

      assert {[], held} = RT.plan_sync_deferred(existing, desired)

      assert {:update, "s4", "10.1.4.93", 4000} in held
      assert {:update, "s5", "10.1.5.109", 4000} in held

      # The op list this produces is byte-identical to a converged backend's.
      # Only the second element tells them apart — which is the whole fix.
      assert RT.plan_sync(existing, desired) == []
    end

    test "an applied op is not reported as held" do
      existing = [have("s4", "10.1.4.10", :up), have("s5", "10.1.5.10", :up)]
      desired = [want("s4", "10.1.4.10"), want("s5", "10.1.5.11")]

      assert {[{:update, "s5", "10.1.5.11", 4000}], []} =
               RT.plan_sync_deferred(existing, desired)
    end

    test "a held remove is reported too, not just a held flip" do
      existing = [have("s5_old", "10.1.5.10", :up)]
      desired = [want("s5_new", "10.1.5.11")]

      # The add proceeds (pure capacity); the delete of the last UP is held.
      assert {[{:add, "s5_new", "10.1.5.11", 4000}], [{:del, "s5_old"}]} =
               RT.plan_sync_deferred(existing, desired)
    end

    test "plan_sync/2 is unchanged — the guard's decisions are not being relaxed" do
      existing = [have("s5", "10.1.5.10", :up)]
      desired = [want("s5", "10.1.5.11")]

      assert RT.plan_sync(existing, desired) == []
    end
  end

  describe "snippet_endpoints/1" do
    @snippet """
    # ROUTE: ops-center.example.com -> be_ops_center
    backend be_ops_center
        balance roundrobin
        option httpchk GET /health
        server s4 10.1.4.93:4000 check cookie s4
        server s5 10.1.5.109:4000 check cookie s5
    """

    test "reads the label and the address:port a snippet declares" do
      assert HAProxy.snippet_endpoints(@snippet) == [
               {"s4", "10.1.4.93", 4000},
               {"s5", "10.1.5.109", 4000}
             ]
    end

    test "ignores non-server lines and malformed endpoints" do
      snippet = """
      backend be_x
          server-template srv 1-4 192.0.2.1:80 check disabled
          server good 10.0.0.1:4000 check
          server broken nonsense check
      """

      assert HAProxy.snippet_endpoints(snippet) == [{"good", "10.0.0.1", 4000}]
    end
  end

  describe "drift_between/2 — the snippet vs what HAProxy is actually serving" do
    test "no drift when every declared slot carries the declared address" do
      intended = [{"s4", "10.1.4.93", 4000}, {"s5", "10.1.5.109", 4000}]
      live = [have("s4", "10.1.4.93", :up), have("s5", "10.1.5.109", :up)]

      assert HAProxy.drift_between(intended, live) == []
    end

    test "the 2026-08-07 divergence: the file says the new VMs, HAProxy holds the dead ones" do
      intended = [{"s4", "10.1.4.93", 4000}, {"s5", "10.1.5.109", 4000}]
      live = [have("s4", "10.1.4.87", :up), have("s5", "10.1.5.103", :down)]

      assert HAProxy.drift_between(intended, live) == [
               %{label: "s4", expected: "10.1.4.93:4000", observed: "10.1.4.87:4000"},
               %{label: "s5", expected: "10.1.5.109:4000", observed: "10.1.5.103:4000"}
             ]
    end

    test "a declared slot HAProxy does not have at all is drift, reported as absent" do
      intended = [{"s4", "10.1.4.93", 4000}, {"s5", "10.1.5.109", 4000}]
      live = [have("s4", "10.1.4.93", :up)]

      assert HAProxy.drift_between(intended, live) == [
               %{label: "s5", expected: "10.1.5.109:4000", observed: :absent}
             ]
    end

    test "an EXTRA runtime slot is not drift — it is a deferred removal, a valid transient" do
      # `plan_sync` holds the delete of a still-UP outgoing member until its
      # replacement is serving. Calling that drift would make every mid-swap
      # tick look broken, which is how the previous verifier lost its audience.
      intended = [{"s4", "10.1.4.93", 4000}]
      live = [have("s4", "10.1.4.93", :up), have("s5_old", "10.1.5.10", :up)]

      assert HAProxy.drift_between(intended, live) == []
    end

    test "a port-only difference is drift" do
      intended = [{"s4", "10.1.4.93", 4000}]
      live = [have("s4", "10.1.4.93", :up) |> Map.put(:port, 0)]

      assert [%{label: "s4", observed: "10.1.4.93:0"}] =
               HAProxy.drift_between(intended, live)
    end

    test "a state that is DOWN is NOT drift on its own — the address is what we wrote" do
      # HAProxy's own check gates traffic. This verifier answers "did my write
      # land", not "is the app healthy" — conflating them would make it fire
      # through every legitimate boot window.
      intended = [{"s5", "10.1.5.109", 4000}]
      live = [have("s5", "10.1.5.109", :down)]

      assert HAProxy.drift_between(intended, live) == []
    end
  end

  describe "address_only_drift?/1 — what the socket alone can repair" do
    test "true when every drifted slot exists and only has the wrong address" do
      drift = [%{label: "s5", expected: "a:4000", observed: "b:4000"}]
      assert HAProxy.address_only_drift?(drift)
    end

    test "false when a slot is missing entirely — that needs a reload, not `set server addr`" do
      drift = [
        %{label: "s4", expected: "a:4000", observed: "b:4000"},
        %{label: "s5", expected: "c:4000", observed: :absent}
      ]

      refute HAProxy.address_only_drift?(drift)
    end

    test "false for no drift at all" do
      refute HAProxy.address_only_drift?([])
    end
  end
end
