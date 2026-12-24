defmodule Fusebox.ControlPlane.DefaultAdapter do
  @moduledoc """
  Production implementation of `Fusebox.ControlPlane.Adapter`.

  Delegates each callback to the existing primitives:

    * `Fusebox.VM` — start / stop / list / restart
    * `Fusebox.Image` — content-addressed inject
    * `Fusebox.Env` — env file write
    * `Fusebox.HAProxy` — backend registration
    * `Fusebox.Health` — HTTP health check

  This is the default adapter when the application is run for real.
  Tests inject a fake adapter via `Application.put_env/3` or the
  `:adapter` opt on the `ControlPlane` calls.
  """

  @behaviour Fusebox.ControlPlane.Adapter

  alias Fusebox.{Env, HAProxy, Health, Image, VM}

  require Logger

  @impl true
  def find_vm_for_project(slug) do
    dashed = String.replace(slug, "_", "-")

    {:ok, vms} = VM.list()

    match =
      Enum.find(vms, fn vm ->
        name = Map.get(vm, :name) || ""
        String.starts_with?(name, "#{dashed}-")
      end)

    if match, do: {:ok, match}, else: :not_found
  end

  @impl true
  def stop_vm(name) do
    case VM.stop(name) do
      :ok -> :ok
      {:error, :not_found} -> stop_untracked(name)
      {:error, _} = err -> err
    end
  end

  # B-1057: `VM.stop/2` returns `{:error, :not_found}` from a process-registry
  # lookup (`VM.Instance.lookup/1`), which means "no Instance process is
  # tracking this name" — NOT "no such VM is running". Those are different
  # facts, and this fleet has run them together for hours at a time: on
  # 2026-08-11 host4 had 7 of its 9 running VMs absent from the registry
  # (B-1059), so every reap aimed at one of them returned `:ok` having touched
  # nothing. `swap_reap_old` advanced on that `:ok`, the swap closed, and the
  # old VM stayed resident — 12 h for my-app-28e541028927, 40 h for
  # shop-1b9962ee92b7, on a host that then OOM-killed an ingest VM.
  #
  # So ask the kernel (§1.4), which is the same source `vm_running?/1` below
  # already uses. Absent from /proc: genuinely gone, `:ok` is the truth. Present:
  # the VM is running and unmanaged, so stop its systemd unit directly — the
  # same unit `VM.stop` would have stopped had it been tracking it — and return
  # what actually happened rather than a comforting `:ok`.
  defp stop_untracked(name) do
    if vm_running?(name) do
      Logger.warning(
        "stop_vm: #{name} is untracked but RUNNING in the kernel — stopping its " <>
          "systemd unit directly (B-1057; registry lost this VM, see B-1059)",
        vm: name
      )

      Fusebox.Systemd.Run.stop_service(name)
    else
      :ok
    end
  end

  @impl true
  # Kernel reality (manifest §1.4 / §5.1 #11): a running firecracker process
  # whose `--id` is this exact name. KernelTruth never caches. B-1058 made
  # `running?/1` the single implementation so `Fusebox.Cleanup` cannot answer
  # this question differently again.
  def vm_running?(name), do: Fusebox.KernelTruth.running?(name)

  @impl true
  def start_vm(name, slug, artifact_path, opts) do
    env_file_path = env_file_path(slug, opts)
    # B-120: for tarball artifacts the bootable image is the one inject_image
    # assembled on this host; for legacy `.ext4` it IS the artifact. Both arms
    # agree via boot_image_path/2 (deterministic, no extra state threaded).
    image = boot_image_path(slug, artifact_path)

    start_opts =
      [
        image: image,
        env_file: env_file_path,
        memory: Keyword.get(opts, :memory, 512),
        cpu: Keyword.get(opts, :cpu, 1),
        boot_timeout: Keyword.get(opts, :boot_timeout, 180_000)
      ]
      |> maybe_put(:ip, Keyword.get(opts, :ip))
      |> maybe_put(:cluster_bridge, Keyword.get(opts, :cluster_bridge))
      |> maybe_put(:cluster_ip, Keyword.get(opts, :cluster_ip))
      |> maybe_put(:sidecar_drive, Keyword.get(opts, :sidecar_drive))
      # B-2849: the resolved bundle rides the RPC so the VM's rootfs carries a
      # one-shot fallback file — a boot with ops_center unreachable still
      # delivers secrets (the get-ops-center-back-up path).
      |> maybe_put(:bundle_map, Keyword.get(opts, :bundle_map))
      # B-5179: the control plane decides whether the console leaves the host.
      |> maybe_put(:console_logs, Keyword.get(opts, :console_logs))

    case VM.start(name, start_opts) do
      {:ok, vm} -> {:ok, Map.put(vm, :name, name)}
      {:error, _} = err -> err
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, _key, ""), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  @impl true
  def inject_image(slug, _artifact_hash, artifact_path, opts) do
    # B-120: the content-addressed artifact for a VM project is now the small
    # release tarball, not a multi-GB baked image. Assemble the bootable ext4
    # HERE on the target host (local prebaked base + tarball) instead of
    # shipping the whole image across the network on every deploy. The build
    # pipeline that "ships a clean base + tarball + env_file split" this hook
    # was reserved for is now real. A legacy `.ext4` artifact already IS the
    # bootable image and is passed through unchanged (direct boot).
    cond do
      not File.exists?(artifact_path) ->
        {:error, :artifact_not_on_disk}

      tarball?(artifact_path) ->
        assemble_from_tarball(slug, artifact_path, opts)

      true ->
        {:ok, %{slug: slug, artifact_path: artifact_path, env_path: env_file_path(slug, opts)}}
    end
  end

  defp tarball?(path), do: String.ends_with?(path, ".tar.gz")

  # Deterministic path the booter (start_vm) boots from for a tarball artifact,
  # so assembler and booter agree without threading extra state. On a ZFS host
  # with the slug enabled (B-187) this is the golden zvol *device* — VM.start
  # clones it per instance. Otherwise it's the assembled `.ext4` file (sparse-cp
  # per instance, the portable fallback). Legacy `.ext4` artifacts are their own
  # bootable image.
  defp boot_image_path(slug, artifact_path) do
    if tarball?(artifact_path) do
      hash = Path.basename(artifact_path, ".tar.gz")

      if Fusebox.Zfs.clone_enabled?(slug),
        do: Fusebox.Zfs.device_path(Fusebox.Zfs.golden_dataset(slug, hash)),
        else: assembled_file_path(slug, hash)
    else
      artifact_path
    end
  end

  # The assembled ext4 *file* for a (slug, hash) — always built (Image.inject
  # target), and on ZFS the source the golden zvol is materialized from.
  defp assembled_file_path(slug, hash),
    do: Path.join(Fusebox.Config.image_dir(), "#{slug}_#{hash}.ext4")

  # Bake local prebaked base + the distributed tarball into a bootable image.
  # Idempotent: a prior assembly for this hash is reused (so a re-dispatch /
  # retry never re-bakes). Per-instance env is NOT baked here — VM.start injects
  # it into the rootfs copy/clone via `:env_file`, exactly as for legacy ext4 VMs.
  defp assemble_from_tarball(slug, tarball_path, opts) do
    hash = Path.basename(tarball_path, ".tar.gz")
    file = assembled_file_path(slug, hash)

    with {:ok, assembled?} <- ensure_assembled_file(slug, file, tarball_path, opts) do
      maybe_materialize_golden(slug, hash, file, assembled?)
    end
  end

  # Build the assembled ext4 file via Image.inject if absent. Returns whether it
  # was freshly assembled (vs reused). This is the pre-B-187 assemble body.
  defp ensure_assembled_file(slug, file, tarball_path, opts) do
    if File.exists?(file) do
      {:ok, false}
    else
      image_dir = Fusebox.Config.image_dir()
      prebaked = Path.join(image_dir, "#{slug}-prebaked.ext4")

      # B-124: the prebaked base is where a project's baked system packages
      # (build_agent: git + gcc + rust + erlang + elixir) live — assembly
      # itself installs none. Silently falling back to the bare runtime-base
      # produces a toolchain-less "builder" that fails at `git clone` with no
      # signal (the failure that pinned build_agent on 2026-06-08). If the
      # prebaked base is absent, say so loudly rather than fall back quietly;
      # for a package-less project runtime-base is still correct, but the
      # operator can now see which case they are in (manifest §1.6).
      unless File.exists?(prebaked) do
        Logger.warning(
          "assemble_from_tarball: prebaked base missing, assembling from runtime-base fallback",
          slug: slug,
          missing_base: prebaked,
          note: "a project needing baked system packages will lack its toolchain (B-124)"
        )
      end

      inject_opts =
        [
          base_image: Path.join(image_dir, "#{slug}-prebaked.ext4"),
          fallback_base_image: Path.join(image_dir, "runtime-base.ext4"),
          tarball: tarball_path,
          output_image: file,
          # B-120: bake the env file into the image, exactly as the legacy
          # build-host bake (Fusebox.Deploy.run) did. Omitting it produced an
          # assembled image with the release but NO /etc/app.env, so the app
          # booted without DATABASE_URL/secrets/RELEASE_NODE and exited before
          # logging → never healthy → swap rolled back forever (my_app
          # 2026-06-08). VM.start re-injects per-instance on top of this; baking
          # it here matches the proven ext4 path and removes the dependency on
          # that injection alone.
          env_file: env_file_path(slug, opts),
          # B-4732: profile-aware artifact verification in Image.inject.
          stack: Keyword.get(opts, :stack, :phoenix)
        ]
        |> maybe_put(:size_mb, Keyword.get(opts, :disk_size_mb))
        |> maybe_put(:flask_entry, Keyword.get(opts, :flask_entry))

      case Image.inject(inject_opts) do
        {:ok, _} -> {:ok, true}
        {:error, _} = err -> err
      end
    end
  end

  # B-187: on a ZFS host with the slug enabled, materialize a golden zvol from
  # the assembled file (snapshot @ready) and return its device — VM.start clones
  # it per instance. Otherwise the file itself is the bootable image.
  defp maybe_materialize_golden(slug, hash, file, assembled?) do
    if Fusebox.Zfs.clone_enabled?(slug) do
      case Fusebox.Zfs.ensure_golden(slug, hash, file) do
        {:ok, device} -> {:ok, %{slug: slug, artifact_path: device, assembled: assembled?}}
        {:error, _} = err -> err
      end
    else
      {:ok, %{slug: slug, artifact_path: file, assembled: assembled?}}
    end
  end

  @impl true
  def write_env(slug, opts) do
    case Keyword.get(opts, :env_content) do
      nil ->
        # No env content provided — assume the legacy env file (written
        # by OpsCenter via SshProvisioner) is current. This keeps the
        # new path additive during the cutover window.
        :ok

      content when is_binary(content) ->
        # B-409: write to the per-placement path when OpsCenter hands one
        # (`:env_file` = /etc/firecracker/<slug>-<name>.env), else the per-slug
        # default (byte-identical).
        case Env.write(slug, content, path: Keyword.get(opts, :env_file)) do
          {:ok, _} -> :ok
          {:error, _} = err -> err
        end
    end
  end

  @impl true
  def restart_vm(name, opts) do
    # Forward release_name + env_file (and the optional boot_token /
    # ops_center_url that the new in-VM bootstrap reads) to VM.restart_app.
    # Without this, restart_app falls back to vm_name_to_slug, which
    # mangles hash-suffixed names like "ops-center-2f879d791031" into
    # "ops_center_2f879d791031" and then can't find the env file at
    # /etc/firecracker/<slug>.env (returns :enoent). Apply_config callers
    # (OpsCenter actuator) pass the correct values; honor them.
    case VM.restart_app(name, restart_opts(opts)) do
      {:ok, _} -> :ok
      :ok -> :ok
      {:error, _} = err -> err
    end
  end

  @doc false
  # B-5299: also forward :run_migrations and :timeout. Without them every
  # apply_config ran bin/migrate + bin/prestart (restart_app defaults to true)
  # under restart_app's 600 s default, longer than the control plane's 300 s
  # apply_config RPC: the host kept working after the caller had given up.
  def restart_opts(opts) do
    []
    |> maybe_put(:release_name, Keyword.get(opts, :release_name))
    |> maybe_put(:env_file, Keyword.get(opts, :env_file))
    |> maybe_put(:boot_token, Keyword.get(opts, :boot_token))
    |> maybe_put(:ops_center_url, Keyword.get(opts, :ops_center_url))
    |> maybe_put(:stack, Keyword.get(opts, :stack))
    |> maybe_put(:run_migrations, Keyword.get(opts, :run_migrations))
    |> maybe_put(:timeout, Keyword.get(opts, :timeout))
  end

  @impl true
  def start_app(name, slug, opts) do
    release_name = Keyword.get(opts, :release_name, slug)
    env_file = Keyword.get(opts, :env_file, "/etc/firecracker/#{slug}.env")
    boot_token = Keyword.get(opts, :boot_token)
    ops_center_url = Keyword.get(opts, :ops_center_url)
    # B-284: cover a worst-case migrate (a swap that jumps many migrations can
    # run minutes) so stop→migrate→daemon→stability completes in one SSH exec
    # rather than the channel tearing down mid-migrate. Matches VM.restart_app's
    # default; the per-slug lock + idempotency make the long hold safe.
    timeout = Keyword.get(opts, :app_start_timeout_ms, 600_000)

    VM.restart_app(name,
      release_name: release_name,
      env_file: env_file,
      boot_token: boot_token,
      ops_center_url: ops_center_url,
      # B-4732: guest start-contract selection (shim vs BEAM daemon).
      stack: Keyword.get(opts, :stack, :phoenix),
      timeout: timeout,
      placement_name: Keyword.get(opts, :placement_name),
      # B-445 §C9: the CONTROL-PLANE slug. restart_app otherwise derives it from
      # the VM name, which yields "my_app_ingest" for a co-located placement
      # while ops_center calls that project "my_app" with placement "ingest" —
      # so the app_* spans and the start_app/total spans landed under different
      # project_slugs and could not be grouped together.
      project_slug: slug,
      # B-445 §C9: the control plane decides whether this VM must migrate
      # (manifest §2.8 — fusebox is a primitive library, not a controller).
      # Absent the opt this is `true`, i.e. today's behaviour.
      run_migrations: Keyword.get(opts, :run_migrations, true)
    )
  end

  @impl true
  def stop_app(name, slug, opts) do
    Fusebox.VM.stop_app(name,
      release_name: Keyword.get(opts, :release_name, slug),
      timeout: Keyword.get(opts, :app_stop_budget_ms, Fusebox.Config.app_stop_budget_ms())
    )
  end

  @impl true
  def health_check(name, opts) do
    cluster_ip = resolve_cluster_ip(name)

    health_opts =
      [
        port: Keyword.get(opts, :health_port, 4000),
        path: Keyword.get(opts, :health_path, "/health"),
        timeout: Keyword.get(opts, :health_timeout, 5_000)
      ]
      |> maybe_put(:ip, cluster_ip)

    # B-065: retry with exponential back-off for up to health_budget_ms.
    # New VMs take 2-5s after beam start for Phoenix to bind the HTTP
    # port. A single-shot probe hits econnrefused and the swap never
    # advances.
    #
    # B-899: the budget bounds the RETRIES, never the first attempt. It used
    # to be a guard clause on `retry_health_check/4` — so a caller that passed
    # no `:health_budget_ms` (the default, 0) got a ZERO-shot check: an instant
    # `{:error, :health_check_budget_exhausted}` with no HTTP request made at
    # all. Measured live on host5 2026-08-04: 27 MICROSECONDS to "fail" a
    # probe against a VM that was answering 200 on :4000/health.
    #
    # `ControlPlane.health_check/3` — the helper behind `apply_config/3` and
    # `apply_version/4` — reads `:health_budget_ms` to set its OWN retry
    # deadline but does NOT put it into the opts it hands the adapter. So both
    # of those primitives never health-checked anything: they burned their full
    # 60s deadline on ~30 no-op adapter calls and returned
    # `:health_check_budget_exhausted`. `apply_config` then rolls the env file
    # back, so `observed_config_hash` never advances and OpsCenter's reconciler
    # re-dispatches forever — a permanent livelock that restarted six live
    # my_app placements every ~2 minutes and consumed 90% of the (single-
    # threaded) Reconciler.Loop's actuation capacity, starving every other
    # project's swap phases.
    #
    # `health_check_vm/3` was immune only because B-065 hard-codes a 30s budget
    # at that ONE call site. Same shape as B-886: the fix landed on one half of
    # a pair and not the other.
    budget_ms = Keyword.get(opts, :health_budget_ms, 0)
    retry_health_check(name, health_opts, budget_ms, 100)
  end

  defp retry_health_check(name, health_opts, budget, delay) do
    t0 = System.monotonic_time(:millisecond)

    case Health.vm_health(name, health_opts) do
      {:ok, %{healthy: true}} ->
        :ok

      {:ok, %{healthy: false, status: status}} ->
        {:error, {:health_unhealthy, status}}

      {:error, {:connect_failed, _reason}} ->
        # Port not open yet — retry after back-off, until the budget is spent.
        # A budget of 0 means "no retries", NOT "no attempt": we have already
        # probed once above by the time we get here.
        elapsed = System.monotonic_time(:millisecond) - t0
        remaining = budget - max(elapsed, delay)

        if remaining <= 0 do
          {:error, :health_check_budget_exhausted}
        else
          Process.sleep(min(delay, remaining))
          retry_health_check(name, health_opts, remaining, min(delay * 2, 5_000))
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_cluster_ip(name) do
    case VM.status(name) do
      {:ok, %{cluster_ip: ip}} when is_binary(ip) and ip != "" -> ip
      _ -> nil
    end
  end

  @impl true
  def register_haproxy(slug, vm_name, opts) do
    case VM.ip(vm_name) do
      {:ok, ip} ->
        domains = Keyword.get(opts, :domains, [])
        port = Keyword.get(opts, :health_port, 4000)
        service_id = Keyword.get(opts, :haproxy_service_id, default_service_id(slug))

        service_def = %{
          id: service_id,
          name: slug,
          servers: ["http://#{ip}:#{port}"],
          domains: domains,
          tls: true,
          health_check: %{
            path: Keyword.get(opts, :health_path, "/health"),
            interval: "5s",
            timeout: "3s"
          }
        }

        case HAProxy.register_service(service_def) do
          :ok -> :ok
          {:error, reason} -> {:error, {:haproxy_reload_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:vm_ip_unavailable, reason}}
    end
  end

  defp env_file_path(slug, opts) do
    case Keyword.get(opts, :env_file) do
      nil -> Path.join(Fusebox.Config.env_dir(), "#{slug}.env")
      path -> path
    end
  end

  # Snippet ID convention: `<slug>-<server_name>` so each fusebox host
  # contributes exactly one snippet per project (and overwrites it on
  # re-deploy). The previous `<slug>-<:inet.gethostname/0>` pattern
  # picked up either the bare-metal hostname (`opscenter1`) or — when
  # the running ops_center release rendered service_def using its own
  # process — the rootfs hostname (`Ubuntu-2404-noble-amd64-base`).
  # That mismatched the legacy `<slug>-host1.cfg` already on disk
  # and Fusebox.HAProxy's assemble step then concatenated TWO
  # `backend be_<slug>` blocks, which `haproxy -c` rejects. Per
  # 2026-04-30 fail-over test: every apply_version on either server
  # produced an orphan snippet.
  defp default_service_id(slug) do
    "#{slug}-#{server_name()}"
  end

  defp server_name do
    case Application.get_env(:fusebox, Fusebox.HeartbeatPump, [])[:server_name] do
      name when is_binary(name) and name != "" ->
        name

      _ ->
        # Last-resort fallback so we never crash. Two hosts won't
        # collide as long as the bare-metal hostnames differ, and the
        # `host-` prefix makes it obvious the env var was missing.
        {:ok, hostname} = :inet.gethostname()
        "host-#{hostname}"
    end
  end
end
