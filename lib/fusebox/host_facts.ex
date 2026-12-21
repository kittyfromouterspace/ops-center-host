defmodule Fusebox.HostFacts do
  @moduledoc """
  Host-level storage facts for the bare-metal host (B-434).

  `Fusebox.HostMetrics` (B-170) rides the fast liveness heartbeat with the
  aggregate host cpu/mem/disk %. That single rootfs % hides the failures that
  actually bite the platform: a meili *dataset* at 98 % while the pool shows
  82 %, or 215 GB locked in stale ZFS transport snapshots (the 2026-06-29
  sweep — both invisible to the heartbeat, only found by SSH).

  This module collects the deeper storage picture on a slower cadence, emitted
  by `Fusebox.HostFactsPump` over a SEPARATE message (not the liveness
  heartbeat — a host-facts collection fault must never perturb the
  control-plane liveness signal, and the payload is heavier/slower-changing):

    * `pools`    — every zpool: size / alloc / free / capacity % / health.
    * `datasets` — per dataset (each pool root + the meili dataset + the meili
      recv base): used, **available** (the allocatable-after-reservations number
      whose approach to 0 is the B-204 reservation-exhaustion tell), quota,
      refreservation, **usedbysnapshots** (the snapshot-leak tell).
    * `mounts`   — per-mount `df` for the platform-critical mounts (the meili +
      scratch datasets + rootfs), which the pool % cannot show.
    * `meili`    — `Fusebox.Zfs.meili_snapshot_usage/0` (snapshot count +
      usedbysnapshots bytes + newest hwm), the B-279 leak-visibility signal.
      On a SERVING host this describes the live clone, which activation destroys
      and re-creates on every adoption — so it legitimately holds no snapshots.
    * `meili_recv` — (B-833) the same shape for the meili RECV BASE, where
      shipped snapshots land. This is the receive-side record: `newest_hwm` is
      the newest snapshot the host HAS, as opposed to the one it serves. nil on a
      host with no recv base. Without it, serving hosts reported
      `meili: {snapshot_count: 0, newest_hwm: null}` and read as "replication is
      not happening here" while it was running fine into a dataset this feed did
      not mention.
    * `control_plane_edge` — (B-698) does the `ops_center_tls` HAProxy frontend on
      this host's fc-bridge `:443` actually ANSWER? Every VM reaches OpsCenter
      through it via an `/etc/hosts` pin, and unit state alone cannot prove it:
      haproxy can be `active` with the frontend unbound or every backend down.
    * `services` — (B-698) `failed_units` (everything systemd currently considers
      failed) plus `units` (explicit ActiveState for the control-plane units).
      ops_center models projects and replicas but never the HOST services that
      carry them, so host6's haproxy could sit `failed` for a week — cutting
      every VM on that host off the control-plane `:443` hairpin — with nothing
      alerting. This is that missing signal.

  All pure I/O, best-effort: a missing/unreadable source **omits** that section
  rather than reporting a misleading zero. Never raises.

  The parsers (`parse_zpool_list/1`, `parse_zfs_datasets/1`, `parse_df/1`) are
  pure and unit-tested; `collect/0` is the only side-effecting entry point.
  """

  require Logger

  alias Fusebox.Zfs

  # Mounts probed by `df` every tick. A mount that doesn't exist on this host is
  # omitted (best-effort). Overridable via `config :fusebox, __MODULE__,
  # mounts: [...]` so a new sidecar mount can be added without a code change.
  @default_mounts ["/", "/var/lib/meilisearch", "/mnt/scratch"]

  # B-698 box 3: the control-plane hairpin probe. Short budget — this runs on the
  # 60s host-facts tick and must never delay it. The hostname comes from
  # Fusebox.Net.ops_center_domain/0 (`config :fusebox, :ops_center_domain`),
  # overridable per-module via `edge_host:` for tests/special fleets.
  @edge_timeout_ms 4_000

  @doc """
  Collect the host storage facts as a JSON-ready map. Each section is
  independently best-effort: a failure in one omits that key, never the whole
  payload, and never raises.
  """
  @spec collect() :: %{optional(atom()) => term()}
  def collect(opts \\ []) do
    pools = pools()

    %{}
    |> maybe_put(:pools, pools)
    |> maybe_put(:datasets, datasets(pools))
    |> maybe_put(:mounts, mounts())
    |> maybe_put(:meili, meili())
    |> maybe_put(:volumes, volumes())
    |> maybe_put(:meili_recv, meili_recv())
    |> maybe_put(:services, services(opts))
    |> maybe_put(:pgbouncer, pgbouncer())
    |> maybe_put(:control_plane_edge, control_plane_edge())
    |> maybe_put(:updates, updates())
  rescue
    e ->
      Logger.warning("HostFacts.collect crashed: #{inspect(e)}")
      %{}
  catch
    kind, reason ->
      Logger.warning("HostFacts.collect threw: #{kind} #{inspect(reason)}")
      %{}
  end

  # ── pending updates / reboot required (B-1063) ───────────────────────────
  #
  # `unattended-upgrades` INSTALLS packages; nothing on this fleet ever reboots
  # a host, so activated fixes and installed fixes drift apart silently and
  # without bound. On 2026-09-03 host4 had been running 7.0.0-22 for 83 days
  # with 7.0.0-30 sitting on disk, and it died of a kernel Oops in the swap
  # cgroup teardown path (`lookup_swap_cgroup_id`, then `BUG: scheduling while
  # atomic`) that left mm locks held — an unbounded D-state pile-up, load 351 at
  # 12% CPU, sshd unable to complete a session. The reset that recovered it was
  # also, incidentally, the kernel upgrade. At that moment EVERY other host was
  # behind too: host5 and host6 on the identical -22, host7 on -28,
  # host3 on -15, two of them at 100% swap occupancy — the exact condition
  # that exercises the faulting path.
  #
  # So this is not hygiene reporting. "Running kernel != installed kernel" is a
  # live-hazard signal on a fleet that reboots only when something breaks, and
  # nothing was measuring it.
  #
  # Two independent facts, because they answer different questions:
  #   * `reboot_required` — the distro's own marker (/var/run/reboot-required),
  #     set by any package that needs a restart to take effect. Broad.
  #   * `kernel_running` vs `kernel_installed` — specific, and the one that
  #     matters most: it is what was actually wrong here, and it is true even
  #     when the marker file has been cleaned up or never written.
  #
  # Cheap and privilege-free: two file reads and a directory listing. No
  # `apt`/`dpkg` invocation — those take seconds, can block on the dpkg lock
  # while unattended-upgrades holds it, and would put a package-manager call in
  # the hot path of a 60-second pump.
  @spec updates() :: map() | nil
  defp updates do
    running = kernel_running()
    installed = kernel_installed()
    scan = package_scan()

    %{
      reboot_required: File.exists?("/var/run/reboot-required"),
      reboot_required_pkgs: reboot_required_pkgs(),
      kernel_running: running,
      kernel_installed: installed,
      # Decided HERE, next to the evidence, rather than by string-comparing two
      # version strings in a monitoring rule five repos away. nil when either
      # side is unknown — "I could not tell" must not read as "up to date".
      kernel_stale:
        if(is_binary(running) and is_binary(installed), do: running != installed, else: nil)
    }
    |> Map.merge(scan)
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  # ── the out-of-band package scan (B-1071) ──────────────────────────────────
  #
  # Everything above is a file read, on purpose (see the block comment). The
  # questions this section answers — how many packages are upgradable, which
  # services are running superseded libraries, whether a newer Postgres major
  # exists — all require apt/dpkg, which takes seconds and can block on the
  # dpkg lock while unattended-upgrades holds it. Putting that in a 60s pump
  # would trade a liveness signal for a package-manager call.
  #
  # So `fleet-package-scan` (roles/common) asks them hourly and leaves the answer
  # in a small JSON file, and this reads it. Cost is one `File.read` of a few
  # hundred bytes.
  #
  # `package_scan_age_s` is part of the contract, not decoration: a scanner that
  # died three weeks ago still leaves a perfectly parseable file full of numbers
  # that were true then. Consumers MUST check the age before believing the rest —
  # this is the same failure `payload_stale` exists for on the scraper side.
  @package_status_path "/var/lib/fusebox/package-status.json"

  defp package_scan do
    with {:ok, body} <- File.read(@package_status_path),
         {:ok, %{} = m} <- Jason.decode(body) do
      %{
        package_scan_generated_at: m["generated_at"],
        package_scan_age_s: scan_age_s(m["generated_at"]),
        upgradable_count: m["upgradable_count"],
        upgradable_security_count: m["upgradable_security_count"],
        upgradable_sample: m["upgradable_sample"] || [],
        # `needrestart_available` distinguishes "nothing needs restarting" from
        # "we cannot tell": absent needrestart yields an empty list either way,
        # and only one of those is good news. The four bare-metal hosts had no
        # needrestart at all until B-1071 while host3 (cloud image) did.
        needrestart_available: m["needrestart_available"],
        services_need_restart: m["services_need_restart"] || [],
        config_review_pending: m["config_review_pending"] || [],
        major_available: m["major_available"] || %{}
      }
    else
      _ -> %{package_scan_generated_at: nil, package_scan_age_s: nil}
    end
  rescue
    _ -> %{package_scan_generated_at: nil, package_scan_age_s: nil}
  end

  defp scan_age_s(nil), do: nil

  defp scan_age_s(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.diff(DateTime.utc_now(), dt, :second)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp scan_age_s(_), do: nil

  defp kernel_running do
    case System.cmd("uname", ["-r"], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # Newest vmlinuz in /boot by VERSION order, not mtime: a reinstall of an older
  # kernel package would otherwise look like an upgrade.
  defp kernel_installed do
    case Path.wildcard("/boot/vmlinuz-*") do
      [] ->
        nil

      paths ->
        paths
        |> Enum.map(&(&1 |> Path.basename() |> String.replace_prefix("vmlinuz-", "")))
        |> Enum.max_by(&version_key/1, fn -> nil end)
    end
  rescue
    _ -> nil
  end

  @doc """
  Sort key for a kernel release string, newest-last.

  `7.0.0-30-generic` must sort ABOVE `7.0.0-9-generic`, which plain string
  comparison gets wrong ("30" < "9"). Splits into integer runs and compares
  those numerically. Pure; public for testing.
  """
  @spec version_key(String.t()) :: [integer()]
  def version_key(release) when is_binary(release) do
    release
    |> String.split(~r/[^0-9]+/, trim: true)
    |> Enum.map(&String.to_integer/1)
  end

  defp reboot_required_pkgs do
    case File.read("/var/run/reboot-required.pkgs") do
      {:ok, body} -> body |> String.split("\n", trim: true) |> Enum.uniq() |> Enum.sort()
      _ -> []
    end
  rescue
    _ -> []
  end

  # ── pgbouncer client slots (B-1004) ──────────────────────────────────────
  #
  # PgBouncer's `max_client_conn` is a hard wall, not a gradient: past it every
  # new client gets `FATAL: no more connections allowed`, live replicas cannot
  # obtain a connection, and the app's /health blocks until HAProxy times it out.
  # host4 hit 1000/1000 on 2026-08-08 and 503'd myapp.com; host7 sat at
  # 964/1000 completely unnoticed, because nothing reported this number.
  #
  # THE DIAGNOSTIC MUST NOT CONNECT TO PGBOUNCER. That is the whole point: at
  # the ceiling you cannot open a connection, so `SHOW POOLS` — the obvious
  # approach — goes blind exactly when it matters. It was useless during the
  # incident. Counting sockets from the outside always works.
  #
  # `ss -tn state established '( sport = :6432 )'` needs no privilege (verified
  # as the fusebox user). The LIMIT does: pgbouncer.ini is 0640
  # postgres:postgres. Rather than grant a read of a sensitive file — a new sudo
  # rule, and one that trips Falco's credential-access rule besides — Ansible
  # publishes it to /etc/fusebox/pgbouncer-limits.env from the SAME variable
  # that renders the ini, so the reported ceiling cannot drift from the enforced
  # one (the B-1049 lesson: derive, never mirror).
  #
  # Absent pooler → nil, and the section is omitted; a host with no pgbouncer
  # (host3) must not look like a host at 0%.
  @pgbouncer_port 6432
  @pgbouncer_limits_file "/etc/fusebox/pgbouncer-limits.env"

  @doc false
  @spec pgbouncer() :: map() | nil
  def pgbouncer do
    case pgbouncer_client_count() do
      nil ->
        nil

      clients ->
        max = pgbouncer_max_client_conn()

        %{
          port: @pgbouncer_port,
          clients: clients,
          max_client_conn: max,
          # nil rather than a guessed denominator — an unknown limit must read as
          # unknown, not as headroom.
          client_pct: if(is_integer(max) and max > 0, do: round(clients * 100 / max))
        }
    end
  end

  defp pgbouncer_client_count do
    case System.cmd(
           "ss",
           ["-tn", "state", "established", "( sport = :#{@pgbouncer_port} )"],
           stderr_to_stdout: true
         ) do
      {out, 0} ->
        # First line is the header; count the rest.
        out |> String.split("\n", trim: true) |> length() |> Kernel.-(1) |> max(0)

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp pgbouncer_max_client_conn do
    with {:ok, body} <- File.read(@pgbouncer_limits_file),
         [_, value] <- Regex.run(~r/^MAX_CLIENT_CONN=(\d+)/m, body),
         {n, _} <- Integer.parse(value) do
      n
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # ── volumes (B-872) ──────────────────────────────────────────────────────
  # ext4 health of the sidecar zvols, read from the SUPERBLOCK via `dumpe2fs -h`.
  #
  # Why the superblock and not `/sys/fs/ext4/<dev>/errors_count`: sysfs only
  # exists while the filesystem is MOUNTED, and it is mounted inside the guest,
  # not on the host. Reading the superblock needs neither — it works whether or
  # not the owning VM is running, from the host that already runs this tick.
  #
  # Why this exists: on 2026-08-01 the my_app ingest scratch accumulated 621
  # ext4 errors, then a further 5012 after a deploy, with nothing anywhere
  # raising a signal. A corrupt scratch is not loud — it makes rsync abort
  # mid-directory, which reads as a successful partial sync. `Filesystem state`
  # flips to "clean with errors" and `FS Error count` becomes non-zero the moment
  # the kernel records one, so this is the cheapest honest health signal there is.
  #
  # Best-effort per volume: a non-ext4 or unreadable device is skipped, never
  # raised. `dumpe2fs -h` is a single superblock read (no scan), so this is
  # cheap enough for the 60s tick even with a dozen volumes.

  @spec volumes() :: [map()]
  defp volumes do
    zvol_paths()
    |> Enum.flat_map(&volume_fact/1)
  end

  defp zvol_paths do
    Path.wildcard("/dev/zvol/*/*") ++ Path.wildcard("/dev/zvol/*/*/*")
  rescue
    _ -> []
  end

  defp volume_fact(path) do
    case System.cmd("dumpe2fs", ["-h", path], stderr_to_stdout: true) do
      {out, 0} ->
        case parse_dumpe2fs(out) do
          nil -> []
          fact -> [Map.put(fact, :device, path)]
        end

      _ ->
        # Not ext4, or unreadable — nothing to report, not an error.
        []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  Parse `dumpe2fs -h` output into `%{state, error_count, healthy?}`.

  `FS Error count` is ABSENT when zero — ext4 only writes it once it has
  recorded an error — so a missing field means 0, not unknown. `Filesystem
  state` reads "clean", "clean with errors", or "not clean". Anything other than
  a bare "clean" with a zero count is unhealthy. Pure.
  """
  @spec parse_dumpe2fs(String.t()) :: map() | nil
  def parse_dumpe2fs(output) when is_binary(output) do
    fields =
      output
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        case String.split(line, ":", parts: 2) do
          [k, v] -> [{k |> String.trim() |> String.downcase(), String.trim(v)}]
          _ -> []
        end
      end)
      |> Map.new()

    case Map.get(fields, "filesystem state") do
      nil ->
        nil

      state ->
        count =
          case Integer.parse(Map.get(fields, "fs error count", "0")) do
            {n, _} -> n
            :error -> 0
          end

        %{
          state: state,
          error_count: count,
          healthy?: state == "clean" and count == 0,
          last_mounted_on: last_mounted_on(fields),
          block_count: int_field(fields, "block count"),
          free_blocks: int_field(fields, "free blocks"),
          block_size: int_field(fields, "block size")
        }
    end
  end

  # ext4 writes the literal string "<not available>" for a filesystem that has
  # never been mounted. Normalised to nil so a never-mounted volume is a distinct
  # state from one mounted at a wrong path, rather than both being "odd strings".
  defp last_mounted_on(fields) do
    case Map.get(fields, "last mounted on") do
      nil -> nil
      "<not available>" -> nil
      "" -> nil
      path -> path
    end
  end

  defp int_field(fields, key) do
    case fields |> Map.get(key, "") |> Integer.parse() do
      {n, _} -> n
      :error -> nil
    end
  end

  # ── pools ────────────────────────────────────────────────────────────────

  @spec pools() :: [map()]
  defp pools do
    case System.cmd("zpool", ["list", "-Hp", "-o", "name,size,alloc,free,capacity,health"],
           stderr_to_stdout: true
         ) do
      {out, 0} -> out |> parse_zpool_list() |> Enum.map(&with_topology/1)
      _ -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  # B-852: pool GEOMETRY, not just capacity.
  #
  # `health` has been collected since B-434 and read by nothing, so a DEGRADED or
  # FAULTED pool is silent. Adding an alert on it is the obvious half; the reason
  # geometry belongs in the same fact is that it decides what that alert MEANS:
  #
  #   * a fault on a mirror is a degraded pool — replace the disk, resilver, no
  #     data is at risk;
  #   * a fault on a single-disk pool is data LOSS — there is no second copy.
  #
  # Same severity word for both would be wrong in one direction or the other, and
  # the difference is not knowable from `health` alone. host5 carries two
  # single-disk data pools (`hot`, `cold`) by deliberate design; host4/6/7 are
  # all mirrors. Nothing recorded that distinction anywhere until now.
  defp with_topology(pool) do
    {vdev_type, redundant, devices} = vdev_shape(pool.name)

    pool
    |> Map.put(:vdev_type, vdev_type)
    |> Map.put(:redundant, redundant)
    |> Map.put(:devices, devices)
    |> Map.put(:rotational, Enum.any?(devices, &rotational?/1))
  end

  defp vdev_shape(name) do
    case System.cmd("zpool", ["list", "-vH", name], stderr_to_stdout: true) do
      {out, 0} -> parse_vdev_shape(out)
      _ -> {nil, nil, []}
    end
  rescue
    _ -> {nil, nil, []}
  catch
    _, _ -> {nil, nil, []}
  end

  @doc """
  From `zpool list -vH <pool>`, the pool's top-level data-vdev shape as
  `{vdev_type, redundant?, leaf_device_names}`.

  `-H` strips indentation, so tree DEPTH is not recoverable — but it does not
  need to be. A child named `mirror-N` / `raidzN-M` / `drNaid...` IS the
  redundancy; children that are bare device names are a stripe of single disks.
  That distinction is the whole question.

  `logs` / `cache` / `spare` / `special` / `dedup` sections are skipped: a
  single-disk L2ARC is not a redundancy problem, and counting it as one would
  make the signal wrong in the safe-looking direction.

  Returns `{nil, nil, []}` shapes as unknown rather than guessing — "I could not
  read the geometry" must not render as "no redundancy".
  """
  @spec parse_vdev_shape(String.t()) :: {String.t() | nil, boolean() | nil, [String.t()]}
  def parse_vdev_shape(output) when is_binary(output) do
    children =
      output
      |> String.split("\n", trim: true)
      # The pool's own summary line has no leading tab; every vdev line does.
      |> Enum.filter(&String.starts_with?(&1, "\t"))
      |> Enum.map(fn line -> line |> String.trim() |> String.split("\t") |> hd() end)
      |> Enum.reject(&(&1 == ""))

    {data, _sections} = take_data_vdevs(children)

    cond do
      data == [] -> {nil, nil, []}
      true -> classify(data)
    end
  end

  # Everything up to the first non-data section header belongs to the data vdevs.
  defp take_data_vdevs(children) do
    Enum.split_while(children, &(&1 not in ~w(logs cache spare special dedup)))
  end

  defp classify(data) do
    redundant_kinds = Enum.filter(data, &redundant_vdev_name?/1)

    if redundant_kinds == [] do
      # A stripe of bare devices: every one of them is a single point of failure
      # for the whole pool.
      {"disk", false, data}
    else
      # Leaves of a redundant vdev also appear in this flat list; keep them as the
      # device inventory and report the vdev kind.
      {hd(redundant_kinds) |> String.replace(~r/-\d+$/, ""), true,
       Enum.reject(data, &redundant_vdev_name?/1)}
    end
  end

  defp redundant_vdev_name?(n),
    do: String.match?(n, ~r/^(mirror|raidz\d?|draid\d?)(-\d+)?$/)

  # by-id name -> resolved block device -> its disk's rotational flag.
  defp rotational?(dev_name) do
    path = Path.join("/dev/disk/by-id", dev_name)

    case System.cmd("lsblk", ["-no", "ROTA", path], stderr_to_stdout: true) do
      {out, 0} -> out |> String.split("\n", trim: true) |> List.first() |> String.trim() == "1"
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @doc """
  Parse `zpool list -Hp -o name,size,alloc,free,capacity,health` (tab-separated,
  exact bytes) into `[%{name, size_bytes, alloc_bytes, free_bytes, cap_pct,
  health}]`. Lines that don't have all six fields (or non-numeric sizes) are
  dropped. Pure.
  """
  @spec parse_zpool_list(String.t()) :: [map()]
  def parse_zpool_list(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(line, "\t", trim: true) do
        [name, size, alloc, free, cap, health] ->
          with {sz, ""} <- Integer.parse(size),
               {al, ""} <- Integer.parse(alloc),
               {fr, ""} <- Integer.parse(free),
               {cp, _} <- Integer.parse(cap) do
            [
              %{
                name: name,
                size_bytes: sz,
                alloc_bytes: al,
                free_bytes: fr,
                cap_pct: cp,
                health: health
              }
            ]
          else
            _ -> []
          end

        _ ->
          []
      end
    end)
  end

  # ── datasets ─────────────────────────────────────────────────────────────

  # The datasets worth per-dataset accounting: each pool's ROOT dataset (the
  # B-204 reservation-exhaustion surface — `available` → 0 while `free` is fine)
  # plus the meili dataset (the 89 %/98 % surface) and, since B-833, the meili
  # RECV BASE — where shipped snapshots land on a serving host, and the tier that
  # actually accumulates `usedbysnapshots` there (60 GB on the builder). It was
  # missing, so the disk a serving host spends on received snapshots was
  # unaccounted for. All are known to exist (pool roots come from `pools`, the
  # meili ones from `Zfs` helpers that return nil when absent), so one `zfs list`
  # over the set exits clean.
  @spec datasets([map()]) :: [map()]
  defp datasets(pools) do
    names =
      (Enum.map(pools, & &1.name) ++ [safe_meili_dataset(), safe_meili_recvbase_dataset()])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case names do
      [] ->
        []

      names ->
        args =
          ["list", "-Hp", "-o", "name,used,available,quota,refreservation,usedbysnapshots"] ++
            names

        case System.cmd("zfs", args, stderr_to_stdout: true) do
          {out, 0} -> parse_zfs_datasets(out)
          # A partial failure (one dataset vanished mid-tick) still prints the
          # good rows to stdout; parse whatever came back.
          {out, _} -> parse_zfs_datasets(out)
        end
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  Parse `zfs list -Hp -o name,used,available,quota,refreservation,usedbysnapshots`
  into `[%{name, used_bytes, available_bytes, quota_bytes, refreservation_bytes,
  usedbysnapshots_bytes}]`. Byte fields that ZFS reports as `none`/`-`/non-numeric
  (e.g. an unset quota or refreservation) become `nil`. Pure.
  """
  @spec parse_zfs_datasets(String.t()) :: [map()]
  def parse_zfs_datasets(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(line, "\t", trim: true) do
        [name, used, avail, quota, refres, ubs] ->
          [
            %{
              name: name,
              used_bytes: to_bytes(used),
              available_bytes: to_bytes(avail),
              quota_bytes: to_bytes(quota),
              refreservation_bytes: to_bytes(refres),
              usedbysnapshots_bytes: to_bytes(ubs)
            }
          ]

        _ ->
          []
      end
    end)
  end

  # ── mounts ───────────────────────────────────────────────────────────────

  @spec mounts() :: [map()]
  defp mounts do
    targets =
      Application.get_env(:fusebox, __MODULE__, []) |> Keyword.get(:mounts, @default_mounts)

    targets
    |> Enum.flat_map(fn target ->
      case System.cmd("df", ["-B1", "--output=target,size,used,avail,pcent", target],
             stderr_to_stdout: true
           ) do
        {out, 0} -> parse_df(out)
        # A missing mount makes df exit non-zero with nothing usable — omit it.
        _ -> []
      end
    end)
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  Parse `df -B1 --output=target,size,used,avail,pcent <path>` (a header line then
  one data row, bytes) into `[%{mount, total_bytes, used_bytes, avail_bytes,
  pct}]`. The header row (non-numeric size) is dropped. Pure.
  """
  @spec parse_df(String.t()) :: [map()]
  def parse_df(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case line |> String.trim() |> String.split(~r/\s+/, trim: true) do
        [mount, size, used, avail, pcent] ->
          with {sz, ""} <- Integer.parse(size),
               {us, ""} <- Integer.parse(used),
               {av, ""} <- Integer.parse(avail),
               {pc, _} <- Integer.parse(String.trim_trailing(pcent, "%")) do
            [%{mount: mount, total_bytes: sz, used_bytes: us, avail_bytes: av, pct: pc}]
          else
            _ -> []
          end

        _ ->
          []
      end
    end)
  end

  # ── meili snapshots (reuse the B-279 signal) ───────────────────────────────

  @spec meili() :: map() | nil
  defp meili do
    Zfs.meili_snapshot_usage()
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  # B-833: the RECEIVE side, which was invisible.
  #
  # `meili/0` above reports the live dataset. On a serving host that is a clone
  # that activation destroys and recreates on every adoption, so it holds no
  # snapshots — host4/host5 reported `snapshot_count: 0, newest_hwm: null`
  # and read as "replication is not happening here" when replication was in fact
  # running fine into `rpool/meili_recvbase`, a dataset absent from this feed
  # entirely.
  #
  # That blind spot is why an enqueued-task count got used as a replication proxy
  # (see ops_center's MeilisearchTaskBacklog): the honest question — "has this
  # serving host received anything, and how recently?" — was unanswerable from
  # the facts pump. With this, `newest_hwm` here is the newest snapshot the host
  # HAS, which paired with the adopted hwm gives the promotion gap directly.
  #
  # nil on a host with no recv base (a builder, or meili not on ZFS) — absence is
  # reported as absence, not as zero.
  @spec meili_recv() :: map() | nil
  defp meili_recv do
    case Zfs.meili_recvbase_dataset() do
      nil -> nil
      ds -> Zfs.meili_snapshot_usage(ds)
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  # ── systemd services (B-698) ───────────────────────────────────────────────

  @doc """
  Parse `systemctl list-units --state=failed --plain --no-legend --no-pager`
  into a list of failed unit names. Pure.

  The columns are `UNIT LOAD ACTIVE SUB DESCRIPTION`; we only want the first.
  A `0 loaded units listed.` trailer (and any blank line) yields nothing.
  """
  @spec parse_failed_units(String.t()) :: [String.t()]
  def parse_failed_units(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case line |> String.trim() |> String.split(~r/\s+/, trim: true) do
        # systemd prefixes a failed unit with a bullet in some locales/versions.
        ["●", unit, load | _] -> [{unit, load}]
        [unit, load | _] -> [{unit, load}]
        _ -> []
      end
    end)
    # The LOAD column is NOT always "loaded" — it is also `masked`, `not-found`,
    # `bad-setting` or `error`. Matching only "loaded" silently dropped those:
    # host6's `falcoctl-artifact-follow.service masked failed failed` was
    # invisible to the first cut of this parser. Key off the unit name instead,
    # which also drops the `0 loaded units listed.` trailer and any non-service
    # unit (timers, mounts, scopes).
    |> Enum.filter(fn {unit, _load} -> String.ends_with?(unit, ".service") end)
    # A `masked` unit is deliberately disabled by an operator; systemd still
    # reporting it `failed` is leftover state, not an outage. Keep it out of the
    # signal rather than paging someone about a service they turned off on
    # purpose.
    |> Enum.reject(fn {_unit, load} -> load == "masked" end)
    |> Enum.map(fn {unit, _load} -> unit end)
  end

  @doc """
  Parse `systemctl show <unit> -p LoadState -p ActiveState -p SubState` into a
  map. A unit that is not installed on this host class reports
  `LoadState=not-found`, which the caller drops so a build host is never accused
  of a missing compute-only unit. Pure.
  """
  @spec parse_unit_show(String.t()) :: %{optional(String.t()) => String.t()}
  def parse_unit_show(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(String.trim(line), "=", parts: 2) do
        [k, v] -> [{k, v}]
        _ -> []
      end
    end)
    |> Map.new()
  end

  # Every unit systemd currently considers failed, plus the explicit state of the
  # control-plane units we care about.
  #
  # B-698: host6's haproxy exited 226/NAMESPACE, burned its 5-restart budget in
  # under a second, tripped the start limit and stayed `failed` for a WEEK. Every
  # VM on that host silently lost its control-plane path (the `ops_center_tls`
  # :443 hairpin lives in that proxy) and NOTHING alerted — ops_center models
  # projects and replicas, never the host services that carry them. This section
  # is the missing signal.
  #
  # `failed` alone is not enough: a unit that was stopped, masked, or never
  # started reads `inactive`, not `failed`. So we also report the explicit state
  # of the watched units and let the rule decide.
  @default_watched_units [
    "haproxy.service",
    "pgbouncer.service",
    "fusebox.service",
    "patroni.service",
    "pg-replica-proxy.service",
    "victorialogs.service",
    # B-5119: the guest resolver. In the fallback so its state is reported
    # even while the control plane is unreachable, when a dead resolver would
    # otherwise go unnoticed.
    "unbound.service"
  ]

  @doc """
  Which units to report the state of, in precedence order (B-824).

  1. **What ops_center declared** (`:watched_units` passed in by the pump, from
     `ManagedService` rows of kind `:host_unit`). This is the real source: the
     declaration belongs in the database, not in this daemon (§1.1).
  2. **App env**, kept as the pre-existing per-host override escape hatch.
  3. **`@default_watched_units`**, the built-in fallback.

  Step 3 is load-bearing and must not be removed. If ops_center is unreachable —
  precisely when a control-plane incident is underway — a host must still report
  its own core units. Falling back to *nothing* would make an ops_center outage
  blind both sides at once, which is the failure this whole area exists to
  prevent.

  An EMPTY declared list also falls back, and that is a correction of the first
  cut of B-824.

  The original reasoning was that `[]` ("ops_center says watch nothing here") is
  a legitimate answer distinct from `nil` ("I could not ask"). It is not, because
  an empty REGISTRY is indistinguishable from a deliberate empty declaration —
  and empty is the state every environment starts in. That shipped, and between
  fusebox picking up this change and the registry being seeded ~33 minutes later,
  every host reported `units: {}` and `ControlPlaneUnitFailed` was blind. The
  distinction was real in the type system and meaningless in practice.

  "Watch none of the core units" is not a thing anyone wants to express: the
  built-in set is the seven units whose loss cuts VMs off the control plane or the
  database path. To stop watching one, remove its `ManagedService` row and it
  simply stops being in the declared list — it is the `@default_watched_units`
  floor that is never worth dropping below.
  """
  @spec watched_units(keyword()) :: [String.t()]
  def watched_units(opts) do
    case Keyword.get(opts, :watched_units) do
      [_ | _] = list ->
        list

      _ ->
        Application.get_env(:fusebox, __MODULE__, [])
        |> Keyword.get(:watched_units, @default_watched_units)
    end
  end

  @spec services(keyword()) :: map() | nil
  defp services(opts) do
    watched = watched_units(opts)

    %{}
    |> maybe_put(:failed_units, failed_units())
    |> maybe_put(:units, watched_unit_states(watched))
    # B-1063: report the watch-list we ACTUALLY used, alongside the states it
    # produced. Without it, a unit missing from `units` is ambiguous — it could
    # be dead, or it could simply never have been asked about — and ops_center
    # resolved that ambiguity as "down". When the watched-units fetch fails this
    # daemon silently falls back to `@default_watched_units`, so every declared
    # unit OUTSIDE that built-in set vanished from the report and was alerted as
    # down on every host at once. On the live fleet the declared-minus-fallback
    # set was exactly `meilisearch.service` and `falco-modern-bpf.service`, and
    # those two flapped in lockstep across host5/6/7 for hours on 2026-09-03,
    # burying the actual incident (a wedged host4) in warning noise.
    #
    # Reporting the list makes the fallback VISIBLE instead of silent: ops_center
    # can now say "not watched here" rather than "not present, therefore dead".
    |> maybe_put(:watched_units, watched)
    |> maybe_put(:running_units, running_units())
    |> case do
      empty when map_size(empty) == 0 -> nil
      map -> map
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp failed_units do
    case System.cmd(
           "systemctl",
           ["list-units", "--state=failed", "--plain", "--no-legend", "--no-pager"],
           stderr_to_stdout: true
         ) do
      {out, 0} -> parse_failed_units(out)
      _ -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  # unit => "active" / "failed" / "inactive". Units absent from this host class
  # (LoadState=not-found) are omitted rather than reported as inactive, so a
  # build host is never flagged for lacking a compute-only unit.
  defp watched_unit_states(units) do
    units
    |> Enum.flat_map(fn unit ->
      case System.cmd(
             "systemctl",
             ["show", unit, "-p", "LoadState", "-p", "ActiveState", "-p", "SubState"],
             stderr_to_stdout: true
           ) do
        {out, 0} ->
          fields = parse_unit_show(out)

          case Map.get(fields, "LoadState") do
            "not-found" -> []
            nil -> []
            _ -> [{unit, Map.get(fields, "ActiveState", "unknown")}]
          end

        _ ->
          []
      end
    end)
    |> Map.new()
  rescue
    # systemctl absent (:enoent) or the batch call otherwise raising: report "no
    # state for anything" instead of nil-ing the whole services map.
    # failed_units/0 and running_units/0 already degrade this way; without the
    # same treatment here the B-1063 watched_units report is lost together with
    # the unit states it exists to annotate.
    _ -> []
  catch
    _, _ -> []
  end

  # ── running-unit inventory (B-836) ─────────────────────────────────────────

  # The `units` section above answers "are the things we watch alive?". It can
  # never answer the mirror question — "what is running here that nobody
  # declared?" — because since B-824 the watch-list comes FROM the declarations.
  # By construction every unit it can see is already declared and the residue is
  # always empty. Not because the answer is empty; because the feed cannot
  # express it.
  #
  # So report the whole running set, and report **where systemd loaded each unit
  # from**. That second field is the point of the design: fusebox applies NO
  # policy about what counts as interesting. It observes (§1.4) and ops_center
  # decides (§1.1), which means the fleet's notion of "furniture" can change
  # without redeploying the host daemon — the exact lesson B-824 exists to teach.
  #
  # `FragmentPath` also solves templated units for free: `user@0.service` and
  # `getty@tty1.service` report the TEMPLATE path (`.../user@.service`), so one
  # declaration covers every instance without pattern-matching on names.
  #
  # One `systemctl show` for the whole set — measured at 0.27s for 37 units on
  # host4, against ~29 separate calls if done per unit.
  defp running_units do
    case System.cmd(
           "systemctl",
           [
             "show",
             "--type=service",
             "--state=running",
             "--property=Id",
             "--property=FragmentPath",
             "--no-pager"
           ],
           stderr_to_stdout: true
         ) do
      {out, 0} -> parse_running_units(out)
      _ -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  Parse `systemctl show --property=Id --property=FragmentPath` into a list of
  `%{"unit" => id, "fragment_path" => path}`.

  Output is blank-line-separated blocks, one per unit, and the property ORDER is
  not guaranteed — so accumulate per block rather than assuming `Id` comes first.
  A unit with no `FragmentPath` (a transient or generated unit systemd cannot
  attribute to a file) still reports, with `fragment_path` nil: "we do not know
  where this came from" is a real answer and a more interesting one than silence.

  Pure.
  """
  @spec parse_running_units(String.t()) :: [map()]
  def parse_running_units(output) when is_binary(output) do
    output
    |> String.split(~r/\n\s*\n/, trim: true)
    |> Enum.flat_map(fn block ->
      fields = parse_unit_show(block)

      case Map.get(fields, "Id") do
        id when is_binary(id) and id != "" ->
          [%{"unit" => id, "fragment_path" => blank_to_nil(Map.get(fields, "FragmentPath"))}]

        _ ->
          []
      end
    end)
    |> Enum.sort_by(& &1["unit"])
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(v), do: v

  # ── control-plane hairpin (B-698 box 3) ────────────────────────────────────

  # Every VM on a Firecracker host reaches OpsCenter through the `ops_center_tls`
  # HAProxy frontend bound to this host's fc-bridge gateway IP on :443, resolved
  # by an `/etc/hosts` pin inside the guest. If that path is broken, secrets
  # bootstrap fails and every app on the host heart-crash-loops — the 2026-07-16
  # host6 outage.
  #
  # Unit state alone does NOT prove this: haproxy can be `active` while the
  # frontend is unbound or every backend is down. So actually SPEAK to it, over
  # the same address the guests use.
  #
  # Deliberately `verify: :verify_none` + an explicit Host header: we are
  # asserting reachability of a known-local address, not authenticating a peer,
  # and the cert is issued for the public hostname rather than the fc-bridge IP.
  # Any HTTP response at all means TLS terminated and HAProxy answered; the
  # status tells whether a backend served it (200) or not (503).
  @spec control_plane_edge() :: map() | nil
  defp control_plane_edge do
    with ip when is_binary(ip) <- fc_bridge_ip(),
         true <- ip != "127.0.0.1" do
      probe_edge(ip)
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp probe_edge(ip) do
    url = String.to_charlist("https://#{ip}/health")
    headers = [{~c"host", String.to_charlist(edge_host())}]

    opts = [
      timeout: @edge_timeout_ms,
      connect_timeout: @edge_timeout_ms,
      ssl: [verify: :verify_none, server_name_indication: String.to_charlist(edge_host())]
    ]

    case :httpc.request(:get, {url, headers}, opts, []) do
      {:ok, {{_, status, _}, _, _}} ->
        %{ip: ip, port: 443, answered: true, status: status, healthy: status in 200..399}

      {:error, reason} ->
        %{ip: ip, port: 443, answered: false, status: nil, healthy: false, error: inspect(reason)}
    end
  end

  defp fc_bridge_ip do
    Application.get_env(:fusebox, :http_bind_ip)
  end

  defp edge_host do
    Application.get_env(:fusebox, __MODULE__, [])
    |> Keyword.get(:edge_host, Fusebox.Net.ops_center_domain())
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  defp safe_meili_recvbase_dataset do
    Zfs.meili_recvbase_dataset()
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp safe_meili_dataset do
    Zfs.meili_dataset()
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  # ZFS `-p` prints unset quota/refreservation as `none` (or `-` in some
  # columns); a real value is exact bytes. Anything non-integer → nil (omit
  # rather than report a misleading 0).
  defp to_bytes(str) do
    case Integer.parse(String.trim(str)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, []), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
