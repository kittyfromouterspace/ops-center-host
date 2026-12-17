defmodule Fusebox.Security.ArtifactScanner do
  @moduledoc """
  Scans /var/lib/firecracker/artifacts/ and maintains the present_artifacts
  Mnesia table with verified on-disk truth.

  Manifest §5.1 #7: Fusebox owns presence-on-disk. OpsCenter reflects it.
  Called by PeriodicScanner on each tick (or can be called independently).
  """

  require Logger

  alias Fusebox.DB

  @artifact_dir "/var/lib/firecracker/artifacts"
  @artifact_extensions ~w(.ext4 .tar.gz)

  @spec scan() :: [{String.t(), String.t(), non_neg_integer(), boolean()}]
  def scan do
    cleanup_poisoned_rows()

    slug_dirs = list_slug_dirs()

    on_disk =
      for slug_dir <- slug_dirs,
          {hash, path, size} <- list_artifacts(slug_dir),
          into: %{} do
        key = slug_hash_key(slug_dir, hash)
        {key, %{slug: slug_dir, hash: hash, path: path, size: size}}
      end

    existing = load_existing()

    for {key, %{slug: slug, hash: hash, size: size}} <- on_disk do
      _old = Map.get(existing, key)
      present = true

      now = System.system_time(:second)

      DB.write(:present_artifacts, {:present_artifacts, key, slug, hash, size, now, present})
    end

    # 2026-06-07 incident: this sweep used to test `Map.has_key?(on_disk,
    # hash)` — the RAW hash, which is never a key of `on_disk` (keyed by
    # `slug_hash_key/2`) — and wrote the tombstone under `hash` instead of
    # `key`. Net effect: EVERY on-disk artifact was tombstoned
    # `present: false` under a duplicate row on every 60s tick, the
    # inventory POST carried both rows, and OpsCenter stripped + re-added
    # `present_on_servers` for the whole store each cycle. The resulting
    # `updated_at` churn meant ArtifactGc's 24h grace gate never passed —
    # GC deleted nothing, ever — and the stores grew to 381/615 GB until
    # the disk saturated the Patroni leader. Key on `key`, write on `key`.
    _stale =
      for {key, %{slug: slug, hash: hash}} <- existing,
          not Map.has_key?(on_disk, key) do
        DB.write(:present_artifacts, {:present_artifacts, key, slug, hash, 0, 0, false})
      end

    :ok
  end

  # One-time (but idempotent, run on every scan) repair of the rows the
  # pre-2026-06-07 stale sweep poisoned: tombstones keyed by the raw
  # artifact hash instead of `slug_hash_key(slug, hash)`. Any row whose
  # key does not match its own (slug, hash) derivation is structurally
  # invalid — delete it. Cheap: the table holds one row per artifact.
  defp cleanup_poisoned_rows do
    for {:present_artifacts, key, slug, hash, _size, _verified_at, _present} <- all_rows(),
        key != slug_hash_key(slug, hash) do
      DB.delete(:present_artifacts, key)
    end

    :ok
  end

  defp all_rows do
    try do
      DB.select(:present_artifacts, [
        {{:present_artifacts, :_, :_, :_, :_, :_, :_}, [], [:"$_"]}
      ])
    rescue
      _ -> []
    catch
      :exit, _ -> []
    end
  end

  @spec inventory() :: [map()]
  def inventory do
    all_rows()
    |> Enum.map(fn {:present_artifacts, _key, slug, hash, size, verified_at, present} ->
      %{slug: slug, hash: hash, size_bytes: size, verified_at: verified_at, present: present}
    end)
  end

  defp list_slug_dirs do
    case File.ls(@artifact_dir) do
      {:ok, entries} ->
        entries
        |> Enum.filter(fn entry ->
          path = Path.join(@artifact_dir, entry)
          File.dir?(path)
        end)

      {:error, _} ->
        []
    end
  end

  defp list_artifacts(slug) do
    dir = Path.join(@artifact_dir, slug)

    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(fn f ->
          # B-120: `Path.extname/1` returns ".gz" for "<hash>.tar.gz" (only the
          # LAST component), so `ext in @artifact_extensions` silently dropped
          # every tarball artifact — the inventory then omitted them and
          # OpsCenter's subtractive reconciliation stripped present_on for VM
          # projects on the new tarball path (the 2026-06-08 my_app livelock).
          # Match the full multi-part suffix instead.
          Enum.any?(@artifact_extensions, &String.ends_with?(f, &1))
        end)
        |> Enum.map(fn f ->
          path = Path.join(dir, f)
          hash = filename_to_hash(f)
          size = file_size(path)
          {hash, path, size}
        end)

      {:error, _} ->
        []
    end
  end

  defp filename_to_hash(filename) do
    base = Path.basename(filename, Path.extname(filename))

    if String.ends_with?(base, ".tar") do
      Path.basename(base, ".tar")
    else
      base
    end
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      {:error, _} -> 0
    end
  end

  defp slug_hash_key(slug, hash) do
    :crypto.hash(:sha256, "#{slug}:#{hash}")
    |> Base.encode16(case: :lower)
    |> String.slice(0, 16)
  end

  defp load_existing do
    try do
      DB.select(:present_artifacts, [
        {{:present_artifacts, :_, :_, :_, :_, :_, true}, [], [:"$_"]}
      ])
    rescue
      _ -> []
    catch
      :exit, _ -> []
    end
    |> Enum.map(fn {:present_artifacts, key, slug, hash, size, verified_at, present} ->
      {key, %{slug: slug, hash: hash, size: size, verified_at: verified_at, present: present}}
    end)
    |> Map.new()
  end
end
