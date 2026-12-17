defmodule Fusebox.HostMetricsTest do
  use ExUnit.Case, async: true

  alias Fusebox.HostMetrics

  describe "parse_proc_stat_cpu/1" do
    test "sums busy and total, folding iowait into idle" do
      # cpu user nice system idle iowait irq softirq steal guest guest_nice
      content = """
      cpu  100 0 50 1000 20 0 5 0 0 0
      cpu0 50 0 25 500 10 0 2 0 0 0
      intr 12345
      """

      # total = 100+0+50+1000+20+0+5 = 1175 ; idle = 1000+20 = 1020 ; busy = 155
      assert HostMetrics.parse_proc_stat_cpu(content) == {155, 1175}
    end

    test "error when no cpu line / malformed" do
      assert HostMetrics.parse_proc_stat_cpu("intr 1\nctxt 2\n") == :error
      assert HostMetrics.parse_proc_stat_cpu("cpu  100 bogus 50\n") == :error
    end
  end

  describe "cpu_pct_from_deltas/2" do
    test "nil prior (first tick) → nil" do
      assert HostMetrics.cpu_pct_from_deltas(nil, {155, 1175}) == nil
    end

    test "percentage from the busy/total delta" do
      # d_busy = 50, d_total = 200 → 25.0%
      assert HostMetrics.cpu_pct_from_deltas({100, 1000}, {150, 1200}) == 25.0
    end

    test "zero total delta (no scheduler movement) → nil" do
      assert HostMetrics.cpu_pct_from_deltas({100, 1000}, {100, 1000}) == nil
    end
  end

  describe "parse_meminfo_pct/1" do
    test "used % from MemTotal and MemAvailable" do
      content = """
      MemTotal:       16000000 kB
      MemFree:         1000000 kB
      MemAvailable:    4000000 kB
      Buffers:          200000 kB
      """

      # (16000000 - 4000000) / 16000000 * 100 = 75.0
      assert HostMetrics.parse_meminfo_pct(content) == 75.0
    end

    test "nil when keys absent" do
      assert HostMetrics.parse_meminfo_pct("MemFree: 1000 kB\n") == nil
    end
  end

  describe "parse_swap_pct/1 (B-591)" do
    test "used % from SwapTotal and SwapFree" do
      content = """
      MemTotal:       16000000 kB
      SwapTotal:       8000000 kB
      SwapFree:          40000 kB
      """

      # (8000000 - 40000) / 8000000 * 100 = 99.5
      assert HostMetrics.parse_swap_pct(content) == 99.5
    end

    test "nil when no swap configured (SwapTotal 0)" do
      assert HostMetrics.parse_swap_pct("SwapTotal: 0 kB\nSwapFree: 0 kB\n") == nil
    end

    test "nil when keys absent" do
      assert HostMetrics.parse_swap_pct("MemTotal: 16000000 kB\n") == nil
    end
  end

  describe "parse_loadavg/1 (B-591)" do
    test "three leading floats" do
      assert HostMetrics.parse_loadavg("0.87 1.25 1.35 1/1234 5678") ==
               %{host_load1: 0.87, host_load5: 1.25, host_load15: 1.35}
    end

    test "empty map when unparseable" do
      assert HostMetrics.parse_loadavg("") == %{}
      assert HostMetrics.parse_loadavg("garbage") == %{}
    end
  end

  describe "parse_zpool_capacity/1" do
    test "max capacity across pools" do
      assert HostMetrics.parse_zpool_capacity("42\n91\n7\n") == 91
    end

    test "single pool" do
      assert HostMetrics.parse_zpool_capacity("63\n") == 63
    end

    test "nil on empty / unparseable" do
      assert HostMetrics.parse_zpool_capacity("") == nil
      assert HostMetrics.parse_zpool_capacity("\n") == nil
    end
  end

  describe "parse_df_pcent/1 (non-ZFS fallback)" do
    test "extracts the percentage from df --output=pcent" do
      assert HostMetrics.parse_df_pcent("Use%\n 73%\n") == 73
      assert HostMetrics.parse_df_pcent("Use%\n100%\n") == 100
    end

    test "nil on empty / unparseable" do
      assert HostMetrics.parse_df_pcent("") == nil
      assert HostMetrics.parse_df_pcent("Use%\n") == nil
    end
  end
end
