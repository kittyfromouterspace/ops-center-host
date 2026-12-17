defmodule Fusebox.MeilisearchSnapshot.Publisher do
  @moduledoc """
  Periodically publishes a newly-cut Meilisearch snapshot (B-094 chunk 5, fusebox
  side): content-address it + distribute to every connected peer fusebox.

  Self-reported, no external trigger (manifest §1.4). The my_app writer cuts a
  snapshot (`POST /snapshots`) into the host snapshot dir; this watcher picks up
  the new file on its next tick, registers it as a content-addressed artifact, and
  fans it out to peers. Idempotent:

    * a snapshot already published (same path+mtime) is skipped;
    * a host with no new snapshot (the non-writer) is a no-op;
    * `register/2` is content-addressed, so re-registering the same bytes is cheap.

  Gated by `config :fusebox, :meilisearch_snapshot_publish_enabled` (default
  `false`) so it stays dormant until the snapshot dir + producer are live. Starts
  in the supervision tree regardless — when disabled, ticks are no-ops.
  """

  use GenServer

  require Logger

  alias Fusebox.ClusterConnector
  alias Fusebox.MeilisearchSnapshot

  @interval_ms :timer.minutes(5)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Force a publish check now (operator / test override; ignores the enabled gate)."
  @spec publish_now() :: :ok
  def publish_now, do: GenServer.call(__MODULE__, :publish_now, 120_000)

  @impl true
  def init(_opts) do
    schedule_tick()
    {:ok, %{last_path: nil, last_mtime: nil}}
  end

  @impl true
  def handle_info(:tick, state) do
    state = if enabled?(), do: maybe_publish(state), else: state
    schedule_tick()
    {:noreply, state}
  end

  @impl true
  def handle_call(:publish_now, _from, state) do
    {:reply, :ok, maybe_publish(state)}
  end

  @doc """
  Pure: should this (path, mtime) be published given the last-published marker?
  Split out so the "new snapshot" decision is unit-testable.
  """
  @spec new_snapshot?(String.t(), term(), map()) :: boolean()
  def new_snapshot?(path, mtime, state) do
    {path, mtime} != {state.last_path, state.last_mtime}
  end

  @doc """
  Pure: did this publish pass fan out to every connected peer? `false` keeps the
  last-published marker unset so the next tick retries (register + distribute are
  both idempotent and content-addressed). Zero connected peers is NOT complete —
  the peer being down at cut time must not freeze the snapshot on one host
  (the 2026-06-06 `827bccfb` artifact sat single-host-recorded for a day).
  """
  @spec distribution_complete?(non_neg_integer(), non_neg_integer()) :: boolean()
  def distribution_complete?(ok, total), do: total > 0 and ok == total

  defp maybe_publish(state) do
    with {:ok, path} <- MeilisearchSnapshot.latest_file(),
         {:ok, %File.Stat{mtime: mtime} = stat} <- File.stat(path) do
      if new_snapshot?(path, mtime, state) do
        publish(path, stat, state)
      else
        state
      end
    else
      # No snapshot on this host (non-writer), or the dir vanished — nothing to do.
      {:error, :no_snapshot} ->
        state

      {:error, reason} ->
        Logger.warning("MeilisearchSnapshot.Publisher: snapshot check failed: #{inspect(reason)}")
        state
    end
  end

  defp publish(path, %File.Stat{mtime: mtime, size: size_bytes}, state) do
    peers = ClusterConnector.connected_peers()

    case MeilisearchSnapshot.register(path) do
      {:ok, %{artifact_hash: hash}} ->
        dist = Map.new(peers, fn peer -> {peer, MeilisearchSnapshot.distribute(hash, peer)} end)
        ok_peers = for {peer, {:ok, _}} <- dist, do: peer
        ok = length(ok_peers)

        Logger.info(
          "MeilisearchSnapshot.Publisher: published #{String.slice(hash, 0, 12)} to #{ok}/#{map_size(dist)} peers"
        )

        # size_bytes + cut_at (snapshot file mtime — host-observed, manifest §1.4)
        # + the peers that VERIFIED the transfer (distribute_artifact is
        # end-to-end sha256-checked), so ops_center's IndexArtifact row carries
        # real backup metadata instead of nulls.
        :telemetry.execute(
          [:fusebox, :meilisearch_snapshot, :published],
          %{peers_total: map_size(dist), peers_ok: ok, size_bytes: size_bytes},
          %{
            node: node(),
            artifact_hash: hash,
            cut_at: mtime_to_iso8601(mtime),
            peers_ok_nodes: Enum.map(ok_peers, &to_string/1)
          }
        )

        if distribution_complete?(ok, map_size(dist)) do
          %{state | last_path: path, last_mtime: mtime}
        else
          Logger.warning(
            "MeilisearchSnapshot.Publisher: distribution incomplete (#{ok}/#{map_size(dist)} peers) — retrying next tick"
          )

          state
        end

      {:error, reason} ->
        Logger.warning("MeilisearchSnapshot.Publisher: register failed: #{inspect(reason)}")
        state
    end
  end

  # File.stat/2 defaults to :universal — the erl tuple is UTC.
  defp mtime_to_iso8601({{_y, _mo, _d}, {_h, _mi, _s}} = erl) do
    erl
    |> NaiveDateTime.from_erl!()
    |> DateTime.from_naive!("Etc/UTC")
    |> DateTime.to_iso8601()
  end

  defp mtime_to_iso8601(_other), do: nil

  defp enabled?, do: Application.get_env(:fusebox, :meilisearch_snapshot_publish_enabled, false)

  defp schedule_tick, do: Process.send_after(self(), :tick, @interval_ms)
end
