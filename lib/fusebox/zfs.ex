defmodule Fusebox.Zfs do
  @moduledoc """
  ZFS clone-rootfs helpers (B-187, build-agent-zfs-native).

  When enabled for a slug AND the firecracker store is on ZFS, a VM's rootfs is
  a `zfs clone` of a per-artifact golden zvol snapshot (`@ready`) instead of a
  per-instance sparse `cp` of an assembled `.ext4`. Instant start, snapshot
  lineage, no loop-mount corruption footgun. Falls back transparently on
  non-ZFS hosts / slugs not in the allowlist, so the code stays portable and
  testable off-fleet.

  Flag: `config :fusebox, :zfs_clone_rootfs_slugs, [...]` (runtime, via
  `ZFS_CLONE_ROOTFS_SLUGS`). Default empty — the path ships dark and is enabled
  per slug (build_agent first) once proven (Decision 10).

  Permission model: fusebox runs as the `fusebox` user and shells `sudo zfs …`
  for mutations (scoped sudoers, matching the existing `sudo mount`/`sudo ip`
  pattern); read-only `zfs list` runs unprivileged.
  """
  require Logger

  @snapshot "ready"

  @doc "Slugs allowed to use the zfs-clone rootfs path (runtime-flippable)."
  @spec clone_slugs() :: [String.t()]
  def clone_slugs, do: Application.get_env(:fusebox, :zfs_clone_rootfs_slugs, [])

  @doc "True when `slug` is allow-listed AND /var/lib/firecracker is on ZFS."
  @spec clone_enabled?(String.t()) :: boolean()
  def clone_enabled?(slug), do: slug in clone_slugs() and firecracker_dataset() != nil

  @doc "The ZFS dataset backing /var/lib/firecracker, or nil if the store is not ZFS."
  @spec firecracker_dataset() :: String.t() | nil
  def firecracker_dataset do
    case run(["list", "-H", "-o", "name", Fusebox.Config.firecracker_root()], sudo: false) do
      {:ok, out} -> String.trim(out)
      _ -> nil
    end
  end

  def golden_dataset(slug, hash), do: "#{firecracker_dataset()}/golden/#{slug}_#{hash}"
  def instance_dataset(vm_name), do: "#{firecracker_dataset()}/instances/#{vm_name}"
  def device_path(dataset), do: "/dev/zvol/#{dataset}"

  @doc "Is `path` a golden zvol device (→ configure should clone, not copy)?"
  @spec golden_device?(term()) :: boolean()
  def golden_device?(path) when is_binary(path),
    do: String.starts_with?(path, "/dev/zvol/") and String.contains?(path, "/golden/")

  def golden_device?(_), do: false

  @doc """
  Materialize a golden zvol from an assembled ext4 file, snapshotted `@ready`.
  Idempotent: returns the device if the snapshot already exists. A half-built
  golden is torn down on failure so a retry re-materializes cleanly.

  B-448: the bake is headroom-gated. A new golden carries a full
  `refreservation`, and it is created BEFORE the old VM's clone is reaped —
  a multi-project deploy burst transiently spikes reservations and, on
  2026-07-02, drove the pool's `available` to 0 mid-deploy: the colocated
  PostgreSQL WAL receiver PANICked on ENOSPC and the Patroni raft journal
  wedged. `ensure_headroom/1` escalates golden GC under pressure and refuses
  the bake if the floor still cannot be met — a deferred deploy is strictly
  better than a PANICked database.
  """
  @spec ensure_golden(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def ensure_golden(slug, hash, source_ext4) do
    ds = golden_dataset(slug, hash)
    snap = "#{ds}@#{@snapshot}"

    if exists?(snap) do
      {:ok, device_path(ds)}
    else
      with {:ok, size} <- volsize_for(source_ext4),
           :ok <- ensure_headroom(size),
           :ok <- create_zvol(ds, size),
           :ok <- dd_file_to_device(source_ext4, device_path(ds)),
           :ok <- snapshot(snap) do
        Logger.info("Materialized golden zvol", slug: slug, dataset: ds, bytes: size)
        {:ok, device_path(ds)}
      else
        {:error, {:insufficient_pool_headroom, _} = reason} ->
          Logger.error("ensure_golden refused — pool headroom (B-448)",
            slug: slug,
            dataset: ds,
            error: inspect(reason)
          )

          {:error, reason}

        {:error, _} = err ->
          _ = destroy(ds)
          Logger.error("ensure_golden failed", slug: slug, dataset: ds, error: inspect(err))
          err
      end
    end
  end

  @doc """
  Require the pool to retain at least the configured headroom floor after
  reserving `needed_bytes` (B-448). Under pressure, escalates golden GC —
  `keep_recent: 1`, then `0` (warm-rollback goldens are shed before the bake
  is refused; a re-bake from the content-addressed artifact is cheap, a
  PANICked colocated DB is not). Fail-open when the pool cannot be queried
  (non-ZFS host / query error): the bake proceeds exactly as before B-448.
  """
  @spec ensure_headroom(non_neg_integer(), keyword()) :: :ok | {:error, term()}
  def ensure_headroom(needed_bytes, opts \\ []) do
    floor = Keyword.get(opts, :floor_bytes, Fusebox.Config.golden_headroom_floor_bytes())
    escalate_headroom(needed_bytes, floor, [1, 0], opts)
  end

  # `:pressure_fun` / `:gc_fun` are test seams — the escalation ordering is the
  # load-bearing logic and must be testable without a ZFS pool.
  defp escalate_headroom(needed, floor, escalation, opts) do
    pressure_fun = Keyword.get(opts, :pressure_fun, &pool_pressure/0)
    gc_fun = Keyword.get(opts, :gc_fun, &gc_goldens/1)

    case pressure_fun.() do
      :error ->
        :ok

      {:ok, %{available_bytes: avail}} when avail - needed >= floor ->
        :ok

      {:ok, %{available_bytes: avail, pool: pool}} ->
        case escalation do
          [keep | rest] ->
            Logger.warning(
              "golden bake headroom low — escalating gc_goldens (B-448)",
              pool: pool,
              available_bytes: avail,
              needed_bytes: needed,
              floor_bytes: floor,
              keep_recent: keep
            )

            _ = gc_fun.(keep_recent: keep)
            escalate_headroom(needed, floor, rest, opts)

          [] ->
            detail = %{
              pool: pool,
              available_bytes: avail,
              needed_bytes: needed,
              floor_bytes: floor
            }

            :telemetry.execute(
              [:fusebox, :zfs, :golden_bake_deferred],
              %{available_bytes: avail, needed_bytes: needed},
              detail
            )

            {:error, {:insufficient_pool_headroom, detail}}
        end
    end
  end

  @doc "Clone `golden@ready` → instance zvol; returns the instance device path. Idempotent on the instance name."
  @spec clone_instance(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def clone_instance(golden_device, vm_name) do
    golden_ds = String.replace_prefix(golden_device, "/dev/zvol/", "")
    inst_ds = instance_dataset(vm_name)
    _ = destroy(inst_ds)
    dev = device_path(inst_ds)

    # wait_for_device: like `zfs create`, `zfs clone` returns before udev has
    # made the /dev/zvol/<ds> node — without this the env-inject mount (and
    # firecracker) race the clone and fail "special device does not exist".
    with {:ok, _} <- run(["clone", "#{golden_ds}@#{@snapshot}", inst_ds]),
         :ok <- wait_for_device(dev) do
      {:ok, dev}
    else
      {:error, reason} -> {:error, {:zfs_clone_failed, reason}}
    end
  end

  @doc """
  Destroy a VM's instance clone (reap on stop). Idempotent — a missing clone is `:ok`.

  B-1058: the outcome is VERIFIED by re-listing the dataset rather than inferred
  from the `zfs destroy` exit. `destroy/1` discards `run/1`'s result and always
  answers `:ok`, so every caller was told the clone was gone whether or not it
  was — and the one case where that matters is precisely the dangerous one: a
  clone still held open by a LIVE VM, which `zfs destroy` correctly refuses. On
  2026-08-11 `Fusebox.Cleanup` spent a day announcing reaps of running
  production VMs' rootfs on that false `:ok`.

  Returns `{:error, {:still_present, dataset}}` when the dataset survives the
  destroy, so a caller can log it, retry it, or decline to count it.
  """
  @spec destroy_instance(String.t()) :: :ok | {:error, {:still_present, String.t()}}
  def destroy_instance(vm_name) do
    ds = instance_dataset(vm_name)
    _ = destroy(ds)

    if exists?(ds), do: {:error, {:still_present, ds}}, else: :ok
  end

  # === B-204: garbage-collect orphaned golden zvols ===

  @golden_keep_recent 2

  @doc """
  Destroy orphaned golden zvols (B-204).

  A golden is baked per deploy SHA (`<fc>/golden/<slug>_<sha>`), each carrying a
  full `refreservation`. Nothing destroyed the old ones, so they accumulated
  until the pool's *allocatable* space (not free space) was exhausted: every
  dataset showed `available 0B` despite a non-trivial `zpool free`, the host root
  hit 100 %, and host writes failed ENOSPC (2026-06-15 host4 incident).

  A golden is GC-eligible when its `@ready` snapshot is the `origin` of no live
  instance clone. Safety, in layers:

    * **fail-closed** — if the in-use set can't be enumerated (the `origin` query
      errors), nothing is destroyed.
    * only goldens **absent from the live origin set** are candidates.
    * `keep_recent` most-recent goldens per slug are retained as warm rollback
      targets (a re-bake from the content-addressed artifact is cheap).
    * the destroy is `zfs destroy -r` — **never `-R`** — so ZFS itself refuses to
      drop a golden that still has a dependent clone; a detection miss cannot
      delete a running VM's rootfs.

  No-op (zeros) on a non-ZFS host. Returns `{:ok, summary}` or `{:error, reason}`
  when enumeration failed (nothing destroyed).
  """
  @spec gc_goldens(keyword()) ::
          {:ok,
           %{
             destroyed: [String.t()],
             bytes_reclaimed: non_neg_integer(),
             kept: non_neg_integer(),
             failed: [{String.t(), term()}]
           }}
          | {:error, term()}
  def gc_goldens(opts \\ []) do
    keep_recent = Keyword.get(opts, :keep_recent, @golden_keep_recent)

    case firecracker_dataset() do
      nil ->
        {:ok, %{destroyed: [], bytes_reclaimed: 0, kept: 0, failed: []}}

      fc ->
        with {:ok, in_use} <- in_use_golden_datasets(fc),
             {:ok, goldens} <- list_goldens(fc) do
          to_destroy = select_goldens_to_destroy(goldens, in_use, keep_recent)
          do_destroy_goldens(to_destroy, length(goldens))
        else
          {:error, reason} = err ->
            Logger.warning("gc_goldens aborted — could not enumerate safely",
              reason: inspect(reason)
            )

            err
        end
    end
  end

  @doc """
  Pure selection of the goldens to destroy: orphans (not in the `in_use` set),
  minus the `keep_recent` most-recent per slug. Unit-tested. `goldens` are
  `%{name, slug, creation, used}`.
  """
  @spec select_goldens_to_destroy([map()], MapSet.t(), non_neg_integer()) :: [map()]
  def select_goldens_to_destroy(goldens, in_use, keep_recent) do
    goldens
    |> Enum.reject(&MapSet.member?(in_use, &1.name))
    |> Enum.group_by(& &1.slug)
    |> Enum.flat_map(fn {_slug, gs} ->
      gs |> Enum.sort_by(& &1.creation, :desc) |> Enum.drop(keep_recent)
    end)
  end

  defp do_destroy_goldens(to_destroy, total) do
    {destroyed, failed, bytes} =
      Enum.reduce(to_destroy, {[], [], 0}, fn g, {ok, err, b} ->
        # `-r` drops the golden + its @ready snapshot; ZFS refuses (non-zero) if a
        # clone still depends, so this is the self-protecting backstop. NEVER -R.
        case run(["destroy", "-r", g.name]) do
          {:ok, _} -> {[g.name | ok], err, b + g.used}
          {:error, reason} -> {ok, [{g.name, reason} | err], b}
        end
      end)

    destroyed = Enum.reverse(destroyed)
    failed = Enum.reverse(failed)

    if destroyed != [] or failed != [] do
      Logger.info("gc_goldens reclaimed orphaned goldens",
        destroyed: length(destroyed),
        bytes_reclaimed: bytes,
        failed: length(failed)
      )

      :telemetry.execute(
        [:fusebox, :zfs, :golden_gc],
        %{destroyed: length(destroyed), bytes_reclaimed: bytes, failed: length(failed)},
        %{}
      )
    end

    {:ok,
     %{
       destroyed: destroyed,
       bytes_reclaimed: bytes,
       kept: total - length(destroyed),
       failed: failed
     }}
  end

  # The set of golden datasets currently cloned by a live instance — the `origin`
  # of every instance under `<fc>/instances`, mapped from `<golden>@ready` back to
  # `<golden>`. A non-clone instance (file-copy rootfs) has origin `-` and is
  # skipped. Fail-closed: a query error (other than "does not exist") aborts GC.
  defp in_use_golden_datasets(fc) do
    parent = "#{fc}/instances"

    case run(["get", "-Hp", "-r", "-o", "value", "origin", parent], sudo: false) do
      {:ok, out} -> {:ok, parse_in_use_goldens(out)}
      {:error, {_, msg}} = err -> if missing_dataset?(msg), do: {:ok, MapSet.new()}, else: err
      {:error, _} = err -> err
    end
  end

  @doc "Parse `zfs get -o value origin` output into the set of in-use golden datasets (`<golden>@ready` → `<golden>`). Pure."
  @spec parse_in_use_goldens(String.t()) :: MapSet.t()
  def parse_in_use_goldens(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reduce(MapSet.new(), fn val, acc ->
      case String.split(String.trim(val), "@", parts: 2) do
        [golden_ds, @snapshot] -> MapSet.put(acc, golden_ds)
        _ -> acc
      end
    end)
  end

  defp list_goldens(fc) do
    parent = "#{fc}/golden"

    case run(["list", "-Hp", "-r", "-o", "name,creation,used", parent], sudo: false) do
      {:ok, out} -> {:ok, parse_goldens(out, parent)}
      {:error, {_, msg}} = err -> if missing_dataset?(msg), do: {:ok, []}, else: err
      {:error, _} = err -> err
    end
  end

  @doc """
  List instance clone datasets (direct children of `<fc>/instances`) with their
  creation time (epoch seconds). Used by `Fusebox.Cleanup` to reap zvols whose VM
  is no longer running — those keep their golden pinned in the `in_use` set, so
  `gc_goldens` can never reclaim it (B-204/B-336). `{:ok, []}` on a non-ZFS host.
  """
  @spec list_instances() ::
          {:ok, [%{name: String.t(), vm_name: String.t(), creation: integer()}]}
          | {:error, term()}
  def list_instances do
    case firecracker_dataset() do
      nil ->
        {:ok, []}

      fc ->
        parent = "#{fc}/instances"

        case run(["list", "-Hp", "-r", "-o", "name,creation", parent], sudo: false) do
          {:ok, out} -> {:ok, parse_instances(out, parent)}
          {:error, {_, msg}} = err -> if missing_dataset?(msg), do: {:ok, []}, else: err
          {:error, _} = err -> err
        end
    end
  end

  @doc """
  Parse `zfs list -Hp -r -o name,creation <instances_parent>` into
  `[%{name, vm_name, creation}]` for the direct instance children. Pure.
  """
  @spec parse_instances(String.t(), String.t()) :: [map()]
  def parse_instances(output, parent) when is_binary(output) and is_binary(parent) do
    prefix = parent <> "/"

    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      with [name, creation] <- String.split(line, "\t", trim: true),
           true <- String.starts_with?(name, prefix),
           vm <- String.replace_prefix(name, prefix, ""),
           true <- vm != "" and not String.contains?(vm, "/"),
           {cre, ""} <- Integer.parse(creation) do
        [%{name: name, vm_name: vm, creation: cre}]
      else
        _ -> []
      end
    end)
  end

  @doc """
  Parse `zfs list -Hp -r -o name,creation,used <golden_parent>` into
  `[%{name, slug, creation, used}]` for the direct golden children. Pure.
  """
  @spec parse_goldens(String.t(), String.t()) :: [map()]
  def parse_goldens(output, parent) when is_binary(output) and is_binary(parent) do
    prefix = parent <> "/"

    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      with [name, creation, used] <- String.split(line, "\t", trim: true),
           true <- String.starts_with?(name, prefix),
           child <- String.replace_prefix(name, prefix, ""),
           true <- child != "" and not String.contains?(child, "/"),
           {slug, _hash} <- split_golden_child(child),
           {cre, ""} <- Integer.parse(creation),
           {u, ""} <- Integer.parse(used) do
        [%{name: name, slug: slug, creation: cre, used: u}]
      else
        _ -> []
      end
    end)
  end

  # `<slug>_<sha>` → {slug, sha}. The sha is a trailing hex run; the slug (which
  # itself may contain underscores, e.g. my_app_ingest) is everything before.
  defp split_golden_child(child) do
    case Regex.run(~r/^(.+)_([0-9a-f]{12,})$/, child) do
      [_, slug, hash] -> {slug, hash}
      _ -> :error
    end
  end

  defp missing_dataset?(msg), do: String.contains?(to_string(msg), "does not exist")

  @doc """
  Pool reservation pressure (B-204): the pool root dataset's `available` bytes —
  the allocatable space *after* reservations. The reservation-exhaustion tell is
  `available` approaching 0 while `zpool free` is still non-trivial, which a plain
  free-space alert misses. Returns `{:ok, %{pool, available_bytes}}` or `:error`.
  """
  @spec pool_pressure() :: {:ok, %{pool: String.t(), available_bytes: non_neg_integer()}} | :error
  def pool_pressure do
    case firecracker_dataset() do
      fc when is_binary(fc) -> pool_pressure_of(fc)
      _ -> :error
    end
  end

  @doc """
  `pool_pressure/0` for the pool that holds `dataset` (B-2525).

  `pool_pressure/0` measures the FIRECRACKER pool, which is the right question
  for golden bakes but the wrong one for meili. On host5 Firecracker lives on
  `hot` (837G free) while Meilisearch's receive base lives on `rpool`, so the
  20G receive floor was checked against the wrong pool and could never refuse.
  The nightly `zfs recv` took rpool's unreserved space to 0 (2026-11-06/07/08),
  and Patroni's raft journal and syslog, on the same pool, hit ENOSPC. The pool
  root's `available` is already net of every child's reservation, so measuring
  the right pool is the whole fix.
  """
  @spec pool_pressure_of(String.t()) ::
          {:ok, %{pool: String.t(), available_bytes: non_neg_integer()}} | :error
  def pool_pressure_of(dataset) when is_binary(dataset) do
    pool = pool_of(dataset)

    with {:ok, out} <- run(["list", "-Hp", "-o", "available", pool], sudo: false),
         {avail, ""} <- Integer.parse(String.trim(out)) do
      {:ok, %{pool: pool, available_bytes: avail}}
    else
      _ -> :error
    end
  end

  @doc """
  Per-VM rootfs disk usage for every clone-rootfs instance on this host (B-190).

  ONE `zfs list -Hp -r` over the `<fc>/instances` parent per call (no per-VM
  shell-storm — the B-153 discipline) → a map keyed by VM name:

      %{"build-agent-abc123" => %{disk_used_mb: 412, disk_total_mb: 8192}, …}

  We read **`logicalreferenced`**, not `referenced`: `referenced` is *physical*
  (post-compression) bytes, while `volsize` is the *logical* provisioned size
  the guest sees, so `referenced/volsize` mixes units and understates fullness
  by the compression ratio (wiki: 277 MB physical vs 581 MB logical at 3.74×
  → 18 % instead of ~38 %, which would hide a near-full guest from
  `VmDiskPressure`). `logicalreferenced/volsize` is apples-to-apples logical
  fullness. The host can read this because disk — unlike Firecracker guest
  memory (B-117) — is host-observable on a zvol. VMs NOT on a clone rootfs
  (file-copy instances, pre-B-123 roll) have no instance dataset, so they're
  absent from the map and keep their guest-reported `disk_*` until that project
  rolls onto the clone (the accepted dual-write transition, fleet-rebuild-2026
  Decision 4).

  ⚠ Without end-to-end discard/TRIM `logicalreferenced` is a high-water-mark
  (freed guest blocks don't return to the zvol). See the fleet-rebuild-2026 TRIM
  decision; until validated, `VmDiskPressure` reads a high-water figure (it
  over-reports, never under-reports — safe for an alert).

  Non-ZFS hosts / no instances dataset → `%{}` (the pump omits disk, leaving the
  guest value untouched).
  """
  @spec instances_disk() :: %{
          optional(String.t()) => %{disk_used_mb: integer(), disk_total_mb: integer()}
        }
  def instances_disk do
    case firecracker_dataset() do
      nil ->
        %{}

      fc ->
        parent = "#{fc}/instances"

        case run(["list", "-Hp", "-r", "-o", "name,logicalreferenced,volsize", parent],
               sudo: false
             ) do
          {:ok, out} -> parse_instances_disk(out, parent)
          _ -> %{}
        end
    end
  end

  @doc """
  Parse `zfs list -Hp -r -o name,logicalreferenced,volsize <parent>` output into
  a `vm_name => %{disk_used_mb, disk_total_mb}` map. Pure (unit-tested).

  Rows are tab-separated `name\\tlogicalreferenced\\tvolsize` in bytes (`-p`).
  Only direct children of `<parent>` with a numeric `volsize` are kept — the
  parent filesystem row (`volsize == "-"`) and any deeper datasets are dropped.
  Both columns are logical bytes, so `used/total` is a comparable fullness ratio.
  """
  @spec parse_instances_disk(String.t(), String.t()) ::
          %{optional(String.t()) => %{disk_used_mb: integer(), disk_total_mb: integer()}}
  def parse_instances_disk(output, parent) when is_binary(output) and is_binary(parent) do
    prefix = parent <> "/"

    output
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, "\t", trim: true) do
        [name, logical_used, volsize] ->
          with true <- String.starts_with?(name, prefix),
               vm <- String.replace_prefix(name, prefix, ""),
               true <- vm != "" and not String.contains?(vm, "/"),
               {used, ""} <- Integer.parse(logical_used),
               {total, ""} <- Integer.parse(volsize),
               true <- total > 0 do
            Map.put(acc, vm, %{
              disk_used_mb: div(used, 1_048_576),
              disk_total_mb: div(total, 1_048_576)
            })
          else
            _ -> acc
          end

        _ ->
          acc
      end
    end)
  end

  # === B-194: Meilisearch index replication (snapshot / send / recv / clone-adopt) ===
  #
  # The meili index lives on its own ZFS *filesystem* dataset mounted at
  # `@meili_mountpoint` (rpool/meili @ host4, hot/meili @ host5). B-195 makes
  # the secondary a clone-adopt replica of the primary's snapshots instead of
  # self-building from S3 (retiring `LocalIndexReconciler` on the follower). These
  # are the generic transport primitives; the topology (who is primary, the
  # cadence, when to adopt) lives in ops_center's reconciler — manifest §1.1, a
  # fusebox primitive executes, it does not decide. Snapshots are namespaced
  # `@meili-<hwm>` (hwm = the S3-parquet high-water mark the index was built to)
  # to keep them distinct from the `@ready` rootfs-golden snapshots above.
  #
  # Unlike the rootfs path (zvols), the meili dataset is a ZFS *filesystem*, so a
  # snapshot is instant + LMDB-consistent (no torn pages — the B-094 rsync hazard)
  # and `send -i` ships only changed blocks, every one checksummed.

  @meili_snap_prefix "meili-"

  @doc "Mountpoint of the meili data dataset (override: `config :fusebox, :meili_mountpoint`)."
  @spec meili_mountpoint() :: String.t()
  def meili_mountpoint,
    do: Application.get_env(:fusebox, :meili_mountpoint, "/var/lib/meilisearch")

  @doc "The ZFS dataset mounted at `meili_mountpoint/0`, or nil if meili is not on ZFS here."
  @spec meili_dataset() :: String.t() | nil
  def meili_dataset do
    case run(["list", "-H", "-o", "name", meili_mountpoint()], sudo: false) do
      {:ok, out} -> String.trim(out)
      _ -> nil
    end
  end

  @doc """
  The meili RECV-BASE dataset on this host, or nil if there is none (B-833).

  This is where `zfs recv` lands shipped snapshots on a serving host. It is NOT
  `meili_dataset/0` — that is the live *clone* the serving Meilisearch runs from,
  which activation destroys and re-clones from a recv-base snapshot on every
  adoption. The two are separate datasets with separate snapshot sets, and the
  received ones are the record of what replication has actually delivered.

  The RPC callers that write to the recv base are handed an explicit
  `base_dataset` by ops_center, but the facts pump normally discovers a sibling
  named `<live>_recvbase` (`rpool/meili` -> `rpool/meili_recvbase`). When the
  receive base is deliberately on another pool, set
  `config :fusebox, :meili_recvbase_dataset` to its full name. Both paths confirm
  the dataset exists before returning it, rather than asserting a name that might
  not exist.

  Returns nil on any failure — a facts probe must never raise into the pump.
  """
  @spec meili_recvbase_dataset() :: String.t() | nil
  def meili_recvbase_dataset do
    case Application.get_env(:fusebox, :meili_recvbase_dataset) do
      nil ->
        case meili_dataset() do
          nil -> nil
          live -> existing_dataset(live <> "_recvbase")
        end

      configured ->
        # The live clone may intentionally stay on another pool. An explicit
        # receive base is still confirmed to exist; never report a phantom one.
        existing_dataset(configured)
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp existing_dataset(candidate) do
    case run(["list", "-H", "-o", "name", candidate], sudo: false) do
      {:ok, out} ->
        case String.trim(out) do
          "" -> nil
          name -> name
        end

      _ ->
        nil
    end
  end

  @doc "Snapshot name for a meili dataset + hwm: `<dataset>@meili-<hwm>`. Pure."
  @spec meili_snap_name(String.t(), String.t()) :: String.t()
  def meili_snap_name(dataset, hwm), do: "#{dataset}@#{@meili_snap_prefix}#{hwm}"

  @doc """
  Cut an instant, LMDB-consistent snapshot of the meili dataset at `hwm`.

  Replaces Meili's blocking native `.snapshot` (the B-094 §0 30 s-timeout
  missed-cut class). Idempotent on `(dataset, hwm)` — an existing snapshot is a
  no-op `:ok`. `{:error, :not_zfs}` off-fleet so callers fail loud (manifest §1.4),
  never silently skip a cut.
  """
  @spec snapshot_meili(String.t()) :: {:ok, String.t()} | {:error, term()}
  def snapshot_meili(hwm) when is_binary(hwm) do
    case meili_dataset() do
      nil ->
        {:error, :not_zfs}

      ds ->
        snap = meili_snap_name(ds, hwm)

        if exists?(snap) do
          {:ok, snap}
        else
          with :ok <- snapshot(snap), do: {:ok, snap}
        end
    end
  end

  @doc """
  Meili replication snapshots on this host, oldest→newest by creation.

  Returns the list of `hwm` strings (the part after `@meili-`). `[]` off-fleet or
  when none exist. Used for replica-lag (latest received vs adopted) and retention.
  """
  @spec meili_snapshots(String.t() | nil) :: [String.t()]
  def meili_snapshots(dataset \\ nil) do
    # On a REPLICA the received snapshots live on the recv BASE dataset
    # (`hot/meili-repl`), NOT the served dataset (`hot/meili`). Callers that know
    # the base must pass it; defaulting to `meili_dataset/0` (the served mount) is
    # the freeze bug fixed 2026-06-15 — `meili_replica_state` read the served
    # dataset, found no `@meili-` snapshots → `received_hwm` nil → the controller
    # forced a full send every tick → blocked by the base's existing snapshot →
    # the replica sat frozen at the cutover doc count for a day.
    case dataset || meili_dataset() do
      nil ->
        []

      ds ->
        case run(["list", "-H", "-t", "snapshot", "-o", "name", "-s", "creation", "-r", ds],
               sudo: false
             ) do
          {:ok, out} -> parse_meili_snapshots(out, ds)
          _ -> []
        end
    end
  end

  @doc """
  Parse `zfs list -t snapshot -o name` output → ordered list of meili `hwm`s. Pure.

  Keeps only this dataset's `@meili-<hwm>` snapshots (drops `@ready` and any other
  namespace), preserving input order (caller sorts by `creation`).
  """
  @spec parse_meili_snapshots(String.t(), String.t()) :: [String.t()]
  def parse_meili_snapshots(output, dataset) when is_binary(output) and is_binary(dataset) do
    prefix = "#{dataset}@#{@meili_snap_prefix}"

    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      name = String.trim(line)

      if String.starts_with?(name, prefix),
        do: [String.replace_prefix(name, prefix, "")],
        else: []
    end)
  end

  @doc """
  Snapshot-space accounting for a meili dataset (B-279 acceptance #4 — leak
  visibility). Returns the `@meili-` snapshot count + ZFS `usedbysnapshots`
  bytes for the dataset + the newest hwm, so a leaking base GC is visible on
  `/drift` before it bites. The B-205 incident (rpool/meili → 519 G / 441
  snapshots) was half-caused by this number being invisible.

  `%{dataset, snapshot_count, usedbysnapshots_bytes, newest_hwm}`, or `nil`
  off-fleet / when the dataset is absent. `usedbysnapshots_bytes` is `nil` if the
  property read fails (the count alone still flags a leak).
  """
  @spec meili_snapshot_usage(String.t() | nil) ::
          %{
            dataset: String.t(),
            snapshot_count: non_neg_integer(),
            usedbysnapshots_bytes: non_neg_integer() | nil,
            newest_hwm: String.t() | nil
          }
          | nil
  def meili_snapshot_usage(dataset \\ nil) do
    case dataset || meili_dataset() do
      nil ->
        nil

      ds ->
        # meili_snapshots/1 returns oldest→newest (sorted by creation), so the
        # newest hwm is the tail.
        snaps = meili_snapshots(ds)

        used =
          case run(["get", "-Hp", "-o", "value", "usedbysnapshots", ds], sudo: false) do
            {:ok, out} ->
              case Integer.parse(String.trim(out)) do
                {n, _} -> n
                :error -> nil
              end

            _ ->
              nil
          end

        %{
          dataset: ds,
          snapshot_count: length(snaps),
          usedbysnapshots_bytes: used,
          newest_hwm: List.last(snaps)
        }
    end
  end

  @doc "SSH key fusebox uses to pipe a `zfs send` to the peer's `zfs recv`."
  @spec replication_ssh_key() :: String.t()
  def replication_ssh_key,
    do: Application.get_env(:fusebox, :replication_ssh_key, "/etc/fusebox/replication_key")

  @doc """
  Replicate this host's meili snapshot `to_hwm` to a peer via `zfs send | ssh peer zfs recv`.

  Decision (B-194, operator 2026-06-14): the SSH-pipe is the transport — the
  canonical, backpressure-correct `zfs send -i a b | ssh peer sudo zfs recv -F <ds>`
  idiom; the stream never enters the BEAM. The reconciler (which knows
  `OpsCenter.Topology`) supplies the peer's `ssh_target` (`fusebox@<wg-ip>`) and
  `peer_dataset` (the receiver's meili dataset — it differs per host:
  `rpool/meili` @ host4 vs `hot/meili` @ host5), keeping this primitive dumb.

  `opts[:from_hwm]` → incremental `send -i` (only changed blocks); `nil` → full
  send. A missing base on the receiver makes `recv` fail; the reconciler retries
  full (it tracks received HWMs in `IndexReplicaState`). `set -o pipefail` so a
  `recv` failure is never masked by `send` success; zfs's per-block checksums
  reject a corrupt/truncated stream (manifest §1.4 — fail loud). Idempotent on
  `(peer_dataset, to_hwm)`: re-sending an already-received increment is a no-op
  `recv`. `{:error, :not_zfs}` / `{:error, {:missing_snapshot, _}}` fail loud.
  """
  @spec send_meili(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def send_meili(ssh_target, peer_dataset, to_hwm, opts \\ [])
      when is_binary(ssh_target) and is_binary(peer_dataset) and is_binary(to_hwm) do
    case meili_dataset() do
      nil ->
        {:error, :not_zfs}

      ds ->
        to_snap = meili_snap_name(ds, to_hwm)

        # B-767: gate on the RECEIVER's headroom before streaming a multi-GiB
        # increment at it. Fail-open when there is no peer node to ask, so
        # behaviour is unchanged for callers that don't pass `:peer_node`.
        with true <- exists?(to_snap) || {:error, {:missing_snapshot, to_snap}},
             :ok <- preflight_recv_headroom(ds, to_hwm, opts) do
          pipeline =
            build_send_pipeline(ds, peer_dataset, to_hwm,
              from_hwm: opts[:from_hwm],
              ssh_target: ssh_target,
              ssh_key: Keyword.get(opts, :ssh_key, replication_ssh_key())
            )

          # `setsid -w`: running the `zfs send | ssh | zfs recv` pipeline directly
          # via System.cmd from the fusebox DAEMON hangs — ssh inherits the BEAM
          # port's session/FDs and the channel never closes (the bare pipeline
          # works fine from an interactive shell, and under `setsid`). A new
          # session detaches it; `-w` waits + propagates the pipeline's exit code.
          case System.cmd("setsid", ["-w", "bash", "-c", pipeline], stderr_to_stdout: true) do
            {_, 0} ->
              Logger.info("send_meili",
                dataset: ds,
                to: to_hwm,
                from: opts[:from_hwm],
                peer: ssh_target
              )

              :ok

            {out, code} ->
              {:error, {:send_meili_failed, code, String.trim(out)}}
          end
        else
          {:error, _} = err -> err
        end
    end
  end

  @doc """
  Exact byte size of the `zfs send` stream that `send_meili/4` would produce,
  via the `-nP` dry run (B-767). `{:ok, bytes}` or `{:error, reason}`.

  This is what makes the receive-side gate honest: the receiver's floor is
  checked against the REAL increment, not a guess. A 3.5 h replication gap
  produced a ~40 GiB increment on 2026-07-28 — an order of magnitude past any
  static per-cycle estimate.
  """
  @spec estimate_send_size(String.t(), String.t(), String.t() | nil) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def estimate_send_size(dataset, to_hwm, from_hwm \\ nil) do
    to_snap = meili_snap_name(dataset, to_hwm)

    args =
      case from_hwm do
        nil -> ["send", "-nP", to_snap]
        from -> ["send", "-nP", "-i", meili_snap_name(dataset, from), to_snap]
      end

    with {:ok, out} <- run(args) do
      # `-P` emits machine-parsable lines; the last is `size\t<bytes>`.
      out
      |> String.split("\n", trim: true)
      |> Enum.find_value({:error, {:no_size_line, String.trim(out)}}, fn line ->
        case String.split(line, ~r/\s+/, trim: true) do
          ["size", bytes] ->
            case Integer.parse(bytes) do
              {n, ""} -> {:ok, n}
              _ -> nil
            end

          _ ->
            nil
        end
      end)
    end
  end

  @doc """
  Ensure THIS host (the receiver) can absorb a `needed_bytes` meili increment and
  still keep `floor_bytes` of post-reservation pool `available` (B-767).

  Mirrors `ensure_headroom/2`'s escalation ladder, with the reclamation tiers
  ordered cheapest-and-most-obviously-safe first. Each tier is re-measured before
  escalating, so a host only sheds what it actually has to:

    1. recv rollback slack — keep only the confirmed base (`keep: 1`). This is
       the tier that would have prevented 2026-07-28 on its own: host4 sat on a
       superseded 37 GiB base that was *within* B-497's `rollback_budget` of 2 and
       so was never a GC candidate, however tight the pool got.
    2. `gc_goldens(keep_recent: 1)` then `0` — shed warm rollback goldens. A
       re-bake from the content-addressed artifact is cheap; a PANICked colocated
       PostgreSQL is not (the same trade `ensure_headroom/2` already makes).

  Fail-OPEN on `:error` (pool unqueryable / non-ZFS host), exactly as
  `ensure_headroom/2` and `MeiliTransport.headroom_verdict/2` do: an unknown pool
  must not wedge replication.
  """
  @spec ensure_recv_headroom(non_neg_integer(), keyword()) :: :ok | {:error, term()}
  def ensure_recv_headroom(needed_bytes, opts \\ []) do
    floor = Keyword.get(opts, :floor_bytes, Fusebox.Config.meili_recv_floor_bytes())
    base = opts[:base_dataset]

    # The recv tier is skipped without an explicit base: the receiver's recv base
    # (`rpool/meili_recvbase`) is NOT `meili_dataset()` (the served clone), and
    # defaulting would point the GC at the wrong dataset.
    recv_tier =
      if is_binary(base),
        do: [{:recv_rollback_slack, fn -> gc_meili_snapshots(1, base) end}],
        else: []

    default_tiers =
      recv_tier ++
        [
          {:goldens_keep_1, fn -> gc_goldens(keep_recent: 1) end},
          {:goldens_keep_0, fn -> gc_goldens(keep_recent: 0) end}
        ]

    # `:tiers` / `:pressure_fun` are test seams — the escalation ORDERING is the
    # load-bearing logic and must be testable without a ZFS pool (same discipline
    # as `ensure_headroom/2`'s `:gc_fun`).
    tiers = Keyword.get(opts, :tiers, default_tiers)

    with :ok <- escalate_recv_headroom(needed_bytes, floor, tiers, opts) do
      ensure_recv_dataset_room(needed_bytes, base, opts)
    end
  end

  # B-1646: the POOL can have room while the recv BASE cannot — a `quota` on the
  # base caps what `zfs recv` may write regardless of pool free space. host4's
  # rpool/meili_recvbase carried a hand-set 320G quota (2026-07-02): the pool had
  # 210G free, this guard said :ok, and every incremental then failed at the
  # quota ("destination … space quota exceeded") for 9 h with no named reason.
  # ZFS reports a dataset's `available` NET of its quota, so compare the
  # increment against that too: reclaim recv rollback slack once, re-measure,
  # then refuse with a distinct reason. Fail-open when unmeasurable.
  @doc "The pool a dataset lives on: its first path component. Pure (B-2525)."
  @spec pool_of(String.t()) :: String.t()
  def pool_of(dataset) when is_binary(dataset), do: dataset |> String.split("/") |> hd()

  # B-2525: measure the pool the recv BASE lives on, not the Firecracker pool.
  # Without a base, keep the old behaviour (nothing better is known).
  @doc false
  @spec recv_pressure_fun(String.t() | nil) :: (-> {:ok, map()} | :error)
  def recv_pressure_fun(base) when is_binary(base), do: fn -> pool_pressure_of(base) end
  def recv_pressure_fun(_), do: &__MODULE__.pool_pressure/0

  defp ensure_recv_dataset_room(_needed, nil, _opts), do: :ok

  defp ensure_recv_dataset_room(needed, base, opts) do
    measure = Keyword.get(opts, :dataset_room_fun, &dataset_room/1)
    reclaim = Keyword.get(opts, :dataset_reclaim_fun, fn -> gc_meili_snapshots(1, base) end)

    case measure.(base) do
      {:ok, %{available_bytes: avail}} when avail >= needed ->
        :ok

      {:ok, _short} ->
        _ = reclaim.()

        case measure.(base) do
          {:ok, %{available_bytes: avail}} when avail >= needed ->
            :ok

          {:ok, room} ->
            detail = Map.merge(room, %{dataset: base, needed_bytes: needed})

            Logger.error(
              "meili recv refused — the recv base's own space (quota) cannot absorb the increment (B-1646)",
              dataset: base,
              available_bytes: room.available_bytes,
              quota_bytes: room[:quota_bytes],
              needed_bytes: needed
            )

            :telemetry.execute(
              [:fusebox, :zfs, :meili_recv_refused],
              %{available_bytes: room.available_bytes, needed_bytes: needed},
              Map.put(detail, :reason, :recv_quota_exhausted)
            )

            {:error, {:recv_quota_exhausted, detail}}

          :error ->
            :ok
        end

      :error ->
        :ok
    end
  end

  @doc """
  The recv base's own writable room: `available` (ZFS reports it net of any
  `quota`) plus the `quota` itself (`nil` when none). `:error` when the dataset
  cannot be queried.
  """
  @spec dataset_room(String.t()) :: {:ok, map()} | :error
  def dataset_room(dataset) do
    case run(["get", "-Hp", "-o", "property,value", "available,quota", dataset], sudo: false) do
      {:ok, out} -> parse_dataset_room(out)
      _ -> :error
    end
  end

  @doc "Parse `zfs get -Hp -o property,value available,quota`. Pure."
  @spec parse_dataset_room(String.t()) :: {:ok, map()} | :error
  def parse_dataset_room(out) do
    props =
      out
      |> String.split("\n", trim: true)
      |> Map.new(fn line ->
        case String.split(line, "\t") do
          [k, v] -> {k, v}
          _ -> {line, nil}
        end
      end)

    with {avail, ""} <- Integer.parse(props["available"] || "") do
      quota =
        case Integer.parse(props["quota"] || "0") do
          {0, _} -> nil
          {q, ""} -> q
          _ -> nil
        end

      {:ok, %{available_bytes: avail, quota_bytes: quota}}
    else
      _ -> :error
    end
  end

  defp escalate_recv_headroom(needed, floor, tiers, opts) do
    pressure_fun = Keyword.get(opts, :pressure_fun, recv_pressure_fun(opts[:base_dataset]))

    case pressure_fun.() do
      :error ->
        :ok

      {:ok, %{available_bytes: avail}} when avail - needed >= floor ->
        :ok

      {:ok, %{available_bytes: avail, pool: pool}} ->
        case tiers do
          [{label, reclaim} | rest] ->
            Logger.warning(
              "meili recv headroom low — escalating reclaim (B-767)",
              pool: pool,
              available_bytes: avail,
              needed_bytes: needed,
              floor_bytes: floor,
              tier: label
            )

            _ = reclaim.()
            escalate_recv_headroom(needed, floor, rest, opts)

          [] ->
            detail = %{
              pool: pool,
              available_bytes: avail,
              needed_bytes: needed,
              floor_bytes: floor
            }

            :telemetry.execute(
              [:fusebox, :zfs, :meili_recv_refused],
              %{available_bytes: avail, needed_bytes: needed},
              detail
            )

            {:error, {:insufficient_recv_headroom, detail}}
        end
    end
  end

  # Ask the receiving host — over BEAM RPC, since its SSH key is pinned to a
  # `zfs recv`-only forced command (B-194) and cannot answer questions — whether
  # it can absorb this increment. No `:peer_node` (or an unreachable one) →
  # fail-open, preserving pre-B-767 behaviour.
  defp preflight_recv_headroom(ds, to_hwm, opts) do
    with node when not is_nil(node) <- opts[:peer_node],
         {:ok, needed} <- estimate_send_size(ds, to_hwm, opts[:from_hwm]) do
      case :rpc.call(
             node,
             __MODULE__,
             :ensure_recv_headroom,
             [needed, [base_dataset: opts[:peer_base_dataset]]],
             Keyword.get(opts, :headroom_timeout, 120_000)
           ) do
        :ok ->
          :ok

        {:error, {:insufficient_recv_headroom, detail}} = err ->
          Logger.error(
            "send_meili: REFUSING send to #{inspect(node)} — receiver cannot absorb " <>
              "#{needed} B and keep its floor (#{inspect(detail)}). Its served corpus " <>
              "stays at the last good snapshot; it is NOT worth ENOSPC-ing a host that " <>
              "also runs PostgreSQL (B-767)."
          )

          err

        {:error, {:recv_quota_exhausted, detail}} = err ->
          Logger.error(
            "send_meili: REFUSING send to #{inspect(node)} — its recv base's own space " <>
              "(quota #{inspect(detail[:quota_bytes])}) cannot absorb #{needed} B " <>
              "(#{inspect(detail)}). Raise or remove the quota on #{detail[:dataset]} (B-1646)."
          )

          err

        {:badrpc, reason} ->
          Logger.warning(
            "send_meili: receiver headroom check unreachable on #{inspect(node)} " <>
              "(#{inspect(reason)}) — proceeding fail-open"
          )

          :ok

        _other ->
          :ok
      end
    else
      nil -> :ok
      {:error, _} -> :ok
    end
  end

  @doc """
  Build the `zfs send … | ssh … zfs recv …` shell pipeline. Pure (unit-tested).

  `from_hwm: nil` → full `zfs send <ds>@meili-<to>`; otherwise incremental
  `zfs send -i <ds>@meili-<from> <ds>@meili-<to>`. Both ends `sudo` (fusebox is
  unprivileged); `set -o pipefail` surfaces a `recv` failure; `ssh -o BatchMode=yes`
  so a key problem fails fast instead of prompting. `recv -F` rolls the receiver
  forward to the stream (discarding any diverging receiver-side changes — the
  replica is read-only by design, B-195).
  """
  @spec build_send_pipeline(String.t(), String.t(), String.t(), keyword()) :: String.t()
  def build_send_pipeline(dataset, peer_dataset, to_hwm, opts) do
    # This string runs under `bash -c`: every interpolated value is validated
    # against a no-metacharacter pattern first (raises on violation).
    Fusebox.Validate.all!(
      [
        zfs_dataset: dataset,
        zfs_dataset: peer_dataset,
        hwm: to_hwm,
        ssh_target: opts[:ssh_target],
        abs_path: opts[:ssh_key],
        port: Keyword.get(opts, :port, Fusebox.Config.host_ssh_port())
      ] ++ if(opts[:from_hwm], do: [hwm: opts[:from_hwm]], else: [])
    )

    to_snap = meili_snap_name(dataset, to_hwm)

    send_args =
      case opts[:from_hwm] do
        nil -> ["zfs", "send", to_snap]
        from -> ["zfs", "send", "-i", meili_snap_name(dataset, from), to_snap]
      end

    # Target is `root@<peer-ip>` on the host SSH port (`:host_ssh_port`); the peer's
    # authorized_keys forces this key to a `zfs recv`-only wrapper (B-194 Ansible),
    # so no `sudo` and no shell. The client-sent `zfs recv -F <peer_dataset>` is
    # what the wrapper validates + execs (the receiver dataset name differs per
    # host). `-F` rolls the read-only replica forward to the stream.
    ssh =
      [
        "ssh",
        "-i",
        opts[:ssh_key],
        "-p",
        Integer.to_string(Keyword.get(opts, :port, Fusebox.Config.host_ssh_port())),
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=accept-new",
        opts[:ssh_target],
        "zfs recv -F #{peer_dataset}"
      ]

    "set -o pipefail; sudo #{Enum.join(send_args, " ")} | #{Enum.join(ssh, " ")}"
  end

  @doc """
  Adopt a received meili snapshot on the SECONDARY: clone-swap the served dataset
  to `@meili-<hwm>` and restart the meili container onto it.

  Reuses the B-187 clone-adopt path. The base dataset is `recv`-only (B-195); the
  container serves from `<live_mountpoint>/data` (the replica's Quadlet `Volume`
  points there, distinct from the primary's `/var/lib/meilisearch/data`).

  Sequence: verify the snapshot exists → stop the unit (reads route to the primary
  via HAProxy during the brief window) → destroy the old live clone (it's released
  now the container is stopped) → `zfs clone -o mountpoint` the snapshot → reset
  any failed state → start the unit. A failed clone leaves the unit stopped —
  **loud**, so the reconciler retries or rolls back to a prior `@meili-<hwm>`,
  never a silent half-state (manifest §1.4).

  Idempotent enough to retry: `destroy` of a missing clone is `:ok`, and a re-clone
  after a destroy reproduces the same live dataset. `opts`: `:base_dataset`
  (default `meili_dataset/0`), `:live_dataset` (default `"<base>/live"`),
  `:live_mountpoint` (default `"/var/lib/meilisearch-live"`), `:unit`
  (default `"meilisearch"`), `:warm` (B-1958 page-cache carry-over, default on
  for the serving mountpoint `/var/lib/meilisearch`; see `Fusebox.MeiliWarm`).
  """
  @spec adopt_meili(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def adopt_meili(hwm, opts \\ []) when is_binary(hwm) do
    case opts[:base_dataset] || meili_dataset() do
      nil ->
        {:error, :not_zfs}

      base ->
        live = opts[:live_dataset] || "#{base}/live"
        mountpoint = opts[:live_mountpoint] || "/var/lib/meilisearch-live"
        unit = opts[:unit] || "meilisearch"
        snap = meili_snap_name(base, hwm)

        if not exists?(snap) do
          {:error, {:missing_snapshot, snap}}
        else
          # B-1958: record the outgoing clone's resident pages while Meili still
          # serves from them, and start reading the same ranges of the new clone
          # as soon as it is mounted. Both fail-open (Fusebox.MeiliWarm). The
          # helper's paths are fixed to the serving hosts' mountpoint.
          warm? = Keyword.get(opts, :warm, mountpoint == "/var/lib/meilisearch")
          _ = if warm?, do: Fusebox.MeiliWarm.capture()

          with :ok <- systemd(:stop, unit),
               _ <- destroy(live),
               {:ok, _} <- run(build_clone_args(snap, live, mountpoint)),
               :ok <- wait_for_device("#{mountpoint}/data"),
               _ <- if(warm?, do: Fusebox.MeiliWarm.start()),
               :ok <- reset_failed(unit),
               :ok <- systemd(:start, unit) do
            Logger.info("adopt_meili", base: base, hwm: hwm, live: live)
            {:ok, hwm}
          else
            {:error, reason} ->
              Logger.error("adopt_meili failed", base: base, hwm: hwm, error: inspect(reason))
              {:error, {:adopt_meili_failed, reason}}
          end
        end
    end
  end

  @doc """
  Reset a replica's recv base for a clean FULL re-seed: stop the served unit, drop
  the live clone, then `destroy -r` the base (snapshots + data).

  Needed when the incremental chain is broken beyond repair — the replica fell
  more than `keep_snapshots` behind so its base aged out of the primary's window,
  or the seed never shared a snapshot with the primary (the 2026-06-15 freeze). A
  plain full `recv` can't fix it in place: the served clone pins a base snapshot,
  so `recv -F` is rejected ("destination has snapshots"). After this, a full
  `send_meili` (from_hwm nil) recreates the base and `adopt_meili` re-clones it.

  Order matters: the clone must die before the base (`destroy -r` of the base
  refuses while a clone depends on one of its snapshots). Idempotent: destroying a
  missing clone/base is `:ok`. Loud-by-omission — the caller checks the follow-up
  send/adopt, which fail if the base is somehow still present.
  """
  @spec reset_meili_replica(keyword()) :: :ok | {:error, term()}
  def reset_meili_replica(opts \\ []) do
    case opts[:base_dataset] || meili_dataset() do
      nil ->
        {:error, :not_zfs}

      base ->
        live = opts[:live_dataset] || "#{base}/live"
        unit = opts[:unit] || "meilisearch"

        _ = systemd(:stop, unit)
        _ = destroy(live)
        _ = destroy(base)
        Logger.info("reset_meili_replica", base: base, live: live)
        :ok
    end
  end

  @doc """
  The hwm the secondary is currently SERVING — the `origin` snapshot of the live
  clone (`zfs get origin <live>` → `<base>@meili-<hwm>`). `nil` if not a clone /
  off-fleet. Pairs with `meili_snapshots/0` (received) for `/drift` replica lag:
  received-HWM minus adopted-HWM. The fusebox pump reports both (manifest §3.3).
  """
  @spec adopted_hwm(keyword()) :: String.t() | nil
  def adopted_hwm(opts \\ []) do
    case opts[:base_dataset] || meili_dataset() do
      nil ->
        nil

      base ->
        live = opts[:live_dataset] || "#{base}/live"

        case run(["get", "-H", "-o", "value", "origin", live], sudo: false) do
          {:ok, out} -> parse_origin_hwm(String.trim(out), base)
          _ -> nil
        end
    end
  end

  @doc "Extract the meili hwm from a clone's `origin` value (`<base>@meili-<hwm>`). Pure."
  @spec parse_origin_hwm(String.t(), String.t()) :: String.t() | nil
  def parse_origin_hwm(origin, base) when is_binary(origin) and is_binary(base) do
    prefix = "#{base}@#{@meili_snap_prefix}"

    if String.starts_with?(origin, prefix),
      do: String.replace_prefix(origin, prefix, ""),
      else: nil
  end

  @doc """
  `zfs clone` argv for the adopt: mountpoint plus the serving properties. Pure
  (unit-tested).

  B-899 — the properties MUST be set here, at creation. This clone is destroyed
  and recreated on every activation (~30 min in production), and a fresh clone
  inherits from its PARENT in the namespace, not from the origin snapshot. So a
  property set on the live dataset afterwards is discarded at the next adopt.
  Observed 2026-08-04: Ansible set `atime=off`/`recordsize=16K` on the serving
  dataset at 13:0x; by 13:12 it had been re-cloned and was back to the pool
  root's `atime=on`/`recordsize=128K`. Applying them at clone time is the only
  placement that survives.

    * `atime=off` — the fleet's documented policy (the ZFS role's
      `zfs_common_props`). On a ~176 GiB search index, `atime=on` turns every
      read into a metadata write for a timestamp nothing consults.
    * `recordsize=16K` — B-196's decision for Meilisearch's LMDB: small random
      page writes, where 128K forces read-modify-write. Matches the receive base
      the clone comes from, so the served dataset and its origin agree.

  Applies to blocks the clone writes itself; blocks shared with the origin keep
  whatever the origin wrote them with.
  """
  @spec build_clone_args(String.t(), String.t(), String.t()) :: [String.t()]
  def build_clone_args(snap, live_dataset, mountpoint),
    do: [
      "clone",
      "-o",
      "mountpoint=#{mountpoint}",
      "-o",
      "atime=off",
      "-o",
      "recordsize=16K",
      snap,
      live_dataset
    ]

  defp systemd(action, unit) do
    case Fusebox.Systemd.action(action, unit) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:systemd, action, reason}}
    end
  end

  # A prior failed start would otherwise block `systemctl start`. Best-effort.
  defp reset_failed(unit) do
    _ = System.cmd("sudo", ["systemctl", "reset-failed", unit], stderr_to_stdout: true)
    :ok
  rescue
    _ -> :ok
  end

  @doc """
  Retain the newest `keep` meili snapshots, destroy older ones (rollback budget).

  Mirrors the rootfs `IndexSnapshotGc`; a bad adopt rolls back to a prior `@meili-<hwm>`
  while it survives. Returns the destroyed hwms. No-op (`[]`) off-fleet or when at/under budget.
  """
  @spec gc_meili_snapshots(pos_integer(), String.t() | nil) :: [String.t()]
  def gc_meili_snapshots(keep, dataset \\ nil) when is_integer(keep) and keep > 0 do
    # On a REPLICA, received snapshots accumulate on the recv BASE (hot/meili-repl),
    # not the served mount — pass it, or the replica side leaks (same class as the
    # received_hwm freeze bug). Defaults to the served dataset (correct on the
    # primary, where the snapshots ARE on rpool/meili).
    case dataset || meili_dataset() do
      nil ->
        []

      ds ->
        snaps = meili_snapshots(ds)
        drop = Enum.drop(snaps, -keep)

        Enum.each(drop, fn hwm -> _ = destroy(meili_snap_name(ds, hwm)) end)

        if drop != [],
          do: Logger.info("gc_meili_snapshots", dataset: ds, kept: keep, destroyed: length(drop))

        drop
    end
  end

  @doc """
  Base-aware GC: destroy every `@meili-<hwm>` on `dataset` whose hwm is NOT in
  `keep_hwms`. Returns the destroyed hwms.

  Unlike `gc_meili_snapshots/2` (keep newest N), the keep-set is computed by the
  ops_center controller (`OpsCenter.ControlPlane.MeiliBaseLifecycle.gc_plan/3`)
  so it can protect each serving host's *confirmed base* regardless of age — the
  B-279 fix for the B-195/B-205 failure class where the incremental base aged out
  of a keep-newest-N window, broke the `send -i` chain, and forced a full reseed.
  Dumb + idempotent (manifest §1.1): destroys exactly what it's told, no policy.
  No-op (`[]`) off-fleet.
  """
  @spec gc_meili_keeping([String.t()], String.t() | nil) :: [String.t()]
  def gc_meili_keeping(keep_hwms, dataset \\ nil) when is_list(keep_hwms) do
    case dataset || meili_dataset() do
      nil ->
        []

      ds ->
        keep = MapSet.new(keep_hwms)
        drop = Enum.reject(meili_snapshots(ds), &MapSet.member?(keep, &1))

        Enum.each(drop, fn hwm -> _ = destroy(meili_snap_name(ds, hwm)) end)

        if drop != [],
          do:
            Logger.info("gc_meili_keeping",
              dataset: ds,
              kept: MapSet.size(keep),
              destroyed: length(drop)
            )

        drop
    end
  end

  # --- internals ---

  defp create_zvol(ds, size_bytes) do
    dev = device_path(ds)

    with {:ok, _} <-
           run(["create", "-V", Integer.to_string(size_bytes), "-o", "volblocksize=16K", ds]),
         :ok <- wait_for_device(dev) do
      :ok
    else
      {:error, reason} -> {:error, {:zfs_create_failed, reason}}
    end
  end

  # `zfs create -V` returns before udev has created the /dev/zvol/<ds> symlink;
  # the dd that follows must wait for the device node to appear.
  defp wait_for_device(dev, attempts \\ 50) do
    cond do
      File.exists?(dev) -> :ok
      attempts <= 0 -> {:error, {:device_never_appeared, dev}}
      true -> Process.sleep(100) && wait_for_device(dev, attempts - 1)
    end
  end

  @doc """
  B-183: snapshot `dataset` as `dataset@<tag>` (idempotent), then prune snapshots
  named `dataset@<prefix>*` down to the newest `keep`. The "rollback net" before
  an irreversible step (a PG schema migration): a snapshot is nearly free on CoW,
  the cost is retention discipline. Best-effort pruning — a list/destroy hiccup
  leaves snapshots in place rather than failing the snapshot.

  Returns `{:ok, "dataset@tag"}`. `{:error, :not_zfs}` when `dataset` doesn't
  exist (off-fleet / non-ZFS host) so the caller fails loud + SKIPS rather than
  proceeding as if protected (manifest §1.4). Public + RPC'd by the OpsCenter
  actuator on the PG leader before triggering a deploy's migrate.
  """
  @spec snapshot_with_retention(String.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, String.t()} | {:error, term()}
  def snapshot_with_retention(dataset, tag, prefix, keep)
      when is_binary(dataset) and is_binary(tag) and is_binary(prefix) and is_integer(keep) and
             keep > 0 do
    if exists?(dataset) do
      snap = "#{dataset}@#{tag}"
      create = if exists?(snap), do: :ok, else: snapshot(snap)

      with :ok <- create do
        prune_snapshots(dataset, prefix, keep)
        {:ok, snap}
      end
    else
      {:error, :not_zfs}
    end
  end

  # List `dataset@<prefix>*` oldest→newest and destroy all but the newest `keep`.
  defp prune_snapshots(dataset, prefix, keep) do
    dataset
    |> list_snapshots(prefix)
    |> snapshots_to_prune(keep)
    |> Enum.each(&destroy/1)

    :ok
  rescue
    _ -> :ok
  end

  @doc "Direct snapshots of `dataset` named `@<prefix>*`, oldest→newest by creation."
  @spec list_snapshots(String.t(), String.t()) :: [String.t()]
  def list_snapshots(dataset, prefix) do
    case run(
           ["list", "-t", "snapshot", "-H", "-o", "name", "-s", "creation", "-d", "1", dataset],
           sudo: false
         ) do
      {:ok, out} ->
        out
        |> String.split("\n", trim: true)
        |> Enum.filter(&String.starts_with?(&1, "#{dataset}@#{prefix}"))

      _ ->
        []
    end
  end

  @doc false
  # Pure: given snapshots oldest→newest, the ones to destroy (all but newest keep).
  @spec snapshots_to_prune([String.t()], pos_integer()) :: [String.t()]
  def snapshots_to_prune(oldest_first, keep) when is_integer(keep) and keep > 0 do
    Enum.drop(oldest_first, -keep)
  end

  defp snapshot(snap) do
    case run(["snapshot", snap]) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:zfs_snapshot_failed, reason}}
    end
  end

  # -r drops snapshots + dependent clones; a missing dataset is not an error.
  defp destroy(ds) do
    _ = run(["destroy", "-r", ds])
    :ok
  end

  defp exists?(name), do: match?({:ok, _}, run(["list", "-H", "-o", "name", name], sudo: false))

  # zvol volsize must be a whole number of MiB ≥ the source image.
  defp volsize_for(file) do
    case File.stat(file) do
      {:ok, %{size: size}} -> {:ok, div(size + 1_048_575, 1_048_576) * 1_048_576}
      {:error, reason} -> {:error, {:stat_failed, reason}}
    end
  end

  # conv=sparse seeks over the source's holes instead of writing zeros — the
  # assembled image is mostly sparse, and the fresh zvol already reads as zero.
  # Run via sudo: the zvol device is root:disk 0660 and fusebox is unprivileged.
  # Scoped sudoers (`dd if=* of=/dev/zvol/* bs=1M conv=sparse`) keeps the grant
  # narrow — this avoids depending on a chown surviving udev (B-187 first cut hit
  # `:dd_failed` permission-denied writing the golden as the fusebox user).
  defp dd_file_to_device(src, dev) do
    case Fusebox.Priv.cmd("dd-zvol", [src, dev]) do
      {_, 0} -> :ok
      {out, code} -> {:error, {:dd_failed, code, String.trim(out)}}
    end
  rescue
    e -> {:error, {:dd_raised, Exception.message(e)}}
  end

  defp run(args, opts \\ []) do
    result =
      if Keyword.get(opts, :sudo, true) do
        {verb, priv_args} = priv_verb(args)
        Fusebox.Priv.cmd(verb, priv_args)
      else
        System.cmd("zfs", args, stderr_to_stdout: true)
      end

    case result do
      {out, 0} -> {:ok, out}
      {out, code} -> {:error, {code, String.trim(out)}}
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  end

  # The privileged zfs shapes, each a typed verb of the helper (which checks
  # every dataset against the configured prefixes). Reads run unprivileged.
  defp priv_verb(["clone", snap, ds]), do: {"zfs-clone", [snap, ds]}
  defp priv_verb(["destroy", "-r", ds]), do: {"zfs-destroy", [ds]}
  defp priv_verb(["snapshot", snap]), do: {"zfs-snapshot", [snap]}

  defp priv_verb(["create", "-V", size, "-o", "volblocksize=16K", ds]),
    do: {"zfs-create-zvol", [size, ds]}

  defp priv_verb(["send", "-nP", to]), do: {"zfs-send-estimate", [to]}
  defp priv_verb(["send", "-nP", "-i", from, to]), do: {"zfs-send-estimate", [to, from]}
end
