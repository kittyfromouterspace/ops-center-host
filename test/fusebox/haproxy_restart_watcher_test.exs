defmodule Fusebox.HAProxyRestartWatcherTest do
  @moduledoc """
  B-617 restart watcher: detect a haproxy restart (worker `Uptime_sec` went
  backwards) and refill the static-edge slots immediately. `Uptime_sec` resets on
  BOTH reload and restart (verified on 3.2.9 — it's the worker's uptime), so the
  watcher fires on both; that's correct because `author_all` is idempotent (a
  real refill after a restart, a no-op after a reload).
  """
  use ExUnit.Case, async: true

  alias Fusebox.HAProxyRestartWatcher, as: W

  describe "parse_uptime/1" do
    test "reads Uptime_sec from a real `show info` dump" do
      info =
        "Name: HAProxy\nVersion: 3.2.9\nProcess_num: 1\nUptime: 0d 0h01m23s\nUptime_sec: 83\nMemmax_MB: 0\n"

      assert W.parse_uptime(info) == 83
    end

    test "nil when absent or non-binary" do
      assert W.parse_uptime("Name: HAProxy\n") == nil
      assert W.parse_uptime(nil) == nil
    end
  end

  describe "check/2 restart detection (pure, no socket)" do
    # current_uptime is nil off the static edge / off a haproxy host (the CI case),
    # so check/2 keeps `last` unchanged and never refills — safe everywhere.
    test "no socket (not a haproxy host / static edge off) → keeps last, no refill" do
      assert W.check(42) == 42
      assert W.check(nil) == nil
    end
  end
end
