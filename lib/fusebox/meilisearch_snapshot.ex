defmodule Fusebox.MeilisearchSnapshot do
  @moduledoc """
  Host-side content-addressing + distribution of Meilisearch snapshots (B-094).

  my_app (inside a VM) triggers `POST /snapshots`; Meilisearch writes the
  snapshot file to its snapshot dir on the **host**, which the VM can't read.
  Fusebox (on the host) picks it up here:

      <snapshot dir>/<meili-name>.snapshot
        → sha256 → /var/lib/firecracker/artifacts/meilisearch/<hash>.snapshot
        → stream to the peer fusebox (verified, atomic)

  It reuses the *exact* VM-image artifact machinery
  (`Fusebox.ControlPlane.register_artifact/3` + `distribute_artifact/4`), so a
  snapshot gets the same content-addressing, per-(artifact,peer) locking,
  atomic rename, and end-to-end hash verification — just with a `.snapshot`
  extension and no ext4 mount check (`expected_files: []`).

  The content-addressed snapshot is simultaneously the **backup** (immutable,
  sha256-named, N versions retained) and the **cold-start baseline**: a node
  imports `<hash>.snapshot`, then tails parquet from the position the snapshot was
  cut at (B-094 chunk 3). A corrupt snapshot is just a hash nobody promotes — it
  can't overwrite the good one (no rsync `--delete`).
  """

  alias Fusebox.ControlPlane

  require Logger

  @slug "meilisearch"
  @snapshot_dir_default "/var/lib/meilisearch/snapshots"

  @doc """
  Content-address a Meilisearch snapshot file into the artifact store. Returns
  `{:ok, %{artifact_hash: hash, ...}}`.
  """
  @spec register(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def register(snapshot_path, opts \\ []) when is_binary(snapshot_path) do
    ControlPlane.register_artifact(@slug, snapshot_path, artifact_opts(opts))
  end

  @doc "Stream a registered snapshot to a peer fusebox node (reuses `distribute_artifact`)."
  @spec distribute(String.t(), node(), keyword()) :: {:ok, map()} | {:error, term()}
  def distribute(hash, peer_node, opts \\ []) when is_binary(hash) and is_atom(peer_node) do
    ControlPlane.distribute_artifact(@slug, hash, peer_node, artifact_opts(opts))
  end

  @doc """
  Newest `.snapshot` file in the Meilisearch snapshot dir — the file
  `POST /snapshots` just wrote. `{:error, :no_snapshot}` if the dir holds none.
  """
  @spec latest_file(keyword()) :: {:ok, String.t()} | {:error, term()}
  def latest_file(opts \\ []) do
    dir = Keyword.get(opts, :dir, @snapshot_dir_default)

    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".snapshot"))
        |> Enum.map(&Path.join(dir, &1))
        |> newest_by_mtime()

      {:error, reason} ->
        {:error, {:snapshot_dir, reason}}
    end
  end

  @doc """
  Publish the latest local snapshot: register it (content-address) and distribute
  to each peer node. Returns the hash + per-peer distribution outcomes. This is
  the choke point the orchestrator (a scanner / ops_center RPC after a snapshot is
  cut) calls.
  """
  @spec publish_latest([node()], keyword()) :: {:ok, map()} | {:error, term()}
  def publish_latest(peer_nodes, opts \\ []) when is_list(peer_nodes) do
    with {:ok, path} <- latest_file(opts),
         {:ok, %{artifact_hash: hash} = info} <- register(path, opts) do
      distribution = Map.new(peer_nodes, fn peer -> {peer, distribute(hash, peer, opts)} end)

      Logger.info(
        "MeilisearchSnapshot.publish_latest hash=#{short(hash)} peers=#{length(peer_nodes)}"
      )

      {:ok, %{artifact_hash: hash, info: info, distribution: distribution}}
    end
  end

  # A snapshot is not a mountable ext4 image: store it as `.snapshot` and skip the
  # ext4 content verification (empty expected_files → verify is a no-op).
  defp artifact_opts(opts) do
    Keyword.merge([extension: "snapshot", expected_files: []], opts)
  end

  defp newest_by_mtime([]), do: {:error, :no_snapshot}

  defp newest_by_mtime(paths) do
    paths
    |> Enum.map(fn p -> {p, File.stat(p)} end)
    |> Enum.flat_map(fn
      {p, {:ok, %File.Stat{mtime: mtime}}} -> [{p, mtime}]
      {_p, _} -> []
    end)
    |> case do
      [] -> {:error, :no_snapshot}
      stats -> {:ok, stats |> Enum.max_by(&elem(&1, 1)) |> elem(0)}
    end
  end

  defp short(hash), do: String.slice(hash, 0, 12)
end
