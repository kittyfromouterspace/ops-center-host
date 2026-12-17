defmodule Fusebox.HAProxyRuntimeTest do
  use ExUnit.Case, async: true

  alias Fusebox.HAProxyRuntime

  # `show servers state` line parsing. srv_port lives at absolute field 18; a
  # prior off-by-index read field 22 (srv_check_addr = "-") and reported EVERY
  # healthy server as port 0 — silently dropping healthy peers from swap merges
  # (resolvable_peer?) and blinding the B-087 repointer. These lock the field map
  # against a real `show servers state be_my_app` dump captured on host4.
  describe "parse_server_line/1" do
    test "reads the real srv_port (field 18), not srv_check_addr" do
      line =
        "10 be_my_app 1 s4 10.1.4.76 2 0 1 1 744 15 3 3 6 0 0 0 - 4000 - 0 0 - - 0"

      assert HAProxyRuntime.parse_server_line(line) ==
               %{name: "s4", addr: "10.1.4.76", port: 4000, state: :up}
    end

    test "maps op_state codes" do
      base = fn op ->
        "10 be_x 1 s4 10.1.4.76 #{op} 0 1 1 744 15 3 3 6 0 0 0 - 4000 - 0 0 - - 0"
      end

      assert HAProxyRuntime.parse_server_line(base.(0)).state == :down
      assert HAProxyRuntime.parse_server_line(base.(2)).state == :up
      assert HAProxyRuntime.parse_server_line(base.(4)).state == :maint
    end

    test "treats a '-' (mid-add, unconfigured) srv_port as 0" do
      line = "10 be_x 1 s5 10.1.5.44 5 0 1 1 0 15 3 3 6 0 0 0 - - - 0 0 - - 0"
      assert HAProxyRuntime.parse_server_line(line).port == 0
    end

    # B-612 (verified live on HAProxy 3.2.9): a FREE `server-template … disabled`
    # slot dumps op_state=0 with admin_state=5 (FMAINT 0x01 | CMAINT 0x04), addr
    # 0.0.0.0 — never op_state=4. It MUST parse `:maint` (FREE) so plan_slots fills it.
    test "a free disabled server-template slot (op=0, admin=5=FMAINT|CMAINT) parses :maint" do
      line = "10 be_my_app 1 srv1 0.0.0.0 0 5 1 1 0 15 3 3 6 0 0 0 - 4000 - 0 0 - - 0"

      assert HAProxyRuntime.parse_server_line(line) ==
               %{name: "srv1", addr: "0.0.0.0", port: 4000, state: :maint}
    end

    # THE trap this fix exists for: a SERVING socket-filled slot keeps CMAINT (0x04)
    # for life but clears FMAINT → admin_state=4, op_state=2 (UP). It must NOT parse
    # :maint (a mask that included CMAINT would flag it FREE → plan_slots duplicates
    # it → the 2026-07-14 canary churn).
    test "a SERVING slot (op=2, admin=4=CMAINT-only) parses :up, NOT :maint" do
      line = "10 be_my_app 1 srv1 10.1.4.76 2 4 1 1 0 6 3 2 6 0 0 0 - 4000 - 0 0 - - 0"
      assert HAProxyRuntime.parse_server_line(line).state == :up
    end

    test "a released slot (op=0, admin=5=FMAINT|CMAINT) parses :maint (FREE, reusable)" do
      line = "10 be_my_app 3 srv3 10.1.4.76 0 5 1 1 0 15 3 3 6 0 0 0 - 4000 - 0 0 - - 0"
      assert HAProxyRuntime.parse_server_line(line).state == :maint
    end

    test "an assigned-but-down slot (op=0, admin=4=CMAINT-only) parses :down, NOT free" do
      line = "10 be_my_app 1 srv1 10.1.4.76 0 4 1 1 0 15 3 3 6 0 0 0 - 4000 - 0 0 - - 0"
      assert HAProxyRuntime.parse_server_line(line).state == :down
    end

    test "a genuinely-down non-template server (op=0, admin=0) parses :down" do
      line = "10 be_my_app 1 srv1 10.1.4.76 0 0 1 1 0 15 3 3 6 0 0 0 - 4000 - 0 0 - - 0"
      assert HAProxyRuntime.parse_server_line(line).state == :down
    end

    test "a drained slot (admin FDRAIN 0x08, no FMAINT) is NOT a free :maint slot" do
      line = "10 be_my_app 1 srv1 10.1.4.76 3 8 1 1 0 15 3 3 6 0 0 0 - 4000 - 0 0 - - 0"
      assert HAProxyRuntime.parse_server_line(line).state != :maint
    end

    test "ignores a malformed / too-short line" do
      assert HAProxyRuntime.parse_server_line("garbage") == nil
      assert HAProxyRuntime.parse_server_line("10 be_x 1") == nil
      assert HAProxyRuntime.parse_server_line(nil) == nil
    end
  end

  # B-612 end-to-end at the parse layer: a pool of `disabled` slot lines (as a live
  # `show servers state be_<slug>` dump would render them) must be seen as FREE by
  # the slot planner and become assignable. Before the fix, every slot parsed
  # `:down` → zero free slots → `free_shortfall?` → empty backend → 503.
  describe "parse → plan_slots (a fresh disabled pool is fillable)" do
    test "a disabled pool assigns a live IP to the first free slot" do
      # real 3.2.9 free-slot dump: op=0, admin=5 (FMAINT|CMAINT), addr 0.0.0.0.
      dump = """
      10 be_my_app 1 srv1 0.0.0.0 0 5 1 1 0 15 3 3 6 0 0 0 - 4000 - 0 0 - - 0
      10 be_my_app 2 srv2 0.0.0.0 0 5 1 1 0 15 3 3 6 0 0 0 - 4000 - 0 0 - - 0
      """

      slots =
        dump
        |> String.split("\n", trim: true)
        |> Enum.map(&HAProxyRuntime.parse_server_line/1)

      assert Enum.all?(slots, &(&1.state == :maint))

      assert HAProxyRuntime.plan_slots(slots, ["10.1.4.10"]) ==
               [{:assign, "srv1", "10.1.4.10"}]
    end
  end

  describe "address_change_ok?/1 (HAProxy `set server addr` ack)" do
    test "accepts HAProxy's real success ack (not Done/empty)" do
      assert HAProxyRuntime.address_change_ok?(
               "IP changed from '10.1.4.42' to '10.1.4.76' by 'stats socket command'\n\n"
             )
    end

    test "accepts Done / empty for forward-compat" do
      assert HAProxyRuntime.address_change_ok?("")
      assert HAProxyRuntime.address_change_ok?("  \n")
      assert HAProxyRuntime.address_change_ok?("Done.")
    end

    test "accepts 'nothing changed' — the addr is already the target (B-621 idempotent re-fill)" do
      assert HAProxyRuntime.address_change_ok?("nothing changed\n\n")
    end

    test "rejects a real error response" do
      refute HAProxyRuntime.address_change_ok?("No such server.")
      refute HAProxyRuntime.address_change_ok?("Server not found.")
    end
  end

  describe "server_op_ok?/2 (add/del acks)" do
    test "accepts the add-server success ack" do
      assert HAProxyRuntime.server_op_ok?("New server registered.\n\n", "registered")
    end

    test "accepts the del-server success ack" do
      assert HAProxyRuntime.server_op_ok?("Server deleted.\n\n", "Server deleted")
    end

    test "rejects add/del errors (incl. a del error that contains the word 'deleted')" do
      refute HAProxyRuntime.server_op_ok?("unknown keyword '192.0.2.1'.\n\n", "registered")
      refute HAProxyRuntime.server_op_ok?("No such server.\n\n", "Server deleted")
      # del ERROR carries "deleted" but not the specific "Server deleted" phrase.
      refute HAProxyRuntime.server_op_ok?(
               "Only servers in maintenance mode can be deleted.\n\n",
               "Server deleted"
             )
    end

    test "empty / Done accepted for forward-compat" do
      assert HAProxyRuntime.server_op_ok?("", "registered")
      assert HAProxyRuntime.server_op_ok?("Done.", "Server deleted")
    end
  end

  # B-633: `show stat` CSV scur parse for the connection-aware reap drain.
  # Fields: 0 pxname · 1 svname · 2 qcur · 3 qmax · 4 scur.
  describe "parse_stat_scur/3" do
    test "reads scur for the matching (backend, server) row" do
      line = "be_my_app,s4,0,0,7,12,0,0,0,0,,0,,,,,,"
      assert HAProxyRuntime.parse_stat_scur(line, "be_my_app", "s4") == 7
    end

    test "zero sessions parses as 0 (drained)" do
      line = "be_my_app,s5,0,0,0,3,0,0,0,0,,0,,,,,,"
      assert HAProxyRuntime.parse_stat_scur(line, "be_my_app", "s5") == 0
    end

    test "nil for a different backend / server / the FRONTEND+BACKEND rows" do
      line = "be_my_app,s4,0,0,7,12,0,0,0,0,,0,,,,,,"
      assert HAProxyRuntime.parse_stat_scur(line, "be_wiki", "s4") == nil
      assert HAProxyRuntime.parse_stat_scur(line, "be_my_app", "s5") == nil
      assert HAProxyRuntime.parse_stat_scur("# pxname,svname,qcur,qmax,scur", "x", "y") == nil

      assert HAProxyRuntime.parse_stat_scur("be_my_app,BACKEND,0,0,7", "be_my_app", "s4") ==
               nil
    end

    test "nil on a malformed scur field" do
      assert HAProxyRuntime.parse_stat_scur("be_x,s4,0,0,-", "be_x", "s4") == nil
      assert HAProxyRuntime.parse_stat_scur("be_x,s4,0,0", "be_x", "s4") == nil
    end
  end
end
