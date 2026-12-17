defmodule Fusebox.HAProxyStateMergeTest do
  @moduledoc """
  B-613: `Fusebox.HAProxy.merge_state_dump/2` — the static-edge pre-reload merge
  that stops a `show servers state` dump from clobbering the StaticEdgeCutover seed
  (or an already-assigned slot) with empty `0.0.0.0 disabled` slot lines. Invariant:
  a reload must never leave a server-template tenant slot empty.

  Field map (state-file v1): `be_id be_name srv_id srv_name srv_addr srv_op_state
  srv_admin_state … SRV_PORT(18) …`. Identity = (be_name, srv_name).
  """
  use ExUnit.Case, async: true

  alias Fusebox.HAProxy

  @header "1\n# be_id be_name srv_id srv_name srv_addr srv_op_state srv_admin_state srv_uweight srv_iweight srv_time_since_last_change srv_check_status srv_check_result srv_check_health srv_check_state srv_agent_state bk_f_forced_id srv_f_forced_id srv_fqdn srv_port srvrecord srv_use_ssl srv_check_port srv_check_addr srv_agent_addr srv_agent_port"

  # a live/seed state line for be/srv at addr with op/admin state.
  defp line(be, id, srv, addr, op, admin),
    do: "10 #{be} #{id} #{srv} #{addr} #{op} #{admin} 1 1 0 15 3 3 6 0 0 0 - 4000 - 0 0 - - 0"

  # a free server-template slot as HAProxy 3.2.9 dumps it: op=0, admin=5 (FMAINT|CMAINT).
  defp disabled(be, id, srv), do: line(be, id, srv, "0.0.0.0", 0, 5)
  defp up(be, id, srv, addr), do: line(be, id, srv, addr, 2, 0)

  defp dump(lines), do: Enum.join([@header | lines], "\n") <> "\n"

  # data lines of a merged dump, keyed (be, srv) => addr, for easy assertions.
  defp addrs(merged) do
    merged
    |> String.split("\n", trim: true)
    |> Enum.reject(&(&1 == "1" or String.starts_with?(&1, "#")))
    |> Map.new(fn l ->
      [_be_id, be, _id, srv, addr | _] = String.split(l)
      {{be, srv}, addr}
    end)
  end

  describe "merge_state_dump/2 — seed preservation" do
    test "a live 0.0.0.0 slot does NOT clobber an existing real-IP seed line" do
      # cutover: config reloaded, slots still disabled in the live dump; the seed
      # file already carries the live IPs. The merge must keep the seed.
      live = dump([disabled("be_my_app", 1, "srv1"), disabled("be_my_app", 2, "srv2")])

      seed =
        dump([
          up("be_my_app", 1, "srv1", "10.1.4.10"),
          disabled("be_my_app", 2, "srv2")
        ])

      merged = HAProxy.merge_state_dump(live, seed)
      a = addrs(merged)

      assert a[{"be_my_app", "srv1"}] == "10.1.4.10"
      assert a[{"be_my_app", "srv2"}] == "0.0.0.0"
    end

    test "seed slots absent from the running config (live dump) are preserved" do
      # before the Ansible reload the running config has no server-template yet, so
      # the live dump has none of the srvN slots — the seed lines must survive.
      live = dump([up("be_ops_center", 1, "s4", "10.1.4.12")])

      seed =
        dump([
          up("be_my_app", 1, "srv1", "10.1.4.10"),
          up("be_my_app", 2, "srv2", "10.1.5.10")
        ])

      a = HAProxy.merge_state_dump(live, seed) |> addrs()

      assert a[{"be_ops_center", "s4"}] == "10.1.4.12"
      assert a[{"be_my_app", "srv1"}] == "10.1.4.10"
      assert a[{"be_my_app", "srv2"}] == "10.1.5.10"
    end
  end

  describe "merge_state_dump/2 — steady state keeps live truth" do
    test "a live real-IP slot wins over a stale file line (a swap advanced the IP)" do
      # socket assigned srv1 → .11 (a swap); the old state file still says .10.
      # B-025 wants the current UP IP persisted, so live wins.
      live = dump([up("be_my_app", 1, "srv1", "10.1.4.11")])
      file = dump([up("be_my_app", 1, "srv1", "10.1.4.10")])

      a = HAProxy.merge_state_dump(live, file) |> addrs()
      assert a[{"be_my_app", "srv1"}] == "10.1.4.11"
    end

    test "idempotent: merging a dump with an identical file is a no-op" do
      d =
        dump([
          up("be_my_app", 1, "srv1", "10.1.4.10"),
          disabled("be_my_app", 2, "srv2")
        ])

      assert HAProxy.merge_state_dump(d, d) == d
    end

    test "survives a SECOND merge (reload → dump → reload) without regressing slots" do
      # simulate the ops_center pump reloading twice while srv1 serves and srv2 is
      # still a free pool slot: the served IP must persist through both.
      live =
        dump([
          up("be_my_app", 1, "srv1", "10.1.4.10"),
          disabled("be_my_app", 2, "srv2")
        ])

      seed =
        dump([
          up("be_my_app", 1, "srv1", "10.1.4.10"),
          disabled("be_my_app", 2, "srv2")
        ])

      once = HAProxy.merge_state_dump(live, seed)
      twice = HAProxy.merge_state_dump(live, once)

      a = addrs(twice)
      assert a[{"be_my_app", "srv1"}] == "10.1.4.10"
      assert a[{"be_my_app", "srv2"}] == "0.0.0.0"
    end
  end

  describe "merge_state_dump/2 — degenerate inputs" do
    test "an empty existing file leaves the live dump intact" do
      live = dump([up("be_my_app", 1, "srv1", "10.1.4.10")])
      assert HAProxy.merge_state_dump(live, "") == live
    end

    test "a headerless / empty live dump falls back to the raw dump (no crash)" do
      assert HAProxy.merge_state_dump("", "whatever") == ""
      assert HAProxy.merge_state_dump("garbage-no-header\n", "x") == "garbage-no-header\n"
    end
  end
end
