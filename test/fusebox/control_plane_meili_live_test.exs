defmodule Fusebox.ControlPlaneMeiliLiveTest do
  use ExUnit.Case, async: true

  alias Fusebox.ControlPlane

  describe "next_live_hwm/2 (B-454 monotonic live-snapshot hwm)" do
    test "uses wall-clock when it is ahead of every existing snapshot" do
      now = 1_800_000_000_000

      assert ControlPlane.next_live_hwm(["1783166767140", "1783100000000"], now) ==
               "1800000000000"
    end

    test "never non-increasing: steps past the newest snapshot even under clock skew" do
      # now is BEHIND the newest existing hwm (clock went back) → newest + 1.
      newest = 1_783_166_767_140

      assert ControlPlane.next_live_hwm([Integer.to_string(newest)], newest - 5_000) ==
               Integer.to_string(newest + 1)
    end

    test "ignores non-numeric legacy hwms" do
      now = 1_800_000_000_000

      assert ControlPlane.next_live_hwm(["cutover-20260619", "1783166767140"], now) ==
               "1800000000000"
    end

    test "no existing snapshots → just the wall clock" do
      assert ControlPlane.next_live_hwm([], 1_800_000_000_000) == "1800000000000"
    end
  end

  describe "quiesce_failure_detail/1 (de-mask the {:quiesce_failed, \"\"} class)" do
    test "surfaces exit_code + stderr when stdout is empty (the 2026-07-07 shape)" do
      detail =
        ControlPlane.quiesce_failure_detail(%{
          stdout: "",
          stderr: "** (exit) :timeout",
          exit_code: 1
        })

      assert detail =~ "exit=1"
      assert detail =~ "stderr=** (exit) :timeout"
      refute detail == ""
    end

    test "includes stdout when present" do
      detail =
        ControlPlane.quiesce_failure_detail(%{
          stdout: "QUIESCE_FAIL {:quiesce_timeout, :meili_tasks_pending}",
          stderr: "",
          exit_code: 0
        })

      assert detail =~ "stdout=QUIESCE_FAIL"
    end

    test "'no output' when the exec produced nothing at all" do
      assert ControlPlane.quiesce_failure_detail(%{stdout: "", stderr: "", exit_code: nil}) ==
               "no output"
    end
  end
end
