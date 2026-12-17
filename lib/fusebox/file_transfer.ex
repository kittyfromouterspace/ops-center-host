defmodule Fusebox.FileTransfer do
  @moduledoc """
  Cross-node file operations over BEAM distribution.

  Large files are chunked (1MB) to avoid loading entire files into memory.
  Small files use direct binary message passing. All transfers use atomic
  rename to prevent partial files.

  No SCP -- all transfers stay within the BEAM.
  """
  use GenServer

  require Logger

  @chunk_size 1_048_576
  @small_file_threshold 10_485_760

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Pull a file from a peer Fusebox node.

  Streams chunks over BEAM distribution for large files.
  Uses direct binary transfer for small files.
  """
  @spec pull_from_peer(atom(), String.t(), String.t()) ::
          {:ok, %{size: integer()}} | {:error, term()}
  def pull_from_peer(peer_node, remote_path, local_path) do
    start_time = System.monotonic_time(:microsecond)

    result =
      case :rpc.call(peer_node, File, :stat, [remote_path], 10_000) do
        {:ok, %{size: size}} when size <= @small_file_threshold ->
          transfer_small_file(peer_node, remote_path, local_path)

        {:ok, %{size: size}} ->
          transfer_large_file_pull(peer_node, remote_path, local_path, size)

        {:error, reason} ->
          {:error, {:remote_stat_failed, reason}}

        {:badrpc, reason} ->
          {:error, {:rpc_failed, reason}}
      end

    duration = System.monotonic_time(:microsecond) - start_time

    case result do
      {:ok, %{size: size}} ->
        :telemetry.execute(
          [:fusebox, :file_transfer, :pull],
          %{duration: duration, size: size},
          %{
            peer: peer_node
          }
        )

        Logger.info("File pulled from peer",
          peer: peer_node,
          path: remote_path,
          size_mb: Float.round(size / 1_048_576, 2),
          duration_s: Float.round(duration / 1_000_000, 2)
        )

      _ ->
        :ok
    end

    result
  end

  @doc """
  B-1440: send `path` to every configured peer, or refuse — never a subset.

  `distribute-prebaked` used to iterate `connected_peers/0` inline from the CLI
  and only warned when that list was EMPTY. A PARTIAL list printed a success line
  per peer it reached and said nothing about the peer it never considered, so a
  run covering 3 of 4 hosts exited 0 and looked exactly like a complete one. That
  is how host7 sat on a seven-week-old base image unnoticed.

  Lives in the release rather than in the `fusebox-ctl` shell wrapper on purpose:
  the wrapper is installed by Ansible from a local checkout and is NOT carried by
  the release, so logic living there ships by neither `git push` nor the
  bootstrap-only playbooks. Keeping the decision here means it deploys with
  fusebox itself and the CLI stays a thin caller.

  Refuses up front when `ClusterConnector.unconfigured_peers/0` is non-empty:
  nothing is sent, because a partial distribution is worse than none — it looks
  finished. Returns `{:ok, peers}` naming who received the file, `{:ok, []}` when
  no peers are connected at all (a single-host fleet is not an error), or
  `{:error, {:unconfigured_peers, nodes}}` / `{:error, {:send_failed, peer,
  reason}}`.
  """
  @spec distribute(String.t(), keyword()) ::
          {:ok, [atom()]}
          | {:error, {:unconfigured_peers, [atom()]} | {:send_failed, atom(), term()}}
  def distribute(path, opts \\ []) do
    case Fusebox.ClusterConnector.unconfigured_peers() do
      [] -> send_to_all(Fusebox.ClusterConnector.connected_peers(), path, opts)
      missing -> {:error, {:unconfigured_peers, missing}}
    end
  end

  # Peers are sent to IN PARALLEL (2026-10-03). Serially, the wall time was the
  # SUM of the copies and the fusebox-ctl RPC budget is 15 min: host4's 03:02
  # prebake run copied an 8 GiB base to host5 (11m22s that night), host6
  # (1m48s), and ran out of budget mid-way to host7 — once host7 joined the
  # peer set, three serial copies sat right at the edge. Parallel makes it the
  # SLOWEST copy. Semantics unchanged: every peer is attempted, any failure is
  # `{:error, {:send_failed, peer, reason}}` (the first failing peer in order),
  # success names every peer in order.
  @doc false
  def send_to_all(peers, path, opts) do
    sender = Keyword.get(opts, :sender, &send_to_peer/4)

    peers
    |> Task.async_stream(fn peer -> {peer, sender.(peer, path, path, opts)} end,
      max_concurrency: max(length(peers), 1),
      timeout: :infinity,
      ordered: true
    )
    |> Enum.map(fn {:ok, result} -> result end)
    |> Enum.find(fn {_peer, result} -> not match?({:ok, _}, result) end)
    |> case do
      nil -> {:ok, peers}
      {peer, {:error, reason}} -> {:error, {:send_failed, peer, reason}}
      {peer, other} -> {:error, {:send_failed, peer, other}}
    end
  end

  @doc """
  Send a local file to a peer Fusebox node.

  Streams chunks over BEAM distribution for large files.
  """
  @spec send_to_peer(atom(), String.t(), String.t(), keyword()) ::
          {:ok, %{size: integer()}} | {:error, term()}
  def send_to_peer(peer_node, local_path, remote_path, opts \\ []) do
    # For cross-cluster transfers, set the target's cookie before connecting
    if cookie = opts[:cookie] do
      Node.set_cookie(peer_node, cookie)
    end

    ensure_peer_connected(peer_node)

    start_time = System.monotonic_time(:microsecond)

    result =
      case File.stat(local_path) do
        {:ok, %{size: size}} when size <= @small_file_threshold ->
          send_small_file(peer_node, local_path, remote_path)

        {:ok, %{size: size}} ->
          send_large_file(peer_node, local_path, remote_path, size)

        {:error, reason} ->
          {:error, {:local_stat_failed, reason}}
      end

    duration = System.monotonic_time(:microsecond) - start_time

    case result do
      {:ok, %{size: size}} ->
        :telemetry.execute(
          [:fusebox, :file_transfer, :send],
          %{duration: duration, size: size},
          %{
            peer: peer_node
          }
        )

        Logger.info("File sent to peer",
          peer: peer_node,
          path: remote_path,
          size_mb: Float.round(size / 1_048_576, 2),
          duration_s: Float.round(duration / 1_000_000, 2)
        )

      _ ->
        :ok
    end

    result
  end

  @doc """
  Receive a chunk of file data from a peer. Called via :rpc.call by the sender.
  Writes to a temp file and atomically renames when complete.
  """
  @spec receive_chunk(String.t(), binary(), non_neg_integer(), non_neg_integer()) ::
          :ok | {:error, term()}
  def receive_chunk(dest_path, chunk, offset, total_size) do
    GenServer.call(__MODULE__, {:receive_chunk, dest_path, chunk, offset, total_size}, 30_000)
  end

  @doc """
  Read a chunk of a local file. Called via :rpc.call by the puller.
  """
  @spec read_chunk(String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, binary()} | {:error, term()}
  def read_chunk(path, offset, size) do
    case File.open(path, [:read, :binary]) do
      {:ok, fd} ->
        try do
          :file.position(fd, offset)
          result = IO.binread(fd, size)

          case result do
            data when is_binary(data) -> {:ok, data}
            :eof -> {:ok, <<>>}
            {:error, reason} -> {:error, reason}
          end
        after
          File.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Server callbacks

  @impl true
  def init(_opts) do
    {:ok, %{transfers: %{}}}
  end

  @impl true
  def handle_call({:receive_chunk, dest_path, chunk, offset, total_size}, _from, state) do
    tmp_path = dest_path <> ".fusebox-tmp"

    # Ensure parent directory exists
    dest_path |> Path.dirname() |> File.mkdir_p!()

    result =
      case File.open(tmp_path, [:read, :write, :binary]) do
        {:ok, fd} ->
          try do
            :file.position(fd, offset)
            IO.binwrite(fd, chunk)
          after
            File.close(fd)
          end

          # Check if transfer is complete
          case File.stat(tmp_path) do
            {:ok, %{size: ^total_size}} ->
              # Atomic move (cp + rm for cross-filesystem safety)
              atomic_move!(tmp_path, dest_path)
              :ok

            {:ok, %{size: _current}} ->
              # More chunks expected
              :ok

            {:error, reason} ->
              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end

    {:reply, result, state}
  end

  # Private helpers

  defp ensure_peer_connected(peer_node) do
    unless peer_node in Node.list() do
      case Node.connect(peer_node) do
        true ->
          # Brief pause for distribution handshake
          Process.sleep(200)

        _ ->
          Logger.warning("Failed to connect to peer #{peer_node}")
      end
    end
  end

  defp transfer_small_file(peer_node, remote_path, local_path) do
    case :rpc.call(peer_node, File, :read, [remote_path], 30_000) do
      {:ok, content} ->
        local_path |> Path.dirname() |> File.mkdir_p!()
        tmp_path = local_path <> ".fusebox-tmp"
        File.write!(tmp_path, content)
        atomic_move!(tmp_path, local_path)
        {:ok, %{size: byte_size(content)}}

      {:error, reason} ->
        {:error, {:remote_read_failed, reason}}

      {:badrpc, reason} ->
        {:error, {:rpc_failed, reason}}
    end
  end

  defp transfer_large_file_pull(peer_node, remote_path, local_path, total_size) do
    local_path |> Path.dirname() |> File.mkdir_p!()
    tmp_path = local_path <> ".fusebox-tmp"

    # Clean up any partial previous transfer
    File.rm(tmp_path)

    result =
      stream_chunks_pull(peer_node, remote_path, tmp_path, 0, total_size)

    case result do
      :ok ->
        atomic_move!(tmp_path, local_path)
        {:ok, %{size: total_size}}

      {:error, reason} ->
        File.rm(tmp_path)
        {:error, reason}
    end
  end

  defp stream_chunks_pull(_peer, _remote, _local, offset, total) when offset >= total, do: :ok

  defp stream_chunks_pull(peer_node, remote_path, tmp_path, offset, total_size) do
    chunk_size = min(@chunk_size, total_size - offset)

    case :rpc.call(peer_node, __MODULE__, :read_chunk, [remote_path, offset, chunk_size], 30_000) do
      {:ok, chunk} when byte_size(chunk) > 0 ->
        case File.open(tmp_path, [:read, :write, :binary, :raw]) do
          {:ok, fd} ->
            try do
              :file.position(fd, offset)
              :file.write(fd, chunk)
            after
              File.close(fd)
            end

          {:error, reason} ->
            {:error, {:write_failed, reason}}
        end

        stream_chunks_pull(
          peer_node,
          remote_path,
          tmp_path,
          offset + byte_size(chunk),
          total_size
        )

      {:ok, <<>>} ->
        :ok

      {:error, reason} ->
        {:error, {:chunk_read_failed, reason}}

      {:badrpc, reason} ->
        {:error, {:rpc_failed, reason}}
    end
  end

  defp send_small_file(peer_node, local_path, remote_path) do
    case File.read(local_path) do
      {:ok, content} ->
        # Ensure remote directory exists
        remote_dir = Path.dirname(remote_path)
        :rpc.call(peer_node, File, :mkdir_p!, [remote_dir], 10_000)

        tmp_remote = remote_path <> ".fusebox-tmp"

        case :rpc.call(peer_node, File, :write, [tmp_remote, content], 30_000) do
          :ok ->
            :rpc.call(peer_node, __MODULE__, :atomic_move!, [tmp_remote, remote_path], 10_000)
            {:ok, %{size: byte_size(content)}}

          {:error, reason} ->
            {:error, {:remote_write_failed, reason}}

          {:badrpc, reason} ->
            {:error, {:rpc_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:local_read_failed, reason}}
    end
  end

  @doc """
  Move a file atomically, falling back to cp + rm for cross-filesystem moves.

  `File.rename!/2` fails with EXDEV when source and destination are on different
  filesystems (e.g. tmpfs → ext4). This function tries rename first, then falls
  back to copy + delete.
  """
  @spec atomic_move!(String.t(), String.t()) :: :ok
  def atomic_move!(source, dest) do
    case File.rename(source, dest) do
      :ok ->
        :ok

      {:error, :exdev} ->
        File.cp!(source, dest)
        File.rm!(source)
        :ok

      {:error, reason} ->
        raise File.RenameError,
          reason: reason,
          action: "rename",
          source: source,
          destination: dest
    end
  end

  defp send_large_file(peer_node, local_path, remote_path, total_size) do
    remote_dir = Path.dirname(remote_path)
    :rpc.call(peer_node, File, :mkdir_p!, [remote_dir], 10_000)

    result = stream_chunks_send(peer_node, local_path, remote_path, 0, total_size)

    case result do
      :ok -> {:ok, %{size: total_size}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stream_chunks_send(_peer, _local, _remote, offset, total) when offset >= total, do: :ok

  defp stream_chunks_send(peer_node, local_path, remote_path, offset, total_size) do
    chunk_size = min(@chunk_size, total_size - offset)

    case read_chunk(local_path, offset, chunk_size) do
      {:ok, chunk} when byte_size(chunk) > 0 ->
        case :rpc.call(
               peer_node,
               __MODULE__,
               :receive_chunk,
               [remote_path, chunk, offset, total_size],
               30_000
             ) do
          :ok ->
            stream_chunks_send(
              peer_node,
              local_path,
              remote_path,
              offset + byte_size(chunk),
              total_size
            )

          {:error, reason} ->
            {:error, {:remote_write_failed, reason}}

          {:badrpc, reason} ->
            {:error, {:rpc_failed, reason}}
        end

      {:ok, <<>>} ->
        :ok

      {:error, reason} ->
        {:error, {:local_read_failed, reason}}
    end
  end
end
