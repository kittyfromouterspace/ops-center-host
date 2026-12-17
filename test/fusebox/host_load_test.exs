defmodule Fusebox.HostLoadTest do
  use ExUnit.Case, async: true

  alias Fusebox.HostLoad

  describe "decide/4 — the pure admission decision (B-099)" do
    test "admits when load is below the threshold" do
      # 8 cores, factor 1.5 → threshold 12.0; load 4.0 is fine.
      assert :ok = HostLoad.decide(4.0, 8, 1.5, false)
    end

    test "admits exactly at the threshold (strict >)" do
      assert :ok = HostLoad.decide(12.0, 8, 1.5, false)
    end

    test "defers when load exceeds the threshold" do
      assert {:error, {:host_busy, info}} = HostLoad.decide(24.0, 8, 1.5, false)
      assert info.loadavg_1m == 24.0
      assert info.cores == 8
      assert info.threshold == 12.0
      assert info.load_factor == 1.5
    end

    test "the 2026-06-06 incident (load ~24 on 8 cores) defers" do
      assert {:error, {:host_busy, _}} = HostLoad.decide(23.7, 8, 1.5, false)
    end

    test "emergency override admits regardless of load" do
      assert :ok = HostLoad.decide(99.0, 8, 1.5, true)
    end

    test "fail-open when load is unreadable (nil)" do
      # A missing /proc/loadavg must never wedge deploys.
      assert :ok = HostLoad.decide(nil, 8, 1.5, false)
    end

    test "respects a custom load factor" do
      # factor 2.0 on 8 cores → threshold 16.0
      assert :ok = HostLoad.decide(15.0, 8, 2.0, false)
      assert {:error, {:host_busy, _}} = HostLoad.decide(17.0, 8, 2.0, false)
    end
  end

  describe "cpu_count/0" do
    test "is always a positive integer" do
      n = HostLoad.cpu_count()
      assert is_integer(n) and n >= 1
    end
  end

  describe "loadavg_1m/0" do
    test "reads the live 1-minute load average (or nil if /proc absent)" do
      case HostLoad.loadavg_1m() do
        nil -> :ok
        f when is_float(f) and f >= 0.0 -> :ok
      end
    end
  end
end
