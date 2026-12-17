defmodule Fusebox.HAProxyRuntimePlanSyncTest do
  @moduledoc """
  B-598 make-before-break planner (`HAProxyRuntime.plan_sync/2`). The invariant:
  a backend never loses its last currently-UP server to a remove or an in-place
  address flip — so a continuous stream of deploys can never strand `be_<slug>`
  at zero UP members (`NOSRV` → 503). The burst simulation is the real proof;
  the unit cases pin the individual decisions.
  """
  use ExUnit.Case, async: true

  alias Fusebox.HAProxyRuntime, as: RT

  # existing slot (as list_servers returns it)
  defp have(name, addr, state), do: %{name: name, addr: addr, port: 4000, state: state}
  # desired server (as callers pass it)
  defp want(name, addr), do: %{name: name, address: addr, port: 4000}

  describe "plan_sync/2 — never-drop-last-UP" do
    test "holds the delete of the last UP server (add new, keep old serving)" do
      existing = [have("s5_v0", "10.1.5.10", :up)]
      desired = [want("s5_v1", "10.1.5.11")]

      # Adds the replacement; does NOT delete the only serving member yet.
      assert RT.plan_sync(existing, desired) == [{:add, "s5_v1", "10.1.5.11", 4000}]
    end

    test "reaps the old once a peer UP survives — add before del" do
      existing = [have("s5_v0", "10.1.5.10", :up), have("s4", "10.1.4.10", :up)]
      desired = [want("s5_v1", "10.1.5.11"), want("s4", "10.1.4.10")]

      ops = RT.plan_sync(existing, desired)
      assert {:add, "s5_v1", "10.1.5.11", 4000} in ops
      assert {:del, "s5_v0"} in ops

      add_i = Enum.find_index(ops, &match?({:add, "s5_v1", _, _}, &1))
      del_i = Enum.find_index(ops, &match?({:del, "s5_v0"}, &1))
      assert add_i < del_i, "a new member must be registered before the old is disturbed"
    end

    test "holds an in-place flip of the last UP server" do
      existing = [have("s5", "10.1.5.10", :up)]
      # same slot name, new address → an in-place `set server addr` (resets health)
      desired = [want("s5", "10.1.5.11")]

      assert RT.plan_sync(existing, desired) == []
    end

    test "flips in place when a peer UP survives" do
      existing = [have("s5", "10.1.5.10", :up), have("s4", "10.1.4.10", :up)]
      desired = [want("s5", "10.1.5.11"), want("s4", "10.1.4.10")]

      assert RT.plan_sync(existing, desired) == [{:update, "s5", "10.1.5.11", 4000}]
    end

    test "a DOWN (dead) slot is removed freely — it is not a serving member" do
      existing = [have("s5_dead", "10.1.5.10", :down), have("s4", "10.1.4.10", :up)]
      desired = [want("s4", "10.1.4.10")]

      assert RT.plan_sync(existing, desired) == [{:del, "s5_dead"}]
    end

    test "no-op when converged" do
      existing = [have("s4", "10.1.4.10", :up), have("s5", "10.1.5.10", :up)]
      desired = [want("s4", "10.1.4.10"), want("s5", "10.1.5.10")]

      assert RT.plan_sync(existing, desired) == []
    end

    test "an already-zero-UP backend recovers (guard does not block when nothing is UP)" do
      existing = [
        have("s4_old", "10.1.4.10", :down),
        have("s5_old", "10.1.5.10", :down)
      ]

      desired = [want("s4_new", "10.1.4.11"), want("s5_new", "10.1.5.11")]

      ops = RT.plan_sync(existing, desired)
      assert {:del, "s4_old"} in ops
      assert {:del, "s5_old"} in ops
      assert {:add, "s4_new", "10.1.4.11", 4000} in ops
    end
  end

  describe "burst simulation — a continuous overlapping-swap stream never strands zero UP" do
    # A new/flipped slot boots for 2 ticks before HAProxy marks it UP.
    @boot_ticks 2

    # Adversarial stream: swap s5, then s4 BEFORE s5's new VM has booted, then s5
    # again, … — both hosts perpetually mid-swap. This is the shape that 503'd
    # myapp at 12:57 (both slots DOWN at the same instant).
    defp swap_stream do
      for v <- 1..6 do
        host = if rem(v, 2) == 1, do: "s5", else: "s4"
        other = if host == "s5", do: "s4", else: "s5"
        # desired = the freshest VM on `host` (new version) + the other host's
        # most recent version.
        [want("#{host}_v#{v}", ip(host, v)), want("#{other}_v#{v - 1}", ip(other, v - 1))]
      end
    end

    defp ip("s5", v), do: "10.1.5.#{10 + v}"
    defp ip("s4", v), do: "10.1.4.#{10 + v}"

    test "guarded plan_sync keeps >= 1 UP at every tick" do
      # start converged: one serving VM per host (v0)
      model0 = [
        %{name: "s4_v0", addr: ip("s4", 0), state: :up, boot: 0},
        %{name: "s5_v0", addr: ip("s5", 0), state: :up, boot: 0}
      ]

      min_up =
        Enum.reduce(swap_stream(), {model0, 999}, fn desired, {model, min} ->
          ops = RT.plan_sync(existing_of(model), desired)
          model = apply_ops(model, ops)
          # The invariant holds at the INSTANT the plan lands (old removed, new
          # not yet UP) — that is exactly when HAProxy would 503. Measure there,
          # before booting heals it.
          min = min(min, up_count(model))
          {advance(model), min}
        end)
        |> elem(1)

      assert min_up >= 1, "backend stranded at zero UP during the swap stream"
    end

    test "the same stream WITHOUT the guard does strand zero UP (the bug this fixes)" do
      model0 = [
        %{name: "s4_v0", addr: ip("s4", 0), state: :up, boot: 0},
        %{name: "s5_v0", addr: ip("s5", 0), state: :up, boot: 0}
      ]

      min_up =
        Enum.reduce(swap_stream(), {model0, 999}, fn desired, {model, min} ->
          ops = unguarded_plan(existing_of(model), desired)
          model = apply_ops(model, ops)
          min = min(min, up_count(model))
          {advance(model), min}
        end)
        |> elem(1)

      assert min_up == 0,
             "expected the unguarded plan to strand the backend (test would be toothless otherwise)"
    end

    # ---- tiny HAProxy model ----

    defp existing_of(model),
      do: Enum.map(model, &%{name: &1.name, addr: &1.addr, port: 4000, state: &1.state})

    defp up_count(model), do: Enum.count(model, &(&1.state == :up))

    # add/flip start DOWN and boot for @boot_ticks; del removes.
    defp apply_ops(model, ops) do
      Enum.reduce(ops, model, fn
        {:add, name, addr, _p}, m ->
          m ++ [%{name: name, addr: addr, state: :down, boot: @boot_ticks}]

        {:update, name, addr, _p}, m ->
          Enum.map(m, fn s ->
            if s.name == name, do: %{s | addr: addr, state: :down, boot: @boot_ticks}, else: s
          end)

        {:del, name}, m ->
          Enum.reject(m, &(&1.name == name))
      end)
    end

    defp advance(model) do
      Enum.map(model, fn
        %{state: :down, boot: b} = s when b > 1 -> %{s | boot: b - 1}
        %{state: :down} = s -> %{s | state: :up, boot: 0}
        s -> s
      end)
    end

    # The pre-B-598 behavior: add + in-place-flip + del with no last-UP guard.
    defp unguarded_plan(existing, desired) do
      existing_map = Map.new(existing, &{&1.name, &1})
      desired_map = Map.new(desired, &{&1.name, &1})

      adds =
        desired
        |> Enum.reject(&Map.has_key?(existing_map, &1.name))
        |> Enum.map(&{:add, &1.name, &1.address, &1.port})

      updates =
        desired
        |> Enum.filter(fn s ->
          case existing_map[s.name] do
            %{addr: a, port: p} -> a != s.address or p != s.port
            _ -> false
          end
        end)
        |> Enum.map(&{:update, &1.name, &1.address, &1.port})

      dels =
        existing
        |> Enum.reject(&Map.has_key?(desired_map, &1.name))
        |> Enum.map(&{:del, &1.name})

      adds ++ updates ++ dels
    end
  end
end
