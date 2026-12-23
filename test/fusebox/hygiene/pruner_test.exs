defmodule Fusebox.Hygiene.PrunerTest do
  @moduledoc """
  B-5173: the pruner must never delete the tap of a VM that is starting. A
  tap is deleted only when it was unowned on two consecutive ticks, and VMs
  registered in VMInstanceRegistry (configuring/starting) own their taps.
  """
  use ExUnit.Case, async: true

  alias Fusebox.Hygiene.Pruner

  @vm "space-7f2d2dca46e5"

  test "a tap unowned for the first time survives the tick" do
    tap = Pruner.tap_name(@vm)
    assert {[], candidates} = Pruner.plan(MapSet.new(), [tap], MapSet.new())
    assert MapSet.member?(candidates, tap)
  end

  test "a tap unowned on two consecutive ticks is deleted" do
    tap = Pruner.tap_name(@vm)
    {[], candidates} = Pruner.plan(MapSet.new(), [tap], MapSet.new())
    assert {[^tap], after_delete} = Pruner.plan(MapSet.new(), [tap], candidates)
    refute MapSet.member?(after_delete, tap)
  end

  test "a tap whose VM appeared between ticks is not deleted" do
    tap = Pruner.tap_name(@vm)
    {[], candidates} = Pruner.plan(MapSet.new(), [tap], MapSet.new())
    assert {[], next} = Pruner.plan(MapSet.new([@vm]), [tap], candidates)
    assert MapSet.size(next) == 0
  end

  test "owners include VMs registered in VMInstanceRegistry, not only running ones" do
    owners = Pruner.owners(["running-a"], [@vm])
    tap = Pruner.tap_name(@vm)
    cl = Pruner.cluster_tap_name(@vm)
    {[], c1} = Pruner.plan(owners, [tap, cl], MapSet.new())
    assert {[], _} = Pruner.plan(owners, [tap, cl], c1)
  end

  describe "tick/4 when a lookup fails (B-5177)" do
    setup do
      tap = Pruner.tap_name(@vm)
      %{tap: tap, previous: MapSet.new([tap])}
    end

    test "a failed VM scan deletes nothing and keeps the candidates", %{tap: tap, previous: prev} do
      assert {[], ^prev} = Pruner.tick({:error, :boom}, {:ok, []}, [tap], prev)
    end

    test "a failed registry lookup deletes nothing and keeps the candidates", %{
      tap: tap,
      previous: prev
    } do
      assert {[], ^prev} = Pruner.tick({:ok, []}, {:error, :badarg}, [tap], prev)
    end

    test "two failed ticks in a row never delete a running VM's tap", %{tap: tap} do
      {[], c1} = Pruner.tick({:error, :boom}, {:error, :boom}, [tap], MapSet.new())
      assert {[], c2} = Pruner.tick({:error, :boom}, {:error, :boom}, [tap], c1)
      assert MapSet.size(c2) == 0
    end

    test "a failed tick does not reset the two-strike count", %{tap: tap} do
      {[], c1} = Pruner.tick({:ok, []}, {:ok, []}, [tap], MapSet.new())
      {[], c2} = Pruner.tick({:error, :boom}, {:ok, []}, [tap], c1)
      assert {[^tap], _} = Pruner.tick({:ok, []}, {:ok, []}, [tap], c2)
    end

    test "with both lookups ok it plans as before", %{tap: tap} do
      assert {[], c1} = Pruner.tick({:ok, ["other"]}, {:ok, []}, [tap], MapSet.new())
      assert {[^tap], _} = Pruner.tick({:ok, ["other"]}, {:ok, []}, [tap], c1)
      assert {[], _} = Pruner.tick({:ok, []}, {:ok, [@vm]}, [tap], c1)
    end
  end
end
