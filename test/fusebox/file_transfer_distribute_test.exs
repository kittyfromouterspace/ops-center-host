defmodule Fusebox.FileTransferDistributeTest do
  use ExUnit.Case, async: true

  alias Fusebox.FileTransfer

  defp sleeper(ms, fail \\ []) do
    fn peer, _src, _dst, _opts ->
      Process.sleep(ms)
      if peer in fail, do: {:error, :boom}, else: {:ok, %{}}
    end
  end

  test "peers are sent to in parallel: wall time is the slowest copy, not the sum" do
    peers = [:a@x, :b@x, :c@x]

    {us, result} =
      :timer.tc(fn -> FileTransfer.send_to_all(peers, "/f", sender: sleeper(300)) end)

    assert result == {:ok, peers}
    assert us < 700_000
  end

  test "any failing peer fails the distribution and is named" do
    peers = [:a@x, :b@x, :c@x]

    assert FileTransfer.send_to_all(peers, "/f", sender: sleeper(10, [:b@x])) ==
             {:error, {:send_failed, :b@x, :boom}}
  end

  test "no peers is an empty success" do
    assert FileTransfer.send_to_all([], "/f", sender: sleeper(0)) == {:ok, []}
  end
end
