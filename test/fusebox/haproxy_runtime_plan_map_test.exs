defmodule Fusebox.HAProxyRuntimePlanMapTest do
  @moduledoc """
  B-604 domain-map reconciler (`HAProxyRuntime.plan_map/2`). ops_center keeps the
  static edge's `domain → be_<slug>` routing map current over the socket — adding
  new domains, updating changed backends, deleting removed ones — with no
  per-domain snippet file and no reload.
  """
  use ExUnit.Case, async: true

  alias Fusebox.HAProxyRuntime, as: RT

  test "adds a new domain" do
    current = %{"myapp.com" => "be_my_app"}
    desired = %{"myapp.com" => "be_my_app", "api.myapp.com" => "be_my_app"}
    assert RT.plan_map(current, desired) == [{:add, "api.myapp.com", "be_my_app"}]
  end

  test "updates a domain re-pointed to a different backend" do
    current = %{"forge.example.com" => "be_worker_app"}
    desired = %{"forge.example.com" => "be_worker_app_v2"}
    assert RT.plan_map(current, desired) == [{:set, "forge.example.com", "be_worker_app_v2"}]
  end

  test "deletes a domain no longer routed (e.g. a removed project)" do
    current = %{"myapp.com" => "be_my_app", "old.example" => "be_gone"}
    desired = %{"myapp.com" => "be_my_app"}
    assert RT.plan_map(current, desired) == [{:del, "old.example"}]
  end

  test "converged map → no ops" do
    m = %{"myapp.com" => "be_my_app", "ops-center.example.com" => "be_ops_center"}
    assert RT.plan_map(m, m) == []
  end

  test "a domainless project contributes nothing (no phantom entry)" do
    # be_fusebox has no domain → it never appears in desired → no map entry
    current = %{"ops-center.example.com" => "be_ops_center"}
    desired = %{"ops-center.example.com" => "be_ops_center"}
    ops = RT.plan_map(current, desired)
    assert ops == []
    refute Enum.any?(ops, fn op -> match?({_, _, "be_fusebox"}, op) end)
  end

  test "mixed add + set + del in one reconcile (adds/sets before dels)" do
    current = %{"a.com" => "be_a", "b.com" => "be_b_old", "gone.com" => "be_gone"}
    desired = %{"a.com" => "be_a", "b.com" => "be_b_new", "c.com" => "be_c"}

    ops = RT.plan_map(current, desired)
    assert {:add, "c.com", "be_c"} in ops
    assert {:set, "b.com", "be_b_new"} in ops
    assert {:del, "gone.com"} in ops
    # a.com unchanged → no op
    refute Enum.any?(ops, fn op -> match?({_, "a.com", _}, op) or match?({:del, "a.com"}, op) end)
    # dels come last
    del_i = Enum.find_index(ops, &match?({:del, _}, &1))
    addset = Enum.take(ops, del_i)
    assert Enum.all?(addset, fn op -> match?({:add, _, _}, op) or match?({:set, _, _}, op) end)
  end
end
