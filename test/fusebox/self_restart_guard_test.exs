defmodule Fusebox.SelfRestartGuardTest do
  use ExUnit.Case, async: true

  alias Fusebox.SelfRestartGuard

  @cooldown_ms :timer.seconds(90)
  @window_ms :timer.minutes(10)

  describe "decide/2 — pure single-flight + circuit-break (B-097)" do
    test "admits when there is no recent history" do
      assert :ok = SelfRestartGuard.decide([], 1_000_000)
    end

    test "defers within the cooldown (single-flight — one restart in flight)" do
      now = 1_000_000
      last = now - 1_000
      assert {:error, {:self_restart_in_flight, meta}} = SelfRestartGuard.decide([last], now)
      assert meta.cooldown_ms == @cooldown_ms
    end

    test "admits again once the cooldown has elapsed" do
      now = 1_000_000
      last = now - (@cooldown_ms + 1)
      assert :ok = SelfRestartGuard.decide([last], now)
    end

    test "opens the circuit at the storm threshold (>=5 in the window)" do
      now = 1_000_000
      # 5 restarts spread across the window, all within it, none in cooldown
      recent = for i <- 1..5, do: now - i * 60_000
      assert {:error, {:self_restart_circuit_open, meta}} = SelfRestartGuard.decide(recent, now)
      assert meta.count == 5
      assert meta.limit == 5
    end

    test "circuit-break takes precedence over cooldown" do
      now = 1_000_000
      # 5 in window AND the last one is within cooldown — circuit wins (we're looping)
      recent = for(i <- 2..5, do: now - i * 60_000) ++ [now - 1_000]
      assert {:error, {:self_restart_circuit_open, _}} = SelfRestartGuard.decide(recent, now)
    end
  end

  describe "admit/1 — disk-backed, survives the restart it gates" do
    setup do
      path =
        Path.join(
          System.tmp_dir!(),
          "fusebox-self-restart-test-#{System.unique_integer([:positive])}.log"
        )

      Application.put_env(:fusebox, :self_restart_log, path)

      on_exit(fn ->
        File.rm_rf(path)
        Application.delete_env(:fusebox, :self_restart_log)
      end)

      %{path: path}
    end

    test "first call admits and records; immediate second call defers (single-flight)" do
      now = System.os_time(:millisecond)
      assert :ok = SelfRestartGuard.admit(now)
      # the recorded timestamp is now on disk → a second call is within cooldown
      assert {:error, {:self_restart_in_flight, _}} = SelfRestartGuard.admit(now + 500)
    end

    test "a call after the cooldown is admitted (history read from disk)" do
      now = System.os_time(:millisecond)
      assert :ok = SelfRestartGuard.admit(now)
      assert :ok = SelfRestartGuard.admit(now + @cooldown_ms + 1)
    end

    test "history older than the window is pruned and does not count" do
      now = System.os_time(:millisecond)
      # seed an old timestamp directly
      File.write!(SelfRestartGuard.log_path(), Integer.to_string(now - @window_ms - 1))
      assert :ok = SelfRestartGuard.admit(now)
    end
  end
end
