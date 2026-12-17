defmodule Fusebox.MeiliRecvbaseFactsTest do
  @moduledoc """
  B-833 — the meili RECV BASE must appear in host facts.

  A serving host's live meili dataset is a clone that activation destroys and
  re-creates on every adoption, so it legitimately holds no snapshots. The facts
  pump only described that clone, so host4/host5 reported
  `meili: {snapshot_count: 0, newest_hwm: null}` and read as "replication is not
  happening here" while it ran fine into `rpool/meili_recvbase` — a dataset the
  feed never mentioned. That blind spot is why an enqueued-task count got used as
  a replication proxy instead.

  These probes shell out to `zfs`, so what is asserted here is the FAIL-SAFE
  contract (a facts probe must never raise, and absence is reported as absence).
  The populated shape is verified against the live hosts, which have a real
  recv base — see the B-833 PR.
  """
  use ExUnit.Case, async: false

  alias Fusebox.HostFacts
  alias Fusebox.Zfs

  describe "Zfs.meili_recvbase_dataset/0" do
    test "never raises, even with no zfs / no such dataset" do
      # The pump calls this every tick. Raising here would take out the whole
      # facts feed — the thing that is supposed to make problems visible.
      assert Zfs.meili_recvbase_dataset() == nil or is_binary(Zfs.meili_recvbase_dataset())
    end

    test "returns nil rather than a guessed name when there is no live dataset" do
      # Derivation is `<live>_recvbase` CONFIRMED to exist. Without a live meili
      # dataset there is nothing to derive from, and asserting a name that may not
      # exist would put a phantom dataset into `zfs list` on every tick.
      if is_nil(Zfs.meili_dataset()) do
        assert Zfs.meili_recvbase_dataset() == nil
      end
    end
  end

  describe "explicit receive-base override" do
    setup do
      previous = Application.get_env(:fusebox, :meili_recvbase_dataset)

      on_exit(fn ->
        if previous do
          Application.put_env(:fusebox, :meili_recvbase_dataset, previous)
        else
          Application.delete_env(:fusebox, :meili_recvbase_dataset)
        end
      end)
    end

    test "a configured base is returned only after it is confirmed to exist" do
      case Zfs.meili_dataset() do
        nil ->
          assert Zfs.meili_recvbase_dataset() == nil

        live ->
          Application.put_env(:fusebox, :meili_recvbase_dataset, live)
          assert Zfs.meili_recvbase_dataset() == live
      end
    end

    test "a configured base that does not exist is reported as absent" do
      Application.put_env(:fusebox, :meili_recvbase_dataset, "hot/definitely_missing_recvbase")
      assert Zfs.meili_recvbase_dataset() == nil
    end
  end

  describe "collect/1 key semantics" do
    test "omits :meili_recv entirely on a host with no recv base" do
      # maybe_put/3 drops nil, so absence is absence — NOT a zero that would read
      # as 'received nothing', which is the exact misreading B-833 is about.
      facts = HostFacts.collect()

      case Map.fetch(facts, :meili_recv) do
        :error ->
          assert true

        {:ok, recv} ->
          # If this host does have one, it must carry the receive-side record.
          assert is_map(recv)
          assert Map.has_key?(recv, :snapshot_count)
          assert Map.has_key?(recv, :newest_hwm)
          assert Map.has_key?(recv, :dataset)
      end
    end

    test ":meili_recv is distinct from :meili — they describe different datasets" do
      facts = HostFacts.collect()

      with {:ok, live} <- Map.fetch(facts, :meili),
           {:ok, recv} <- Map.fetch(facts, :meili_recv) do
        refute live[:dataset] == recv[:dataset],
               "the live clone and the recv base must not be the same dataset (B-833)"
      end
    end
  end

  describe "parse_zfs_datasets/1 handles a recv-base row" do
    test "the recv base parses like any other dataset" do
      # `usedbysnapshots` on the recv base is the tier that actually accumulates
      # (60 GB on the builder) and was unaccounted for.
      out = """
      rpool\t1000\t2000\t0\t0\t0
      rpool/meili\t500\t2000\t0\t0\t0
      rpool/meili_recvbase\t64424509440\t2000\t0\t0\t64424509440
      """

      rows = HostFacts.parse_zfs_datasets(out)
      recv = Enum.find(rows, &(&1.name == "rpool/meili_recvbase"))

      assert recv, "recv base row must survive parsing"
      assert recv.usedbysnapshots_bytes == 64_424_509_440
    end
  end
end
