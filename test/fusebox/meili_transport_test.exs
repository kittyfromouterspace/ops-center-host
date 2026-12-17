defmodule Fusebox.MeiliTransportTest do
  use ExUnit.Case, async: true

  alias Fusebox.MeiliTransport

  # B-622: the pool-headroom floor check that stops the transport from creating a
  # new @meili-<hwm> snapshot when the pool is near-full (the self-reinforcing
  # disk-full wedge — 2026-07-15). `headroom_verdict/2` is the pure decision core.
  describe "headroom_verdict/2" do
    @floor 15 * 1024 * 1024 * 1024

    test "proceeds when available is above the floor" do
      assert MeiliTransport.headroom_verdict(
               {:ok, %{pool: "rpool", available_bytes: @floor}},
               @floor
             ) ==
               :ok

      assert MeiliTransport.headroom_verdict(
               {:ok, %{pool: "rpool", available_bytes: @floor + 1}},
               @floor
             ) == :ok
    end

    test "refuses (with detail) when available is below the floor — the 2026-07-15 wedge" do
      # rpool available 6.1 GiB, floor 15 GiB → refuse, don't snapshot.
      pressure = {:ok, %{pool: "rpool", available_bytes: 6_531_416_064}}

      assert {:refuse, detail} = MeiliTransport.headroom_verdict(pressure, @floor)
      assert detail.available_bytes == 6_531_416_064
      assert detail.floor_bytes == @floor
      assert detail.pool == "rpool"
    end

    test "fails OPEN when the pool can't be queried (never block the transport on a query error)" do
      assert MeiliTransport.headroom_verdict(:error, @floor) == :ok
    end
  end
end
