defmodule Fusebox.RegistryReconcilerTest do
  @moduledoc """
  The pure dwell/selection logic for both directions of the reconciler.

  B-631: a `registry_only` name (registry claims a VM with no /proc process) is
  reaped only after it has been continuously divergent for >= dwell_ms — never
  on the first sighting, so a mid-boot / mid-shutdown transition can't be
  mistaken for a phantom.

  B-1059: a `kernel_only` name (a running VM the registry has forgotten) is
  re-adopted under the same dwell rule. The two directions are deliberately
  separate — separate clocks, separate mode flags — because they are not
  symmetric in consequence: a wrong reap loses bookkeeping, a wrong adopt does
  nothing (adopting an already-tracked VM is a no-op). Several tests below exist
  only to hold that separation in place.
  """
  use ExUnit.Case, async: true

  alias Fusebox.RegistryReconciler

  defp dvg(registry_only, kernel_only \\ []) do
    %{
      registry_only: MapSet.new(registry_only),
      kernel_only: MapSet.new(kernel_only),
      both: MapSet.new()
    }
  end

  @dwell 120_000

  test "a first-seen phantom is recorded but NOT reaped (dwell not elapsed)" do
    {reap, dwell} = RegistryReconciler.plan_reap(dvg(["vm-a"]), %{}, 1_000, @dwell)
    assert reap == []
    assert Map.has_key?(dwell, "vm-a")
  end

  test "a phantom past the dwell window is reaped" do
    dwell0 = %{"vm-a" => 0}
    {reap, _} = RegistryReconciler.plan_reap(dvg(["vm-a"]), dwell0, @dwell + 1, @dwell)
    assert reap == ["vm-a"]
  end

  test "a phantom exactly at the dwell boundary is reaped (>=)" do
    {reap, _} = RegistryReconciler.plan_reap(dvg(["vm-a"]), %{"vm-a" => 0}, @dwell, @dwell)
    assert reap == ["vm-a"]
  end

  test "a name that recovered (no longer registry_only) is dropped from dwell — its clock resets" do
    # vm-a was divergent long ago...
    dwell0 = %{"vm-a" => 0}
    # ...but this tick it's no longer a phantom (recovered), so it leaves the map.
    {reap, dwell} = RegistryReconciler.plan_reap(dvg([]), dwell0, @dwell + 1, @dwell)
    assert reap == []
    refute Map.has_key?(dwell, "vm-a")

    # If it re-diverges next tick, the dwell clock starts fresh (not from 0) —
    # so it is not instantly reaped.
    {reap2, _} = RegistryReconciler.plan_reap(dvg(["vm-a"]), dwell, @dwell + 2, @dwell)
    assert reap2 == []
  end

  test "the dwell timestamp is preserved across ticks while still divergent (clock keeps running)" do
    {[], dwell1} = RegistryReconciler.plan_reap(dvg(["vm-a"]), %{}, 1_000, @dwell)
    assert dwell1 == %{"vm-a" => 1_000}

    # Same phantom next tick, before dwell elapses → still not reaped, same t0.
    {[], dwell2} = RegistryReconciler.plan_reap(dvg(["vm-a"]), dwell1, 50_000, @dwell)
    assert dwell2 == %{"vm-a" => 1_000}

    # ...and once now - t0 >= dwell, reaped.
    {reap, _} = RegistryReconciler.plan_reap(dvg(["vm-a"]), dwell2, 1_000 + @dwell, @dwell)
    assert reap == ["vm-a"]
  end

  test "multiple phantoms each track their own dwell independently" do
    dwell0 = %{"old" => 0}

    {reap, dwell} =
      RegistryReconciler.plan_reap(dvg(["old", "new"]), dwell0, @dwell + 1, @dwell)

    # `old` (t0=0) is past dwell; `new` (first seen this tick) is not.
    assert reap == ["old"]
    assert Map.fetch!(dwell, "new") == @dwell + 1
  end

  test "kernel_only names never enter the reap set — the two directions don't mix" do
    {reap, dwell} =
      RegistryReconciler.plan_reap(dvg([], ["ghost-proc"]), %{}, @dwell + 1, @dwell)

    assert reap == []
    assert dwell == %{}
  end

  describe "plan_readopt/4 (B-1059)" do
    test "a first-seen kernel-only VM is recorded but NOT re-adopted (dwell not elapsed)" do
      {adopt, dwell} = RegistryReconciler.plan_readopt(dvg([], ["vm-a"]), %{}, 1_000, @dwell)
      assert adopt == []
      assert Map.has_key?(dwell, "vm-a")
    end

    test "a kernel-only VM past the dwell window is re-adopted" do
      {adopt, _} =
        RegistryReconciler.plan_readopt(dvg([], ["vm-a"]), %{"vm-a" => 0}, @dwell + 1, @dwell)

      assert adopt == ["vm-a"]
    end

    test "a VM that got tracked again is dropped from dwell — its clock resets" do
      {adopt, dwell} =
        RegistryReconciler.plan_readopt(dvg([], []), %{"vm-a" => 0}, @dwell + 1, @dwell)

      assert adopt == []
      assert dwell == %{}
    end

    # The mirror of the reap-side guard. A phantom (registry claims it, no
    # process) must never be handed to adoption — adoption is for VMs the kernel
    # confirms are running, and pointing it at a phantom would be an attempt to
    # track something that does not exist.
    test "registry_only names never enter the re-adopt set" do
      {adopt, dwell} =
        RegistryReconciler.plan_readopt(dvg(["phantom"], []), %{}, @dwell + 1, @dwell)

      assert adopt == []
      assert dwell == %{}
    end

    test "each direction keeps its own clock, so one cannot starve the other" do
      div = dvg(["phantom"], ["lost-vm"])

      {reap, reap_dwell} = RegistryReconciler.plan_reap(div, %{}, 1_000, @dwell)
      {adopt, adopt_dwell} = RegistryReconciler.plan_readopt(div, %{}, 1_000, @dwell)

      assert reap == []
      assert adopt == []
      assert Map.keys(reap_dwell) == ["phantom"]
      assert Map.keys(adopt_dwell) == ["lost-vm"]
    end
  end
end
