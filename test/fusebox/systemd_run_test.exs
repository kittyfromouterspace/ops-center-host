defmodule Fusebox.Systemd.RunTest do
  use ExUnit.Case, async: true

  alias Fusebox.Systemd.Run

  describe "cgroup_memory_properties/1" do
    test "sizes MemoryMax above guest RAM (overhead headroom) — never equal to it" do
      props = Run.cgroup_memory_properties(2048)
      # The 2026-06-22 OOM was MemoryMax == guest RAM (2 GiB) with no slack.
      refute "--property=MemoryMax=2048M" in props
      assert "--property=MemoryMax=2304M" in props
    end

    test "adds a soft MemoryHigh below the hard MemoryMax for graceful reclaim" do
      props = Run.cgroup_memory_properties(2048)
      assert "--property=MemoryHigh=2176M" in props
      high = extract(props, "MemoryHigh")
      max = extract(props, "MemoryMax")
      assert high < max
      assert high > 2048
    end

    test "headroom floors at 256 MiB for small guests" do
      # 12.5% of 512 = 64 < 256 floor → headroom = 256.
      assert "--property=MemoryMax=768M" in Run.cgroup_memory_properties(512)
    end

    test "headroom scales to 12.5% for large guests" do
      # 12.5% of 4096 = 512 > 256 floor → headroom = 512.
      assert "--property=MemoryMax=4608M" in Run.cgroup_memory_properties(4096)
    end
  end

  describe "B-2716 sandbox_enabled?/2" do
    test "off (the default) never sandboxes" do
      refute Run.sandbox_enabled?("my-app-compute-31685ab8005e", :off)
    end

    test "all sandboxes every VM" do
      assert Run.sandbox_enabled?("ops-center-00b2d268e697", :all)
    end

    test "prefixes select one VM class for a canary" do
      mode = {:prefixes, ["my-app-compute"]}
      assert Run.sandbox_enabled?("my-app-compute-31685ab8005e", mode)
      refute Run.sandbox_enabled?("my-app-31685ab8005e", mode)
      refute Run.sandbox_enabled?("ops-center-00b2d268e697", mode)
    end

    test "an unknown mode fails safe to unsandboxed" do
      refute Run.sandbox_enabled?("wiki-6a4c3b83fc6e", :bogus)
    end
  end

  describe "B-2716 sandbox_properties/1" do
    @dir "/var/lib/firecracker/instances/my-app-compute-31685ab8005e"

    test "keeps exactly the two capabilities firecracker needs" do
      props = Run.sandbox_properties([@dir])
      assert "--property=CapabilityBoundingSet=CAP_NET_ADMIN CAP_DAC_OVERRIDE" in props
      refute Enum.any?(props, &(&1 =~ "CAP_SYS_ADMIN"))
    end

    test "filesystem is read-only except the instance dir" do
      props = Run.sandbox_properties([@dir])
      assert "--property=ProtectSystem=strict" in props
      assert "--property=ReadWritePaths=#{@dir}" in props
      assert "--property=NoNewPrivileges=yes" in props
    end

    test "only kvm, tun and zvol block devices are allowed" do
      props = Run.sandbox_properties([@dir])
      assert "--property=DevicePolicy=closed" in props

      assert Enum.filter(props, &String.starts_with?(&1, "--property=DeviceAllow=")) == [
               "--property=DeviceAllow=/dev/kvm rw",
               "--property=DeviceAllow=/dev/net/tun rw",
               "--property=DeviceAllow=block-zvol rw"
             ]
    end

    test "every entry is a systemd-run --property flag" do
      assert Enum.all?(Run.sandbox_properties([@dir]), &String.starts_with?(&1, "--property="))
    end

    test "refuses to build a sandbox with no writable path" do
      assert_raise FunctionClauseError, fn -> Run.sandbox_properties([]) end
    end
  end

  describe "B-2753 sandbox_properties/2 non-root variant" do
    @dir "/var/lib/firecracker/instances/my-app-compute-31685ab8005e"

    test "runs as the dedicated firecracker user with the fusebox run group" do
      props = Run.sandbox_properties([@dir], true)
      assert "--property=User=firecracker" in props
      assert "--property=Group=fusebox" in props
      assert "--property=UMask=0007" in props
    end

    test "the VMM carries NO capabilities at all" do
      props = Run.sandbox_properties([@dir], true)
      assert "--property=CapabilityBoundingSet=" in props
      refute Enum.any?(props, &(&1 =~ "CAP_"))
    end

    test "keeps the B-2716 confinement (NoNewPrivileges, closed devices, ro filesystem)" do
      props = Run.sandbox_properties([@dir], true)
      assert "--property=NoNewPrivileges=yes" in props
      assert "--property=ProtectSystem=strict" in props
      assert "--property=ReadWritePaths=#{@dir}" in props
      assert "--property=DevicePolicy=closed" in props
    end

    test "the root variant is unchanged (UMask=0000 + the two capabilities)" do
      props = Run.sandbox_properties([@dir], false)
      assert "--property=UMask=0000" in props
      assert "--property=CapabilityBoundingSet=CAP_NET_ADMIN CAP_DAC_OVERRIDE" in props
    end
  end

  describe "B-2753 uid_drop_enabled?/1 and vmm_user_for/1" do
    @vm "wiki-6a4c3b83fc6e"

    test "off by default: root VMM, nil tap owner" do
      refute Run.uid_drop_enabled?(@vm)
      assert Run.vmm_user_for(@vm) == nil
    end

    test "prefix mode selects matching VMs only" do
      with_uid_mode({:prefixes, ["reports"]}, fn ->
        refute Run.uid_drop_enabled?(@vm)
        assert Run.vmm_user_for(@vm) == nil
        assert Run.vmm_user_for("reports-de16cccf2d15") == "firecracker"
        assert Run.uid_drop_enabled?("reports-de16cccf2d15")
      end)
    end

    test ":all selects every VM" do
      with_uid_mode(:all, fn ->
        assert Run.uid_drop_enabled?(@vm)
        assert Run.vmm_user_for(@vm) == "firecracker"
      end)
    end
  end

  defp with_uid_mode(mode, fun) do
    Enum.each([:vm_sandbox_uid], fn key ->
      Application.put_env(:fusebox, key, mode)
    end)

    try do
      fun.()
    after
      Application.delete_env(:fusebox, :vm_sandbox_uid)
    end
  end

  defp extract(props, key) do
    props
    |> Enum.find_value(fn p ->
      case Regex.run(~r/--property=#{key}=(\d+)M/, p) do
        [_, n] -> String.to_integer(n)
        _ -> nil
      end
    end)
  end
end
