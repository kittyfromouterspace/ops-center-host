defmodule Fusebox.Cleanup do
  @moduledoc """
  Housekeeping for old images, dead VM instances, and stale VMs.

  Removes stale images and instance directories based on age and count,
  keeping the most recent N items per project. Also stops duplicate VMs
  where multiple versions of the same project are running.

  B-455 added the two host-file classes that previously had no working GC:
  derived boot images (`cleanup_old_images/2` — which ran but was inert, see
  its comment) and the build-upload landing zone (`cleanup_old_releases/2` —
  which did not exist). Both are rebuildable caches, so the sweep is safe by
  construction; the guards exist to protect what is in flight or in use, not
  to protect data.
  """

  require Logger

  @default_keep 5

  # B-455: how many landing-zone release tarballs to keep per project, and the age
  # below which one is never swept. Only the seconds-old newest file is ever in
  # flight (DeployOrchestrator fetches it, distributes it, and never reads it
  # again), so `keep` here is pure paranoia rather than a functional requirement.
  @default_release_keep 2
  @release_min_age_s 7 * 24 * 60 * 60

  @doc """
  Remove old images, dead VM instances, and stale VMs.

  ## Options

    * `:keep` - Number of recent images to keep per project (default: 5)
    * `:release_keep` - Number of recent release tarballs to keep per project (default: 2)
    * `:image_dir` - Override image directory
    * `:instance_dir` - Override instance directory
    * `:release_dir` - Override release (landing zone) directory

  """
  @spec run(keyword()) :: {:ok, map()} | {:error, term()}
  def run(opts \\ []) do
    start_time = System.monotonic_time(:microsecond)
    keep = Keyword.get(opts, :keep, @default_keep)
    release_keep = Keyword.get(opts, :release_keep, @default_release_keep)
    image_dir = Keyword.get(opts, :image_dir, Fusebox.Config.image_dir())
    instance_dir = Keyword.get(opts, :instance_dir, Fusebox.Config.instance_dir())
    release_dir = Keyword.get(opts, :release_dir, Fusebox.Config.release_dir())

    removed_images = cleanup_old_images(image_dir, keep)
    removed_releases = cleanup_old_releases(release_dir, release_keep)
    removed_staging = cleanup_orphan_staging(image_dir)
    removed_instances = cleanup_dead_instances(instance_dir)
    # B-336: reap leaked ZFS instance clones BEFORE gc_goldens so the golden they
    # pin becomes reclaimable in the same tick. Must precede cleanup_orphan_goldens.
    reaped_instance_zvols = cleanup_dead_instance_zvols()
    reaped_vms = reap_stale_vms()
    removed_taps = cleanup_orphan_cluster_taps()
    removed_env_mounts = cleanup_orphan_env_mounts()
    # B-204: destroy clone-less golden zvols (each carries a full refreservation)
    # before they exhaust the pool's allocatable space → host ENOSPC. Self-
    # protecting (zfs destroy -r). Then surface reservation pressure.
    removed_goldens = cleanup_orphan_goldens()
    check_pool_pressure()

    duration = System.monotonic_time(:microsecond) - start_time

    :telemetry.execute([:fusebox, :cleanup, :run], %{duration: duration}, %{
      removed_images: length(removed_images),
      removed_releases: length(removed_releases),
      removed_staging: length(removed_staging),
      removed_instances: length(removed_instances),
      reaped_instance_zvols: length(reaped_instance_zvols),
      reaped_vms: length(reaped_vms),
      removed_taps: length(removed_taps),
      removed_env_mounts: length(removed_env_mounts),
      removed_goldens: length(removed_goldens)
    })

    Logger.info("Cleanup completed",
      removed_images: length(removed_images),
      removed_releases: length(removed_releases),
      removed_staging: length(removed_staging),
      removed_instances: length(removed_instances),
      reaped_instance_zvols: length(reaped_instance_zvols),
      reaped_vms: length(reaped_vms),
      removed_taps: length(removed_taps),
      removed_env_mounts: length(removed_env_mounts),
      removed_goldens: length(removed_goldens),
      duration_ms: div(duration, 1_000)
    )

    {:ok,
     %{
       removed_images: removed_images,
       removed_releases: removed_releases,
       removed_staging: removed_staging,
       removed_instances: removed_instances,
       reaped_instance_zvols: reaped_instance_zvols,
       reaped_vms: reaped_vms,
       removed_taps: removed_taps,
       removed_env_mounts: removed_env_mounts,
       removed_goldens: removed_goldens
     }}
  end

  # B-336: reap leaked ZFS instance clones. A clone-rootfs VM's instance zvol is
  # destroyed on a clean stop (Fusebox.VM.Instance.cleanup_instance → destroy_
  # instance), but an abnormal exit, a failed systemd unit, or a graceful fusebox
  # restart that never re-adopts the now-undesired VM leaves the zvol behind.
  # `cleanup_dead_instances` only removes the instance *directory*, not the zvol —
  # so the orphan clone keeps its golden pinned in gc_goldens' `in_use` set and the
  # golden can never be reclaimed (the 2026-06-22 host4 refreservation exhaustion:
  # ~22 stale instance clones pinning ~20 goldens). Sweep zvols whose VM is not
  # running, past a grace window so an in-flight `swap_start_new` clone (cloned but
  # the VM not yet started/registered) isn't caught.
  #
  # B-1058: "not running" is asked of the KERNEL, and the destroy's result is
  # honoured. Both halves were wrong, and the combination pointed `zfs destroy` at
  # live production rootfs every 5 minutes for a day.
  #
  # `vm_running?/1` used to be `VM.Instance.lookup(name) != nil` — the process
  # registry. When that registry lost 7 of host4's 9 running VMs on 2026-08-11
  # (B-1059), this sweep judged wiki, build_agent, ops_center and
  # reports dead and tried to destroy the rootfs of each, on a
  # loop, including the control plane's own. Nothing was lost, because `zfs
  # destroy` refuses a busy device — but a busy-device error is not a safety
  # design, it is the last thing between this loop and an outage. The original
  # comment leaned on exactly that ("a misjudged 'not running' cannot drop a live
  # VM's rootfs"); the lesson is that the misjudgement is the bug, and the guard
  # is what you have left when the bug ships. So: kernel truth, per §1.4 — the
  # same source `DefaultAdapter.vm_running?/1` uses, so there is now one answer
  # to "is this VM running" instead of two.
  #
  # And the destroy is no longer assumed. It returned `[vm]` unconditionally, so
  # `reaped_instance_zvols` counted, and the log line announced, reaps that
  # provably never happened — the §2.12 "never silently report success" failure,
  # in the one place where a false success is indistinguishable from a real one.
  @instance_zvol_grace_s 15 * 60

  defp cleanup_dead_instance_zvols do
    case Fusebox.Zfs.list_instances() do
      {:ok, instances} ->
        now = System.os_time(:second)

        instances
        |> Enum.filter(fn %{vm_name: vm, creation: created} ->
          not vm_running?(vm) and now - created > @instance_zvol_grace_s
        end)
        |> Enum.flat_map(&destroy_instance_zvol/1)

      {:error, _} ->
        []
    end
  rescue
    e ->
      Logger.warning("cleanup_dead_instance_zvols raised: #{Exception.message(e)}")
      []
  end

  # Report what happened, not what was attempted. A failed destroy is logged at
  # warning (it is retried next tick, so a persistent one is a standing signal
  # that something still holds the device) and is NOT counted as reaped.
  defp destroy_instance_zvol(%{vm_name: vm}) do
    case Fusebox.Zfs.destroy_instance(vm) do
      :ok ->
        Logger.info("Cleanup: reaped dead instance zvol", vm: vm)
        [vm]

      other ->
        Logger.warning(
          "Cleanup: instance zvol destroy did NOT take for #{vm}: #{inspect(other, limit: 5)}",
          vm: vm
        )

        []
    end
  end

  # B-204: GC orphaned golden zvols. Best-effort — a failure (e.g. could not
  # enumerate the in-use set) leaves goldens in place and returns []; the next
  # tick retries. Never raises into the cleanup tick.
  defp cleanup_orphan_goldens do
    case Fusebox.Zfs.gc_goldens() do
      {:ok, %{destroyed: destroyed}} -> destroyed
      {:error, _} -> []
    end
  rescue
    e ->
      Logger.warning("cleanup_orphan_goldens raised: #{Exception.message(e)}")
      []
  end

  # B-204: reservation-exhaustion early warning. `available` (post-reservation)
  # near 0 is the host-ENOSPC precursor a plain free-space check misses. Emits
  # telemetry every tick (→ OpsCenter) and a structured warning under threshold.
  @pool_available_warn_bytes 10 * 1024 * 1024 * 1024
  defp check_pool_pressure do
    case Fusebox.Zfs.pool_pressure() do
      {:ok, %{pool: pool, available_bytes: avail}} ->
        :telemetry.execute([:fusebox, :zfs, :pool_pressure], %{available_bytes: avail}, %{
          pool: pool
        })

        if avail < @pool_available_warn_bytes do
          Logger.warning("ZFS pool reservation pressure",
            pool: pool,
            available_bytes: avail,
            threshold_bytes: @pool_available_warn_bytes
          )
        end

      :error ->
        :ok
    end
  rescue
    _ -> :ok
  end

  # Reap leaked /tmp/fusebox-env-* loop mounts and their empty
  # mountpoint dirs. Belt-and-suspenders: Fusebox.VM.Instance's env
  # injection should always unmount in its `after` block, but a busy
  # mount or an old release without the fix would leak silently. The
  # accumulated leaks (2,665 on host1, 3,486 on host2 by
  # 2026-05-17) drove os_mon's disksup into multi-second scans that
  # made `bin/fusebox stop` time out, leaving zombie BEAMs holding the
  # epmd name and producing a deadlock for the systemd restart cycle.
  # B-097 #4: a young non-mount fusebox-env-* dir is an env injection IN FLIGHT
  # (between `File.mkdir_p!` and `sudo mount` in Fusebox.VM.Instance) — NOT an
  # orphan. Reaping it is the 2026-06-06 mkdir-vs-mount race ("mount: …: mount
  # point does not exist") that the restart-storm churn triggered. Only sweep a
  # non-mount dir once it is older than this grace window; genuine leaked *mounts*
  # are always reaped immediately (a mount is never an in-flight injection).
  @env_mount_stale_after_ms :timer.minutes(5)

  defp cleanup_orphan_env_mounts do
    tmp_dir = System.tmp_dir!()

    candidates =
      case File.ls(tmp_dir) do
        {:ok, entries} ->
          entries
          |> Enum.filter(&String.starts_with?(&1, "fusebox-env-"))
          |> Enum.map(&Path.join(tmp_dir, &1))

        _ ->
          []
      end

    mounts = active_mount_points()
    now_ms = System.os_time(:millisecond)

    reaped =
      for path <- candidates, reduce: [] do
        acc ->
          cond do
            not File.dir?(path) ->
              acc

            MapSet.member?(mounts, path) ->
              # A genuinely leaked loop mount — detach (lazy fallback) then remove.
              _ = sudo_safe("umount", [path])
              _ = sudo_safe("umount-lazy", [path])

              case File.rm_rf(path) do
                {:ok, _} -> [path | acc]
                _ -> acc
              end

            stale_dir?(path, now_ms) ->
              # An old, never-mounted leftover (an empty dir a completed injection
              # failed to rm). Safe to remove — too old to be in flight.
              case File.rm_rf(path) do
                {:ok, _} -> [path | acc]
                _ -> acc
              end

            true ->
              # Young, non-mount dir = an env injection in flight. Leave it.
              acc
          end
      end

    if reaped != [] do
      Logger.warning(
        "Cleanup: reaped #{length(reaped)} orphan /tmp/fusebox-env-* mount(s). " <>
          "If this is non-zero on every cleanup tick, the env-injection " <>
          "umount path is leaking — see Fusebox.VM.Instance.ensure_unmounted/1."
      )
    end

    reaped
  end

  defp sudo_safe(verb, args) do
    case Fusebox.Priv.cmd(verb, args) do
      {_, 0} -> :ok
      _ -> :error
    end
  rescue
    _ -> :error
  end

  # True if `path`'s mtime is older than the env-mount grace window. Conservative:
  # if we can't stat it, treat it as NOT stale (don't reap something in flight).
  defp stale_dir?(path, now_ms) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} when is_integer(mtime) ->
        now_ms - mtime * 1000 > @env_mount_stale_after_ms

      _ ->
        false
    end
  end

  # The set of currently-mounted paths, read once from /proc/mounts. Paths in
  # /proc/mounts have no spaces here (our mount points never do), so a plain
  # field split is sufficient.
  defp active_mount_points do
    case File.read("/proc/mounts") do
      {:ok, content} ->
        content
        |> String.split("\n", trim: true)
        |> Enum.map(fn line -> line |> String.split(" ", parts: 3) |> Enum.at(1) end)
        |> Enum.reject(&is_nil/1)
        |> MapSet.new()

      _ ->
        MapSet.new()
    end
  end

  @doc """
  Stop stale VMs where multiple versions of the same project are running.

  Groups running VMs by project slug (derived from the VM name by stripping
  the version suffix), then stops all but the newest version for each project.

  VM names follow the pattern `{slug}-v{version}` where version is a
  timestamp like `20260420131822`. The newest VM (highest version) is kept.

  Can also be called standalone for on-demand cleanup:

      Fusebox.Cleanup.reap_stale_vms()

  """
  @spec reap_stale_vms() :: [String.t()]
  def reap_stale_vms do
    case Fusebox.VM.list() do
      {:ok, vms} ->
        vms
        |> Enum.filter(&vm_alive?(&1))
        |> group_vms_by_project()
        |> Enum.flat_map(fn {project, project_vms} ->
          if length(project_vms) > 1 do
            stop_stale_versions(project, project_vms)
          else
            []
          end
        end)

      _ ->
        []
    end
  end

  defp vm_alive?(%{state: state}) when state in [:running, :app_ready, :booting], do: true
  defp vm_alive?(_), do: false

  # Group VMs by project slug (strip the version suffix from the name).
  # e.g. "my-app-v20260420131822" -> "my-app"
  defp group_vms_by_project(vms) do
    Enum.group_by(vms, fn %{name: name} ->
      name
      |> String.replace(~r/-v[\d][\d.-]*$/, "")
      |> String.replace(~r/-current$/, "")
      |> String.replace(~r/-[0-9a-f]{12}$/, "")
    end)
  end

  # VMs older than this grace period are considered orphans and will be
  # stopped when duplicates exist. A normal phased swap completes in 2–5
  # minutes; 15 minutes is generous enough to never catch a healthy swap.
  @orphan_grace_period_ms :timer.minutes(15)

  # Given multiple VMs for the same project, decide which (if any) to stop.
  #
  # With `stop_existing: false` (phased swap), the old VM stays alive until
  # `:swap_reap_old`. If the swap is abandoned (B-013 intent-first
  # precedence), the half-started new VM becomes an orphan — neither the
  # old VM nor the abandoned new VM get reaped. The reaper uses
  # `created_at` (set once in VM init, persisted in recovery.json) to
  # identify the newest VM and safely stops any older duplicate past the
  # grace period.
  defp stop_stale_versions(project, vms) do
    project
    |> reap_targets(vms, System.os_time(:millisecond))
    |> Enum.flat_map(fn {vm, kind} ->
      age_min = div(System.os_time(:millisecond) - (vm.created_at || 0), 60_000)

      Logger.info(
        "Stale VM reaper: stopping #{kind} VM #{vm.name} " <>
          "(age=#{age_min}min, grace=#{div(@orphan_grace_period_ms, 60_000)}min)"
      )

      case Fusebox.VM.stop(vm.name) do
        :ok ->
          [vm.name]

        {:error, reason} ->
          Logger.warning("Stale VM reaper: failed to stop #{vm.name}: #{inspect(reason)}")

          []
      end
    end)
  end

  @doc """
  Pure reap decision: given a project's running VMs and `now`, return the
  `[{vm, kind}]` that should be stopped. Public + side-effect-free so the
  policy is unit-tested directly (see `test/fusebox/cleanup_test.exs`).
  """
  @spec reap_targets(String.t(), [map()], integer()) :: [{map(), String.t()}]
  def reap_targets(_project, vms, _now) when length(vms) <= 1, do: []

  def reap_targets(project, vms, now) do
    # created_at may be nil for VMs adopted before this fix landed.
    # Fall back to started_at (also imperfect, but better than crash).
    with_created_at =
      Enum.map(vms, fn vm ->
        if is_nil(vm.created_at) do
          %{vm | created_at: vm.started_at || 0}
        else
          vm
        end
      end)

    # Sort by created_at descending — newest first.
    sorted = Enum.sort_by(with_created_at, & &1.created_at, :desc)
    [newest | older] = sorted

    past_grace? = fn vm -> now - (vm.created_at || 0) > @orphan_grace_period_ms end

    # A phased swap is only ever new-beside-old — TWO VMs of one placement. So:
    #
    #   * the IMMEDIATE previous version (`older`'s newest) is the one a live
    #     swap keeps serving until the replacement is healthy. It stays under the
    #     B-325 hold: don't reap it until `newest` is ESTABLISHED (`:app_ready`,
    #     or itself outlived the grace window). On 2026-06-21 reaping it too
    #     eagerly stopped a 91-min serving VM while its ~2-min-old replacement
    #     was still health-gating → the host briefly had zero serving VMs.
    #
    #   * anything 2+ versions behind `newest` (`deep`) CANNOT be part of the
    #     current swap — it's a leaked / abandoned-swap orphan. Reap it past
    #     grace UNCONDITIONALLY. Without this, a rapid multi-hop retarget (the
    #     fleet pushed one project's main 3x in ~15 min on 2026-07-08) or a
    #     `newest` that never reaches `:app_ready` (the http-less
    #     ingest/build/parse roles) keeps `newest_established?` false forever, so
    #     the old guard held EVERY older duplicate → 8 orphan VMs + fc-bridge IP
    #     collisions piled up on one host before a hand cleanup. Capping the live
    #     set at newest + immediate-previous stops the pileup while preserving
    #     the swap-safety hold.
    {immediate_prev, deep} =
      case older do
        [] -> {[], []}
        [prev | rest] -> {[prev], rest}
      end

    deep_orphans = Enum.filter(deep, past_grace?)

    prev_orphans =
      cond do
        immediate_prev == [] ->
          []

        newest_established?(newest, now) ->
          Enum.filter(immediate_prev, past_grace?)

        true ->
          if Enum.any?(immediate_prev, past_grace?) do
            Logger.info(
              "Stale VM reaper: project #{project} holding previous-version VM " <>
                "#{hd(immediate_prev).name} — newest #{newest.name} not yet established " <>
                "(state=#{inspect(newest.state)}); a swap may be in progress (B-325)."
            )
          end

          []
      end

    Enum.map(deep_orphans, &{&1, "deep-orphan (2+ versions behind)"}) ++
      Enum.map(prev_orphans, &{&1, "previous-version"})
  end

  # B-325: the newest sibling is "established" (and thus safe to reap older
  # duplicates behind) when its app is confirmed healthy — fusebox's in-VM
  # readiness state `:app_ready`, set when the app inside the VM passes its
  # health gate / signals readiness — OR when it has itself outlived the orphan
  # grace window. The age fallback bounds the wait so non-HTTP roles (ingest /
  # build VMs that never reach `:app_ready`) still get their stale duplicate
  # reaped once the swap window has clearly passed, rather than leaking orphans
  # forever (which would re-open the B-204/B-336 golden/zvol reservation leak).
  defp newest_established?(%{state: :app_ready}, _now), do: true

  defp newest_established?(%{created_at: created_at}, now) do
    now - (created_at || 0) > @orphan_grace_period_ms
  end

  defp newest_established?(_vm, _now), do: false

  # B-455: GC derived boot images.
  #
  # These are the per-hash local derivations of `(tarball, prebaked base)` that
  # `Fusebox.Image.assemble_from_tarball/*` writes as `<slug>_<sha256>.ext4`. The
  # manifest (§1.3, B-120 amendment) deliberately does NOT track them as artifacts
  # — they are a rebuildable cache — but nothing else swept them either, so they
  # grew one-per-deploy-per-project forever: 836 images / 202 GiB real on host4
  # by 2026-08-10, on a pool that also holds PostgreSQL's WAL (the B-767 ENOSPC
  # class). This ran every 5 minutes the whole time and removed nothing.
  #
  # WHY IT WAS INERT: `group_by_project/1` derived its key by stripping a trailing
  # `_v1.2.3.ext4` / `_<timestamp>.ext4` — naming that predates B-120's
  # content-addressed `<slug>_<sha256>.ext4`. Both regexes require a DIGIT where a
  # sha256 puts hex letters, so neither ever matched, the key stayed the full
  # filename, every group had exactly one member, and `Enum.drop(keep)` dropped
  # nothing. Parse the real shape instead of pattern-matching a dead convention.
  #
  # THREE INDEPENDENT GUARDS, all of which must agree before a file is removed:
  #
  #   1. Not backing a RUNNING VM. Load-bearing, not decorative: on the non-ZFS
  #      hosts (host6/7) a VM boots directly from this flat file, and a VM that
  #      has run for weeks sits far outside any keep-N/age window. Derived from
  #      kernel truth (§1.4) via the short hash embedded in the VM name, never
  #      from the registry.
  #   2. Older than @image_min_age_s — protects a derivation in flight for a swap
  #      that has not started its VM yet.
  #   3. Outside the keep-N newest for its slug — warm rollback material, mirroring
  #      `gc_goldens`' keep_recent policy.
  #
  # Files with no parseable `_<sha256>` (`runtime-base.ext4`, `<slug>-prebaked.ext4`,
  # `vmlinux`) are never candidates: they are bases, not derivations.
  @image_min_age_s 24 * 60 * 60

  # Public only so the test suite can drive the REAL sweep against a temp dir with
  # an injected running-set. The previous test for this function tested a
  # reimplementation of its grouping (`group_vms_for_test`), which is precisely how
  # a sweep that removed nothing for two months went unnoticed.
  @doc false
  @spec cleanup_old_images(String.t(), non_neg_integer(), MapSet.t() | nil) :: [String.t()]
  def cleanup_old_images(image_dir, keep, running \\ nil) do
    case File.ls(image_dir) do
      {:ok, files} ->
        running = running || running_short_hashes()
        now = System.os_time(:second)

        files
        |> Enum.filter(&String.ends_with?(&1, ".ext4"))
        |> Enum.reject(&String.ends_with?(&1, "-current.ext4"))
        |> Enum.reject(&String.ends_with?(&1, "-prebaked.ext4"))
        |> Enum.flat_map(&parse_derived_image(&1, image_dir))
        |> Enum.group_by(& &1.slug)
        |> Enum.flat_map(fn {_slug, images} ->
          images
          |> Enum.sort_by(& &1.mtime, :desc)
          |> Enum.drop(keep)
          |> Enum.filter(fn img ->
            now - img.mtime > @image_min_age_s and
              not MapSet.member?(running, short_hash(img.hash))
          end)
          |> Enum.flat_map(fn img ->
            Logger.info("Removing old derived image", path: img.path, slug: img.slug)

            case File.rm_rf(img.path) do
              {:ok, _} -> [img.name]
              _ -> []
            end
          end)
        end)

      {:error, _} ->
        []
    end
  rescue
    e ->
      Logger.warning("cleanup_old_images raised: #{Exception.message(e)}")
      []
  end

  # `<slug>_<64 hex>.ext4` → a candidate. Anything else → not a derived image.
  defp parse_derived_image(name, image_dir) do
    case Regex.run(~r/^(.+)_([0-9a-f]{64})\.ext4$/, name) do
      [_, slug, hash] ->
        path = Path.join(image_dir, name)

        case File.stat(path, time: :posix) do
          {:ok, %{mtime: mtime}} when is_integer(mtime) ->
            [%{name: name, path: path, slug: slug, hash: hash, mtime: mtime}]

          # Cannot stat → cannot age-check → not a candidate.
          _ ->
            []
        end

      _ ->
        []
    end
  end

  defp short_hash(hash), do: String.slice(hash, 0, 12)

  # The short hashes of every RUNNING VM, from `/proc` (§1.4) rather than the
  # registry. A VM is named `<slug-with-dashes>-<short12>` (`my-app-eff8a4c2c9fc`);
  # pinned VMs carry no hash (`chat-service`) and simply contribute nothing. On any
  # failure this returns an EMPTY set, which would make the sweep less protective —
  # so `scan/0` raising is caught by the caller's rescue and the whole tick yields
  # rather than sweeping with a blind guard.
  defp running_short_hashes do
    Fusebox.KernelTruth.scan()
    |> Enum.flat_map(fn %{name: name} ->
      case name |> String.split("-") |> List.last() do
        <<segment::binary-size(12)>> = candidate ->
          if String.match?(segment, ~r/^[0-9a-f]{12}$/), do: [candidate], else: []

        _ ->
          []
      end
    end)
    |> MapSet.new()
  end

  # B-455: GC the build-upload landing zone.
  #
  # `DeployOrchestrator.fetch_and_distribute/2` lands `<slug>_<timestamp>.tar.gz`
  # here on every build, distributes it, and never reads it again — the durable
  # copy is the content-addressed `artifacts/<slug>/<sha256>.tar.gz` that
  # ArtifactGc already manages. These are therefore pure duplicates, and they had
  # no GC of any kind: 1,024 tarballs / 103 GiB on host4 (582 for my_app
  # alone) going back to 2026-06-25.
  #
  # Age is the primary bound (a tarball is in flight for seconds, so a week is
  # enormously generous); keep-N is a second, independent floor so a project that
  # simply has not deployed in a week never loses its whole landing zone.
  # B-649: assembly staging files orphaned by a crash, an OOM kill, or a fusebox
  # restart mid-bake.
  #
  # `Image.inject` writes `<slug>_<hash>.ext4.staging.<n>`, mounts it via a loop
  # device, and renames it into place only on full success. B-649 fixed the
  # in-process leak (a RAISE escaped the teardown, so the reconciler orphaned one
  # staging+mount+loop triple every ~25-30 s retry — 863 leaked loops on host6
  # pinning ~137 GB that could not be reclaimed because a loop device holds the
  # inode open). Nothing inside the process runs when the BEAM is killed outright,
  # so this is the periodic backstop.
  #
  # These were invisible to every other sweep: `…​.ext4.staging.<n>` does not end
  # in `.ext4`, so B-455's derived-image GC skips it. host5 still held 11
  # orphans dating to 2026-06-25 when this was written.
  #
  # NOT swept here: the loop devices themselves. `mount -o loop` auto-detaches on
  # umount, the raise-path fix restores that, and zero leaked loops were observed
  # fleet-wide afterwards — so a `losetup -d` grant would widen sudo for a
  # condition that no longer occurs. If deleted-backed loops ever reappear,
  # THAT is the signal the in-process teardown regressed, and it wants a fix at
  # the source rather than a reaper here.
  @staging_min_age_s 6 * 60 * 60

  @doc false
  @spec cleanup_orphan_staging(String.t()) :: [String.t()]
  def cleanup_orphan_staging(image_dir) do
    now = System.os_time(:second)

    case File.ls(image_dir) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&(&1 =~ ~r/\.staging\.\d+$/))
        |> Enum.flat_map(fn name ->
          path = Path.join(image_dir, name)

          case File.stat(path, time: :posix) do
            {:ok, %{mtime: mtime}} when is_integer(mtime) and now - mtime > @staging_min_age_s ->
              Logger.warning("Cleanup: removing orphaned assembly staging file (B-649)",
                path: path,
                age_h: Float.round((now - mtime) / 3600, 1)
              )

              case File.rm_rf(path) do
                {:ok, _} -> [name]
                _ -> []
              end

            _ ->
              []
          end
        end)

      {:error, _} ->
        []
    end
  rescue
    e ->
      Logger.warning("cleanup_orphan_staging raised: #{Exception.message(e)}")
      []
  end

  @doc false
  @spec cleanup_old_releases(String.t(), non_neg_integer()) :: [String.t()]
  def cleanup_old_releases(release_dir, keep) do
    case File.ls(release_dir) do
      {:ok, slugs} ->
        now = System.os_time(:second)
        Enum.flat_map(slugs, &sweep_release_slug(Path.join(release_dir, &1), keep, now))

      {:error, _} ->
        []
    end
  rescue
    e ->
      Logger.warning("cleanup_old_releases raised: #{Exception.message(e)}")
      []
  end

  defp sweep_release_slug(slug_dir, keep, now) do
    with true <- File.dir?(slug_dir),
         {:ok, entries} <- File.ls(slug_dir) do
      entries
      |> Enum.filter(&String.ends_with?(&1, ".tar.gz"))
      |> Enum.flat_map(fn name ->
        path = Path.join(slug_dir, name)

        case File.stat(path, time: :posix) do
          {:ok, %{mtime: mtime}} when is_integer(mtime) ->
            [%{name: name, path: path, mtime: mtime}]

          _ ->
            []
        end
      end)
      |> Enum.sort_by(& &1.mtime, :desc)
      |> Enum.drop(keep)
      |> Enum.filter(&(now - &1.mtime > @release_min_age_s))
      |> Enum.flat_map(fn tarball ->
        Logger.info("Removing stale release tarball", path: tarball.path)

        case File.rm_rf(tarball.path) do
          {:ok, _} -> [tarball.name]
          _ -> []
        end
      end)
    else
      _ -> []
    end
  end

  defp cleanup_dead_instances(instance_dir) do
    case File.ls(instance_dir) do
      {:ok, dirs} ->
        # Find instance dirs with no running VM
        dirs
        |> Enum.filter(fn dir ->
          instance_path = Path.join(instance_dir, dir)
          File.dir?(instance_path) && !vm_running?(dir)
        end)
        |> Enum.filter(fn dir ->
          # Only clean up instances older than 1 hour
          instance_path = Path.join(instance_dir, dir)

          case File.stat(instance_path) do
            {:ok, %{mtime: mtime}} ->
              mtime_unix = :calendar.datetime_to_gregorian_seconds(mtime)
              now_unix = :calendar.datetime_to_gregorian_seconds(:calendar.local_time())
              now_unix - mtime_unix > 3600

            _ ->
              false
          end
        end)
        |> Enum.map(fn dir ->
          path = Path.join(instance_dir, dir)
          Logger.info("Removing dead instance", path: path)
          File.rm_rf(path)
          dir
        end)

      {:error, _} ->
        []
    end
  end

  # B-1058: kernel truth (§1.4), not the process registry. This answer decides
  # whether a `zfs destroy` is aimed at a VM's rootfs, so it must come from the
  # lowest source available — the same one `DefaultAdapter.vm_running?/1` uses.
  # `Instance.lookup/1` answers a different question ("is an Instance process
  # tracking this name?") that reads the same at a glance and is not the same
  # fact: on 2026-08-11 it said "not running" about six live VMs for a day.
  defp vm_running?(name), do: Fusebox.KernelTruth.running?(name)

  # Remove orphan cluster TAP devices left behind by VMs whose lifecycle
  # state was lost (e.g. fusebox restart adopted a running VM without
  # propagating cluster_tap from recovery.json — fixed in vm.ex, but this
  # is the defense-in-depth backstop). The naming convention is
  # `c-<short-slug>-<random>`; we leave any TAP whose first-segment slug
  # corresponds to a live VM alone, and delete the rest.
  #
  # Bridge enumeration is done by reading `/sys/class/net/*/master` rather
  # than calling `ip link show master <bridge>` per-bridge, because we
  # don't know the bridge names up front and the kernel exposes the
  # parent bridge for every netdev via sysfs.
  defp cleanup_orphan_cluster_taps do
    case Fusebox.VM.list() do
      {:ok, vms} ->
        alive = Enum.filter(vms, &vm_alive?(&1))

        live_taps =
          alive
          |> Enum.map(&Map.get(&1, :cluster_tap))
          |> Enum.reject(&is_nil/1)
          |> MapSet.new()

        # Defensive: if there are live VMs with a cluster_bridge configured
        # but NONE of them report a cluster_tap, the upstream map shape is
        # broken (we'd sweep up every c-* tap and kill every cluster).
        # Bail out loudly instead — the next tick can retry once the bug is
        # fixed. This is what bit us on 2026-05-12 when an earlier version
        # of this function shipped before `get_state` exposed cluster_tap.
        expected = Enum.count(alive, &Map.get(&1, :cluster_bridge))

        if expected > 0 and MapSet.size(live_taps) == 0 do
          Logger.warning(
            "cleanup_orphan_cluster_taps: #{expected} live VMs have a cluster_bridge but " <>
              "0 report a cluster_tap. Refusing to sweep — would delete live taps. " <>
              "Likely a get_state shape regression."
          )

          []
        else
          all_cluster_taps()
          |> Enum.reject(&MapSet.member?(live_taps, &1))
          |> Enum.flat_map(fn tap ->
            Logger.info("Removing orphan cluster tap", tap: tap)

            case Fusebox.Priv.cmd("tap-del", [tap]) do
              {_, 0} ->
                [tap]

              {output, code} ->
                Logger.warning("Failed to delete orphan tap",
                  tap: tap,
                  code: code,
                  output: String.trim(output)
                )

                []
            end
          end)
        end

      _ ->
        []
    end
  end

  # Enumerate every netdev whose name matches `c-*` (Fusebox's cluster
  # tap naming convention). We don't filter by bridge here — any orphan
  # c-* netdev attached to a bridge we manage is fair game. If a future
  # workload uses the same naming convention this filter would be too
  # broad; that's not the case today.
  defp all_cluster_taps do
    case File.ls("/sys/class/net") do
      {:ok, names} -> Enum.filter(names, &String.starts_with?(&1, "c-"))
      _ -> []
    end
  end
end
