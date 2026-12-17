defmodule Fusebox.BackendRepointerTest do
  use ExUnit.Case, async: true

  alias Fusebox.BackendRepointer

  # B-087 (Phase 1): the repointer live-patches a be_<slug> server slot to the
  # live web VM IP on that slot's fc-bridge host (via the HAProxy Runtime API)
  # whenever the loaded address is no longer a running VM — the reaped-IP swap
  # window. `plan_repoints/2` is the pure decision; these lock its behaviour.

  # A loaded server slot as `HAProxyRuntime.list_servers/1` returns it.
  defp slot(name, addr, port \\ 4000, state \\ :up),
    do: %{name: name, addr: addr, port: port, state: state}

  describe "plan_repoints/2" do
    test "repoints a slot whose host has a new live IP (the reaped-IP window)" do
      # s4 slot still points at the reaped .42; the live web VM on host4 is .71.
      servers = [slot("s4", "172.20.4.42"), slot("s5", "172.20.5.41")]
      live = ["172.20.4.71", "172.20.5.41"]

      assert BackendRepointer.plan_repoints(servers, live) ==
               [{"s4", "172.20.4.42", "172.20.4.71", 4000}]
    end

    test "no-op when every slot already points at a live IP" do
      servers = [slot("s4", "172.20.4.71"), slot("s5", "172.20.5.41")]
      live = ["172.20.4.71", "172.20.5.41"]
      assert BackendRepointer.plan_repoints(servers, live) == []
    end

    test "leaves a slot alone when its host has no running web VM (HAProxy check owns it)" do
      # host5 has no live web IP → don't repoint to nothing; a truly-down
      # server is handled by HAProxy's own health check, not by us.
      servers = [slot("s4", "172.20.4.42"), slot("s5", "172.20.5.41")]
      live = ["172.20.4.71"]

      assert BackendRepointer.plan_repoints(servers, live) == [
               {"s4", "172.20.4.42", "172.20.4.71", 4000}
             ]
    end

    test "keeps the slot's own port when repointing" do
      servers = [slot("s4", "172.20.4.42", 4001)]
      live = ["172.20.4.71"]

      assert BackendRepointer.plan_repoints(servers, live) ==
               [{"s4", "172.20.4.42", "172.20.4.71", 4001}]
    end

    test "skips a transient slot with a zero/'-' port (mid-reconfigure)" do
      servers = [slot("s4", "172.20.4.42", 0)]
      live = ["172.20.4.71"]
      assert BackendRepointer.plan_repoints(servers, live) == []
    end

    test "ignores a non-fc-bridge address" do
      servers = [slot("s4", "10.0.0.5")]
      live = ["172.20.4.71"]
      assert BackendRepointer.plan_repoints(servers, live) == []
    end

    test "picks the lowest-sorted live IP so both edges converge identically" do
      # Two live web VMs briefly on host4 (co-located swap window): deterministic
      # target keeps both edges byte-consistent.
      servers = [slot("s4", "172.20.4.42")]
      live = ["172.20.4.90", "172.20.4.71"]

      assert BackendRepointer.plan_repoints(servers, live) ==
               [{"s4", "172.20.4.42", "172.20.4.71", 4000}]
    end

    test "does not repoint a slot already at one of two live IPs on its host" do
      servers = [slot("s4", "172.20.4.90")]
      live = ["172.20.4.90", "172.20.4.71"]
      assert BackendRepointer.plan_repoints(servers, live) == []
    end

    test "empty live set is a no-op" do
      assert BackendRepointer.plan_repoints([slot("s4", "172.20.4.42")], []) == []
    end
  end

  describe "fc_octet/1" do
    test "extracts the fc-bridge host octet" do
      assert BackendRepointer.fc_octet("172.20.4.71") == "4"
      assert BackendRepointer.fc_octet("172.20.5.41") == "5"
    end

    test "nil for non-fc-bridge or malformed input" do
      assert BackendRepointer.fc_octet("10.0.0.1") == nil
      assert BackendRepointer.fc_octet("nope") == nil
      assert BackendRepointer.fc_octet(nil) == nil
    end
  end

  describe "web_ips_newest_first/1 (B-3511)" do
    test "same-slug IPs come back newest VM first, whatever their sort order" do
      vms = [
        %{name: "my-app-24a88edd0dc3", ip: "172.20.5.148", start_ticks: 1_000},
        %{name: "my-app-cea24e085875", ip: "172.20.5.150", start_ticks: 9_000}
      ]

      assert BackendRepointer.web_ips_newest_first(vms) == %{
               "my_app" => ["172.20.5.150", "172.20.5.148"]
             }
    end

    test "the newer VM wins even when its IP sorts first" do
      vms = [
        %{name: "wiki-aaaaaaaaaaaa", ip: "172.20.5.20", start_ticks: 1_000},
        %{name: "wiki-bbbbbbbbbbbb", ip: "172.20.5.9", start_ticks: 2_000}
      ]

      assert %{"wiki" => ["172.20.5.9", "172.20.5.20"]} =
               BackendRepointer.web_ips_newest_first(vms)
    end

    test "a VM with no start time sorts last; ops_center and ip-less VMs are excluded" do
      vms = [
        %{name: "wiki-aaaaaaaaaaaa", ip: "172.20.5.20"},
        %{name: "wiki-bbbbbbbbbbbb", ip: "172.20.5.21", start_ticks: 5},
        %{name: "ops-center-cccccccccccc", ip: "172.20.5.30", start_ticks: 9},
        %{name: "wiki-dddddddddddd", start_ticks: 99}
      ]

      assert BackendRepointer.web_ips_newest_first(vms) == %{
               "wiki" => ["172.20.5.21", "172.20.5.20"]
             }
    end
  end

  describe "start_ticks/1" do
    test "reads this process's own start time from /proc (a positive integer)" do
      pid = System.pid() |> String.to_integer()
      assert is_integer(BackendRepointer.start_ticks(pid))
      assert BackendRepointer.start_ticks(pid) > 0
    end

    test "a missing pid or non-integer is nil, not a crash" do
      assert BackendRepointer.start_ticks(999_999_999) == nil
      assert BackendRepointer.start_ticks(nil) == nil
    end
  end

  describe "slug_ips_newest_first/2 (B-3511, be_ops_center)" do
    test "ops_center VMs newest first; other slugs excluded" do
      vms = [
        %{name: "ops-center-6e48b18f47e7", ip: "172.20.5.106", start_ticks: 100},
        %{name: "ops-center-ce76746e08f5", ip: "172.20.5.110", start_ticks: 900},
        %{name: "my-app-16e53a5fb62d", ip: "172.20.5.156", start_ticks: 999}
      ]

      assert BackendRepointer.slug_ips_newest_first(vms, "ops_center") ==
               ["172.20.5.110", "172.20.5.106"]
    end

    test "ip-less entries dropped, missing start time sorts last" do
      vms = [
        %{name: "ops-center-aaaaaaaaaaaa", ip: "172.20.4.90"},
        %{name: "ops-center-bbbbbbbbbbbb", ip: "172.20.4.95", start_ticks: 1},
        %{name: "ops-center-cccccccccccc", start_ticks: 50}
      ]

      assert BackendRepointer.slug_ips_newest_first(vms, "ops_center") ==
               ["172.20.4.95", "172.20.4.90"]
    end
  end
end
