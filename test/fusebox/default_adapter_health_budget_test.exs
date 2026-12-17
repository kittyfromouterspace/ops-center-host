defmodule Fusebox.DefaultAdapterHealthBudgetTest do
  @moduledoc """
  B-899 regression: `health_budget_ms` bounds the RETRIES of a health check,
  never the first attempt.

  It used to be a guard clause on `retry_health_check/4`, so the default
  (`0`) produced a ZERO-shot check — an instant
  `{:error, :health_check_budget_exhausted}` with no VM lookup and no HTTP
  request. Measured on host5 2026-08-04: 27 microseconds to "fail" a probe
  against a VM that was answering 200 on `:4000/health`.

  That default is what `ControlPlane.apply_config/3` and
  `ControlPlane.apply_version/4` got: the private `ControlPlane.health_check/3`
  helper reads `:health_budget_ms` for its own retry deadline but never puts it
  into the opts it hands the adapter. So both primitives never health-checked
  anything — they burned their full 60s deadline on ~30 no-op adapter calls,
  and `apply_config` then rolled the env file back, so `observed_config_hash`
  never advanced and OpsCenter's reconciler re-dispatched forever.
  """
  use ExUnit.Case, async: true

  alias Fusebox.ControlPlane.DefaultAdapter

  @absent "b899-no-such-vm-#{System.unique_integer([:positive])}"

  describe "health_check/2 with no :health_budget_ms (the default)" do
    test "still attempts the check instead of short-circuiting on the budget" do
      # An absent VM cannot be resolved to an IP, so the ONLY way to see
      # `:not_found` here is for the adapter to have gone past the budget
      # check and actually tried to locate the VM. Pre-fix this returned
      # `{:error, :health_check_budget_exhausted}` without looking at all.
      assert {:error, :not_found} = DefaultAdapter.health_check(@absent, [])
    end

    test "reports the REAL failure, never a fabricated budget_exhausted" do
      # The distinction matters operationally: `:health_check_budget_exhausted`
      # reads as "the app did not come up in time" and sent four separate
      # investigations after storage and network. `:not_found` names the
      # actual fault.
      assert {:error, reason} = DefaultAdapter.health_check(@absent, [])
      refute reason == :health_check_budget_exhausted
    end
  end

  describe "health_check/2 with an explicit budget" do
    test "an explicit budget does not change how a non-retryable error surfaces" do
      # Only `{:error, {:connect_failed, _}}` is retryable — everything else
      # returns immediately regardless of budget, so a wedged VM does not sit
      # in the actuator for the whole window.
      assert {:error, :not_found} =
               DefaultAdapter.health_check(@absent, health_budget_ms: 30_000)
    end

    test "returns promptly rather than sleeping out the budget" do
      {micros, {:error, :not_found}} =
        :timer.tc(fn -> DefaultAdapter.health_check(@absent, health_budget_ms: 30_000) end)

      assert micros < 5_000_000,
             "a non-retryable failure must not consume the retry budget (took #{micros}us)"
    end
  end
end
