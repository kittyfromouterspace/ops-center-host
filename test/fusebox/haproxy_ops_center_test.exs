defmodule Fusebox.HAProxyOpsCenterTest do
  use ExUnit.Case, async: false

  alias Fusebox.HAProxy

  # A realistic be_ops_center snippet as build_service_config/4 writes it,
  # with one backend per server (host1 .101.50, host2 .102.44).
  @snippet """
  # ROUTE: ops-center.example.com -> be_ops_center
  backend be_ops_center
      balance roundrobin
      cookie srv_id insert indirect nocache httponly
      option httpchk GET /health
      http-check expect status 200
      timeout check 2000
      retries 3
      retry-on all-retryable-errors
      option redispatch
      default-server inter 1000 fall 2 rise 2
      server srv0_192_168_101_50 172.20.1.50:4000 check cookie srv0_192_168_101_50
      server srv1_192_168_102_44 172.20.2.44:4000 check cookie srv1_192_168_102_44
  """

  describe "parse_backend_snippet/1" do
    test "extracts both server URLs and the routed domain" do
      assert {servers, domains} = HAProxy.parse_backend_snippet(@snippet)

      assert servers == [
               "http://172.20.1.50:4000",
               "http://172.20.2.44:4000"
             ]

      assert domains == ["ops-center.example.com"]
    end

    test "returns empty lists for an empty/garbage snippet" do
      assert {[], []} = HAProxy.parse_backend_snippet("")
    end
  end

  describe "prefer_healthy/2 (B-151 #3 — point the local slot at a serving VM)" do
    test "empty and single-VM short-circuit with no probe" do
      boom = fn _ -> raise "must not probe" end
      assert HAProxy.prefer_healthy([], boom) == []
      assert HAProxy.prefer_healthy(["172.20.1.50"], boom) == ["172.20.1.50"]
    end

    test "with old+new on the host, keeps only the one passing /health" do
      old = "172.20.1.50"
      new = "172.20.1.52"
      # New VM still booting → only the old (serving) VM is kept for the slot.
      assert HAProxy.prefer_healthy([old, new], fn ip -> ip == old end) == [old]
    end

    test "keeps ALL when the probe is inconclusive (none healthy) — HAProxy still gates" do
      ips = ["172.20.1.50", "172.20.1.52"]
      assert HAProxy.prefer_healthy(ips, fn _ -> false end) == ips
    end

    test "keeps both when both are healthy (either serves)" do
      ips = ["172.20.1.50", "172.20.1.52"]
      assert HAProxy.prefer_healthy(ips, fn _ -> true end) == ips
    end

    test "B-229: works on {label, host, port} tuples (tenant dedup uses this shape)" do
      old = {"s1", "172.20.1.50", 4000}
      new = {"s1", "172.20.1.52", 4000}
      # During a tenant swap both collide on s1; keep the serving (old) member.
      assert HAProxy.prefer_healthy([old, new], fn {_l, h, _p} -> h == "172.20.1.50" end) ==
               [old]

      # None answering → keep all (HAProxy's own check still gates).
      assert HAProxy.prefer_healthy([old, new], fn _ -> false end) == [old, new]
    end
  end

  describe "extract_server_labels/1 (B-229 — membership vs address change)" do
    test "returns the sorted stable labels declared in a snippet" do
      assert HAProxy.extract_server_labels(@snippet) == [
               "srv0_192_168_101_50",
               "srv1_192_168_102_44"
             ]
    end

    test "a pure address repoint keeps the SAME label set (→ runtime fast path)" do
      two = """
      backend be_my_app
          server s1 172.20.4.41:4000 check cookie s1
          server s2 172.20.5.22:4000 check cookie s2
      """

      # host4's VM moved .41 -> .43; labels unchanged.
      repointed = String.replace(two, "172.20.4.41", "172.20.4.43")

      assert HAProxy.extract_server_labels(two) == HAProxy.extract_server_labels(repointed)
      assert HAProxy.extract_server_labels(two) == ["s1", "s2"]
    end

    test "dropping/restoring a slot CHANGES the label set (→ must reload, not runtime add)" do
      one = "backend be_my_app\n    server s1 172.20.4.41:4000 check cookie s1\n"

      two =
        "backend be_my_app\n    server s1 172.20.4.41:4000 check cookie s1\n" <>
          "    server s2 172.20.5.22:4000 check cookie s2\n"

      refute HAProxy.extract_server_labels(one) == HAProxy.extract_server_labels(two)
      assert HAProxy.extract_server_labels(one) == ["s1"]
    end

    test "empty / garbage snippet yields no labels" do
      assert HAProxy.extract_server_labels("") == []
    end
  end

  describe "local_subnet_prefix/1" do
    test "derives the host's bridge /24 from the configured plan" do
      assert HAProxy.local_subnet_prefix("host1") == "172.20.1."
      assert HAProxy.local_subnet_prefix("server4") == "172.20.4."
    end

    test "follows a non-default bridge plan" do
      prev = Application.get_env(:fusebox, :bridge_network)
      Application.put_env(:fusebox, :bridge_network, prefix: "10.1", host_offset: 0)

      try do
        assert HAProxy.local_subnet_prefix("host2") == "10.1.2."
      after
        if prev,
          do: Application.put_env(:fusebox, :bridge_network, prev),
          else: Application.delete_env(:fusebox, :bridge_network)
      end
    end

    test "a name without a host index has no subnet" do
      assert HAProxy.local_subnet_prefix("edge") == nil
    end
  end

  describe "merge_local_server/3" do
    test "replaces the local (host1) entry, keeps the peer" do
      {existing, _} = HAProxy.parse_backend_snippet(@snippet)

      merged = HAProxy.merge_local_server(existing, "172.20.1.", "http://172.20.1.52:4000")

      assert merged == [
               "http://172.20.2.44:4000",
               "http://172.20.1.52:4000"
             ]
    end

    test "replaces the local (host2) entry, keeps the peer" do
      {existing, _} = HAProxy.parse_backend_snippet(@snippet)

      merged = HAProxy.merge_local_server(existing, "172.20.2.", "http://172.20.2.60:4000")

      assert merged == [
               "http://172.20.1.50:4000",
               "http://172.20.2.60:4000"
             ]
    end

    test "adds the local entry when only the peer was present" do
      merged =
        HAProxy.merge_local_server(
          ["http://172.20.2.44:4000"],
          "172.20.1.",
          "http://172.20.1.52:4000"
        )

      assert merged == ["http://172.20.2.44:4000", "http://172.20.1.52:4000"]
    end

    test "is idempotent when the new URL already matches the local entry" do
      merged =
        HAProxy.merge_local_server(
          ["http://172.20.2.44:4000", "http://172.20.1.52:4000"],
          "172.20.1.",
          "http://172.20.1.52:4000"
        )

      assert merged == ["http://172.20.2.44:4000", "http://172.20.1.52:4000"]
    end

    test "from-empty yields just the local entry" do
      assert HAProxy.merge_local_server([], "172.20.1.", "http://172.20.1.52:4000") ==
               ["http://172.20.1.52:4000"]
    end
  end

  describe "ops_center_server_set/3 (B-087)" do
    test "combines local + peer into a sorted, deduped set" do
      assert HAProxy.ops_center_server_set(
               ["http://172.20.1.50:4000"],
               ["http://172.20.2.42:4000"],
               []
             ) == ["http://172.20.1.50:4000", "http://172.20.2.42:4000"]
    end

    test "renders byte-identical regardless of which host computes it (sorted)" do
      local = ["http://172.20.1.50:4000"]
      peer = ["http://172.20.2.42:4000"]
      # host1 sees {local: .50, peer: .42}; host2 sees {local: .42, peer: .50}
      assert HAProxy.ops_center_server_set(local, peer, []) ==
               HAProxy.ops_center_server_set(peer, local, [])
    end

    test "peer scan empty → preserve existing non-local entries (failover kept on RPC blip)" do
      existing = ["http://172.20.1.50:4000", "http://172.20.2.42:4000"]

      assert HAProxy.ops_center_server_set(["http://172.20.1.50:4000"], [], existing) ==
               ["http://172.20.1.50:4000", "http://172.20.2.42:4000"]
    end

    test "peer scan empty + no prior snippet → just local" do
      assert HAProxy.ops_center_server_set(["http://172.20.1.50:4000"], [], []) ==
               ["http://172.20.1.50:4000"]
    end

    test "includes both local VMs during a swap (old + new), deduped" do
      local = ["http://172.20.1.50:4000", "http://172.20.1.12:4000"]
      peer = ["http://172.20.2.42:4000"]

      assert HAProxy.ops_center_server_set(local, peer, []) == [
               "http://172.20.1.12:4000",
               "http://172.20.1.50:4000",
               "http://172.20.2.42:4000"
             ]
    end

    test "all empty → empty set" do
      assert HAProxy.ops_center_server_set([], [], []) == []
    end
  end

  describe "server_label/2 (B-145)" do
    test "maps the fc-bridge /24 to a stable, IP-free host label" do
      assert HAProxy.server_label("172.20.1.49", 0) == "s1"
      assert HAProxy.server_label("172.20.1.12", 7) == "s1"
      assert HAProxy.server_label("172.20.2.41", 1) == "s2"
      assert HAProxy.server_label("172.20.2.42", 9) == "s2"
    end

    test "B-229: data-driven off the octet — covers the host4/host5 fleet" do
      # Hosts 4/5 (10.1.4/10.1.5): the label must follow the ordinal
      # (100+N) rather than silently falling back to the positional index.
      assert HAProxy.server_label("172.20.4.43", 0) == "s4"
      assert HAProxy.server_label("172.20.4.50", 3) == "s4"
      assert HAProxy.server_label("172.20.5.43", 1) == "s5"
      assert HAProxy.server_label("172.20.5.50", 9) == "s5"
    end

    test "B-229: two VMs on the same host collapse to ONE label (so dedup fires)" do
      # The swap-window invariant the prefer-healthy dedup relies on: old+new on
      # host4 must share a label, not split into srv0/srv1.
      assert HAProxy.server_label("172.20.4.43", 0) ==
               HAProxy.server_label("172.20.4.45", 1)
    end

    test "the label is independent of the IP within the subnet (survives a deploy)" do
      # host2's VM moves .42 -> .41 across a swap; the label (and thus the
      # cookie value + runtime slot name) does not move.
      assert HAProxy.server_label("172.20.2.42", 1) ==
               HAProxy.server_label("172.20.2.41", 1)
    end

    test "falls back to the positional index (still IP-free) for an unknown subnet" do
      assert HAProxy.server_label("10.0.0.5", 0) == "srv0"
      assert HAProxy.server_label("172.16.3.9", 2) == "srv2"
    end
  end

  describe "missing_members/2 (B-886 — the §2.12 verify-after-write core)" do
    # This pump returned :ok on both hosts while be_ops_center still pointed at
    # an address with no VM behind it. be_ops_center is the path every heartbeat,
    # MCP call and operator page travels, so a silent no-op is discovered only
    # when the control plane is unreachable — or not at all: the same fault
    # stalled an ops_center swap for ten minutes behind a healthy edge.

    test "everything rendered → nothing missing" do
      s = ["http://172.20.4.93:4000", "http://172.20.5.109:4000"]
      assert HAProxy.missing_members(s, s) == []
    end

    test "a member silently dropped from the render is reported" do
      intended = ["http://172.20.4.93:4000", "http://172.20.5.109:4000"]
      rendered = ["http://172.20.4.93:4000"]

      assert HAProxy.missing_members(intended, rendered) == ["http://172.20.5.109:4000"]
    end

    test "the exact B-886 shape: peer half left at the OLD address" do
      # local (s4) correct, peer (s5) stale — what both edges showed after the
      # 2026-08-03 swap while the pump reported success.
      intended = ["http://172.20.4.93:4000", "http://172.20.5.109:4000"]
      rendered = ["http://172.20.4.93:4000", "http://172.20.5.104:4000"]

      assert HAProxy.missing_members(intended, rendered) == ["http://172.20.5.109:4000"],
             "a stale peer member must be reported, not returned as :ok"
    end

    test "an extra rendered member is not 'missing' — we assert coverage, not equality" do
      # A draining old member may still be present; that is not a failed write.
      intended = ["http://172.20.4.93:4000"]
      rendered = ["http://172.20.4.93:4000", "http://172.20.5.104:4000"]

      assert HAProxy.missing_members(intended, rendered) == []
    end

    test "an empty render loses everything" do
      intended = ["http://172.20.4.93:4000"]
      assert HAProxy.missing_members(intended, []) == intended
    end
  end
end
