defmodule Fusebox.HAProxyTenantOnePerHostTest do
  # B-3511: on 2026-12-08 host5's my_app swap deadlocked. The old
  # (172.20.5.148) and new (172.20.5.150) web VMs were both healthy and
  # shared the label `s5`; the tenant render kept the first healthy member in
  # sorted order (the OLD one) on every re-author, while the stale-VM reaper
  # waited for the new one to take over. `one_per_host/2` now picks per host,
  # newest serving first, before anything is sorted.
  use ExUnit.Case, async: true

  alias Fusebox.HAProxy

  @old "172.20.5.148"
  @new "172.20.5.150"
  @s4 "172.20.4.167"

  defp all_serving(_ip), do: true

  test "both same-host VMs healthy: the NEWEST (listed first) wins, not the lower-sorted IP" do
    # local_web_ips/0 lists newest first, so the new VM (.150) comes first even
    # though .148 sorts before it.
    assert HAProxy.one_per_host([@new, @old], &all_serving/1) == [@new]
  end

  test "B-229/B-598 still hold: a still-booting new VM never takes the slot from a serving old one" do
    serving? = fn ip -> ip == @old end
    assert HAProxy.one_per_host([@new, @old], serving?) == [@old]
  end

  test "neither serving: keep the newest rather than empty the slot (HAProxy's check still gates)" do
    assert HAProxy.one_per_host([@new, @old], fn _ -> false end) == [@new]
  end

  test "a single VM per host is passed through without a probe" do
    probe = fn ip -> send(self(), {:probed, ip}) && true end
    assert HAProxy.one_per_host([@s4, @new], probe) == [@s4, @new]
    refute_received {:probed, _}
  end

  test "one survivor per host, hosts in first-seen order" do
    assert HAProxy.one_per_host([@new, @s4, @old], &all_serving/1) == [@new, @s4]
  end

  test "addresses outside the fc-bridge scheme pass through untouched" do
    assert HAProxy.one_per_host(["10.0.0.5", "10.0.0.6"], &all_serving/1) == [
             "10.0.0.5",
             "10.0.0.6"
           ]
  end

  test "empty in, empty out" do
    assert HAProxy.one_per_host([], &all_serving/1) == []
  end
end
