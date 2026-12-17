defmodule Fusebox.AppLivenessProbeTest do
  @moduledoc """
  B-982: the host-side liveness attestation.

  The behaviours worth pinning are the SAFE-BY-OMISSION ones. Every path that
  is not a fresh, positive reading must produce nothing, because "nothing" is
  what makes OpsCenter fall back to today's behaviour instead of holding a
  recreate on evidence it does not have.
  """
  use ExUnit.Case, async: false

  alias Fusebox.AppLivenessProbe

  @table :fusebox_app_liveness

  setup do
    # The prober is not started in test (no /proc firecracker processes), so the
    # table is ours to own here.
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)
    on_exit(fn -> if :ets.whereis(@table) != :undefined, do: :ets.delete(@table) end)
    :ok
  end

  defp new_table, do: :ets.new(@table, [:named_table, :public, :set])

  describe "reading/1" do
    test "returns nil when the table does not exist at all" do
      # A disabled or never-started prober must not raise into the pump's tick.
      assert AppLivenessProbe.reading("wiki-abc123456789") == nil
    end

    test "returns nil for a VM with no reading" do
      new_table()
      assert AppLivenessProbe.reading("wiki-abc123456789") == nil
    end

    test "returns a fresh positive reading" do
      new_table()
      :ets.insert(@table, {"wiki-abc123456789", :ok, System.monotonic_time(:millisecond)})

      assert %{status: :ok, age_ms: age} = AppLivenessProbe.reading("wiki-abc123456789")
      assert age >= 0
    end

    test "returns nil for a reading older than the freshness bound" do
      # THE important one. A wedged prober must not be able to pin a stale
      # "the app is fine" over an app that has since died — the veto has to
      # lapse on its own, without anyone noticing the prober stopped.
      new_table()
      stale = System.monotonic_time(:millisecond) - 10 * 60 * 1000
      :ets.insert(@table, {"wiki-abc123456789", :ok, stale})

      assert AppLivenessProbe.reading("wiki-abc123456789") == nil
    end

    test "carries negative readings through, which OpsCenter treats as no evidence" do
      new_table()
      now = System.monotonic_time(:millisecond)
      :ets.insert(@table, {"my-app-parse-abc123456789", :unreachable, now})

      assert %{status: :unreachable} = AppLivenessProbe.reading("my-app-parse-abc123456789")
    end

    test "returns nil for a non-binary name" do
      new_table()
      assert AppLivenessProbe.reading(nil) == nil
    end
  end

  describe "targets/0" do
    test "never raises and returns a list" do
      # There are no firecracker processes in CI; the contract is that this is
      # an empty list, not an exception on the prober's tick.
      assert is_list(AppLivenessProbe.targets())
    end
  end

  describe "probe_targets/1 (B-1550)" do
    test "a VM with nothing listening reads :unreachable, promptly, never vanishes" do
      # A worker placement with no HTTP endpoint. Before B-1550 Req retried
      # the refused connection past the task timeout and the VM got no
      # reading at all.
      {:ok, sock} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(sock)
      :ok = :gen_tcp.close(sock)

      {us, result} =
        :timer.tc(fn -> AppLivenessProbe.probe_targets([{"worker-vm", "127.0.0.1", port}]) end)

      assert result == [{"worker-vm", :unreachable}]
      assert us < 1_000_000
    end

    test "a VM without an address reads :no_ip" do
      assert AppLivenessProbe.probe_targets([{"no-addr", nil, 4000}]) == [{"no-addr", :no_ip}]
    end
  end

  describe "probe_now/0" do
    test "returns a map and never raises with no local VMs" do
      assert AppLivenessProbe.probe_now() == %{}
    end
  end
end
