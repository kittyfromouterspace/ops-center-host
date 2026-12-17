defmodule Fusebox.HAProxyRuntimePlanSlotsTest do
  @moduledoc """
  B-603 server-template slot planner (`HAProxyRuntime.plan_slots/2`). In the
  static edge, a tenant `be_<slug>` is a fixed pool of `server-template` slots;
  fusebox ASSIGNS a live VM IP to a free (`:maint`) slot and RELEASES a slot whose
  VM is gone — never in-place-flipping a serving slot, and never releasing the
  last UP slot.
  """
  use ExUnit.Case, async: true

  alias Fusebox.HAProxyRuntime, as: RT

  # a pool slot as list_servers returns it. state :maint = FREE.
  defp slot(name, addr, state), do: %{name: name, addr: addr, port: 4000, state: state}
  defp free(name), do: slot(name, "0.0.0.0", :maint)

  describe "plan_slots/2 — assign / release / make-before-break" do
    test "assigns a new IP to the first free slot" do
      slots = [free("srv1"), free("srv2")]
      assert RT.plan_slots(slots, ["10.1.4.10"]) == [{:assign, "srv1", "10.1.4.10"}]
    end

    test "converged pool → no ops" do
      slots = [
        slot("srv1", "10.1.4.10", :up),
        slot("srv2", "10.1.5.10", :up),
        free("srv3")
      ]

      assert RT.plan_slots(slots, ["10.1.4.10", "10.1.5.10"]) == []
    end

    test "releases a stale slot when a peer stays UP" do
      slots = [
        slot("srv1", "10.1.4.10", :up),
        slot("srv2", "10.1.5.10", :up),
        free("srv3")
      ]

      assert RT.plan_slots(slots, ["10.1.5.10"]) == [{:release, "srv1"}]
    end

    test "a DOWN stale slot (reaped VM) is freed while an UP peer survives" do
      slots = [slot("srv1", "10.1.4.10", :down), slot("srv2", "10.1.5.10", :up)]
      assert RT.plan_slots(slots, ["10.1.5.10"]) == [{:release, "srv1"}]
    end

    test "a swap assigns the new VM BEFORE releasing the old (peer survives)" do
      slots = [
        slot("srv1", "10.1.4.10", :up),
        slot("srv2", "10.1.5.10", :up),
        free("srv3")
      ]

      # host-4 swaps .10 → .11; host-5 unchanged and UP
      assert RT.plan_slots(slots, ["10.1.4.11", "10.1.5.10"]) ==
               [{:assign, "srv3", "10.1.4.11"}, {:release, "srv1"}]
    end

    test "never releases the last UP slot — defers until a replacement is UP" do
      slots = [slot("srv1", "10.1.4.10", :up), free("srv2")]
      # the only UP slot's VM is being replaced; the new one isn't up yet.
      # Assign the new slot; do NOT release the last serving slot this tick.
      assert RT.plan_slots(slots, ["10.1.4.11"]) == [{:assign, "srv2", "10.1.4.11"}]
    end

    test "caps (no assign) when the free pool is exhausted" do
      slots = [slot("srv1", "10.1.4.10", :up)]
      assert RT.plan_slots(slots, ["10.1.4.11", "10.1.5.11"]) == []
    end
  end

  describe "plan_slots/2 — dedup (B-621: churn leaves duplicate-addr slots)" do
    test "releases DOWN duplicate copies of an addr, keeps one" do
      # be_my_app churn: .104.66 landed on srv2/srv3/srv4 (all down), .105.46 UP.
      slots = [
        slot("srv1", "10.1.5.46", :maint),
        slot("srv2", "10.1.4.66", :down),
        slot("srv3", "10.1.4.66", :down),
        slot("srv4", "10.1.4.66", :down),
        slot("srv5", "10.1.5.46", :up)
      ]

      plan = RT.plan_slots(slots, ["10.1.5.46", "10.1.4.66"])
      releases = for {:release, n} <- plan, do: n
      # two of the three .104.66 copies released; exactly one .104.66 slot kept.
      assert length(releases) == 2
      assert Enum.all?(releases, &(&1 in ["srv2", "srv3", "srv4"]))
      # no assigns (both desired IPs already covered), and srv5 (UP .105.46) untouched.
      refute Enum.any?(plan, &match?({:assign, _, _}, &1))
      refute {:release, "srv5"} in plan
    end

    test "when duplicates include an UP slot, the UP one is kept" do
      slots = [
        slot("srv1", "10.1.4.10", :down),
        slot("srv2", "10.1.4.10", :up),
        slot("srv3", "10.1.4.10", :down)
      ]

      plan = RT.plan_slots(slots, ["10.1.4.10"])
      releases = for {:release, n} <- plan, do: n
      assert Enum.sort(releases) == ["srv1", "srv3"]
      refute {:release, "srv2"} in plan
    end

    test "no duplicates → no dedup releases (unchanged behaviour)" do
      slots = [
        slot("srv1", "10.1.4.10", :up),
        slot("srv2", "10.1.5.10", :up),
        free("srv3")
      ]

      assert RT.plan_slots(slots, ["10.1.4.10", "10.1.5.10"]) == []
    end
  end

  describe "burst — the plan never strands zero UP" do
    @boot_ticks 2
    @pool 8

    test "guarded plan_slots keeps >= 1 UP through a disciplined overlapping-swap stream" do
      min_up =
        Enum.reduce(disciplined_stream(), {converged(), 999}, fn desired, {m, mn} ->
          m = apply_ops(m, RT.plan_slots(existing_of(m), desired))
          mn = min(mn, up_count(m))
          {advance(m), mn}
        end)
        |> elem(1)

      assert min_up >= 1, "backend stranded at zero UP during the slot swap stream"
    end

    test "simultaneous both-host swap: guard holds the last UP; unguarded strands (teeth)" do
      model = converged()
      # both hosts swap in the SAME tick — both current UP slots go stale at once.
      desired = ["10.1.4.11", "10.1.5.11"]

      guarded = apply_ops(model, RT.plan_slots(existing_of(model), desired))

      assert up_count(guarded) >= 1,
             "guard must hold the outgoing UP slots until replacements are up"

      unguarded = apply_ops(model, unguarded_plan(existing_of(model), desired))
      assert up_count(unguarded) == 0, "the same step unguarded releases both UP slots → NOSRV"
    end

    # ── tiny slot-pool model ──
    # Start converged: two VMs (one per host) UP on srv1/srv2; the rest free.
    defp converged do
      base = for i <- 1..@pool, do: %{name: "srv#{i}", addr: "0.0.0.0", state: :maint, boot: 0}

      base
      |> put_slot("srv1", "10.1.4.10", :up)
      |> put_slot("srv2", "10.1.5.10", :up)
    end

    # Realistic reconciler discipline: the old VM stays in kernel truth (desired)
    # until the new one is UP, so every tick retains a currently-UP IP; both hosts
    # churn back-to-back. host4 = 10.1.4.1x, host5 = .105.1x.
    defp disciplined_stream do
      [
        ["10.1.4.10", "10.1.5.10", "10.1.4.11"],
        ["10.1.5.10", "10.1.4.11", "10.1.5.11"],
        ["10.1.4.11", "10.1.5.11", "10.1.4.12"],
        ["10.1.5.11", "10.1.4.12", "10.1.5.12"],
        ["10.1.4.12", "10.1.5.12", "10.1.4.13"]
      ]
    end

    defp existing_of(model),
      do: Enum.map(model, &%{name: &1.name, addr: &1.addr, port: 4000, state: &1.state})

    defp up_count(model), do: Enum.count(model, &(&1.state == :up))

    defp put_slot(model, name, addr, state) do
      Enum.map(model, fn s ->
        if s.name == name, do: %{s | addr: addr, state: state, boot: 0}, else: s
      end)
    end

    defp apply_ops(model, ops) do
      Enum.reduce(ops, model, fn
        {:assign, name, ip}, m ->
          Enum.map(m, fn s ->
            if s.name == name, do: %{s | addr: ip, state: :down, boot: @boot_ticks}, else: s
          end)

        {:release, name}, m ->
          Enum.map(m, fn s ->
            if s.name == name, do: %{s | addr: "0.0.0.0", state: :maint, boot: 0}, else: s
          end)
      end)
    end

    # only a booting slot (boot set on assign) transitions to UP; a released slot
    # is :maint and stays free.
    defp advance(model) do
      Enum.map(model, fn
        %{state: :down, boot: b} = s when b > 1 -> %{s | boot: b - 1}
        %{state: :down, boot: 1} = s -> %{s | state: :up, boot: 0}
        s -> s
      end)
    end

    # pre-B-603 shape: assign new, release ALL stale (no last-UP guard).
    defp unguarded_plan(slots, desired_ips) do
      desired = MapSet.new(desired_ips)
      assigned = for s <- slots, s.state != :maint, into: %{}, do: {s.addr, s.name}
      free = for s <- slots, s.state == :maint, do: s.name
      new_ips = desired_ips |> Enum.uniq() |> Enum.reject(&Map.has_key?(assigned, &1))

      {assigns, _} =
        Enum.reduce(new_ips, {[], free}, fn ip, {ops, fr} ->
          case fr do
            [s | rest] -> {[{:assign, s, ip} | ops], rest}
            [] -> {ops, []}
          end
        end)

      releases = for {ip, name} <- assigned, not MapSet.member?(desired, ip), do: {:release, name}
      Enum.reverse(assigns) ++ releases
    end
  end
end
