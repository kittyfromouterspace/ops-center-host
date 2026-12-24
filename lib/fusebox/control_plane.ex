defmodule Fusebox.ControlPlane do
  @moduledoc """
  Authoritative reconciliation primitives.

  Two synchronous, idempotent functions that the OpsCenter reconciler
  RPCs into to bring one (project, server) replica to its declared
  state. Calls are content-addressed by `artifact_hash`. There are no
  mutable symlinks; the artifact file at
  `/var/lib/firecracker/artifacts/<slug>/<hash>.ext4` is the canonical
  source of truth.

  The legacy imperative `Fusebox.DeployOrchestrator` (and the host1-era
  `Fusebox.BuildServer` it fetched artifacts through) was removed on
  2026-12-08: nothing had called it since the reconciler cutover.

  See `the control plane's docs/future-architecture.md`.

  ## Idempotency

  Calling `apply_version/4` twice with the same args must converge to
  the same result. The fast path checks whether a VM is already
  running with the target artifact and config; if so, returns `:ok`
  without further action.

  ## Adapter

  All side effects go through `Fusebox.ControlPlane.Adapter`. The
  default adapter delegates to the existing primitives. Tests inject
  a fake adapter via the `:adapter` opt or via app config at
  `:fusebox, :control_plane_adapter`.
  """

  require Logger

  alias Fusebox.{HAProxy, LockManager, VM}

  @artifact_dir_default "/var/lib/firecracker/artifacts"
  @apply_version_lock_timeout_ms 600_000
  @apply_config_lock_timeout_ms 120_000
  # B-5299: how long a control-plane operation may hold {:control_plane, slug}
  # before LockManager's stale check force-releases it. The default 120 s cut
  # apply_config off mid-restart (a ~5 min env write + restart + health gate on
  # 2026-12-24), letting a second operation in. A crashed holder is still
  # released at once through its monitor; this bounds only a hung one.
  @control_plane_lock_opts [stale_after_ms: 900_000]
  # B-5299: the control plane gives apply_config 300 s. A restart that runs
  # longer is not waited for there, so stop it here first: the env file is then
  # rolled back and the caller gets the real error instead of a bare :timeout.
  # A caller that passes its own :timeout keeps it.
  @apply_config_restart_timeout_ms 240_000
  @register_artifact_lock_timeout_ms 600_000
  @hash_chunk_size 1024 * 1024

  @type slug :: String.t()
  @type hash :: String.t()

  @type opts :: [
          replica_servers: [String.t()],
          source_ref: String.t() | nil,
          adapter: module(),
          artifact_dir: String.t(),
          health_port: pos_integer() | nil,
          health_path: String.t() | nil,
          domains: [String.t()],
          haproxy_service_id: String.t() | nil
        ]

  @type result :: :ok | {:error, term()}

  @doc """
  Bring the project's replica to running `artifact_hash` with config
  fingerprinted by `config_hash`.

  Synchronous: returns only after the new VM is up and registered, or
  after a deterministic failure.

  Idempotent: calling twice with the same args is safe. If the VM is
  already at the desired version and config, returns `:ok`
  immediately.
  """
  @spec apply_version(slug(), hash(), hash() | nil, opts()) :: result()
  def apply_version(slug, artifact_hash, config_hash, opts \\ [])
      when is_binary(slug) and is_binary(artifact_hash) do
    adapter = adapter(opts)
    # B-200: link a reuse-dependent's tarball under its own slug BEFORE resolving
    # the artifact path (`resolve_artifact_path` only prefers the tarball if it's
    # already on disk) and the `ensure_artifact_on_disk` pre-flight below. The
    # reconciler drives THIS entry point (`apply_version/4`), not
    # `start_vm_for_version/4` — which had the only `maybe_link` call — so without
    # this every reconciler-driven deploy of `my_app_ingest` stranded on a
    # missing symlink until an operator hand-created it (the recurring B-200 trap,
    # e.g. the 2026-06-18 re-pin). Idempotent + best-effort; a genuine miss still
    # fails loudly at `ensure_artifact_on_disk`.
    maybe_link_reused_artifact(slug, artifact_hash, opts)
    artifact_path = artifact_path(slug, artifact_hash, opts)

    log("apply_version", slug,
      artifact: short(artifact_hash),
      config: short(config_hash),
      source_ref: short(opts[:source_ref])
    )

    LockManager.with_lock(
      {:control_plane, slug},
      @apply_version_lock_timeout_ms,
      @control_plane_lock_opts,
      fn ->
        with :ok <- ensure_artifact_on_disk(artifact_path),
             :fast_path_miss <- maybe_fast_path(adapter, slug, artifact_path, config_hash) do
          do_apply_version(adapter, slug, artifact_hash, config_hash, artifact_path, opts)
        else
          :ok ->
            log("apply_version converged via fast path", slug, artifact: short(artifact_hash))
            :ok

          {:error, _} = err ->
            err
        end
      end
    )
  end

  @doc """
  Bare-metal variant of `apply_version/4`.

  Used by projects whose `deploy_strategy == :bare_metal` (Fusebox
  itself today). Instead of swapping a Firecracker VM, this:

    1. Resolves the content-addressed tarball at
       `<artifact_dir>/<slug>/<hash>.tar.gz`.
    2. Distributes to peers (via the existing artifact distribution
       path the actuator already uses) — assumed already on disk on
       at least the local node before this is called.
    3. For each peer in `replica_servers` other than the local node,
       in parallel: RPC `Fusebox.FS.extract_tarball` + `Fusebox.Systemd.action(:restart, slug)`.
    4. Locally last: extract + `Systemd.action(:restart, slug)`. For
       `slug == "fusebox"`, the restart is delayed via `systemd-run
       --on-active=2`, so this RPC returns BEFORE the local BEAM
       dies. The new daemon comes up via systemd; the reconciler
       observes convergence on the next tick via heartbeat.

  Returns `:ok` once the local restart was *scheduled* — not after
  the new daemon is healthy. Convergence is verified by heartbeat.

  Idempotent in the same sense as `apply_version/4`: calling twice
  with the same hash is safe (the second call extracts the same
  tarball over the same install dir; systemd restart of an already-
  current unit is a no-op-ish and harmless).
  """
  @spec apply_version_bare_metal(slug(), hash(), opts()) :: result()
  def apply_version_bare_metal(slug, artifact_hash, opts \\ [])
      when is_binary(slug) and is_binary(artifact_hash) do
    # slug becomes /opt/<slug> and /etc/<slug>; the hash a file name.
    case Fusebox.Validate.all(slug: slug, artifact_hash: artifact_hash) do
      :ok -> do_apply_version_bare_metal(slug, artifact_hash, opts)
      {:error, _} = err -> err
    end
  end

  defp do_apply_version_bare_metal(slug, artifact_hash, opts) do
    tarball_path = bare_metal_tarball_path(slug, artifact_hash, opts)
    install_dir = "/opt/#{slug}"
    replica_servers = Keyword.get(opts, :replica_servers, []) |> List.wrap()

    log("apply_version_bare_metal", slug,
      artifact: short(artifact_hash),
      tarball: tarball_path,
      replica_servers: replica_servers
    )

    LockManager.with_lock(
      {:control_plane, slug},
      @apply_version_lock_timeout_ms,
      @control_plane_lock_opts,
      fn ->
        with :ok <- ensure_artifact_on_disk(tarball_path),
             {:ok, peer_nodes} <- resolve_peer_nodes(replica_servers),
             :ok <- ensure_tarball_on_peers(tarball_path, artifact_hash, peer_nodes),
             :ok <- deploy_to_peers(slug, tarball_path, install_dir, peer_nodes, artifact_hash),
             :ok <- deploy_locally(slug, tarball_path, install_dir, artifact_hash) do
          log("apply_version_bare_metal scheduled", slug,
            artifact: short(artifact_hash),
            peers: length(peer_nodes)
          )

          :ok
        end
      end
    )
  end

  # Stream the tarball to each peer that doesn't already have it on
  # disk. The actuator's pre-flight `check_artifact_present` only
  # validates the LOCAL server has the file — for the bare-metal
  # multi-replica path we have to push it across before extracting on
  # the peer, otherwise the extract step trips :tar_error.
  #
  # Uses Fusebox.FileTransfer.send_to_peer (same primitive
  # distribute_artifact uses for ext4 distribution). Existing-file
  # check on the peer is best-effort: if File.exists? fails on RPC,
  # we just send the file (idempotent — same path, same content).
  defp ensure_tarball_on_peers(_tarball_path, _hash, []), do: :ok

  defp ensure_tarball_on_peers(tarball_path, hash, peer_nodes) do
    results =
      peer_nodes
      |> Task.async_stream(
        fn peer -> {peer, ensure_tarball_on_peer(tarball_path, hash, peer)} end,
        timeout: 120_000,
        ordered: false,
        on_timeout: :kill_task
      )
      |> Enum.map(fn
        {:ok, {peer, result}} -> {peer, result}
        {:exit, reason} -> {:unknown_peer, {:error, {:task_exit, reason}}}
      end)

    case Enum.filter(results, fn {_, r} -> r != :ok end) do
      [] -> :ok
      [{peer, {:error, reason}} | _] -> {:error, {:peer_distribute_failed, peer, reason}}
    end
  end

  # B-235 #3: a present-on-peer tarball is no longer trusted on existence alone —
  # FileTransfer only checks the byte count, so a chunk-reordered/truncated copy
  # lands at the right size with the wrong content (the 2026-06-16 corrupt-gzip).
  # Verify the peer's copy against the content-address hash; (re-)send + re-verify
  # on absence or mismatch, so the extract step always sees a sound tarball.
  defp ensure_tarball_on_peer(tarball_path, hash, peer_node) do
    case :rpc.call(peer_node, File, :exists?, [tarball_path], 10_000) do
      true ->
        if hash == "" or verify_remote_artifact(peer_node, tarball_path, hash) == :ok do
          :ok
        else
          Logger.warning(
            "ensure_tarball_on_peer: peer #{peer_node} has a CORRUPT #{short(hash)} tarball, re-sending"
          )

          send_and_verify_tarball(tarball_path, hash, peer_node)
        end

      false ->
        send_and_verify_tarball(tarball_path, hash, peer_node)

      {:badrpc, reason} ->
        {:error, {:rpc, reason}}
    end
  end

  defp send_and_verify_tarball(tarball_path, hash, peer_node) do
    case Fusebox.FileTransfer.send_to_peer(peer_node, tarball_path, tarball_path, []) do
      {:ok, _info} ->
        if hash == "", do: :ok, else: verify_remote_artifact(peer_node, tarball_path, hash)

      {:error, _} = err ->
        err
    end
  end

  defp bare_metal_tarball_path(slug, artifact_hash, opts) do
    artifact_path(slug, artifact_hash, Keyword.put(opts, :extension, "tar.gz"))
  end

  # Resolve `replica_servers` (list of "host1" / "host2" / ...)
  # to the peer Fusebox node atoms, EXCLUDING the local node. The
  # local node is always deployed last. Unknown server names log a
  # warning and are skipped — better to deploy to the known peers
  # than to fail the whole apply.
  defp resolve_peer_nodes(replica_servers) do
    self_node = node()

    nodes =
      replica_servers
      |> Enum.map(fn name -> {name, Fusebox.Client.resolve_node(name)} end)
      |> Enum.flat_map(fn
        {_name, ^self_node} ->
          []

        {_name, peer} when is_atom(peer) ->
          [peer]

        {name, _} ->
          Logger.warning("apply_version_bare_metal: unknown server name '#{name}', skipping")
          []
      end)
      |> Enum.uniq()

    {:ok, nodes}
  end

  # Deploy to all peer nodes in parallel. A failure on any peer aborts
  # the whole call — the reconciler will retry next tick. We do NOT
  # treat partial peer failure as success even for self-deploys (where
  # `DeployOrchestrator.run_bare_metal` historically did continue),
  # because the reconciler now drives this and partial state is
  # confusing — better to fail fast and let the operator see it on
  # /drift.
  defp deploy_to_peers(_slug, _tarball, _install_dir, [], _hash), do: :ok

  defp deploy_to_peers(slug, tarball, install_dir, peer_nodes, hash) do
    results =
      peer_nodes
      |> Task.async_stream(
        fn peer -> {peer, deploy_to_peer(slug, tarball, install_dir, hash, peer)} end,
        timeout: 120_000,
        ordered: false,
        on_timeout: :kill_task
      )
      |> Enum.map(fn
        {:ok, {peer, result}} -> {peer, result}
        {:exit, reason} -> {:unknown_peer, {:error, {:task_exit, reason}}}
      end)

    case Enum.filter(results, fn {_, r} -> r != :ok end) do
      [] ->
        :ok

      [{peer, {:error, reason}} | _] ->
        Logger.warning(
          "apply_version_bare_metal peer failed slug=#{slug} peer=#{peer} reason=#{inspect(reason)}"
        )

        {:error, {:peer_failed, peer, reason}}
    end
  end

  defp deploy_to_peer(slug, tarball, install_dir, hash, peer_node) do
    # B-235 #1: skip a peer that is ALREADY on the target artifact. The
    # bare-metal apply restarts the peer unconditionally; while another peer was
    # failing to converge, each reconciler retry re-restarted the healthy peer,
    # burning its B-097 SelfRestartGuard budget until the circuit opened and
    # DEADLOCKED the lagging peer's deploy (2026-06-16). A converged peer needs
    # no restart, so don't issue one. Hash unknown (nil) → proceed (idempotent).
    if hash != "" and peer_converged?(peer_node, slug, hash) do
      Logger.info(
        "apply_version_bare_metal: peer #{peer_node} already on #{short(hash)} for #{slug}, skipping restart"
      )

      :ok
    else
      case :rpc.call(
             peer_node,
             __MODULE__,
             :extract_and_restart,
             [slug, tarball, install_dir, hash],
             90_000
           ) do
        :ok -> :ok
        {:error, _} = err -> err
        {:badrpc, reason} -> {:error, {:rpc, reason}}
        other -> {:error, {:unexpected, other}}
      end
    end
  end

  # True iff `peer_node` already reports `hash` as its deployed artifact. A
  # badrpc / read failure returns false (fail-safe: proceed with the deploy
  # rather than wrongly skip a peer that actually needs it).
  defp peer_converged?(peer_node, slug, hash) do
    case :rpc.call(peer_node, __MODULE__, :deployed_hash, [slug], 10_000) do
      ^hash -> true
      _ -> false
    end
  end

  defp deploy_locally(slug, tarball, install_dir, hash) do
    extract_and_restart(slug, tarball, install_dir, hash)
  end

  @doc """
  Extract `tarball` into `install_dir` atomically, write the artifact
  hash to `/etc/<slug>/deployed_hash` (so the heartbeat pump can
  report it), and `systemctl restart <slug>`.

  Public so peer nodes can RPC into it; not intended for direct use
  by the reconciler. Returns `:ok` once the restart was scheduled
  (for self-restart of fusebox, that's the delayed `systemd-run`
  trick; for everything else, an immediate `systemctl restart`).

  The deployed-hash file is the canonical source for the bare-metal
  observed_version reported by `Fusebox.HeartbeatPump`. Without it,
  OpsCenter can't tell which artifact is actually running on the
  bare-metal host (no Firecracker VM = no image path to scan).

  ## B-027 Fix 1: Atomic extraction

  Extracts to a staging directory on the same filesystem (`/opt/`),
  then uses `File.rename/2` (atomic `rename(2)` syscall on same
  filesystem) to swap:

      /opt/fusebox-staging/<hash>/  ← extract here
      /opt/fusebox/                 ← after: rename old → /opt/fusebox-prev
      /opt/fusebox-prev/            ← previous release kept for rollback

  Both source and dest are under `/opt/` (`/dev/md2`), so `rename(2)`
  is atomic. Prevents the 2026-05-25 class of crash where a SIGTERM
  mid-write left zero-byte `.beam` files inside the live install dir.

  ## B-027 Fix 2: Deploy lock

  Acquires an exclusive lock at `/tmp/fusebox-deploy.lock` before
  extracting. Returns `{:error, :deploy_in_progress}` immediately if
  another deploy is already running. The lock file lives on tmpfs so it
  disappears on reboot/service restart. OpsCenter retries on next tick.
  """
  @deploy_lock_path "/tmp/fusebox-deploy.lock"
  @staging_base "/opt/fusebox-staging"

  @spec extract_and_restart(slug(), String.t(), String.t(), hash()) ::
          :ok | {:error, term()}
  def extract_and_restart(slug, tarball, install_dir, artifact_hash) do
    case acquire_deploy_lock(slug) do
      {:ok, lock_fd} ->
        try do
          do_extract_and_restart(slug, tarball, install_dir, artifact_hash)
        after
          :file.close(lock_fd)
          File.rm(@deploy_lock_path)
        end

      {:error, :deploy_in_progress} = err ->
        err
    end
  end

  defp acquire_deploy_lock(slug), do: acquire_deploy_lock(slug, _cleared_stale = false)

  defp acquire_deploy_lock(slug, cleared_stale) do
    File.mkdir_p(Path.dirname(@deploy_lock_path))

    case :file.open(@deploy_lock_path, [:write, :exclusive]) do
      {:ok, fd} ->
        :file.write(fd, "#{slug} pid=#{:os.getpid()} at=#{DateTime.utc_now()}")
        {:ok, fd}

      {:error, :eexist} ->
        # A fusebox SELF-deploy schedules its own restart, so the BEAM dies
        # before the `File.rm(@deploy_lock_path)` cleanup in
        # extract_and_restart runs — the lock survives the restart owned by a
        # now-dead PID. Without a staleness check it blocks EVERY future
        # deploy to this host forever (2026-06-03: host2 pinned to an old
        # fusebox for ~12h). Treat a lock whose writer PID is gone as stale,
        # remove it once, and retry.
        if not cleared_stale and stale_deploy_lock?() do
          Logger.warning(
            "extract_and_restart: clearing stale deploy lock (writer PID dead) slug=#{slug}"
          )

          File.rm(@deploy_lock_path)
          acquire_deploy_lock(slug, true)
        else
          Logger.warning(
            "extract_and_restart: deploy lock held by a live process, returning :deploy_in_progress slug=#{slug}"
          )

          {:error, :deploy_in_progress}
        end

      {:error, reason} ->
        Logger.warning(
          "extract_and_restart: could not open deploy lock (#{inspect(reason)}), proceeding without lock slug=#{slug}"
        )

        {:ok, :no_lock}
    end
  end

  # The lock file content is "<slug> pid=<PID> at=<ISO8601>". The lock is
  # stale iff that PID is no longer alive (Linux: no /proc/<pid>). If the
  # file can't be read or the PID can't be parsed, treat it as stale — the
  # alternative (blocking deploys forever) is strictly worse, and a genuinely
  # in-progress deploy re-creates the lock immediately on its own backend.
  defp stale_deploy_lock? do
    case File.read(@deploy_lock_path) do
      {:ok, content} ->
        case Regex.run(~r/pid=(\d+)/, content) do
          [_, pid] -> not File.dir?("/proc/#{pid}")
          _ -> true
        end

      {:error, _} ->
        true
    end
  end

  defp do_extract_and_restart(slug, tarball, install_dir, artifact_hash) do
    staging_dir = Path.join(@staging_base, artifact_hash)
    prev_dir = "#{install_dir}-prev"

    with :ok <- verify_tarball_hash(tarball, artifact_hash),
         :ok <- File.rm_rf(staging_dir) |> then(&elem(&1, 0)),
         :ok <- File.mkdir_p(staging_dir),
         :ok <- Fusebox.FS.extract_tarball(tarball, staging_dir, strip_components: 1),
         :ok <- Fusebox.FS.chown(staging_dir, slug, slug),
         :ok <- smoke_test_release(slug, staging_dir),
         :ok <- atomic_swap(install_dir, staging_dir, prev_dir),
         :ok <- write_deployed_hash(slug, artifact_hash),
         :ok <- Fusebox.Systemd.action(:restart, slug) do
      # Remove this deploy's staging dir (now empty after the rename); the base
      # belongs to the fusebox role. Leave prev_dir for rollback.
      clean_staging(staging_dir)
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "extract_and_restart: failed slug=#{slug} reason=#{inspect(reason)}; cleaning staging dir"
        )

        File.rm_rf(staging_dir)
        {:error, reason}
    end
  end

  # A bare-metal release replaces the host agent on every listed host. One that
  # cannot start (a musl build on a host without the matching musl libraries
  # fails with "Error relocating beam.smp") would restart-loop on all of them at
  # once, and the unit's integrity check only looks at file headers. So the new
  # release, still in staging, must boot in `eval` mode, load every module (and
  # with them every NIF) and load crypto before it is swapped in.
  @smoke_marker "FUSEBOX_RELEASE_SMOKE_OK"
  @smoke_timeout_s 90

  @doc false
  def smoke_marker, do: @smoke_marker

  # Variables the running release's start script and ERTS export into the
  # agent's environment. The staged release's start script keeps an inherited
  # RELEASE_VSN instead of reading its own, and then looks for its boot files
  # under the running version, so they are all unset for the smoke run.
  @release_env_vars ~w(BINDIR EMU PROGNAME ROOTDIR)

  @doc false
  def smoke_env do
    inherited =
      for {name, _} <- System.get_env(),
          String.starts_with?(name, "RELEASE_") or name in @release_env_vars,
          do: {name, nil}

    inherited ++ [{"RELEASE_DISTRIBUTION", "none"}, {"RELEASE_COOKIE", "release-smoke-test"}]
  end

  @doc false
  def smoke_eval_code do
    """
    bad = for {m, _, _} <- :code.all_available(), r = :code.ensure_loaded(List.to_atom(m)), match?({:error, e} when e in [:on_load_failure, :badfile], r), do: m
    _ = :crypto.info_lib()
    if bad == [], do: IO.puts("#{@smoke_marker}"), else: (IO.puts("modules failed to load: " <> inspect(bad)); System.halt(1))
    """
  end

  @doc false
  @spec smoke_test_release(slug(), Path.t()) :: :ok | {:error, term()}
  def smoke_test_release(slug, release_dir) do
    bin = Path.join([release_dir, "bin", slug])

    if File.regular?(bin) do
      {output, status} =
        System.cmd("timeout", [to_string(@smoke_timeout_s), bin, "eval", smoke_eval_code()],
          env: smoke_env(),
          cd: release_dir,
          stderr_to_stdout: true
        )

      if status == 0 and String.contains?(output, @smoke_marker) do
        :ok
      else
        tail = output |> String.split("\n") |> Enum.take(-15) |> Enum.join("\n")

        Logger.error(
          "smoke_test_release: #{slug} release does not start (exit #{status}): #{tail}"
        )

        {:error, {:release_smoke_failed, status, tail}}
      end
    else
      {:error, {:release_smoke_failed, :no_start_script, bin}}
    end
  end

  @doc false
  @spec clean_staging(Path.t()) :: :ok
  def clean_staging(staging_dir) do
    _ = File.rm_rf(staging_dir)
    :ok
  end

  # B-235 #3: the bare-metal release tarball is content-addressed — its name IS
  # its sha256. Verify content matches BEFORE extracting so a corrupted-in-
  # distribution copy (right size, bad gzip — 2026-06-16 host5) fails with an
  # explicit {:artifact_hash_mismatch, …} the operator can act on, instead of an
  # opaque {:tar_error, "not in gzip format"} that needs a manual md5sum hunt.
  # The /3 backward-compat shim passes "" — skip the check there (no expected hash).
  # Public (@doc false) for unit testing the integrity gate without a deploy.
  @doc false
  def verify_tarball_hash(_tarball, ""), do: :ok

  def verify_tarball_hash(tarball, expected_hash) do
    case sha256_file(tarball) do
      {:ok, ^expected_hash} ->
        :ok

      {:ok, actual} ->
        Logger.error(
          "extract_and_restart: tarball hash mismatch tarball=#{tarball} expected=#{short(expected_hash)} actual=#{short(actual)} — corrupt/partial distribution, refusing to extract"
        )

        {:error, {:artifact_hash_mismatch, expected: expected_hash, actual: actual}}

      {:error, reason} ->
        {:error, {:artifact_hash_unreadable, reason}}
    end
  end

  # Rename old install_dir → prev_dir, then staging → install_dir.
  # Both renames are on the same filesystem (/opt/ = /dev/md2) so the
  # kernel performs them as atomic `rename(2)` calls. If install_dir
  # does not exist yet (first deploy) we skip the first rename.
  defp atomic_swap(install_dir, staging_dir, prev_dir) do
    if File.exists?(install_dir) do
      # Remove any pre-existing prev so the rename below doesn't fail
      # with ENOTEMPTY. Best-effort; if it fails the main rename will
      # also fail and we return the error.
      File.rm_rf(prev_dir)

      case File.rename(install_dir, prev_dir) do
        :ok ->
          case File.rename(staging_dir, install_dir) do
            :ok ->
              :ok

            {:error, reason} ->
              # The new release couldn't be moved in. Attempt to restore
              # the previous one so the service keeps running.
              Logger.error(
                "atomic_swap: staging→install rename failed (#{inspect(reason)}), attempting to restore prev"
              )

              _ = File.rename(prev_dir, install_dir)
              {:error, {:staging_rename_failed, reason}}
          end

        {:error, reason} ->
          {:error, {:prev_rename_failed, reason}}
      end
    else
      # First-ever deploy — no existing install dir to rename away.
      case File.rename(staging_dir, install_dir) do
        :ok -> :ok
        {:error, reason} -> {:error, {:staging_rename_failed, reason}}
      end
    end
  end

  # Backwards-compat shim — older callers (none in tree, but defensive)
  # might invoke /3. Default hash to "" so the file is empty rather than
  # absent; HeartbeatPump treats empty as "no observed_version yet".
  @spec extract_and_restart(slug(), String.t(), String.t()) :: :ok | {:error, term()}
  def extract_and_restart(slug, tarball, install_dir) do
    extract_and_restart(slug, tarball, install_dir, "")
  end

  # /etc/<slug>/deployed_hash is the contract HeartbeatPump reads.
  defp deployed_hash_path(slug), do: Path.join("/etc/#{slug}", "deployed_hash")

  @doc """
  Read the artifact hash a bare-metal `slug` is currently deployed on, from
  `/etc/<slug>/deployed_hash` (written by `extract_and_restart`). Returns the
  trimmed hash, or `nil` if the file is absent/empty/unreadable. Public so a
  peer can be RPC'd for its converged version before a bare-metal apply (B-235).
  """
  @spec deployed_hash(slug()) :: String.t() | nil
  def deployed_hash(slug) when is_binary(slug) do
    case File.read(deployed_hash_path(slug)) do
      {:ok, content} ->
        case String.trim(content) do
          "" -> nil
          hash -> hash
        end

      {:error, _} ->
        nil
    end
  end

  # Mode 0644 (operator-readable) since the hash isn't secret. A
  # write failure logs a warning but does NOT abort the deploy —
  # observability degradation is preferable to deploy failure.
  defp write_deployed_hash(slug, hash) when is_binary(hash) do
    dir = "/etc/#{slug}"
    path = deployed_hash_path(slug)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(path, hash) do
      _ = File.chmod(path, 0o644)
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "apply_version_bare_metal: could not write deployed_hash slug=#{slug} reason=#{inspect(reason)}"
        )

        :ok
    end
  end

  @doc """
  Phase 1 of the phased swap: start a new VM at `(slug, artifact_hash)`
  beside any existing VM for the project. Does NOT touch HAProxy and
  does NOT stop the old VM. The reconciler advances to phase 2
  (`health_check_vm`) on `:ok`; the actuator never collapses both into
  one call.

  Idempotent on `(slug, artifact_hash)`:

    * If the named VM is already running and healthy, returns `:ok`
      immediately (no-op).
    * If a partial start left the VM in a half-state, the underlying
      `start_vm` adapter is responsible for converging it.

  Returns `{:error, reason}` on any failure inside write_env /
  inject_image / start_vm / start_app. The reconciler stays at
  `swap_phase = :swap_start_new` and surfaces `last_swap_error`
  on /drift.
  """
  @spec start_vm_for_version(slug(), hash(), hash() | nil, opts()) :: result()
  def start_vm_for_version(slug, artifact_hash, config_hash, opts \\ [])
      when is_binary(slug) and is_binary(artifact_hash) do
    adapter = adapter(opts)
    # B-200: a reuse-dependent (e.g. my_app_ingest rides my_app's artifact
    # via `artifact_source_slug`) has no tarball of its own — the file lives under
    # the SOURCE slug. Link it under this slug on the fly so the resolution + the
    # `ensure_artifact_on_disk` pre-flight below find it, instead of requiring an
    # operator to hand-create the symlink on every my_app deploy (the
    # 2026-06-14 USPTO ingest strand). Idempotent + best-effort.
    maybe_link_reused_artifact(slug, artifact_hash, opts)
    # FUTURE: default `stop_existing` to `false` once phased swap is the
    # universal path (currently only the reconciler's `swap_start_new`
    # passes `stop_existing: false`; one-shot deploys still default to
    # `true`). Making `false` the default would eliminate the foot-gun
    # where `start_vm_for_version` kills the old VM before the new VM
    # is proven healthy, but requires updating all call sites that
    # expect the old stop-then-start behaviour.
    artifact_path = artifact_path(slug, artifact_hash, opts)
    new_vm_name = vm_name(slug, artifact_hash, placement_of(opts))

    log("start_vm_for_version", slug,
      artifact: short(artifact_hash),
      config: short(config_hash),
      vm: new_vm_name
    )

    LockManager.with_lock(
      {:control_plane, slug},
      @apply_version_lock_timeout_ms,
      @control_plane_lock_opts,
      fn ->
        t0 = System.monotonic_time(:millisecond)

        result =
          cond do
            # B-115: honour the documented idempotency contract (§3.4.1).
            # The named VM is content-addressed, so if a firecracker process
            # with this exact name is already running, this artifact is
            # already started — return :ok without rm-rf'ing + re-copying its
            # rootfs. Without this, a re-dispatch (e.g. after the OpsCenter
            # 90s RPC timeout fired while a multi-GB cold copy on HDD md2 was
            # still running) tore down the just-booted VM and re-copied,
            # driving the 2026-06-07 retry-copy thrash. The lock serialises a
            # genuinely in-flight first copy; this short-circuits the retry
            # once that copy has produced a running VM.
            vm_already_running?(adapter, new_vm_name) ->
              log("start_vm_for_version idempotent no-op — VM already running", slug,
                vm: new_vm_name,
                artifact: short(artifact_hash)
              )

              :ok

            true ->
              do_start_vm_for_version(
                adapter,
                slug,
                artifact_hash,
                artifact_path,
                new_vm_name,
                opts
              )
          end

        # B-005: emit [:fusebox, :vm, :start] from the control-plane level so
        # the swap orchestration outcome is visible (the lower-level vm.ex emit
        # only fires when the firecracker process successfully boots — it misses
        # image-inject or start_app failures).
        {outcome, reason} =
          case result do
            :ok -> {:ok, nil}
            {:error, r} -> {:error, r}
          end

        # B-445 §A: `project_slug`/`vm_name`/`server_name`/`placement_name` added
        # so ops_center can persist this as the `:total` span next to the
        # per-step rows. `slug` is kept for wire compatibility with any consumer
        # (or in-flight buffered batch) still reading the old key.
        :telemetry.execute(
          [:fusebox, :vm, :start],
          %{duration_ms: System.monotonic_time(:millisecond) - t0},
          Map.merge(
            step_ctx(slug, artifact_hash, new_vm_name, opts),
            %{slug: slug, outcome: outcome, reason: reason}
          )
        )

        result
      end
    )
  end

  # The actual start sequence, run only when the target VM is not already
  # running (B-115). Extracted from start_vm_for_version so the idempotency
  # short-circuit reads cleanly.
  defp do_start_vm_for_version(adapter, slug, artifact_hash, artifact_path, new_vm_name, opts) do
    # B-445 §A: `swap_start_new` is 85-90% of a swap's wall-clock (p50 143s /
    # p90 380s, measured over 7 days of converged swaps on 2026-07-28) and
    # until now it emitted exactly ONE whole-call span, so the phase was
    # opaque. Each step below is timed individually; ops_center persists them
    # to `vm_start_steps`. `step: :total` on the outer event lets
    # sum(parts) ≈ total catch anything still unnamed.
    ctx = step_ctx(slug, artifact_hash, new_vm_name, opts)

    with :ok <-
           timed_step(:ensure_artifact, ctx, fn -> ensure_artifact_on_disk(artifact_path) end),
         :ok <-
           timed_step(:stop_others, ctx, fn ->
             maybe_stop_other_vms(adapter, slug, new_vm_name, opts)
           end),
         :ok <-
           timed_step(:write_env, ctx, fn ->
             keep_env_before_start(slug, artifact_hash, opts)
             adapter.write_env(slug, opts)
           end),
         {:ok, _} <-
           timed_step(:inject_image, ctx, fn ->
             adapter.inject_image(slug, artifact_hash, artifact_path, opts)
           end),
         {:ok, _vm} <-
           timed_step(:start_vm, ctx, fn ->
             adapter.start_vm(new_vm_name, slug, artifact_path, opts)
           end),
         :ok <-
           timed_step(:start_app, ctx, fn -> start_app(adapter, new_vm_name, slug, opts) end) do
      log("start_vm_for_version ok", slug, vm: new_vm_name, artifact: short(artifact_hash))
      # B-080 #2: ops_center can't rely on its own in-VM HAProxyDeriver
      # during its own swap (old deriver reaped, new one not yet synced).
      # Pre-stage the local be_ops_center backend host-side. Best-effort:
      # never fail the start over it — the in-VM deriver remains primary.
      _ = maybe_register_ops_center_backend(slug, opts)
      # B-087 (Phase 1): a new tenant web VM is now in kernel truth. Nudge the
      # PEER edges to repoint their (about-to-be) stale slot to it at once,
      # rather than waiting for the ≤15s pump. No-op unless enabled; never fails
      # the start.
      _ = maybe_nudge_backend_repoint(slug)
      :ok
    else
      {:error, _} = err ->
        Logger.warning("start_vm_for_version failed",
          slug: slug,
          vm: new_vm_name,
          artifact: short(artifact_hash),
          reason: inspect(elem(err, 1))
        )

        err
    end
  end

  # B-445 §A: shared metadata for every start-step event of one VM start.
  #
  # `project_slug` (not `slug`) is the key ops_center's TelemetryHandler reads
  # — `fusebox_scope/1` has always looked for `project_slug` while the
  # whole-call `[:fusebox, :vm, :start]` event emitted `slug`, so that event's
  # SLI scope silently resolved to `:unknown`. New events use the key the
  # consumer expects; the old event keeps `slug` for wire compatibility and
  # ops_center now accepts either.
  defp step_ctx(slug, artifact_hash, vm_name, opts) do
    %{
      project_slug: slug,
      hash: artifact_hash,
      vm_name: vm_name,
      placement_name: placement_of(opts) || "default",
      server_name: local_server_name()
    }
  end

  defp local_server_name do
    Application.get_env(:fusebox, Fusebox.HeartbeatPump, [])[:server_name] ||
      System.get_env("SERVER_NAME")
  end

  # B-445 §A: run one start step, emit its duration, return its result
  # untouched.
  #
  # Instrumentation must never change the behaviour of the thing it measures,
  # so: the result passes through verbatim (the caller's `with` still sees the
  # exact same term), a raise propagates after the timing is emitted rather
  # than being swallowed (a crashed step is a real failure and must not be
  # converted into a silent one), and `:telemetry.execute/3` failures cannot
  # reach the caller.
  defp timed_step(step, ctx, fun) do
    t0 = System.monotonic_time(:millisecond)

    try do
      result = fun.()
      emit_step(step, ctx, t0, outcome_of(result))
      result
    rescue
      e ->
        emit_step(step, ctx, t0, {:error, Exception.message(e)})
        reraise e, __STACKTRACE__
    end
  end

  defp outcome_of(:ok), do: {:ok, nil}
  defp outcome_of({:ok, _}), do: {:ok, nil}
  defp outcome_of({:error, reason}), do: {:error, inspect(reason)}
  defp outcome_of(_other), do: {:ok, nil}

  defp emit_step(step, ctx, t0, {outcome, reason}) do
    :telemetry.execute(
      [:fusebox, :vm, :start_step],
      %{duration_ms: System.monotonic_time(:millisecond) - t0},
      Map.merge(ctx, %{step: step, outcome: outcome, reason: reason})
    )
  catch
    _, _ -> :ok
  end

  # B-115: ask the adapter whether this exact VM is already running.
  # Optional callback — adapters that don't implement it (e.g. older test
  # fakes) are treated as "unknown → proceed", preserving prior behaviour.
  # Any error observing kernel state is also "proceed" (fail-safe: a false
  # negative just does the normal start; a false positive would skip a
  # needed start, so we only short-circuit on a confident `true`).
  defp vm_already_running?(adapter, name) do
    function_exported?(adapter, :vm_running?, 1) and adapter.vm_running?(name) == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @doc """
  Phase 2 of the phased swap: probe `/health` on the named VM exactly
  once. Idempotent (a single GET; no retries — retry is the
  reconciler's job by re-firing the decision next tick). Returns
  `:ok` only if the VM responds with HTTP 200 inside the timeout.
  """
  @spec health_check_vm(slug(), hash(), opts()) :: result()
  def health_check_vm(slug, artifact_hash, opts \\ [])
      when is_binary(slug) and is_binary(artifact_hash) do
    adapter = adapter(opts)
    target_vm = vm_name(slug, artifact_hash, placement_of(opts))

    # B-065: allow the adapter to retry the health check with back-off
    # for up to 30 seconds. New VMs take 2-5 seconds after beam start
    # for Phoenix to bind the http port — single-shot probes at
    # health_budget_ms: 0 cause the reconciler to loop indefinitely
    # on econnrefused (2026-06-02 wiki/cafemanager/ops_center outage).
    budget_opts = Keyword.put(opts, :health_budget_ms, 30_000)

    case adapter.health_check(target_vm, budget_opts) do
      :ok ->
        log("health_check_vm ok", slug, vm: target_vm)
        :ok

      {:error, _} = err ->
        Logger.warning("health_check_vm failed",
          slug: slug,
          vm: target_vm,
          reason: inspect(elem(err, 1))
        )

        err
    end
  end

  @doc """
  Host-truth VM liveness: is a Firecracker VM for `slug` actually running on
  THIS host per the kernel-confirmed `VMRegistry` — independent of the guest
  app's heartbeat/health?

  This is the host-truth gate for the reconciler's stale-heartbeat self-heal
  (B-122 #4). A stale *guest* heartbeat must not be read as "VM missing" and
  trigger a destructive recreate-swap when the host can plainly see the VM is
  up — the 2026-06-08 build_agent flap, where a recreate-swap's own ~80s boot
  window (a heartbeat gap) was treated as a missing VM and re-swapped, looping
  the only builder.

  Returns `true` only when a running VM whose name maps to `slug` is present in
  the registry. Any uncertainty — no match, registry error — returns `false`,
  so the caller **fail-SAFE**s toward its existing behavior (swap) and never
  suppresses self-healing of a genuinely-gone VM.
  """
  @spec vm_running?(slug(), opts()) :: boolean()
  def vm_running?(slug, _opts \\ []) when is_binary(slug) do
    node()
    |> Fusebox.VMRegistry.list_on_node()
    |> Enum.any?(fn vm ->
      name = to_string(vm[:name] || Map.get(vm, :name) || "")

      Fusebox.HeartbeatPump.slug_from_vm_name(name) == slug and
        (vm[:status] || Map.get(vm, :status)) == :running
    end)
  rescue
    e ->
      Logger.warning("vm_running? check failed (fail-safe: false)",
        slug: slug,
        error: Exception.message(e)
      )

      false
  end

  @doc """
  Phase 5 of the phased swap (the reaper): stop the named VM. Used
  to retire the OLD VM after the swap drained, AND used by the
  reconciler's `:swap_rollback` branch to retire the NEW VM if
  health-check failed.

  Idempotent: stopping a VM that's already gone returns `:ok`.
  Stopping a name that never existed returns `:ok`.

  ## `:ok` means the VM is gone, verified (B-1057)

  This is the one primitive whose caller acts irreversibly on its answer:
  `swap_reap_old` treats `:ok` as "the old VM is retired" and closes the swap.
  So `:ok` must mean the VM is *gone*, not that the call did not raise.

  Before B-1057 it meant neither. `{:error, :not_found}` — which the adapter
  derives from a process-registry lookup, i.e. "nothing is tracking this name" —
  was mapped straight to `:ok` here and in `DefaultAdapter.stop_vm/1`. On
  2026-08-11 host4 had 7 of 9 running VMs missing from that registry (B-1059);
  reaps returned `:ok`, swaps closed, and two old VMs kept running for 12 h and
  40 h until the host ran out of memory and OOM-killed a my_app ingest VM.

  Now the outcome is verified against kernel truth (§1.4) after the stop, in the
  same shape as B-977's HAProxy gate: a stop whose target is still in `/proc`
  returns `{:error, {:still_running, vm}}`, the phase does NOT advance, and the
  next tick retries the idempotent stop. "I could not look" and "I looked and it
  is gone" no longer collapse into the same answer (§1.6, §2.12).
  """
  @spec stop_vm_for_version(slug(), hash(), opts()) :: result()
  def stop_vm_for_version(slug, artifact_hash, opts \\ [])
      when is_binary(slug) and is_binary(artifact_hash) do
    adapter = adapter(opts)
    target_vm = vm_name(slug, artifact_hash, placement_of(opts))

    log("stop_vm_for_version", slug, vm: target_vm)

    # B-633: connection-aware reap. Before stopping the old VM, drain its
    # HAProxy server (stop new traffic, let in-flight requests finish) up to a
    # bounded budget. No-op when :tenant_conn_drain_budget_ms is 0 (default).
    maybe_conn_drain(slug, target_vm)

    # B-1004: let the guest shut down ORDERLY before we destroy it, so its
    # supervision tree runs `terminate/2` and the app releases what it holds —
    # most visibly its DB pool, whose sockets are otherwise never FIN'd and leak
    # a PgBouncer client slot per dead VM (host4: 1000/1000 max_client_conn
    # over 57 days → myapp.com 503). Bounded and fail-open: any outcome falls
    # through to stop_vm below, so an unreachable or wedged guest cannot block a
    # reap.
    maybe_stop_app(adapter, target_vm, slug, opts)

    t0 = System.monotonic_time(:millisecond)

    result =
      case adapter.stop_vm(target_vm) do
        :ok ->
          verify_stopped(adapter, slug, target_vm)

        {:error, :not_found} ->
          verify_stopped(adapter, slug, target_vm)

        {:error, _} = err ->
          Logger.warning("stop_vm_for_version failed",
            slug: slug,
            vm: target_vm,
            reason: inspect(elem(err, 1))
          )

          err
      end

    # B-005: emit [:fusebox, :vm, :stop] for observability.
    {outcome, reason} =
      case result do
        :ok -> {:ok, nil}
        {:error, r} -> {:error, r}
      end

    :telemetry.execute(
      [:fusebox, :vm, :stop],
      %{duration_ms: System.monotonic_time(:millisecond) - t0},
      %{slug: slug, hash: artifact_hash, outcome: outcome, reason: reason}
    )

    # B-087 (Phase 1): the old VM is gone, so any peer edge still pointing its
    # slot at this reaped IP is now serving a dead backend. Nudge the peers to
    # repoint to the live (new) web VM from kernel truth immediately. No-op
    # unless enabled.
    if outcome == :ok, do: maybe_nudge_backend_repoint(slug)
    if outcome == :ok, do: settle_env_after_stop(slug, artifact_hash, opts)

    result
  end

  # A start writes the incoming version's env before the VM boots. When
  # OpsCenter rolls that swap back it only stops the new VM, so the file kept
  # naming the failed version: the control-plane watchdog booted it after a
  # host reboot, and the heartbeat reported the surviving VM with the new
  # CONFIG_HASH. So a start keeps the env it replaces (same mode, next to it),
  # and stopping that version puts it back while the VM it names still runs.
  # Best effort: neither step ever fails a start or a stop.
  defp keep_env_before_start(slug, artifact_hash, opts) do
    with content when is_binary(content) <- Keyword.get(opts, :env_content),
         path = env_file_path(slug, opts),
         {:ok, current} <- File.read(path),
         running when is_binary(running) and running != artifact_hash <-
           env_artifact_hash(current) do
      case Fusebox.SecureFile.write(env_backup_path(path, artifact_hash), current) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("could not keep the env replaced by this start",
            slug: slug,
            reason: inspect(reason)
          )
      end
    end

    :ok
  end

  defp settle_env_after_stop(slug, artifact_hash, opts) do
    path =
      Keyword.get(opts, :env_file) ||
        Fusebox.HeartbeatPump.env_file_path(slug, placement_of(opts))

    backup = env_backup_path(path, artifact_hash)

    with {:ok, previous} <- File.read(backup) do
      with {:ok, current} <- File.read(path),
           ^artifact_hash <- env_artifact_hash(current),
           previous_hash when is_binary(previous_hash) <- env_artifact_hash(previous),
           true <- named_vm_running?(vm_name(slug, previous_hash, placement_of(opts)), opts),
           :ok <- Fusebox.SecureFile.write(path, previous) do
        Logger.warning(
          "stopped #{short(artifact_hash)} while #{short(previous_hash)} still runs: rolled-back start, " <>
            "env file restored to the running version",
          slug: slug,
          path: path
        )
      end

      _ = File.rm(backup)
    end

    :ok
  end

  defp env_backup_path(path, artifact_hash),
    do: "#{path}.before-#{String.slice(artifact_hash, 0, 12)}"

  defp env_artifact_hash(content) do
    case Regex.run(~r/^ARTIFACT_HASH=["']?([0-9a-f]{64})/m, content) do
      [_, hash] -> hash
      _ -> nil
    end
  end

  # Fail-safe: any doubt means "not running", so the env is left as it is.
  defp named_vm_running?(name, opts) do
    case Keyword.get(opts, :vm_running?) do
      fun when is_function(fun, 1) ->
        fun.(name)

      _ ->
        node()
        |> Fusebox.VMRegistry.list_on_node()
        |> Enum.any?(fn vm ->
          to_string(vm[:name] || "") == name and vm[:status] == :running
        end)
    end
  rescue
    _ -> false
  end

  # B-1057: confirm the reap TOOK before reporting it did.
  #
  # A stop is not instantaneous — `systemctl stop` returns once the unit is down,
  # but the firecracker process can linger in `/proc` for a moment after — so a
  # single immediate scan would produce false `:still_running`. Poll to a small
  # budget and only then call it a failure. Verification is deliberately cheap:
  # `vm_running?/1` is a `/proc` scan, no RPC, no lock.
  #
  # An adapter without `vm_running?/1` (a hand-rolled test double) is trusted as
  # before — this must not turn "the fake said :ok" into a hard error.
  @verify_stopped_budget_ms 5_000
  @verify_stopped_interval_ms 250

  defp verify_stopped(adapter, slug, vm_name) do
    if function_exported?(adapter, :vm_running?, 1) do
      deadline = System.monotonic_time(:millisecond) + verify_stopped_budget_ms()
      do_verify_stopped(adapter, slug, vm_name, deadline)
    else
      :ok
    end
  end

  defp do_verify_stopped(adapter, slug, vm_name, deadline) do
    cond do
      not adapter.vm_running?(vm_name) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        Logger.error(
          "stop_vm_for_version returned but #{vm_name} is STILL RUNNING in the kernel " <>
            "after #{verify_stopped_budget_ms()}ms — refusing to report :ok (B-1057). " <>
            "The phase will not advance; the next tick retries the idempotent stop.",
          slug: slug,
          vm: vm_name
        )

        {:error, {:still_running, vm_name}}

      true ->
        Process.sleep(@verify_stopped_interval_ms)
        do_verify_stopped(adapter, slug, vm_name, deadline)
    end
  end

  defp verify_stopped_budget_ms do
    Application.get_env(:fusebox, :verify_stopped_budget_ms, @verify_stopped_budget_ms)
  end

  # B-633: put the old VM's HAProxy server into :drain and wait (bounded) for its
  # in-flight sessions to finish before the reap severs them. Gated off by default
  # (:tenant_conn_drain_budget_ms = 0). Best-effort: a missing IP / server / socket
  # never blocks the reap.
  # B-1004. Optional adapter callback, so the test adapters (which implement the
  # behaviour directly) need no change and simply skip the step.
  defp maybe_stop_app(adapter, vm_name, slug, opts) do
    cond do
      Fusebox.Config.app_stop_budget_ms() == 0 ->
        :ok

      not function_exported?(adapter, :stop_app, 3) ->
        :ok

      true ->
        _ = adapter.stop_app(vm_name, slug, opts)
        :ok
    end
  rescue
    # Belt: the callback is already fail-open internally, but a reap must not be
    # blocked by anything this step does.
    _ -> :ok
  end

  defp maybe_conn_drain(slug, vm_name) do
    budget = conn_drain_budget_ms()

    if budget > 0 do
      case VM.ip(vm_name) do
        {:ok, ip} ->
          outcome = Fusebox.HAProxyRuntime.drain_ip("be_#{slug}", ip, budget)

          log("stop_vm_for_version conn-drain", slug, vm: vm_name)

          :telemetry.execute(
            [:fusebox, :tenant_backend, :conn_drain],
            %{budget_ms: budget},
            %{slug: slug, ip: ip, outcome: outcome}
          )

        _ ->
          :ok
      end
    end

    :ok
  end

  defp conn_drain_budget_ms,
    do: Application.get_env(:fusebox, :tenant_conn_drain_budget_ms, 0)

  @doc """
  Push a fresh one-shot boot token into an already-running VM's rootfs
  (`/run/ops/boot-token`, tmpfs, mode 0600).

  This is the out-of-band refresh path for B-069. The reconciler issues a
  boot token at `start_vm_for_version` time, but a VM whose *first*
  bootstrap fails before the token TTL lapses (e.g. the OpsCenter front
  door is down) can never self-heal: heart re-execs `bin/<release> daemon`
  in-VM — it does NOT route back through Fusebox — so each restart re-reads
  the same now-expired token file. OpsCenter's `BootTokenRefresher` rotates
  the token and calls this to re-stage a live token on the running VM, so
  the next heart-driven bootstrap attempt succeeds once the dependency
  recovers. The short TTL is preserved (a leaked old token still dies on
  schedule); only the VM that Fusebox confirms running gets the fresh one.

  Idempotent: writing the same path twice is a no-op-equivalent overwrite.
  Derives the VM name from `(slug, artifact_hash)` so the naming scheme
  stays Fusebox's contract (mirrors every other ControlPlane primitive).
  """
  @spec push_boot_token(slug(), hash(), String.t(), opts()) :: result()
  def push_boot_token(slug, artifact_hash, token, opts \\ [])
      when is_binary(slug) and is_binary(artifact_hash) and is_binary(token) do
    target_vm = vm_name(slug, artifact_hash, placement_of(opts))
    log("push_boot_token", slug, vm: target_vm)
    # `:pusher` is an injection seam for tests; production uses the real
    # SSH-backed Fusebox.Env.push_boot_token/2.
    pusher = Keyword.get(opts, :pusher, &Fusebox.Env.push_boot_token/2)
    pusher.(target_vm, token)
  end

  @doc """
  Phase 3 of the phased swap: force HAProxy to assemble and reload the
  latest service config so the new VM's backend is picked up atomically.

  Relies on the OpsCenter `HAProxyDeriver` having already written the
  correct service snippet with the new VM's pool IP via
  `Fusebox.HAProxy.register_service/1`. This function does NOT construct
  the service definition — it only assembles + reloads the already-written
  snippets. The HAProxyDeriver writes on every heartbeat and every
  reconciler tick, so the snippet should already reflect the new VM.

  Idempotent and locked against concurrent writes. Safe to call at any
  point in the swap lifecycle. Returns `:ok` on successful assembly +
  reload; `{:error, reason}` on config validation failure or reload error.

  See B-028 (swap HAProxy atomicity gate) + B-050 (transition window closed).
  """
  @spec haproxy_converge(slug(), hash(), opts()) :: result()
  def haproxy_converge(slug, target_hash, opts) do
    log("haproxy_converge", slug, target: short(target_hash))

    # B-051 follow-up: during a phased swap, the new VM was started and
    # health-checked but NEVER registered in HAProxy. The swap_haproxy_converge
    # phase just called assemble_and_reload() which only reloaded the stale
    # config still pointing at old IPs. This produced a 503 window until some
    # external mechanism (or the VM self-registration) caught up.
    #
    # Fix: look up the new VM's IP and register it in HAProxy BEFORE the reload.
    # By the time this phase runs, swap_health_check_new has already confirmed
    # the VM is healthy — so we're only exposing a proven-good backend.
    vm_name = vm_name(slug, target_hash, placement_of(opts))

    with {:ok, ip} <- VM.ip(vm_name) do
      domains = Keyword.get(opts, :domains, [])
      port = Keyword.get(opts, :health_port, 4000)
      service_id = Keyword.get(opts, :haproxy_service_id, slug)

      # B-229 #2: register the FULL membership (this host's new VM + the existing
      # peer slot at its CURRENT address), not just the new VM. Passing only
      # ["http://new_ip"] collapses be_<slug> to one server — a membership change
      # vs the on-disk 2-server config — which forces a file reassemble + reload
      # (HAProxy.can_use_runtime_api? requires identical server labels). A reload
      # resets EVERY server (s4 AND s5) to checking-DOWN for ~rise*inter (~10s),
      # so both slots are down together → both edges 503 (wiki/myapp swaps,
      # 2026-06-21). With both labels present it takes the no-reload runtime path,
      # and sync_servers only `set server addr`s the slot whose address actually
      # changed (the local one) — the peer is untouched and serves throughout.
      servers = swap_server_urls("be_#{slug}", ip, port)

      service_def = %{
        id: service_id,
        name: slug,
        servers: servers,
        domains: domains,
        tls: true,
        health_check: %{
          path: Keyword.get(opts, :health_path, "/health"),
          interval: "5s",
          timeout: "3s"
        }
      }

      case HAProxy.register_service(service_def) do
        :ok ->
          log("haproxy_converge ok", slug, target: short(target_hash))
          :ok

        # B-979: `register_service` now verifies its own work against
        # `show servers state` before claiming success, and this is the boundary
        # where that verdict has to survive. On 2026-08-07 the host KNEW the write
        # had not taken — it logged the failure locally every 30 s — and this RPC
        # still handed `:ok` back to OpsCenter's `swap_wait_haproxy` gate, which
        # released `swap_reap_old` and killed the only VM behind host5's edge.
        # The information existed on the host and was thrown away at the edge.
        # An error here holds the swap at `:swap_wait_haproxy` (B-977) instead —
        # a stalled deploy, not a 17-minute blackout and a six-project recreate
        # storm.
        {:error, {:did_not_take, detail}} ->
          Logger.error("haproxy_converge did NOT take — refusing to report convergence",
            slug: slug,
            target: short(target_hash),
            detail: inspect(detail)
          )

          {:error, {:did_not_take, detail}}

        {:error, reason} ->
          Logger.warning("haproxy_converge HAProxy registration failed",
            slug: slug,
            target: short(target_hash),
            reason: inspect(reason)
          )

          {:error, reason}
      end
    else
      {:error, reason} ->
        Logger.warning("haproxy_converge failed to get VM IP",
          slug: slug,
          target: short(target_hash),
          vm: vm_name,
          reason: inspect(reason)
        )

        {:error, {:vm_ip_unavailable, reason}}
    end
  end

  # B-229 #2: full desired server set for a swap converge — the existing peer
  # slot(s) (kept at their CURRENT address so sync_servers leaves them untouched)
  # plus this host's new VM. Reading the live backend means we never collapse
  # membership (→ reload → both-down 503). Falls back to just the new VM on a
  # fresh/unknown backend (first deploy — a reload there is harmless, no traffic
  # yet).
  defp swap_server_urls(backend, new_ip, new_port) do
    case Fusebox.HAProxyRuntime.list_servers(backend) do
      {:ok, current} when current != [] ->
        merge_swap_servers(current, new_ip, new_port)

      _ ->
        ["http://#{new_ip}:#{new_port}"]
    end
  end

  # Pure merge: drop the slot on the same fc-bridge host as the new VM (the local
  # slot being repointed), keep peer slots at their current address, append the
  # new VM. Exposed for tests.
  @doc false
  @spec merge_swap_servers([map()], String.t(), pos_integer()) :: [String.t()]
  def merge_swap_servers(current, new_ip, new_port) do
    peers =
      current
      |> Enum.reject(fn s -> same_fc_host?(Map.get(s, :addr), new_ip) end)
      |> Enum.filter(&resolvable_peer?/1)
      |> Enum.map(fn s -> "http://#{s.addr}:#{s.port}" end)

    peers ++ ["http://#{new_ip}:#{new_port}"]
  end

  # A Runtime-API server slot is usable as a peer backend URL only if it carries
  # a real address AND a real port. `HAProxyRuntime.list_servers` maps HAProxy's
  # `-` (no port) to 0 for a slot that is mid-reconfiguration during a swap;
  # building `http://addr:0` from it renders an invalid `server sN addr:0` line,
  # which HAProxy rejects as a FATAL config ("neither service port nor check
  # port") — one bad backend then wedges EVERY reload on the host (the my_app
  # swap stall + fleet-wide stale-backend 503, 2026-07-09; the aggressive
  # deep-orphan reaper of B-482 widened the transient window). Dropping the
  # transient peer keeps the converge valid (the local new VM + any good peers);
  # the peer re-registers itself on its next converge/heartbeat.
  defp resolvable_peer?(%{addr: addr, port: port}),
    do: is_binary(addr) and addr not in ["", "-"] and is_integer(port) and port > 0

  defp resolvable_peer?(_), do: false

  defp same_fc_host?(addr_a, addr_b) do
    a = fc_third_octet(addr_a)
    a != nil and a == fc_third_octet(addr_b)
  end

  defp fc_third_octet(ip), do: Fusebox.BackendRepointer.fc_octet(ip)

  @doc """
  Apply a new config to the running VM (env regen + restart). Does
  not change the image. Faster than `apply_version/4`.

  ## The env write is REVERSIBLE (B-871)

  OpsCenter derives `observed_config_hash` from the on-disk env file, and its
  reconciler treats `observed == desired` as convergence. So the env file is not
  merely an input here — it is the *evidence* that a VM is running this config.

  Writing it before a restart that then fails leaves that evidence lying: a new
  hash on disk beside a VM still running the old environment. OpsCenter reads
  it, declares the placement converged, and stops trying. That is how the
  my_app ingest placement sat on stale env after its registry-A pull config was
  restored on 2026-08-01 — the config looked applied and was not.

  So the previous file is captured first and put back if the restart or the
  health check fails. On success the new file stands; on failure the on-disk
  hash still describes what the VM is actually running, and OpsCenter retries
  because it still sees drift. `observed_config_hash` means "a VM booted with
  this" again, which is what B-175 assumed when it made the apply path the file's
  single writer.
  """
  @spec apply_config(slug(), hash() | nil, opts()) :: result()
  def apply_config(slug, config_hash, opts \\ []) when is_binary(slug) do
    adapter = adapter(opts)

    log("apply_config", slug, config: short(config_hash))

    LockManager.with_lock(
      {:control_plane, slug},
      @apply_config_lock_timeout_ms,
      @control_plane_lock_opts,
      fn ->
        with {:ok, vm} <- locate_vm(adapter, slug, opts) do
          previous = capture_env(slug, opts)

          # B-51: a config-only apply keeps the running version, so the schema
          # is migrated already; migrate only when the database settings moved.
          opts =
            Keyword.put(
              opts,
              :run_migrations,
              migrate_for_config?(previous_bytes(previous), opts[:env_content], opts)
            )

          with :ok <- adapter.write_env(slug, opts),
               :ok <-
                 adapter.restart_vm(
                   vm.name,
                   Keyword.put_new(opts, :timeout, @apply_config_restart_timeout_ms)
                 ),
               :ok <- config_health_gate(adapter, vm.name, opts) do
            log("apply_config ok", slug, vm: vm.name)
            :ok
          else
            {:error, reason} = err ->
              restore_env(previous, slug, reason)
              err
          end
        else
          {:error, _} = err -> err
        end
      end
    )
  end

  # B-899, manifest §2.8 (fusebox is a primitive library, not a controller — the
  # CONTROL PLANE decides, exactly as it already does for `:run_migrations`).
  #
  # An http-less placement serves no HTTP on `health_port`: my_app's
  # ingest/build/parse/compute and build_agent all run `health_check_strategy:
  # :heartbeat` and self-report over the heartbeat instead. The gate below can
  # therefore NEVER pass for them — so `apply_config` failed on every attempt,
  # rolled the env back, left `observed_config_hash` describing the old config,
  # and OpsCenter's reconciler re-dispatched it forever. Four of my_app's six
  # placements sat in that livelock on 2026-08-04, each cycle restarting a live
  # VM and burning ~99s of the (single-threaded) Reconciler.Loop.
  #
  # B-278 #2 / B-141 fixed exactly this shape for the phased swap — `SwapBook`
  # skips the `swap_wait_haproxy` gate for http-less projects, and
  # `swap_health_check_new` branches to a heartbeat gate — and never reached
  # apply_config. Third instance of a fix landing on one half of a pair (cf.
  # B-886, and the B-065 budget above).
  #
  # `:none` does NOT mean unverified. `restart_vm/2` is `VM.restart_app`, which
  # already stops, migrates, respawns the daemon and holds a stability window
  # before returning — the same evidence the swap path has before ITS heartbeat
  # gate. Beyond that, an app that dies later stops heartbeating and OpsCenter's
  # HeartbeatWatchdog degrades it to `:down`, which the reconciler recovers via
  # `recreate_app_dead`. What is given up is the INLINE env rollback for these
  # placements; what is bought is that they can converge at all.
  #
  # Absent the opt this is `:http` — today's behaviour, byte-identical.
  defp config_health_gate(adapter, vm_name, opts) do
    case Keyword.get(opts, :health_gate, :http) do
      :none ->
        Logger.debug("apply_config: http-less placement, skipping the HTTP health gate",
          vm: vm_name
        )

        :ok

      _http ->
        health_check(adapter, vm_name, opts)
    end
  end

  # Snapshot the env file so a failed apply can undo its own write. Returns a
  # token describing what to put back, never raises.
  #
  # `:no_write` when OpsCenter passed no `:env_content` — `write_env/2` is then a
  # no-op, so there is nothing to undo. `:unreadable` when the file exists but we
  # could not read it: we must NOT guess, because restoring wrong bytes is worse
  # than leaving the new ones.
  @doc """
  B-51: whether a config apply runs `bin/migrate`. The control plane sends
  `migrate_if_env_changed: prefixes`: a config-only apply keeps the running
  version, so migrate only when an env key starting with one of the prefixes
  differs between the previous env and the new one, or when there is no
  readable previous env. Without it, `:run_migrations` (default true) decides.
  """
  @spec migrate_for_config?(String.t() | nil, String.t() | nil, keyword()) :: boolean()
  def migrate_for_config?(previous, new, opts) do
    case Keyword.get(opts, :migrate_if_env_changed) do
      prefixes when is_list(prefixes) and prefixes != [] ->
        is_nil(previous) or is_nil(new) or env_keys(previous, prefixes) != env_keys(new, prefixes)

      _ ->
        Keyword.get(opts, :run_migrations, true)
    end
  end

  defp env_keys(content, prefixes) do
    content
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    |> Enum.map(&String.replace_prefix(&1, "export ", ""))
    |> Enum.flat_map(fn line ->
      case String.split(line, "=", parts: 2) do
        [key, value] -> [{String.trim(key), value}]
        _ -> []
      end
    end)
    |> Enum.filter(fn {key, _} -> String.starts_with?(key, prefixes) end)
    |> Map.new()
  end

  defp previous_bytes({:restore, _path, bytes}), do: bytes
  defp previous_bytes(_), do: nil

  defp capture_env(slug, opts) do
    case Keyword.get(opts, :env_content) do
      nil ->
        :no_write

      _content ->
        path = env_file_path(slug, opts)

        case File.read(path) do
          {:ok, bytes} -> {:restore, path, bytes}
          {:error, :enoent} -> {:remove, path}
          {:error, _reason} -> :unreadable
        end
    end
  end

  defp restore_env(:no_write, _slug, _reason), do: :ok
  defp restore_env(:unreadable, _slug, _reason), do: :ok

  defp restore_env({:restore, path, bytes}, slug, reason) do
    case Fusebox.SecureFile.write(path, bytes) do
      :ok ->
        Logger.warning(
          "apply_config failed (#{inspect(reason)}) — env file rolled back so observed_config_hash " <>
            "keeps describing the RUNNING config and the reconciler retries",
          slug: slug,
          path: path
        )

        :ok

      {:error, write_error} ->
        # The dangerous state: the new hash is on disk but the VM never took it,
        # so OpsCenter will read convergence that did not happen. Loud on purpose.
        Logger.error(
          "apply_config failed (#{inspect(reason)}) AND the env rollback failed " <>
            "(#{inspect(write_error)}) — #{path} now advertises a config the VM is NOT running; " <>
            "OpsCenter may false-converge this placement (B-871)",
          slug: slug,
          path: path
        )

        :ok
    end
  end

  defp restore_env({:remove, path}, slug, reason) do
    _ = File.rm(path)

    Logger.warning(
      "apply_config failed (#{inspect(reason)}) — removed the env file we had just created " <>
        "(none existed before) so no stale convergence evidence is left behind",
      slug: slug,
      path: path
    )

    :ok
  end

  # Mirrors DefaultAdapter.env_file_path/2 — the per-placement path OpsCenter
  # hands over (`/etc/firecracker/<slug>-<placement>.env`), else the per-slug
  # default.
  defp env_file_path(slug, opts) do
    Keyword.get(opts, :env_file) || Path.join(Fusebox.Config.env_dir(), "#{slug}.env")
  end

  @doc """
  Register a build artifact at the canonical content-addressed path.

  Streams sha256 of `source_path`, computes the target path
  `<artifact_dir>/<slug>/<sha256_hex>.ext4`, and copies the file there.

  Idempotent: if the target already exists with a matching hash, the
  copy is skipped. A re-hash after copy defends against silent
  corruption. The build agent's distribution to other servers is
  handled separately by Fusebox's file-transfer code.

  ## Options

    * `:artifact_dir` — overrides the default artifact root, primarily
      useful in tests.
    * `:expected_files` — a list of absolute paths (within the image
      filesystem) that MUST exist for the artifact to be considered
      valid. When provided, the image is loop-mounted read-only after
      the hash+copy and each path is checked. If any path is missing,
      registration fails with `{:error, {:invalid_artifact, missing}}`
      and the partially-staged file is cleaned up. This is the
      "constraint check" the architecture (§9.3) relies on so a build
      agent that produces an empty image cannot ever advance to
      `BuildArtifact.status = :ready`. Callers (build_agent) should
      pass at least `["/opt/app/bin/<release_name>"]`.

  ## Returns

    * `{:ok, %{artifact_hash: hex, artifact_path: path, size_bytes: n}}`
    * `{:error, :source_not_found}` — `source_path` missing or not a regular file
    * `{:error, :hash_collision_at_target_path}` — target exists with a
      different hash (defensive — should be impossible)
    * `{:error, {:invalid_artifact, [path, ...]}}` — `:expected_files`
      were specified and one or more were missing inside the image
    * `{:error, term()}` — any underlying I/O / FS error
  """
  @spec register_artifact(slug(), String.t(), keyword()) ::
          {:ok,
           %{artifact_hash: String.t(), artifact_path: String.t(), size_bytes: non_neg_integer()}}
          | {:error, term()}
  def register_artifact(slug, source_path, opts \\ [])
      when is_binary(slug) and is_binary(source_path) do
    with :ok <- validate_source(source_path),
         {:ok, hash, size_bytes} <- hash_and_size(source_path) do
      target_path = artifact_path_for(slug, hash, opts)
      expected_files = Keyword.get(opts, :expected_files, [])

      LockManager.with_lock({:artifact, slug, hash}, @register_artifact_lock_timeout_ms, fn ->
        with {:ok, info} <- do_register_artifact(slug, source_path, hash, size_bytes, target_path),
             :ok <- verify_image_contents(target_path, expected_files, slug, hash) do
          {:ok, info}
        else
          {:error, _} = err ->
            err
        end
      end)
    end
  end

  @doc """
  Compute the canonical artifact path for a `(slug, hash)`. Public so
  callers and tests can predict it.
  """
  @spec artifact_path_for(slug(), hash(), keyword()) :: String.t()
  def artifact_path_for(slug, artifact_hash, opts \\ []) do
    artifact_path(slug, artifact_hash, opts)
  end

  @doc """
  Distribute a registered artifact to a peer Fusebox node.

  Reads the canonical artifact file from local disk and streams it over
  BEAM distribution to the same canonical path on `peer_node`. The
  caller (the OpsCenter reconciler actuator) decides which node to push
  to and is responsible for marking the artifact `present_on` the
  target server in OpsCenter's `BuildArtifact` row after this returns
  `:ok`.

  This is the architecture-aligned counterpart to `register_artifact/3`:
  fusebox owns *placement* and *cross-server distribution* of artifacts;
  the build agent never reaches across networks (per
  `docs/future-architecture.md` §9.3).

  ## Returns

    * `{:ok, %{size: bytes}}` — file fully streamed and renamed atomically
      at the target. Hash is verified by `register_artifact` on receive,
      not here.
    * `{:error, :artifact_not_local}` — local copy missing; caller should
      try a different source node or wait for the source build to finish.
    * `{:error, term()}` — any underlying transfer error.
  """
  @spec distribute_artifact(slug(), hash(), node(), keyword()) ::
          {:ok, %{size: non_neg_integer()}} | {:error, term()}
  def distribute_artifact(slug, hash, peer_node, opts \\ [])
      when is_binary(slug) and is_binary(hash) and is_atom(peer_node) do
    local_path = artifact_path_for(slug, hash, opts)

    # Serialize per (artifact, peer) so concurrent OpsCenter reconciler
    # ticks don't race two transfers to the same destination. Without
    # the lock, two parallel actuators each call send_to_peer; the
    # second one's mid-transfer write clobbers the first's
    # already-verified file, the first's verify_remote_artifact then
    # sees a hash mismatch and deletes the file via the rm RPC below
    # — leaving zero artifact on the peer in steady state. Observed
    # 2026-05-03: ops_center artifacts kept disappearing from host2
    # within seconds of every transfer.
    LockManager.with_lock(
      {:distribute, hash, peer_node},
      @apply_version_lock_timeout_ms,
      fn ->
        do_distribute_artifact(slug, hash, peer_node, local_path, opts)
      end
    )
  end

  # === B-194: Meilisearch ZFS replication (reconciler-driven RPC entrypoints) ===
  #
  # Thin wrappers over `Fusebox.Zfs`; the reconciler owns cadence + topology
  # (who is primary, when to adopt) — manifest §1.1, a primitive executes, it does
  # not decide. Each mutating call is serialized per-key so two reconciler ticks
  # can't race a send/adopt on the same dataset (same discipline as
  # `distribute_artifact`). Called on the PRIMARY (`meili_snapshot`/`meili_send`)
  # or the SECONDARY (`meili_adopt`) fusebox node by IP/`:rpc`.

  @doc "Cut `@meili-<hwm>` on the primary's meili dataset. Idempotent."
  @spec meili_snapshot(String.t()) :: {:ok, String.t()} | {:error, term()}
  def meili_snapshot(hwm) when is_binary(hwm), do: Fusebox.Zfs.snapshot_meili(hwm)

  @doc "Replicate snapshot `to_hwm` to a peer via the SSH-pipe (see `Fusebox.Zfs.send_meili/4`)."
  @spec meili_send(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def meili_send(ssh_target, peer_dataset, to_hwm, opts \\ [])
      when is_binary(ssh_target) and is_binary(peer_dataset) and is_binary(to_hwm) do
    LockManager.with_lock(
      {:meili_send, peer_dataset, to_hwm},
      @apply_version_lock_timeout_ms,
      fn -> Fusebox.Zfs.send_meili(ssh_target, peer_dataset, to_hwm, opts) end
    )
  end

  @doc """
  B-767: ask THIS host whether it can absorb a `needed_bytes` meili increment and
  still keep its pool floor, escalating reclamation if not. Called ON the receiver
  (by the sender's pre-flight RPC, and available to ops_center for diagnostics).
  See `Fusebox.Zfs.ensure_recv_headroom/2`.
  """
  @spec meili_ensure_recv_headroom(non_neg_integer(), keyword()) :: :ok | {:error, term()}
  def meili_ensure_recv_headroom(needed_bytes, opts \\ [])
      when is_integer(needed_bytes) and needed_bytes >= 0,
      do: Fusebox.Zfs.ensure_recv_headroom(needed_bytes, opts)

  @doc "Clone-adopt `@meili-<hwm>` on the secondary + restart the meili container."
  @spec meili_adopt(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def meili_adopt(hwm, opts \\ []) when is_binary(hwm) do
    LockManager.with_lock(
      {:meili_adopt, hwm},
      @apply_version_lock_timeout_ms,
      fn -> Fusebox.Zfs.adopt_meili(hwm, opts) end
    )
  end

  @doc "Retain N meili snapshots on this host (rollback budget). `opts[:base_dataset]` for a replica."
  @spec meili_gc(pos_integer(), keyword()) :: [String.t()]
  def meili_gc(keep, opts \\ []) when is_integer(keep) and keep > 0,
    do: Fusebox.Zfs.gc_meili_snapshots(keep, opts[:base_dataset])

  @doc """
  Base-aware GC (B-279): destroy meili snapshots EXCEPT the explicit `keep_hwms`.
  The keep-set is computed controller-side by
  `OpsCenter.ControlPlane.MeiliBaseLifecycle.gc_plan/3` so it protects each
  serving host's confirmed `send -i` base regardless of age. `opts[:base_dataset]`
  for a replica's recv base. Returns the destroyed hwms.
  """
  @spec meili_gc_keeping([String.t()], keyword()) :: [String.t()]
  def meili_gc_keeping(keep_hwms, opts \\ []) when is_list(keep_hwms),
    do: Fusebox.Zfs.gc_meili_keeping(keep_hwms, opts[:base_dataset])

  @doc "List the meili snapshot hwms on this host (B-279: the `existing` set for the base-aware GC plan). `opts[:base_dataset]` for a replica recv base."
  @spec meili_snapshot_list(keyword()) :: [String.t()]
  def meili_snapshot_list(opts \\ []), do: Fusebox.Zfs.meili_snapshots(opts[:base_dataset])

  @doc "Snapshot count + `usedbysnapshots` bytes for a meili dataset (B-279 acceptance #4 — base-leak visibility on `/drift`). `opts[:base_dataset]` for a serving recv base; nil off-fleet."
  @spec meili_snapshot_usage(keyword()) :: map() | nil
  def meili_snapshot_usage(opts \\ []), do: Fusebox.Zfs.meili_snapshot_usage(opts[:base_dataset])

  # B-302: async host-local transport cycle (trigger + observe via SHORT cross-host
  # RPCs; the long quiesce/send work runs in a Task here, never spanning the dist
  # link). See Fusebox.MeiliTransport.
  @doc "B-302: start one async build→serve transport cycle. Short RPC — returns `{:ok, :started | :already_running}` immediately."
  @spec meili_transport_start([Fusebox.MeiliTransport.target()], keyword()) ::
          {:ok, :started | :already_running}
  def meili_transport_start(targets, opts \\ []) when is_list(targets),
    do: Fusebox.MeiliTransport.start_cycle(targets, opts)

  @doc "B-302: observe-only transport cycle status (`%{phase, result, started_at}`). Short RPC."
  @spec meili_transport_status() :: map()
  def meili_transport_status, do: Fusebox.MeiliTransport.status()

  # B-297: a CHEAP, non-quiescing content watermark for THIS host's local Meili,
  # so the ops_center transport controller can ship on index-advance instead of a
  # blind timer. Meili's task `uid` is monotonic and increments on every write
  # task — inserts AND `partial_update`s — so it (unlike doc-count) catches the CN
  # re-import / api-tail update case. `pending` (enqueued+processing) is the
  # idle gate: 0 = safe to quiesce cheaply. Read straight off the local Meili
  # (`MEILI_HTTP_ADDR`/`MEILI_MASTER_KEY` from `/etc/meilisearch.env`) — no app RPC,
  # no quiesce. Build vs serving watermarks are directly comparable: a served set
  # is a `zfs clone` of the build's `data.ms`, same LMDB task-uid lineage.
  @doc "B-297: `%{uid: latest task uid | nil, pending: enqueued+processing count}` for the local Meili. Cheap (two HTTP GETs), non-quiescing. `{:error, reason}` if Meili/env unreachable."
  @spec meili_index_watermark() ::
          {:ok, %{uid: non_neg_integer() | nil, pending: non_neg_integer()}} | {:error, term()}
  def meili_index_watermark do
    with {:ok, addr, key} <- meili_http_config() do
      base = "http://#{addr}"
      headers = if key in [nil, ""], do: [], else: [{"authorization", "Bearer #{key}"}]
      opts = [headers: headers, receive_timeout: 5_000, connect_options: [timeout: 3_000]]

      with {:ok, %{status: 200, body: %{"results" => results, "total" => _}}} <-
             Req.get("#{base}/tasks?limit=1", opts),
           {:ok, %{status: 200, body: %{"total" => pending}}} <-
             Req.get("#{base}/tasks?statuses=enqueued,processing&limit=0", opts) do
        uid =
          case results do
            [%{"uid" => u} | _] when is_integer(u) -> u
            _ -> nil
          end

        {:ok, %{uid: uid, pending: pending}}
      else
        {:ok, %{status: status}} -> {:error, {:http, status}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # Parse MEILI_HTTP_ADDR + MEILI_MASTER_KEY out of the host's meili env file.
  defp meili_http_config(path \\ "/etc/meilisearch.env") do
    case File.read(path) do
      {:ok, contents} ->
        env =
          contents
          |> String.split("\n", trim: true)
          |> Enum.reduce(%{}, fn line, acc ->
            case String.split(String.trim(line), "=", parts: 2) do
              [k, v] -> Map.put(acc, k, v)
              _ -> acc
            end
          end)

        case Map.get(env, "MEILI_HTTP_ADDR") do
          addr when is_binary(addr) and addr != "" ->
            {:ok, addr, Map.get(env, "MEILI_MASTER_KEY")}

          _ ->
            {:error, :no_meili_addr}
        end

      {:error, reason} ->
        {:error, {:meili_env, reason}}
    end
  end

  # B-280: the cooperative rolling restart-import activation primitives. Dumb +
  # idempotent (manifest §1.1); the rolling sequence (one host at a time, never
  # both serving hosts out) is decided controller-side by
  # `OpsCenter.ControlPlane.MeiliActivation`.
  @meili_serve_backend "be_meilisearch"

  @doc """
  B-280: idempotent restart-import activation — clone the received `@meili-<hwm>`
  into the served dataset and **restart** the Meili unit onto it (`meili_adopt`
  already stops the unit before cloning, so the B-195 live-clone-adopt-under-a-
  running-Meili class is structurally absent). No-op when this host already serves
  `hwm` (so a re-run mid-roll is safe). `opts` forwarded to `adopt_meili`
  (`:base_dataset` / `:live_dataset` / `:live_mountpoint` / `:unit`).
  """
  @spec meili_activate(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def meili_activate(hwm, opts \\ []) when is_binary(hwm) do
    if Fusebox.Zfs.adopted_hwm(opts) == hwm do
      {:ok, hwm}
    else
      meili_adopt(hwm, opts)
    end
  end

  @doc """
  B-1958: the background page-cache prewarm `meili_activate` starts on this host
  (`%{state: :running | :done | :failed | :absent, status: map}`). The
  activation controller keeps a freshly activated host out of the search pool
  while `state` is `:running`. Cheap, read-only.
  """
  @spec meili_warm_status() :: map()
  def meili_warm_status, do: Fusebox.MeiliWarm.status()

  @doc "B-280: hold a meili server OUT of the search pool (HAProxy `maint`) before its restart so queries fail to the peer. `server_label` e.g. `s4`. Idempotent. `opts[:backend]` default `be_meilisearch`."
  @spec meili_pool_out(String.t(), keyword()) :: :ok | {:error, term()}
  def meili_pool_out(server_label, opts \\ []) when is_binary(server_label),
    do:
      Fusebox.HAProxyRuntime.set_server_state(
        opts[:backend] || @meili_serve_backend,
        server_label,
        :maint
      )

  @doc "B-280: return a meili server to the search pool (HAProxy `ready`) after a confirmed-ready restart. Idempotent."
  @spec meili_pool_in(String.t(), keyword()) :: :ok | {:error, term()}
  def meili_pool_in(server_label, opts \\ []) when is_binary(server_label),
    do:
      Fusebox.HAProxyRuntime.set_server_state(
        opts[:backend] || @meili_serve_backend,
        server_label,
        :ready
      )

  @doc "B-280: this host's HAProxy view of a meili server's pool state (`:up` = serving; `:maint`/`:drain`/`:down` = held out). `nil` if unknown/off-fleet."
  @spec meili_pool_state(String.t(), keyword()) :: atom() | nil
  def meili_pool_state(server_label, opts \\ []) when is_binary(server_label) do
    case Fusebox.HAProxyRuntime.list_servers(opts[:backend] || @meili_serve_backend) do
      {:ok, servers} ->
        Enum.find_value(servers, fn s -> if s.name == server_label, do: s.state end)

      _ ->
        nil
    end
  end

  @doc """
  B-359: the labels of the servers currently UP in this host's view of a
  project's backend (`be_<slug>`), read from the live HAProxy runtime.

  Used by the reconciler's cross-host swap gate to decide whether swinging a
  host's backend to its new VM (or reaping its old one) would leave a peer
  actually serving — HAProxy truth, not the guest heartbeat (which can read
  `:ok` while the backend is Layer4-down, the 2026-06-22 myapp both-down).

  Returns `{:ok, [label]}` (e.g. `["s4", "s5"]`) or `{:error, reason}` — the
  caller treats an error as "unknown" and fails OPEN (does not gate).
  """
  @spec haproxy_up_servers(slug()) :: {:ok, [String.t()]} | {:error, term()}
  def haproxy_up_servers(slug) when is_binary(slug) do
    case Fusebox.HAProxyRuntime.list_servers("be_" <> slug) do
      {:ok, servers} ->
        {:ok, for(s <- servers, s.state == :up, do: s.name)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # B-454: must exceed the in-guest quiesce's own drain budget so the guest
  # always decides the outcome (its failure path resumes the writers). If this
  # exec died first, a quiesce that then SUCCEEDED in the VM would leave the
  # builder paused with no caller left to resume it.
  @meili_quiesce_timeout 2_100_000
  @meili_resume_timeout 30_000

  @doc """
  Settings for the index-writer quiesce around a search snapshot. Project
  specific, so there are no defaults:

      config :fusebox, :meili_snapshot_source,
        slug: "my_app_build",                 # project whose VM writes the index
        quiesce_command: "/opt/app/bin/...",  # prints "QUIESCE_OK <hwm>" on success
        resume_command: "/opt/app/bin/..."    # exit 0 on success

  Each key can be overridden through `opts`.
  """
  @spec meili_source_settings(keyword()) :: %{
          slug: String.t() | nil,
          quiesce_command: String.t() | nil,
          resume_command: String.t() | nil
        }
  def meili_source_settings(opts) do
    conf = Application.get_env(:fusebox, :meili_snapshot_source, [])

    Map.new([:slug, :quiesce_command, :resume_command], fn k ->
      {k, Keyword.get(opts, k) || Keyword.get(conf, k)}
    end)
  end

  defp meili_source(opts, command_key) do
    settings = meili_source_settings(opts)

    with %{slug: slug} when is_binary(slug) <- settings,
         cmd when is_binary(cmd) and cmd != "" <- Map.get(settings, command_key),
         {:ok, slug} <- Fusebox.Validate.slug(slug) do
      {:ok, slug, cmd}
    else
      {:error, _} = err -> err
      _ -> {:error, :meili_quiesce_not_configured}
    end
  end

  @doc """
  B-44: run one declared cron command (kind B) in `slug`'s VM at `vm_ip` on
  this host. The spec is validated here (argv list, caps); the command runs
  as the app's run user with its output discarded. See `Fusebox.CronCommand`.
  """
  @spec run_cron_command(String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, {:not_started | :lost, term()}}
  def run_cron_command(slug, vm_ip, spec) when is_binary(slug) and is_binary(vm_ip),
    do: Fusebox.CronCommand.run(slug, vm_ip, spec)

  @doc """
  B-279: quiesce the configured build VM's index writer to a consistent
  `data.ms` so a ZFS snapshot is LMDB-consistent, returning the build's
  high-water-mark.

  The configured `quiesce_command` runs in the guest and must drain in-flight
  writes, LEAVE THE WRITER PAUSED on success and print `QUIESCE_OK <hwm>`
  (or `QUIESCE_FAIL <reason>`); the caller must `meili_resume_build/1` after
  `meili_snapshot`. See `meili_source_settings/1`.
  """
  @spec meili_quiesce_build(keyword()) :: {:ok, String.t()} | {:error, term()}
  def meili_quiesce_build(opts \\ []) do
    with {:ok, slug, cmd} <- meili_source(opts, :quiesce_command),
         {:ok, vm} <- build_vm_name(slug),
         {:ok, %{stdout: out} = res} <- Fusebox.VM.exec(vm, cmd, timeout: @meili_quiesce_timeout) do
      with [_, hwm] <- Regex.run(~r/QUIESCE_OK (\S+)/, out || ""),
           {:ok, hwm} <- Fusebox.Validate.hwm(hwm) do
        {:ok, hwm}
      else
        _ ->
          # No (valid) marker line: the command failed before printing it.
          # Surface exit_code + a bounded stdout/stderr snippet.
          {:error, {:quiesce_failed, quiesce_failure_detail(res)}}
      end
    end
  end

  # Build a diagnosable reason from the failed quiesce exec (fusebox captures
  # stdout only, so a stderr-only failure otherwise surfaces as ""). Pure over the
  # exec result map; bounded so a log line stays sane.
  @doc false
  def quiesce_failure_detail(res) when is_map(res) do
    parts =
      [
        {"exit", Map.get(res, :exit_code)},
        {"stdout", res |> Map.get(:stdout) |> quiesce_snippet()},
        {"stderr", res |> Map.get(:stderr) |> quiesce_snippet()}
      ]
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> Enum.map_join(" ", fn {k, v} -> "#{k}=#{v}" end)

    if parts == "", do: "no output", else: parts
  end

  defp quiesce_snippet(nil), do: nil
  defp quiesce_snippet(s) when is_binary(s), do: s |> String.trim() |> String.slice(0, 300)
  defp quiesce_snippet(other), do: other |> inspect() |> String.slice(0, 300)

  @doc """
  B-454: a monotonic epoch-ms hwm for a LIVE (non-quiesced) snapshot — host-local,
  needs no build-VM rpc (so it works even when the build VM's quiesce rpc is
  wedged). Guaranteed strictly greater than the newest existing `@meili-<hwm>` on
  the build dataset so the `send -i` chain and activation `max()` order correctly.
  """
  @spec meili_live_hwm() :: String.t()
  def meili_live_hwm do
    next_live_hwm(Fusebox.Zfs.meili_snapshots(), System.os_time(:millisecond))
  end

  @doc """
  Pure core of `meili_live_hwm/0`: the next snapshot hwm given the existing snapshot
  hwms and the current epoch-ms. `max(now, newest_numeric_hwm + 1)` — wall-clock
  under normal conditions, but never non-increasing even under clock skew. Ignores
  non-numeric legacy hwms. Returns a string.
  """
  @spec next_live_hwm([String.t()], integer()) :: String.t()
  def next_live_hwm(existing_hwms, now_ms) when is_list(existing_hwms) and is_integer(now_ms) do
    newest =
      existing_hwms
      |> Enum.map(fn h ->
        case Integer.parse(to_string(h)) do
          {n, ""} -> n
          _ -> 0
        end
      end)
      |> Enum.reduce(0, &max/2)

    Integer.to_string(max(now_ms, newest + 1))
  end

  @doc "B-279: resume the configured build VM's index writer after a snapshot. Idempotent."
  @spec meili_resume_build(keyword()) :: :ok | {:error, term()}
  def meili_resume_build(opts \\ []) do
    with {:ok, slug, cmd} <- meili_source(opts, :resume_command),
         {:ok, vm} <- build_vm_name(slug),
         {:ok, %{exit_code: 0}} <- Fusebox.VM.exec(vm, cmd, timeout: @meili_resume_timeout) do
      :ok
    end
  end

  # Resolve a slug to its running VM name (e.g. "my_app_build" →
  # "my-app-build-<hash>"). The build host runs exactly one such VM.
  defp build_vm_name(slug) do
    prefix = String.replace(slug, "_", "-") <> "-"

    case Fusebox.VM.list() do
      {:ok, vms} ->
        case Enum.find(vms, &(is_binary(&1.name) and String.starts_with?(&1.name, prefix))) do
          nil -> {:error, {:no_running_vm, slug}}
          vm -> {:ok, vm.name}
        end

      err ->
        err
    end
  end

  @doc "Reset a replica's recv base (stop unit + drop clone + destroy base) for a clean full re-seed."
  @spec meili_reset_replica(keyword()) :: :ok | {:error, term()}
  def meili_reset_replica(opts \\ []) do
    LockManager.with_lock(
      {:meili_reset, opts[:base_dataset] || "default"},
      @apply_version_lock_timeout_ms,
      fn -> Fusebox.Zfs.reset_meili_replica(opts) end
    )
  end

  @doc """
  Replica HWMs for the heartbeat / `/drift` lag: latest received snapshot vs the
  snapshot the live clone is currently serving. On the primary `adopted_hwm` is
  nil (it serves its base directly). Single writer = the fusebox pump (§3.3).
  """
  @spec meili_replica_state(keyword()) :: %{
          received_hwm: String.t() | nil,
          adopted_hwm: String.t() | nil
        }
  def meili_replica_state(opts \\ []) do
    # received_hwm must come from the recv BASE dataset (opts[:base_dataset],
    # e.g. hot/meili-repl), not the served mount — see Fusebox.Zfs.meili_snapshots/1.
    base = opts[:base_dataset] || Fusebox.Zfs.meili_dataset()

    %{
      received_hwm: List.last(Fusebox.Zfs.meili_snapshots(base)),
      adopted_hwm: Fusebox.Zfs.adopted_hwm(opts)
    }
  end

  defp do_distribute_artifact(slug, hash, peer_node, local_path, opts) do
    cond do
      not File.exists?(local_path) ->
        Logger.warning("distribute_artifact: local copy missing",
          slug: slug,
          artifact: short(hash),
          path: local_path
        )

        {:error, :artifact_not_local}

      # Fast path: peer already has a byte-identical copy. The lock
      # above is per (hash, peer), so this check is race-free within
      # a Fusebox node. Avoids re-transferring large ext4s on every
      # actuator tick that pre-flighted the dispatch before noticing
      # the previous one had landed.
      verify_remote_artifact(peer_node, local_path, hash) == :ok ->
        case File.stat(local_path) do
          {:ok, %{size: size}} ->
            log("distribute_artifact already_present", slug,
              artifact: short(hash),
              peer: peer_node,
              size: size
            )

            {:ok, %{size: size}}

          _ ->
            {:ok, %{size: 0}}
        end

      true ->
        log("distribute_artifact starting", slug,
          artifact: short(hash),
          peer: peer_node,
          path: local_path
        )

        case Fusebox.FileTransfer.send_to_peer(peer_node, local_path, local_path, opts) do
          {:ok, %{size: size}} = ok ->
            case verify_remote_artifact(peer_node, local_path, hash) do
              :ok ->
                log("distribute_artifact ok", slug,
                  artifact: short(hash),
                  peer: peer_node,
                  size: size
                )

                ok

              {:error, reason} = err ->
                Logger.error("distribute_artifact: peer hash mismatch; deleting bad copy",
                  slug: slug,
                  artifact: short(hash),
                  peer: peer_node,
                  reason: inspect(reason)
                )

                # Delete the corrupted file on the peer so it cannot be
                # adopted on the next apply_version (which would kernel-
                # panic on mount). Best-effort: even if rm RPC fails the
                # caller still gets the verification error.
                _ = :rpc.call(peer_node, File, :rm, [local_path], 10_000)
                err
            end

          {:error, reason} = err ->
            Logger.warning("distribute_artifact failed",
              slug: slug,
              artifact: short(hash),
              peer: peer_node,
              reason: inspect(reason)
            )

            err
        end
    end
  end

  @doc """
  Stream-sha256 of `path` on the local node. Public so peers can RPC it
  for post-transfer verification (see `distribute_artifact/4`).

  Returns `{:ok, hex}` or `{:error, reason}`. Same algorithm
  (`hash_and_size/1`) used by `register_artifact`.
  """
  @spec sha256_file(String.t()) :: {:ok, String.t()} | {:error, term()}
  def sha256_file(path) when is_binary(path) do
    case hash_and_size(path) do
      {:ok, hex, _size} -> {:ok, hex}
      {:error, _} = err -> err
    end
  end

  ## Internals

  # Distribution writes content-addressed files but `Fusebox.FileTransfer`
  # only checks the byte count — a truncated or chunk-reordered copy can
  # land at the right size with the wrong content. Without this verify
  # step, the peer registers a bad rootfs.ext4 under the desired hash;
  # the next apply_version copies it into an instance dir and the VM
  # kernel panics with "VFS unable to mount root fs". RPC the
  # streaming sha256 of the *destination path* on the peer and compare.
  defp verify_remote_artifact(peer_node, path, expected_hash) do
    case :rpc.call(peer_node, __MODULE__, :sha256_file, [path], 60_000) do
      {:ok, ^expected_hash} -> :ok
      {:ok, actual} -> {:error, {:hash_mismatch, expected: expected_hash, actual: actual}}
      {:error, reason} -> {:error, {:remote_sha256_failed, reason}}
      {:badrpc, reason} -> {:error, {:rpc_failed, reason}}
    end
  end

  defp do_register_artifact(slug, source_path, hash, size_bytes, target_path) do
    log("register_artifact", slug,
      artifact: short(hash),
      size: size_bytes,
      source: source_path
    )

    cond do
      File.exists?(target_path) ->
        case verify_existing(target_path, hash, size_bytes) do
          :ok ->
            log("register_artifact already_present", slug, artifact: short(hash))
            {:ok, %{artifact_hash: hash, artifact_path: target_path, size_bytes: size_bytes}}

          {:error, _} = err ->
            err
        end

      true ->
        with :ok <- ensure_artifact_dir(target_path),
             :ok <- File.cp(source_path, target_path),
             :ok <- verify_post_copy(target_path, hash, size_bytes) do
          log("register_artifact ok", slug, artifact: short(hash), path: target_path)
          {:ok, %{artifact_hash: hash, artifact_path: target_path, size_bytes: size_bytes}}
        else
          {:error, reason} = err ->
            Logger.warning("register_artifact failed",
              slug: slug,
              artifact: short(hash),
              reason: inspect(reason)
            )

            # Best-effort cleanup so a partial copy never poisons the
            # canonical path.
            _ = File.rm(target_path)
            err
        end
    end
  end

  defp validate_source(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:ok, _other} -> {:error, :source_not_found}
      {:error, _} -> {:error, :source_not_found}
    end
  end

  defp ensure_artifact_dir(target_path) do
    dir = Path.dirname(target_path)

    case Fusebox.FS.ensure_dir(dir) do
      :ok -> :ok
      {:ok, :ok} -> :ok
      {:error, _} = err -> err
    end
  end

  defp verify_existing(target_path, expected_hash, expected_size) do
    with {:ok, %File.Stat{size: ^expected_size}} <- File.stat(target_path),
         {:ok, ^expected_hash, ^expected_size} <- hash_and_size(target_path) do
      :ok
    else
      {:ok, %File.Stat{size: _other_size}} ->
        {:error, :hash_collision_at_target_path}

      {:ok, _other_hash, _other_size} ->
        {:error, :hash_collision_at_target_path}

      {:error, _} = err ->
        err
    end
  end

  defp verify_post_copy(target_path, expected_hash, expected_size) do
    case hash_and_size(target_path) do
      {:ok, ^expected_hash, ^expected_size} ->
        :ok

      {:ok, _hash, _size} ->
        {:error, :post_copy_verification_failed}

      {:error, _} = err ->
        err
    end
  end

  # Loop-mount the image read-only and assert each `expected_files` path
  # exists. No-op when the list is empty (preserves backward
  # compatibility with callers that haven't been updated yet). On
  # validation failure, deletes the artifact file so the broken bytes
  # never linger at the canonical path.
  defp verify_image_contents(_target_path, [], _slug, _hash), do: :ok

  defp verify_image_contents(target_path, expected_files, slug, hash) do
    mount_point =
      Path.join(System.tmp_dir!(), "fusebox-verify-#{:erlang.phash2({target_path, hash})}")

    case Fusebox.Mount.mount(target_path, mount_point, options: "loop,ro") do
      :ok ->
        result = check_expected_files(mount_point, expected_files)
        _ = Fusebox.Mount.umount(mount_point)
        _ = File.rm_rf(mount_point)
        handle_verify_result(result, target_path, slug, hash, expected_files)

      {:error, reason} ->
        Logger.warning("register_artifact: image mount for verification failed",
          slug: slug,
          artifact: short(hash),
          path: target_path,
          reason: inspect(reason)
        )

        _ = File.rm(target_path)
        {:error, {:invalid_artifact, {:mount_failed, reason}}}
    end
  end

  defp check_expected_files(mount_point, expected_files) do
    missing =
      Enum.reject(expected_files, fn path ->
        rel = String.trim_leading(path, "/")
        File.exists?(Path.join(mount_point, rel))
      end)

    case missing do
      [] -> :ok
      _ -> {:missing, missing}
    end
  end

  defp handle_verify_result(:ok, _target, _slug, _hash, _expected), do: :ok

  defp handle_verify_result({:missing, missing}, target_path, slug, hash, _expected) do
    Logger.warning("register_artifact: image is missing required files",
      slug: slug,
      artifact: short(hash),
      missing: missing
    )

    _ = File.rm(target_path)
    {:error, {:invalid_artifact, missing}}
  end

  defp hash_and_size(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        try do
          init = :crypto.hash_init(:sha256)
          {final, size} = stream_hash(io, init, 0)
          hex = final |> :crypto.hash_final() |> Base.encode16(case: :lower)
          {:ok, hex, size}
        catch
          :throw, {:error, _} = err -> err
        after
          File.close(io)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp stream_hash(io, ctx, acc_size) do
    case IO.binread(io, @hash_chunk_size) do
      :eof ->
        {ctx, acc_size}

      {:error, _} = err ->
        throw(err)

      data when is_binary(data) ->
        stream_hash(io, :crypto.hash_update(ctx, data), acc_size + byte_size(data))
    end
  end

  defp do_apply_version(adapter, slug, artifact_hash, config_hash, artifact_path, opts) do
    new_vm_name = vm_name(slug, artifact_hash, placement_of(opts))

    with :ok <- adapter.write_env(slug, opts),
         {:ok, _} <- adapter.inject_image(slug, artifact_hash, artifact_path, opts),
         :ok <- maybe_stop_existing(adapter, slug, new_vm_name),
         {:ok, _vm} <-
           deploy_step(slug, :start_new, fn ->
             adapter.start_vm(new_vm_name, slug, artifact_path, opts)
           end),
         # `start_vm` only boots the VM kernel; the OTP release inside is
         # NOT auto-started (per /sbin/init contract). Push env + run
         # `bin/<release> daemon` via SSH so the app comes up before we
         # health-check.
         :ok <- start_app(adapter, new_vm_name, slug, opts),
         :ok <-
           deploy_step(slug, :health_check, fn ->
             health_check(adapter, new_vm_name, opts)
           end),
         :ok <- adapter.register_haproxy(slug, new_vm_name, opts) do
      log("apply_version ok", slug,
        vm: new_vm_name,
        artifact: short(artifact_hash),
        config: short(config_hash)
      )

      :ok
    else
      {:error, :haproxy_reload_failed} = err ->
        Logger.error("apply_version: HAProxy reload failed; not advancing",
          slug: slug,
          vm: new_vm_name
        )

        # Best-effort rollback: stop the VM we just started so we don't
        # leave an unrouted live VM behind.
        _ = adapter.stop_vm(new_vm_name)
        err

      {:error, reason} = err ->
        Logger.warning("apply_version failed",
          slug: slug,
          vm: new_vm_name,
          reason: inspect(reason)
        )

        err
    end
  end

  defp ensure_artifact_on_disk(path) do
    if File.exists?(path), do: :ok, else: {:error, :artifact_not_on_disk}
  end

  # `:ok` means "fast path applied — converged, do not proceed".
  # `:fast_path_miss` means "do the work".
  defp maybe_fast_path(adapter, slug, artifact_path, config_hash) do
    case adapter.find_vm_for_project(slug) do
      {:ok, %{name: name, image: ^artifact_path} = vm} ->
        if config_matches?(vm, config_hash) do
          # Idempotent: VM already serving this artifact with this config.
          # Health check before declaring victory.
          case adapter.health_check(name, []) do
            :ok ->
              :ok

            {:error, _} ->
              # Same image but unhealthy → re-converge (start_vm will
              # detect a name collision and the adapter handles).
              :fast_path_miss
          end
        else
          :fast_path_miss
        end

      _ ->
        :fast_path_miss
    end
  end

  defp config_matches?(_vm, nil), do: true

  defp config_matches?(%{opts: opts}, config_hash) when is_list(opts),
    do: Keyword.get(opts, :config_hash) == config_hash

  defp config_matches?(_vm, _config_hash), do: false

  # B-699: resolve the EXACT VM this call is about, never "some VM of this slug".
  #
  # `find_vm_for_project/1` matches on slug alone. Since the B-410 per-placement
  # re-key a host can run several VMs of one project (host7 runs `build` AND
  # `parse`), so slug-only resolution picks whichever it finds first. That is how
  # an `apply_config` for `parse` wrote parse's env into the pinned `build` VM and
  # restarted it: the build VM's BEAM then had a RELEASE_NODE and
  # `inet_dist_use_interface` for an address it does not hold, died on
  # `eaddrnotavail` before the app started, and heart re-read the same env forever
  # — the sole indexer was down ~12.5 h.
  #
  # When the caller names the target (artifact_hash + placement), rebuild the
  # canonical name and require THAT vm. Fail closed if it isn't running: falling
  # back to a sibling is exactly the bug. Callers that pass no artifact_hash keep
  # the legacy slug-only behaviour, so single-placement projects are unaffected.
  defp locate_vm(adapter, slug, opts) do
    case expected_vm_name(slug, opts) do
      nil ->
        locate_vm(adapter, slug)

      name ->
        if adapter.vm_running?(name) do
          {:ok, %{name: name}}
        else
          {:error, {:vm_not_found, name}}
        end
    end
  end

  defp locate_vm(adapter, slug) do
    case adapter.find_vm_for_project(slug) do
      {:ok, vm} -> {:ok, vm}
      :not_found -> {:error, :vm_not_found}
      {:error, _} = err -> err
    end
  end

  @doc false
  @spec expected_vm_name(slug(), keyword()) :: String.t() | nil
  def expected_vm_name(slug, opts) do
    case Keyword.get(opts, :artifact_hash) do
      hash when is_binary(hash) and hash != "" -> vm_name(slug, hash, placement_of(opts))
      _ -> nil
    end
  end

  defp maybe_stop_existing(adapter, slug, new_vm_name) do
    case adapter.find_vm_for_project(slug) do
      {:ok, %{name: ^new_vm_name}} ->
        # Same name — start_vm will be a no-op or replace.
        :ok

      {:ok, %{name: existing}} ->
        adapter.stop_vm(existing)

      _ ->
        :ok
    end
  end

  defp maybe_stop_other_vms(adapter, slug, new_vm_name, opts) do
    if Keyword.get(opts, :stop_existing, true) do
      stop_other_vms(adapter, slug, new_vm_name, placement_of(opts))
    else
      Logger.info("start_vm_for_version: keeping existing VMs (phased swap)", slug: slug)
      :ok
    end
  end

  defp stop_other_vms(adapter, slug, new_vm_name, placement_name) do
    dashed = String.replace(slug, "_", "-")

    # B-409: scope the "stop stale VMs of this slug" sweep to THIS placement, so a
    # recreate (`stop_existing: true`, e.g. a sidecar project) never tears down a
    # CO-LOCATED sibling placement of the same project on the same host
    # (`my-app-` matches both `my-app-web-…` and `my-app-ingest-…`). For a
    # materialised placement the prefix is `<slug>-<name>-`; otherwise the legacy
    # `<slug>-` (a default-placement project has no named co-located sibling).
    prefix =
      case placement_name do
        pn when is_binary(pn) and pn != "" and pn != "default" -> "#{dashed}-#{pn}-"
        _ -> "#{dashed}-"
      end

    {:ok, all_vms} = Fusebox.VM.list()

    all_vms
    |> Enum.filter(fn vm ->
      name = Map.get(vm, :name, "")

      String.starts_with?(name, prefix) and name != new_vm_name and
        Map.get(vm, :state) in [:running, :app_ready, :booting]
    end)
    |> Enum.each(fn %{name: name} ->
      Logger.info("stop_other_vms: stopping stale VM for #{slug}: #{name}")
      adapter.stop_vm(name)
    end)

    :ok
  end

  # SSH into the freshly-booted VM, push the host's env file in, and
  # daemonize the OTP release. Routed through the adapter so test runs
  # can stub out the SSH/file ops; the default adapter calls
  # `Fusebox.VM.restart_app/2` (which tolerates a not-yet-running
  # release thanks to its `2>/dev/null stop` swallow).
  defp start_app(adapter, vm_name, slug, opts) do
    case adapter.start_app(vm_name, slug, opts) do
      :ok ->
        log("apply_version app started", slug, vm: vm_name)
        :ok

      {:error, reason} = err ->
        Logger.warning("apply_version: app start failed",
          slug: slug,
          vm: vm_name,
          reason: inspect(reason)
        )

        err
    end
  end

  # THIS loop owns the retry budget for `apply_config/3` and `apply_version/4`:
  # it re-probes every `sleep` ms until `deadline`. `opts` is deliberately handed
  # to the adapter UNCHANGED, so the adapter makes exactly one attempt per
  # iteration — do NOT "fix" this by putting `:health_budget_ms` into `opts`, or
  # the adapter's own back-off nests inside this one and the effective bound
  # becomes budget x budget.
  #
  # B-899: that only holds because the adapter now always attempts once. While a
  # zero budget short-circuited `retry_health_check/4` before probing, this loop
  # spun ~30 no-op calls and then reported `:health_check_budget_exhausted` for a
  # VM that was healthy the whole time.
  defp health_check(adapter, vm_name, opts) do
    budget = Keyword.get(opts, :health_budget_ms, 60_000)
    sleep = Keyword.get(opts, :health_retry_sleep_ms, 2_000)
    deadline = System.monotonic_time(:millisecond) + budget
    do_health_check(adapter, vm_name, opts, deadline, sleep)
  end

  defp do_health_check(adapter, vm_name, opts, deadline, sleep) do
    case adapter.health_check(vm_name, opts) do
      :ok ->
        :ok

      {:error, _} = err ->
        if System.monotonic_time(:millisecond) >= deadline do
          err
        else
          Process.sleep(sleep)
          do_health_check(adapter, vm_name, opts, deadline, sleep)
        end
    end
  end

  ## Helpers

  defp adapter(opts) do
    Keyword.get(
      opts,
      :adapter,
      Application.get_env(:fusebox, :control_plane_adapter, Fusebox.ControlPlane.DefaultAdapter)
    )
  end

  defp artifact_path(slug, artifact_hash, opts) do
    base = Keyword.get(opts, :artifact_dir, @artifact_dir_default)

    case Keyword.get(opts, :extension) do
      nil -> resolve_artifact_path(base, slug, artifact_hash)
      extension -> Path.join([base, slug, "#{artifact_hash}.#{extension}"])
    end
  end

  # B-200: cross-project artifact reuse (one-build-two-intents). A dependent slug
  # (`artifact_source_slug` opt) has no tarball of its own; the file is under the
  # SOURCE slug. Create a relative symlink `<base>/<dep>/<hash>.<ext> ->
  # ../<src>/<hash>.<ext>` so the normal path resolution + on-disk pre-flight pass.
  # Relative so it survives the artifact_dir moving. Idempotent (skips when the
  # dep path already resolves) and best-effort (a real miss still fails loudly at
  # ensure_artifact_on_disk). No-op for non-reuse projects.
  #
  # Public + `@doc false` so the regression test can exercise the link/idempotency/
  # no-op cases directly without booting a VM through a mock adapter.
  @doc false
  def maybe_link_reused_artifact(slug, artifact_hash, opts) do
    with src_slug when is_binary(src_slug) and src_slug != slug <-
           Keyword.get(opts, :artifact_source_slug),
         base <- Keyword.get(opts, :artifact_dir, @artifact_dir_default),
         ext <- Keyword.get(opts, :extension, "tar.gz"),
         dep_path <- Path.join([base, slug, "#{artifact_hash}.#{ext}"]),
         src_path <- Path.join([base, src_slug, "#{artifact_hash}.#{ext}"]),
         false <- File.exists?(dep_path),
         true <- File.exists?(src_path) do
      File.mkdir_p(Path.dirname(dep_path))
      _ = File.rm(dep_path)
      rel_target = Path.join(["..", src_slug, "#{artifact_hash}.#{ext}"])

      case File.ln_s(rel_target, dep_path) do
        :ok ->
          log("linked reused artifact", slug,
            artifact: short(artifact_hash),
            source_slug: src_slug
          )

        {:error, reason} ->
          Logger.warning(
            "B-200 reuse-link failed for #{slug}/#{short(artifact_hash)}: #{inspect(reason)}"
          )
      end
    else
      _ -> :ok
    end
  end

  # B-120: a (slug, hash) may be stored as a release tarball (VM projects — the
  # bootable image is assembled on the target host from base + tarball) or as a
  # bootable `.ext4` (legacy). With no explicit `:extension`, prefer the tarball
  # if present, else fall back to `.ext4` (which also yields the correct
  # `:artifact_not_on_disk` path when neither exists). Callers that know the
  # kind (e.g. bare-metal registration) still pass `:extension` explicitly.
  defp resolve_artifact_path(base, slug, artifact_hash) do
    tarball = Path.join([base, slug, "#{artifact_hash}.tar.gz"])

    if File.exists?(tarball) do
      tarball
    else
      Path.join([base, slug, "#{artifact_hash}.ext4"])
    end
  end

  @doc """
  Compute the VM name for a given (slug, artifact_hash[, placement_name]). Public
  so callers (and tests) can predict it.

  B-409: a non-"default" `placement_name` embeds the placement
  (`<slug>-<name>-<hash12>`) so two co-located VMs of one project on one host get
  DISTINCT systemd units / firecracker names. This MUST mirror the OpsCenter
  actuator's `predicted_vm_name/3`; `slug_and_placement_from_vm_name/1` inverts it.
  Absent/"default" → the legacy `<slug>-<hash12>` (byte-identical).
  """
  @spec vm_name(slug(), hash()) :: String.t()
  def vm_name(slug, artifact_hash), do: vm_name(slug, artifact_hash, nil)

  @spec vm_name(slug(), hash(), String.t() | nil) :: String.t()
  def vm_name(slug, artifact_hash, placement_name) do
    slug_part = String.replace(slug, "_", "-")
    short = String.slice(artifact_hash, 0, 12)

    case placement_name do
      pn when is_binary(pn) and pn != "" and pn != "default" -> "#{slug_part}-#{pn}-#{short}"
      _ -> "#{slug_part}-#{short}"
    end
  end

  # B-409: the placement label from deploy opts (nil → legacy single-VM shapes).
  defp placement_of(opts), do: Keyword.get(opts, :placement_name)

  # B-080 #2 / B-087: after starting an ops_center VM, host-side (re)author the
  # be_ops_center backend from Fusebox cluster ground truth (local + peer VM
  # scan) so we don't depend on the new VM's in-VM HAProxyDeriver booting +
  # syncing (the 2026-06-03 self-swap 503 window). The new VM is already in the
  # local kernel scan, so its IP lands in the backend immediately. No-op for
  # every other slug. Best-effort — logged, never raised.
  defp maybe_register_ops_center_backend("ops_center", _opts) do
    case HAProxy.register_ops_center_cluster() do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("start_vm_for_version: ops_center host-side HAProxy register failed",
          reason: inspect(reason)
        )

        :ok
    end
  rescue
    e ->
      Logger.warning("start_vm_for_version: ops_center host-side HAProxy register raised",
        error: Exception.message(e)
      )

      :ok
  end

  defp maybe_register_ops_center_backend(_slug, _opts), do: :ok

  # B-087 (Phase 1): after a tenant VM start/reap, nudge the PEER edges to
  # repoint their be_<slug> slot for this host to the live web VM from kernel
  # truth (Runtime API only, no reload), closing the reaped-IP swap window
  # instantly rather than at the next ≤15s pump. No-op for ops_center (its own
  # pump owns be_ops_center) and when the feature is off. Best-effort — the
  # nudge is `:rpc.cast` inside; never fails or blocks the swap.
  defp maybe_nudge_backend_repoint(slug) do
    # B-087 Phase 2: if fusebox is the sole author for this slug, re-author its
    # local be_<slug> from ground truth immediately (no-op unless slug is in
    # :fusebox_authored_backends). Then nudge peers to repoint their slot for the
    # Phase 1 (deriver-authored) slugs.
    Fusebox.TenantBackendAuthor.maybe_author(slug)
    Fusebox.BackendRepointer.nudge_peers(slug)
    :ok
  rescue
    e ->
      Logger.warning("maybe_nudge_backend_repoint raised", error: Exception.message(e))
      :ok
  catch
    _, _ -> :ok
  end

  # B-005: wrap a deploy phase in [:fusebox, :deploy, :step] telemetry.
  # `phase` must be one of the atoms the monitoring proposal §10.1 defines:
  # :start_new | :health_check | :drain | :reap_old | :rollback.
  defp deploy_step(slug, phase, fun) do
    t0 = System.monotonic_time(:millisecond)
    result = fun.()

    {outcome, _reason} =
      case result do
        :ok -> {:ok, nil}
        {:ok, _} -> {:ok, nil}
        {:error, r} -> {:error, r}
        other -> {:ok, other}
      end

    :telemetry.execute(
      [:fusebox, :deploy, :step],
      %{duration_ms: System.monotonic_time(:millisecond) - t0},
      %{slug: slug, phase: phase, outcome: outcome}
    )

    result
  end

  defp short(nil), do: "—"
  defp short(s) when is_binary(s), do: String.slice(s, 0, 12)

  # --- B-46: declared background processes ------------------------------------

  @doc """
  Install a project's background-process spec into `vm_name` and start or
  reload the guest supervisor. Core's sync calls this; the spec is validated
  again here (see `Fusebox.Processes`).
  """
  @spec apply_processes(slug(), String.t(), map()) :: :ok | {:error, term()}
  def apply_processes(slug, vm_name, spec) when is_binary(slug) and is_binary(vm_name) do
    Fusebox.Processes.apply(slug, vm_name, spec)
  end

  @doc """
  The name of `slug`'s VM on this host, or `{:error, :no_vm}` when the registry
  holds none in any state. Core moves a `replicas: :one` process off this host
  on `:no_vm`, so unlike `vm_running?/2` this is not fail-safe-to-false: a
  registry failure raises, the RPC fails, and core keeps the assignment.
  A running VM is preferred when the registry holds more than one (a swap).
  """
  @spec project_vm(slug()) :: {:ok, String.t()} | {:error, :no_vm}
  def project_vm(slug) when is_binary(slug) do
    node()
    |> Fusebox.VMRegistry.list_on_node()
    |> Enum.map(fn vm -> {to_string(vm[:name] || ""), vm[:status]} end)
    |> Enum.filter(fn {name, _} ->
      name != "" and Fusebox.HeartbeatPump.slug_from_vm_name(name) == slug
    end)
    |> Enum.sort_by(fn {_, status} -> if status == :running, do: 0, else: 1 end)
    |> case do
      [{name, _} | _] -> {:ok, name}
      [] -> {:error, :no_vm}
    end
  end

  @doc "Read supervisor and instance state of `vm_name` (a VM of `slug`)."
  @spec process_state(slug(), String.t()) :: {:ok, map()} | {:error, term()}
  def process_state(slug, vm_name) when is_binary(slug) and is_binary(vm_name) do
    if Fusebox.HeartbeatPump.slug_from_vm_name(vm_name) == slug,
      do: Fusebox.Processes.read_state(vm_name),
      else: {:error, {:vm_not_of_project, vm_name, slug}}
  end

  defp log(label, slug, fields) do
    Logger.info("Fusebox.ControlPlane #{label}", [{:slug, slug} | fields])
  end
end
