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
end
