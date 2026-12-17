defmodule Fusebox.CgroupReaderTest do
  use ExUnit.Case, async: true

  alias Fusebox.CgroupReader

  describe "parse_kv/2" do
    test "extracts a field from memory.stat / cpu.stat shape" do
      # Real sample from a production VM cgroup.
      mem_stat = "anon 696131584\nfile 21925888\nkernel 4055040\npagetables 1421312\n"
      assert CgroupReader.parse_kv(mem_stat, "anon") == 696_131_584
      assert CgroupReader.parse_kv(mem_stat, "file") == 21_925_888
      assert CgroupReader.parse_kv(mem_stat, "kernel") == 4_055_040
    end

    test "cpu.stat usage_usec" do
      cpu = "usage_usec 1762941203\nuser_usec 1322892734\nsystem_usec 440048469\n"
      assert CgroupReader.parse_kv(cpu, "usage_usec") == 1_762_941_203
    end

    test "missing key and nil content are nil" do
      assert CgroupReader.parse_kv("anon 1\n", "nope") == nil
      assert CgroupReader.parse_kv(nil, "anon") == nil
    end
  end

  describe "parse_mem_max/1" do
    test "byte count" do
      assert CgroupReader.parse_mem_max("1073741824\n") == 1_073_741_824
    end

    test "unlimited (`max`) → nil so no limit field is emitted" do
      assert CgroupReader.parse_mem_max("max\n") == nil
    end

    test "nil → nil" do
      assert CgroupReader.parse_mem_max(nil) == nil
    end
  end

  describe "parse_psi/2" do
    test "extracts some/full avg10 from a .pressure file" do
      psi = """
      some avg10=24.13 avg60=10.00 avg300=3.33 total=18811326962
      full avg10=12.50 avg60=5.00 avg300=1.00 total=13749660
      """

      assert CgroupReader.parse_psi(psi, "some") == 24.13
      assert CgroupReader.parse_psi(psi, "full") == 12.50
    end

    test "idle (0.00) and missing line/content" do
      assert CgroupReader.parse_psi("some avg10=0.00 avg60=0.00 total=1\n", "some") == 0.0
      # cpu.pressure on some kernels has no `full` line
      assert CgroupReader.parse_psi("some avg10=1.0 total=1\n", "full") == nil
      assert CgroupReader.parse_psi(nil, "some") == nil
    end
  end

  describe "parse_io_stat/1" do
    test "sums rbytes/wbytes across devices" do
      content = """
      8:0 rbytes=1000 wbytes=2000 rios=10 wios=20 dbytes=0 dios=0
      259:0 rbytes=500 wbytes=250 rios=5 wios=3 dbytes=0 dios=0
      """

      assert CgroupReader.parse_io_stat(content) == %{
               cgroup_io_read_bytes: 1500,
               cgroup_io_write_bytes: 2250
             }
    end

    test "empty io.stat (no accounting) → empty map (field omitted)" do
      assert CgroupReader.parse_io_stat("") == %{}
      assert CgroupReader.parse_io_stat(nil) == %{}
    end
  end

  describe "read_for_vm/2 against a fixture cgroup tree" do
    setup do
      root = Path.join(System.tmp_dir!(), "cgtest-#{System.unique_integer([:positive])}")
      unit = Path.join([root, "firecracker.slice", "fusebox-vm-wiki-d67940a3c5f8.service"])
      File.mkdir_p!(unit)
      File.write!(Path.join(unit, "memory.current"), "722112512\n")
      File.write!(Path.join(unit, "memory.max"), "1073741824\n")
      File.write!(Path.join(unit, "memory.peak"), "734961664\n")
      File.write!(Path.join(unit, "memory.stat"), "anon 696131584\nfile 21925888\n")
      File.write!(Path.join(unit, "cpu.stat"), "usage_usec 1762941203\nuser_usec 1\n")
      File.write!(Path.join(unit, "io.stat"), "")

      File.write!(
        Path.join(unit, "cpu.pressure"),
        "some avg10=0.00 avg60=0.00 avg300=0.00 total=1\n"
      )

      File.write!(
        Path.join(unit, "memory.pressure"),
        "some avg10=3.20 avg60=1.00 total=2\nfull avg10=1.10 avg60=0.50 total=1\n"
      )

      File.write!(Path.join(unit, "io.pressure"), "some avg10=12.75 avg60=4.00 total=3\n")

      File.write!(
        Path.join(unit, "memory.events"),
        "low 0\nhigh 0\nmax 6581\noom 0\noom_kill 2\n"
      )

      on_exit(fn -> File.rm_rf(root) end)
      %{root: root}
    end

    test "reads + converts the real-shaped files; omits empty io.stat", %{root: root} do
      m = CgroupReader.read_for_vm("wiki-d67940a3c5f8", root)

      assert m.cgroup_mem_used_mb == div(722_112_512, 1_048_576)
      assert m.cgroup_mem_limit_mb == div(1_073_741_824, 1_048_576)
      assert m.cgroup_mem_peak_mb == div(734_961_664, 1_048_576)
      assert m.cgroup_mem_anon_mb == div(696_131_584, 1_048_576)
      assert m.cgroup_mem_file_mb == div(21_925_888, 1_048_576)
      assert m.cgroup_cpu_usage_usec == 1_762_941_203
      refute Map.has_key?(m, :cgroup_io_read_bytes)
      # B-117 Phase 2.5: PSI some-avg10 + oom_kill
      assert m.psi_cpu_some_avg10 == 0.0
      assert m.psi_mem_some_avg10 == 3.20
      assert m.psi_io_some_avg10 == 12.75
      assert m.cgroup_oom_kill == 2
    end

    test "a VM with no cgroup dir yields an empty map (all fields omitted)", %{root: root} do
      assert CgroupReader.read_for_vm("does-not-exist", root) == %{}
    end

    test "`max` memory limit omits the limit field", %{root: root} do
      unit = Path.join([root, "firecracker.slice", "fusebox-vm-wiki-d67940a3c5f8.service"])
      File.write!(Path.join(unit, "memory.max"), "max\n")
      m = CgroupReader.read_for_vm("wiki-d67940a3c5f8", root)
      refute Map.has_key?(m, :cgroup_mem_limit_mb)
      assert Map.has_key?(m, :cgroup_mem_used_mb)
    end
  end
end
