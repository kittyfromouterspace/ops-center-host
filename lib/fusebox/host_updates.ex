defmodule Fusebox.HostUpdates do
  # Attributes used inside @moduledoc interpolation must precede it.
  @keep_snapshots 5

  @moduledoc """
  B-1571 (B-1539 slice 3): bounded package updates for the bare-metal host.

  `Fusebox.HostPackages` is deliberately READ-ONLY (it is a scanner, safe on
  any cadence). This module is the mutation half, and it is deliberately
  narrow:

    * **Upgrades only, never installs.** Every call goes through
      `apt-get install --only-upgrade`, which refuses to install a package
      that is not already present. The primitive cannot grow the host's
      attack surface, only move an installed package to its candidate (or a
      pinned `name=version`, which is how a `host_vulnerable` alert's
      `fixed_version` maps to an action).
    * **Explicit package list, always.** There is no blanket-upgrade entry
      point. The caller (ops_center's approved-proposal spine) names exactly
      what may change; anything else apt would touch is out of scope.
    * **A ZFS snapshot is taken BEFORE apt runs.** The fleet is root-on-ZFS
      (`scripts/server-refresh/root-on-zfs-bootstrap.sh`): the root dataset
      (and `/boot`, when it is its own dataset) is snapshotted as
      `@pre-apt-<tag>` first, and a snapshot failure ABORTS the update. See
      the rollback section below.
    * **Fails closed on a held dpkg lock.** unattended-upgrades or a human's
      apt run holding the lock is a refusal (`{:error, :dpkg_locked}`), never
      a wait-and-retry — a maintenance step that queues behind another
      package operation is a step whose blast radius you cannot see.
    * **Out of band.** This is invoked over Fusebox RPC from an approved
      ops_center proposal — never from the liveness pump's hot path, where an
      apt call can block on the dpkg lock (the same reason the package SCAN
      lives in `fleet-package-scan` and leaves a JSON file).

  ## Rollback

  `zfs rollback` on a mounted `/` is refused, so the snapshot is NOT a live
  undo button — it is a boot-time recovery anchor:

    1. Boot-time revert (the full undo): clone the snapshot beside the live
       root — `zfs clone rpool/ROOT/<distro>@pre-apt-<tag> rpool/ROOT/rollback`
       — point the pool's `bootfs` (and the GRUB `root=ZFS=` kernel arg) at
       the clone, reboot. From the provider's rescue system if the host is
       unreachable. `/boot` rolls back the same way from
       `bpool/BOOT/<distro>@pre-apt-<tag>`.
    2. Diagnosis without any revert: `zfs diff rpool/ROOT/<distro>@pre-apt-<tag>`
       lists EXACTLY what apt changed; mount the snapshot read-only to recover
       individual files.

  Only the OS datasets are snapshotted. Data datasets (postgres, meili,
  vlogs) are deliberately NOT: rolling them back with the OS would corrupt
  divergent data, and a package update has no business touching them.

  Snapshots cost only overwritten blocks, but an unbounded series leaks the
  way the meili snapshots did — after a successful apply the `@pre-apt-*`
  series is pruned to the newest #{@keep_snapshots} per dataset.

  ## Sudoers

  The one new grant (infrastructure/roles/fusebox/templates/sudoers.j2):

      fusebox ALL=(root) NOPASSWD: /usr/bin/env DEBIAN_FRONTEND=noninteractive \
        /usr/bin/apt-get install --only-upgrade -y \
        -o Dpkg\:\:Options\:\:=--force-confdef -o Dpkg\:\:Options\:\:=--force-confold *

  (`env VAR=value cmd` is the only way a variable survives sudo's env_reset;
  the fixed argv prefix is what makes the grant an exact inventory entry
  rather than `apt-get *`; and sudoers escapes the option colons as `\:` —
  an unescaped colon is a list separator and visudo rejects the file.) `zfs snapshot`/`destroy` were already granted for
  the deploy pipeline; `zfs list`, `findmnt`, `dpkg-query` and `apt-get -s`
  need no privilege. Per the file's TRUST MODEL note (B-1461) the fusebox
  account is already root-equivalent, so this is an inventory entry, not a
  new containment claim.

  A second, narrower grant lets `simulate/1` refresh the package lists when a
  pinned fixed_version is missing from them (lists older than the advisory):

      fusebox ALL=(root) NOPASSWD: /usr/bin/apt-get update -qq

  ## Testing

  Parsers and validators are pure and public. Command execution goes through
  the `:cmd` override (`Application.get_env(:fusebox, __MODULE__)[:cmd]`) so
  tests can script the apt/zfs conversation without a Debian host.
  """

  require Logger

  # Upper bound on one approved step, not a number apt imposes: a proposal
  # carrying 500 packages is a dist-upgrade wearing a list, and should be
  # refused on sight.
  @max_packages 50

  # apt on a real upgrade can take minutes (kernel + initramfs rebuilds). Ten
  # minutes is generous without being unbounded; the ops_center dispatcher
  # RPC timeout is set wider than this.
  @apt_timeout_ms 600_000

  @snapshot_prefix "pre-apt"

  @version_missing ~r/E: Version '([^']+)' for '([^']+)' was not found/

  # Debian binary package names: lowercase alnum start, then alnum/+/-/. — plus
  # an optional `=version` pin (the alert's fixed_version). Anything else is a
  # spec we refuse to hand to apt.
  @name_re ~r/^[a-z0-9][a-z0-9+.\-]*$/
  @version_re ~r/^[A-Za-z0-9.+~:_-]+$/

  @typedoc "A validated package spec: the name, plus an optional pinned version."
  @type spec :: %{name: String.t(), version: String.t() | nil}

  # ------------------------------------------------------------------ API ---

  @doc """
  What WOULD change, without changing anything: `apt-get -s install
  --only-upgrade <specs>` parsed into `[%{name, from, to}]`.

  Needs no privilege and takes no snapshot — this is the shadow/dry-run half
  of the rung (B-1571: report what would be installed before any real run).
  """
  @spec simulate([String.t()]) :: {:ok, [map()]} | {:error, term()}
  def simulate(packages) when is_list(packages) do
    with {:ok, specs} <- validate_packages(packages),
         {:ok, specs} <- bounded(resolve_installed(specs)) do
      argv = ["apt-get", "-s", "install", "--only-upgrade" | Enum.map(specs, &render/1)]

      case run_cmd(argv) do
        {out, 0} ->
          {:ok, parse_simulation(out)}

        {out, code} ->
          # A pinned fixed_version apt has never heard of means the host's
          # package lists predate the advisory (host4 libfreetype6,
          # 2026-10-07: USN at 06:15, lists from the previous evening, the dry
          # run failed and nothing retried). Refresh the lists once and
          # simulate again; the common path stays unprivileged.
          if version_missing?(out) and refresh_lists() == :ok do
            case run_cmd(argv) do
              {out2, 0} -> {:ok, parse_simulation(out2)}
              {out2, code2} -> {:error, classify_apt_failure(out2, code2)}
            end
          else
            {:error, classify_apt_failure(out, code)}
          end
      end
    end
  end

  @doc """
  True when apt refused a `name=version` pin it cannot find in its lists. Pure.
  """
  @spec version_missing?(String.t()) :: boolean()
  def version_missing?(output) when is_binary(output),
    do: Regex.match?(@version_missing, output)

  # `apt-get update` touches only /var/lib/apt/lists (not the dpkg lock); the
  # exact argv is the sudoers grant. Best-effort: without the grant, `-n` fails
  # instead of prompting and the caller reports the original failure.
  defp refresh_lists do
    case run_cmd(["sudo", "-n", "/usr/bin/apt-get", "update", "-qq"], timeout: 120_000) do
      {_out, 0} ->
        Logger.info("HostUpdates: apt lists refreshed for a missing pinned version")
        :ok

      {out, code} ->
        Logger.warning(
          "HostUpdates: apt lists refresh failed (#{code}): #{String.slice(out, 0, 200)}"
        )

        :error
    end
  end

  @doc """
  Apply a bounded update: snapshot the OS datasets, then
  `apt-get install --only-upgrade -y <specs>`, then verify with dpkg-query.

  Options:

    * `:snapshot_tag` — suffix for the `@pre-apt-<tag>` snapshot names
      (sanitised; default: a UTC timestamp). ops_center passes a
      proposal-derived tag so the rollback anchor names the decision that
      created it.

  Returns `{:ok, outcome}` with the snapshot names and the before/after
  versions dpkg reports, or `{:error, reason}`. A snapshot failure aborts
  BEFORE apt runs; an apt failure leaves the snapshot in place as the
  rollback anchor.
  """
  @spec apply([String.t()], keyword()) :: {:ok, map()} | {:error, term()}
  def apply(packages, opts \\ []) when is_list(packages) do
    tag = sanitize_tag(Keyword.get(opts, :snapshot_tag) || timestamp_tag())

    with {:ok, specs} <- validate_packages(packages),
         {:ok, specs} <- bounded(resolve_installed(specs)),
         {:ok, snapshots} <- snapshot_os_datasets(tag),
         {:ok, before_versions} <- installed_versions(Enum.map(specs, & &1.name)),
         {:ok, apt_tail} <- run_apt(specs),
         {:ok, after_versions} <- installed_versions(Enum.map(specs, & &1.name)) do
      prune_snapshots()

      {:ok,
       %{
         snapshots: snapshots,
         before: before_versions,
         after: after_versions,
         apt_output_tail: apt_tail
       }}
    end
  end

  # ------------------------------------------------------------- validation ---

  @doc """
  Validate and normalise a list of `"name"` / `"name=version"` specs.

  Public and pure so the fence is testable without apt. Refusals:

    * an empty list — the whole point of the primitive is that a human-approved
      proposal NAMES what may change; an empty list is a blanket upgrade with
      the word "blanket" filed off;
    * more than #{@max_packages} specs — that is a dist-upgrade wearing a list;
    * any spec that is not a valid Debian package name with an optional
      `=version` pin — this list becomes argv, and argv is only safe because
      every element is proven to be a package name and nothing else.
  """
  @spec validate_packages([term()]) :: {:ok, [spec()]} | {:error, term()}
  def validate_packages(packages) when is_list(packages) do
    cond do
      packages == [] ->
        {:error, :empty_package_list}

      length(packages) > @max_packages ->
        {:error, {:too_many_packages, length(packages), @max_packages}}

      true ->
        packages
        |> Enum.reduce_while({:ok, []}, fn raw, {:ok, acc} ->
          case parse_spec(raw) do
            {:ok, spec} -> {:cont, {:ok, [spec | acc]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)
        |> case do
          {:ok, specs} -> {:ok, Enum.reverse(specs)}
          error -> error
        end
    end
  end

  @doc """
  Parse one `"name"` / `"name=version"` spec into a validated `spec()`.
  Pure.
  """
  @spec parse_spec(term()) :: {:ok, spec()} | {:error, term()}
  def parse_spec(raw) when is_binary(raw) do
    case String.split(raw, "=", parts: 2) do
      [name] ->
        validate_name(name, nil)

      [name, version] ->
        if Regex.match?(@version_re, version) do
          validate_name(name, version)
        else
          {:error, {:invalid_version, raw}}
        end
    end
  end

  def parse_spec(raw), do: {:error, {:invalid_package_spec, raw}}

  defp validate_name(name, version) do
    if Regex.match?(@name_re, name) do
      {:ok, %{name: name, version: version}}
    else
      {:error, {:invalid_package_name, name}}
    end
  end

  # ------------------------------------------------ source -> binary names ---

  @doc """
  Expand SOURCE package names to the binary packages installed from them.

  A `host_vulnerable` alert (USN data) names the SOURCE package — `expat`,
  `openssl`, `systemd` — but apt installs and upgrades BINARY packages
  (`libexpat1`, `libssl3t64`, `libsystemd0`, …). `apt-get install
  --only-upgrade expat` answers "Skipping expat, it is not installed" and
  changes nothing, so an alert-driven update silently resolved to zero
  changes (observed on host6, 2026-09-26: expat -> libexpat1).

  Per spec: a name that IS an installed binary package is kept as-is; a name
  that is the source of installed binaries expands to each of them, carrying
  the `=version` pin (Debian/Ubuntu binaries share their source's version,
  barring binNMUs — apt refuses a pin that doesn't exist, it never guesses);
  anything else is kept unchanged (apt reports it skipped). Only INSTALLED
  binaries are ever named, so `--only-upgrade` stays upgrades-only.

  Unprivileged (`dpkg-query`). If it fails, the specs pass through unchanged —
  the pre-existing behaviour.
  """
  @spec resolve_installed([spec()]) :: [spec()]
  def resolve_installed(specs) when is_list(specs) do
    case run_cmd([
           "dpkg-query",
           "-W",
           "-f=${db:Status-Abbrev}|${Package}|${source:Package}\n"
         ]) do
      {out, 0} -> expand_specs(specs, parse_installed_sources(out))
      _ -> specs
    end
  end

  @doc """
  Parse `dpkg-query -W -f='${db:Status-Abbrev}|${Package}|${source:Package}\\n'`
  into `{installed_binaries :: MapSet, source => [binary]}` — installed (`ii`)
  rows only. Pure.
  """
  @spec parse_installed_sources(String.t()) :: {MapSet.t(), %{String.t() => [String.t()]}}
  def parse_installed_sources(output) when is_binary(output) do
    rows =
      for line <- String.split(output, "\n", trim: true),
          [status, pkg, src] <- [String.split(line, "|", parts: 3)],
          String.starts_with?(status, "ii"),
          # multi-arch rows read "libfoo:amd64"; apt takes the bare name.
          bin = pkg |> String.split(":") |> hd(),
          src = String.trim(src),
          do: {bin, if(src == "", do: bin, else: src)}

    binaries = MapSet.new(rows, &elem(&1, 0))

    by_source =
      rows
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
      |> Map.new(fn {src, bins} -> {src, bins |> Enum.uniq() |> Enum.sort()} end)

    {binaries, by_source}
  end

  # Expansion can grow the list (systemd is 7 binaries); the 50-spec bound
  # holds on what apt will actually be handed, not on what was asked.
  defp bounded(specs) when length(specs) > @max_packages,
    do: {:error, {:too_many_packages, length(specs), @max_packages}}

  defp bounded(specs), do: {:ok, specs}

  @doc "Expand specs against `parse_installed_sources/1` output. Pure."
  @spec expand_specs([spec()], {MapSet.t(), map()}) :: [spec()]
  def expand_specs(specs, {binaries, by_source}) do
    specs
    |> Enum.flat_map(fn %{name: name, version: version} = spec ->
      # The name itself when it is an installed binary (or unknown — apt then
      # reports the skip), PLUS every installed binary built from a source of
      # that name: `openssl` is both a binary and the source of libssl3t64,
      # and the vulnerable code lives in the library.
      siblings =
        by_source
        |> Map.get(name, [])
        |> Enum.reject(&(&1 == name))
        |> Enum.map(&%{name: &1, version: version})

      if MapSet.member?(binaries, name) or siblings == [],
        do: [spec | siblings],
        else: siblings
    end)
    |> Enum.uniq_by(& &1.name)
  end

  defp render(%{name: name, version: nil}), do: name
  defp render(%{name: name, version: version}), do: "#{name}=#{version}"

  # -------------------------------------------------------------- snapshot ---

  # The OS datasets: the root dataset always, /boot when it is its own
  # dataset. Discovered with findmnt rather than hardcoded — the bootstrap
  # names them rpool/ROOT/<distro> + bpool/BOOT/<distro> (ubuntu or debian), and asking the
  # mount table means a renamed dataset does not silently turn the snapshot
  # into a no-op on the wrong dataset.
  defp snapshot_os_datasets(tag) do
    with {:ok, root} <- zfs_dataset_at("/"),
         {:ok, boot} <- optional_zfs_dataset_at("/boot") do
      datasets = Enum.reject([root, boot], &is_nil/1)

      Enum.reduce_while(datasets, {:ok, []}, fn dataset, {:ok, acc} ->
        snapshot = snapshot_name(dataset, tag)

        case run_cmd(["sudo", "zfs", "snapshot", snapshot]) do
          {_out, 0} ->
            Logger.info("HostUpdates: pre-apt snapshot #{snapshot}")
            {:cont, {:ok, [snapshot | acc]}}

          {out, code} ->
            {:halt, {:error, {:snapshot_failed, dataset, code, String.slice(out, 0, 200)}}}
        end
      end)
      |> case do
        {:ok, snapshots} -> {:ok, Enum.reverse(snapshots)}
        error -> error
      end
    end
  end

  @doc """
  The snapshot name for a dataset + tag: `<dataset>@pre-apt-<tag>`. Pure.
  """
  @spec snapshot_name(String.t(), String.t()) :: String.t()
  def snapshot_name(dataset, tag) when is_binary(dataset) and is_binary(tag) do
    "#{dataset}@#{@snapshot_prefix}-#{tag}"
  end

  @doc """
  Sanitise a caller-supplied snapshot tag to the ZFS component charset. Pure.
  """
  @spec sanitize_tag(term()) :: String.t()
  def sanitize_tag(tag) when is_binary(tag) do
    case Regex.replace(~r/[^A-Za-z0-9_.:-]/, tag, "-") do
      "" -> timestamp_tag()
      clean -> String.slice(clean, 0, 64)
    end
  end

  def sanitize_tag(_), do: timestamp_tag()

  defp timestamp_tag do
    DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(:basic)
  end

  defp zfs_dataset_at(mount) do
    case findmnt_source(mount) do
      {:ok, source} ->
        if zfs_dataset?(source) do
          {:ok, source}
        else
          {:error, {:rootfs_not_zfs, mount, source}}
        end

      error ->
        error
    end
  end

  # A ZFS dataset is `pool/dataset` — it CONTAINS a slash but never STARTS
  # with one; `/dev/sda1` is the answer a non-ZFS root gives findmnt.
  defp zfs_dataset?(source) do
    String.contains?(source, "/") and not String.starts_with?(source, "/")
  end

  # /boot is a separate dataset on the fleet's layout, but a host without one
  # is not an error — the root snapshot then covers it.
  defp optional_zfs_dataset_at(mount) do
    case findmnt_source(mount) do
      {:ok, source} ->
        if zfs_dataset?(source), do: {:ok, source}, else: {:ok, nil}

      {:error, :not_mounted} ->
        {:ok, nil}

      error ->
        error
    end
  end

  defp findmnt_source(mount) do
    case run_cmd(["findmnt", "-n", "-o", "SOURCE", mount]) do
      {out, 0} ->
        case String.trim(out) do
          "" -> {:error, :not_mounted}
          # findmnt annotates some sources ("...[/dir]"); strip the suffix.
          source -> {:ok, source |> String.split("[") |> hd()}
        end

      {_out, _code} ->
        {:error, :not_mounted}
    end
  end

  # ------------------------------------------------------------------- apt ---

  defp run_apt(specs) do
    # env(1) carries DEBIAN_FRONTEND past sudo's env_reset — see the moduledoc.
    argv =
      [
        "sudo",
        "env",
        "DEBIAN_FRONTEND=noninteractive",
        "/usr/bin/apt-get",
        "install",
        "--only-upgrade",
        "-y",
        "-o",
        "Dpkg::Options::=--force-confdef",
        "-o",
        "Dpkg::Options::=--force-confold"
      ] ++ Enum.map(specs, &render/1)

    Logger.info(
      "HostUpdates: apt-get install --only-upgrade #{Enum.map_join(specs, " ", &render/1)}"
    )

    case run_cmd(argv, timeout: @apt_timeout_ms) do
      {out, 0} ->
        {:ok, out |> String.split("\n") |> Enum.take(-20) |> Enum.join("\n")}

      {out, code} ->
        {:error, classify_apt_failure(out, code)}
    end
  end

  @doc """
  Classify an apt failure from its output + exit code. Public and pure.

  A held dpkg lock is its OWN answer (`:dpkg_locked`) — the dispatcher
  surfaces it as a defer-conditions refusal, distinct from a real apt error.
  """
  @spec classify_apt_failure(String.t(), integer() | atom()) :: term()
  def classify_apt_failure(output, exit_code) do
    cond do
      dpkg_locked?(output) ->
        :dpkg_locked

      # Still missing after a refresh: the mirror has not published it yet.
      match = Regex.run(@version_missing, output) ->
        [_, version, pkg] = match
        {:version_not_available, pkg, version}

      true ->
        {:apt_failed, exit_code,
         output |> String.split("\n") |> Enum.take(-10) |> Enum.join("\n")}
    end
  end

  @doc """
  True when apt/dpkg output shows the package-manager lock is held. Pure.
  """
  @spec dpkg_locked?(String.t()) :: boolean()
  def dpkg_locked?(output) when is_binary(output) do
    String.contains?(output, "Could not get lock") or
      String.contains?(output, "dpkg frontend is locked") or
      String.contains?(output, "Unable to acquire the dpkg frontend lock")
  end

  @doc """
  Parse `apt-get -s install` output into the changes it WOULD make:
  `[%{name, from, to}]` from the `Inst` lines. Pure.
  """
  @spec parse_simulation(String.t()) :: [map()]
  def parse_simulation(output) when is_binary(output) do
    # Inst <name> [<from>] (<to> <repo> [<arch>])   — the bracketed <from> is
    # absent for a pure install, which --only-upgrade can never produce.
    ~r/^Inst\s+(\S+)\s+\[([^\]]+)\]\s+\((\S+)/m
    |> Regex.scan(output)
    |> Enum.map(fn [_, name, from, to] -> %{name: name, from: from, to: to} end)
  end

  # ---------------------------------------------------------------- verify ---

  defp installed_versions(names) do
    case run_cmd(["dpkg-query", "-W", "-f=${Package} ${Version}\n" | names]) do
      {out, 0} -> {:ok, parse_dpkg_versions(out)}
      {out, code} -> {:error, {:dpkg_query, code, String.slice(out, 0, 200)}}
    end
  end

  @doc """
  Parse `dpkg-query -W -f='${Package} ${Version}\\n'` into `[{name, version}]`.
  Pure.
  """
  @spec parse_dpkg_versions(String.t()) :: [{String.t(), String.t()}]
  def parse_dpkg_versions(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(String.trim(line), " ", parts: 2) do
        [name, version] -> [{name, version}]
        _ -> []
      end
    end)
  end

  # ----------------------------------------------------------------- prune ---

  # After a SUCCESSFUL apply, keep the newest @keep_snapshots pre-apt snapshots
  # per OS dataset. Runs after the update, never before: the newest snapshot
  # (the one just taken) is the rollback anchor for what just changed.
  defp prune_snapshots do
    for mount <- ["/", "/boot"], {:ok, dataset} <- [optional_zfs_dataset_at(mount)], dataset do
      existing = pre_apt_snapshots(dataset)
      doomed = snapshots_to_prune(existing, @keep_snapshots)

      for snapshot <- doomed do
        case run_cmd(["sudo", "zfs", "destroy", snapshot]) do
          {_out, 0} -> Logger.info("HostUpdates: pruned snapshot #{snapshot}")
          {out, code} -> Logger.warning("HostUpdates: prune #{snapshot} failed (#{code}): #{out}")
        end
      end
    end

    :ok
  end

  # Oldest-first list of this dataset's pre-apt snapshots.
  defp pre_apt_snapshots(dataset) do
    case run_cmd(["zfs", "list", "-t", "snapshot", "-o", "name", "-s", "creation", "-H", dataset]) do
      {out, 0} ->
        out
        |> String.split("\n", trim: true)
        |> Enum.filter(&String.contains?(&1, "@#{@snapshot_prefix}-"))

      _ ->
        []
    end
  end

  @doc """
  Which of an oldest-first snapshot list to destroy, keeping `keep` newest.
  Pure.
  """
  @spec snapshots_to_prune([String.t()], non_neg_integer()) :: [String.t()]
  def snapshots_to_prune(existing, keep) when is_list(existing) and is_integer(keep) do
    Enum.take(existing, max(length(existing) - keep, 0))
  end

  # ------------------------------------------------------------------ seam ---

  # One seam for every subprocess so tests can script the whole conversation.
  # `timeout:` wraps the call in a Task — System.cmd has no timeout of its own,
  # and an apt run that hangs must not hang the RPC caller forever.
  defp run_cmd(argv, opts \\ [])

  defp run_cmd([program | args], opts) do
    timeout = Keyword.get(opts, :timeout, 60_000)

    case cmd_override() do
      nil ->
        task = Task.async(fn -> System.cmd(program, args, stderr_to_stdout: true) end)

        case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
          {:ok, result} -> result
          nil -> {"command timed out after #{timeout}ms", 124}
        end

      fun when is_function(fun, 2) ->
        fun.(program, args)
    end
  end

  defp cmd_override, do: Application.get_env(:fusebox, __MODULE__, [])[:cmd]
end
