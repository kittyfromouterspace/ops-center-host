defmodule Fusebox.KernelTruthTest do
  use ExUnit.Case, async: true

  alias Fusebox.KernelTruth

  describe "scan/0" do
    test "returns a list" do
      # Pure I/O — we can't deterministically assert the contents on a
      # CI box (it depends on what's actually running), but we can
      # assert the contract: never raises, always returns a list of
      # entries with `:name` and `:pid`.
      result = KernelTruth.scan()
      assert is_list(result)

      Enum.each(result, fn entry ->
        assert is_map(entry)
        assert is_binary(entry.name)
        assert is_integer(entry.pid)
        assert entry.pid > 0
      end)
    end
  end

  describe "scan_checked/1 (B-5177)" do
    test "an unreadable process table is an error, not an empty list" do
      missing = Path.join(System.tmp_dir!(), "no-proc-#{System.unique_integer([:positive])}")
      assert {:error, :enoent} = KernelTruth.scan_checked(missing)
    end

    test "a readable process table with no firecracker processes is ok and empty" do
      dir = Path.join(System.tmp_dir!(), "proc-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(dir, "4242"))
      File.write!(Path.join([dir, "4242", "cmdline"]), "sleep\u00001000\u0000")
      on_exit(fn -> File.rm_rf!(dir) end)
      assert {:ok, []} = KernelTruth.scan_checked(dir)
    end

    test "agrees with scan/0 on this host" do
      assert {:ok, list} = KernelTruth.scan_checked()

      assert Enum.map(list, & &1.name) |> Enum.sort() ==
               KernelTruth.scan() |> Enum.map(& &1.name) |> Enum.sort()
    end
  end

  describe "running?/1 (B-1058)" do
    test "a name no firecracker process carries is not running" do
      refute KernelTruth.running?("definitely-not-a-vm-#{System.unique_integer([:positive])}")
    end

    test "agrees with scan/0 for every name the kernel reports" do
      # The point of this predicate is that there is ONE answer to "is this VM
      # running". Whatever `/proc` says on this box, `running?/1` must say the
      # same — a divergence between the two is the B-1058 bug in miniature.
      for %{name: name} <- KernelTruth.scan() do
        assert KernelTruth.running?(name)
      end
    end
  end

  describe "divergence/1" do
    test "computes the three-way split" do
      registry_names = ["alpha", "beta"]

      result = KernelTruth.divergence(registry_names)

      assert %{kernel_only: %MapSet{}, registry_only: %MapSet{}, both: %MapSet{}} = result

      # registry_only must include any registry name that's not in
      # kernel; on a host with no firecracker processes this is the
      # full registry list.
      kernel_set = KernelTruth.scan() |> Enum.map(& &1.name) |> MapSet.new()
      registry_set = MapSet.new(registry_names)

      assert MapSet.equal?(
               result.registry_only,
               MapSet.difference(registry_set, kernel_set)
             )

      assert MapSet.equal?(
               result.kernel_only,
               MapSet.difference(kernel_set, registry_set)
             )

      assert MapSet.equal?(
               result.both,
               MapSet.intersection(kernel_set, registry_set)
             )
    end
  end
end
