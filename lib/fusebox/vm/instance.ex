defmodule Fusebox.VM.Instance do
  @moduledoc """
  Per-VM GenServer owning the Firecracker struct.

  Manages the full VM lifecycle: configure -> start -> boot -> monitor -> stop.
  Tracks state, readiness, IP address. Monitors the VM process via systemd.
  Emits telemetry on state transitions. Cleans up on termination.

  Firecracker processes are spawned as systemd transient services
  (`fusebox-vm-{name}.service`) so they survive BEAM restarts. On startup,
  existing services are discovered and VMs are re-adopted without rebooting.
  See `docs/SYSTEMD_PERMISSIONS.md` for required permissions.

  ## States

  - :configuring - Initial configuration phase
  - :starting - Firecracker process starting
  - :booting - VM booting, waiting for init
  - :running - VM running, init signaled ready
  - :app_ready - Application inside VM is ready
  - :stopping - VM being stopped
  - :stopped - VM fully stopped
  - :crashed - VM process died unexpectedly
  """
  use GenServer, restart: :temporary

  require Logger

  # B-611: max bytes of the guest serial-console tail captured into the pre-stop
  # diagnostic. Bounds the diagnostic file (one per VM, overwritten each stop, so
  # total on-disk is bounded by ~#{256}KiB × live-VM-count).
  @console_tail_bytes 256 * 1024

  # B-700 graceful stop budgets. Deliberately tight: this runs on EVERY VM stop,
  # including inside a phased swap, and must never make a stop slower than the
  # 30s hard path it replaces.
  #
  # `release stop` gets 10s — the same bound restart_app uses, since a mid-boot
  # BEAM has no distribution listener and would otherwise hang. The whole guest
  # script gets 20s including SSH setup. There is no post-poweroff wait: firecracker
  # does not exit when the guest halts (measured), so waiting would only burn budget.
  # B-1186: how often the guest balloon driver reports free/available memory
  # back to the host. 60s is cheap (a virtio notification) and makes guest
  # pressure observable at all, which the host side cannot infer: Firecracker's
  # RSS is a high-water mark, so a guest that freed 18 GiB looks identical to
  # one still using it.
  @balloon_stats_interval_s 60

  @release_stop_timeout_ms 10_000
  @quiesce_timeout_ms 20_000

  @type state ::
          :configuring
          | :starting
          | :booting
          | :running
          | :app_ready
          | :stopping
          | :stopped
          | :crashed

  defstruct [
    :name,
    :firecracker,
    :ip,
    :image,
    :memory,
    :cpu,
    # B-1186: virtio-balloon size in MiB, or nil for no balloon device.
    # The balloon is the ONLY way to get guest memory back: the host commits
    # guest pages lazily as the guest touches them and never reclaims them, so
    # a VM that once peaked at its configured size pins that memory for life.
    # Firecracker rejects a balloon attach after boot ("not supported after
    # starting the microVM"), so this is decided here, pre-boot, or not at all.
    :balloon_mib,
    :serial_log,
    :opts,
    :started_at,
    :created_at,
    :ready_waiters,
    :app_ready_waiters,
    :systemd_unit,
    :cluster_bridge,
    :cluster_ip,
    :cluster_tap,
    state: :configuring,
    persistent: false
  ]

  # Client API

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: via(name))
  end

  @doc "Get the current state of this VM instance."
  @spec get_state(String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_state(name) do
    case lookup(name) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, :get_state)
    end
  end

  @doc """
  Resize this VM's balloon (B-1186), in MiB.

  Inflating hands guest memory back to the host; deflating returns it to the
  guest. This is the only lever that shrinks a running VM's footprint —
  `mem_size_mib` is fixed at boot and Firecracker has no memory hotplug.

  Requires a balloon attached pre-boot (`balloon_mib` at start). Firecracker
  rejects an attach on a running VM, so a VM booted without one must be
  restarted to gain the capability; `{:error, :no_balloon}` says exactly that.

  Inflation is cooperative: it can only reclaim what the guest genuinely has
  free, and squeezing a busy guest pushes it into its own reclaim. The device
  is always attached with `deflate_on_oom: true` as the safety valve.
  """
  @spec resize_balloon(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  def resize_balloon(name, amount_mib) when is_integer(amount_mib) and amount_mib >= 0 do
    case lookup(name) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, {:resize_balloon, amount_mib}, 30_000)
    end
  end

  @doc """
  Guest-reported balloon statistics (B-1186): `free_memory`, `available_memory`,
  `total_memory`, and `actual_mib` vs `target_mib`.

  This is the only view of what a guest is ACTUALLY using — the host sees
  Firecracker's RSS, which is a high-water mark and says nothing about how much
  of it the guest still needs. Sizing a host from RSS is what caused B-1183.
  """
  @spec balloon_stats(String.t()) :: {:ok, map()} | {:error, term()}
  def balloon_stats(name) do
    case lookup(name) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, :balloon_stats, 15_000)
    end
  end

  @doc "Signal that VM init is ready (FIFO signal received)."
  @spec signal_ready(String.t()) :: :ok
  def signal_ready(name) do
    case lookup(name) do
      nil -> :ok
      pid -> GenServer.cast(pid, :signal_ready)
    end
  end

  @doc "Signal that the application inside the VM is ready."
  @spec signal_app_ready(String.t()) :: :ok
  def signal_app_ready(name) do
    case lookup(name) do
      nil -> :ok
      pid -> GenServer.cast(pid, :signal_app_ready)
    end
  end

  @doc "Request VM stop."
  @spec request_stop(String.t(), keyword()) :: :ok | {:error, :not_found}
  def request_stop(name, opts \\ []) do
    case lookup(name) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, {:stop, opts}, 60_000)
    end
  end

  @doc "Wait for VM to reach at least :running state."
  @spec wait_ready(String.t(), pos_integer()) ::
          :ok | {:error, :timeout | :not_found | {:start_failed, String.t()}}
  def wait_ready(name, timeout \\ 120_000) do
    case lookup(name) do
      nil ->
        {:error, :not_found}

      pid ->
        try do
          GenServer.call(pid, {:wait_ready, timeout}, timeout + 1_000)
        catch
          :exit, {:timeout, _} ->
            {:error, :timeout}

          :exit, {{:start_failed, message}, _call} ->
            {:error, {:start_failed, message}}

          :exit, {:noproc, _call} ->
            {:error, :not_found}

          :exit, {reason, _call} ->
            {:error, {:vm_crashed, inspect(reason)}}
        end
    end
  end

  @doc "Get VM's IP address."
  @spec get_ip(String.t()) :: {:ok, String.t()} | {:error, :not_found | :no_ip}
  def get_ip(name) do
    case lookup(name) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, :get_ip)
    end
  end

  @doc "Rename a VM instance, re-registering it under the new name."
  @spec rename(String.t(), String.t()) :: :ok | {:error, :not_found}
  def rename(old_name, new_name) do
    case lookup(old_name) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, {:rename, new_name})
    end
  end

  @doc "Look up an instance PID by VM name."
  @spec lookup(String.t()) :: pid() | nil
  def lookup(name) do
    case Registry.lookup(Fusebox.VMInstanceRegistry, name) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  # Server callbacks

  # B-5166: a crash report prints state, last message and reason. On
  # 2026-12-22 a VM that could not start printed `opts.bundle_map` (a
  # project's secret values) three times. Fusebox.Redact's log filter covers
  # every process; this keeps :sys.get_status and crash reports of THIS
  # process clean even without it.
  @impl true
  def format_status(status) do
    status
    |> Map.take([:state, :message, :reason])
    |> Map.new(fn {key, value} -> {key, Fusebox.Redact.redact(value)} end)
    |> then(&Map.merge(status, &1))
  end

  @doc false
  # The bundle is only needed until it is written into the rootfs.
  def drop_secrets(%__MODULE__{opts: opts} = state) when is_list(opts),
    do: %{state | opts: Keyword.drop(opts, [:bundle_map, :env_content, :boot_token])}

  def drop_secrets(state), do: state

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    Process.flag(:trap_exit, true)

    now = System.os_time(:millisecond)

    state = %__MODULE__{
      name: name,
      image: resolve_image(Keyword.get(opts, :image)),
      memory: Keyword.get(opts, :memory, 512),
      cpu: Keyword.get(opts, :cpu, 1),
      balloon_mib: Keyword.get(opts, :balloon_mib),
      ip: Keyword.get(opts, :ip),
      persistent: Keyword.get(opts, :persistent, false),
      systemd_unit: Keyword.get(opts, :systemd_unit),
      cluster_bridge: Keyword.get(opts, :cluster_bridge),
      cluster_ip: Keyword.get(opts, :cluster_ip),
      # Adopted VMs supply cluster_tap from recovery.json so the cleanup
      # path can delete the tap when the VM stops. Fresh-start VMs leave
      # this nil; the :configure path populates it after ensure_cluster_tap.
      cluster_tap: Keyword.get(opts, :cluster_tap),
      opts: opts,
      ready_waiters: [],
      app_ready_waiters: [],
      created_at: Keyword.get(opts, :created_at) || now
    }

    if Keyword.get(opts, :adopt, false) do
      {:ok, state, {:continue, :adopt}}
    else
      {:ok, state, {:continue, :configure}}
    end
  end

  @impl true
  def handle_continue(:configure, state) do
    Logger.info("Configuring VM", vm: state.name, image: state.image)
    transition(state, :configuring)

    instance_dir = Path.join(Fusebox.Config.instance_dir(), state.name)
    File.mkdir_p!(instance_dir)

    # B-097 #3: persist the cold-start intent NOW — before the expensive rootfs
    # copy and independent of terminate/2 (which a SIGKILLed fusebox never runs)
    # — so a restart that interrupts this boot can finish it via Autostart. The
    # intent is cleared on :running (recovery.json takes over) and on explicit
    # stop. See Fusebox.VM.StartIntent.
    Fusebox.VM.StartIntent.record(state.name, state.opts)

    # Each VM needs its own rootfs copy (Firecracker opens it read-write).
    # For persistent VMs (e.g. build VM), reuse existing rootfs to preserve
    # installed toolchains and cached deps. For non-persistent VMs, always
    # start from a clean instance directory to ensure the latest image is
    # used after redeploys (no stale rootfs, socket, or serial log).
    vm_rootfs =
      if Fusebox.Zfs.golden_device?(state.image) do
        # B-187: the rootfs is an instant `zfs clone` of the golden zvol — no
        # byte copy, snapshot lineage, reaped on stop (cleanup_instance). This
        # supersedes the persistent-rootfs reuse branch (Decision 2): the clone
        # is fresh every start, so build_agent is recreate-per-version with the
        # toolchain on its cache zvol (B-188), not a reused rootfs.
        File.mkdir_p!(instance_dir)
        # Drop any pre-B-187 reused file rootfs left in the instance dir.
        File.rm(Path.join(instance_dir, "rootfs.ext4"))

        case Fusebox.Zfs.clone_instance(state.image, state.name) do
          {:ok, device} ->
            Logger.info("Cloned golden rootfs for VM",
              vm: state.name,
              golden: state.image,
              clone: device
            )

            device

          {:error, reason} ->
            # Fail loud (manifest §1.4): a clone failure must not boot a VM with
            # the wrong rootfs. The swap rolls back exactly like a copy failure.
            raise "zfs clone of golden rootfs failed — refusing to boot. " <>
                    "vm=#{state.name} golden=#{state.image} error=#{inspect(reason)}"
        end
      else
        file = Path.join(instance_dir, "rootfs.ext4")

        if state.persistent && File.exists?(file) do
          Logger.info("Reusing existing rootfs for persistent VM", vm: state.name, rootfs: file)
        else
          # For non-persistent VMs, remove any stale instance directory first.
          # A previous VM with the same name may have left behind a rootfs that
          # would shadow the newly deployed image if we only did File.cp!
          # (which does overwrite, but stale sockets/logs also cause issues).
          if !state.persistent && File.exists?(instance_dir) do
            Logger.info("Removing stale instance directory for non-persistent VM",
              vm: state.name,
              dir: instance_dir
            )

            File.rm_rf!(instance_dir)
            File.mkdir_p!(instance_dir)
          end

          Logger.info("Copying rootfs for VM", vm: state.name, from: state.image)
          copy_rootfs_sparse!(state.image, file)
        end

        # B-2753: a non-root VMM opens the file rootfs read-write; make it
        # group-writable for its run group (`Group=fusebox`). The VMM user's
        # `disk` group covers zfs-clone zvols, not this file. Applies to the
        # reuse branch too — a persistent rootfs predates the flag flip.
        if Fusebox.Systemd.Run.vmm_user_for(state.name), do: File.chmod!(file, 0o660)

        file
      end

    # B-2753: a non-root VMM must be able to create the API socket and
    # serial.log inside the fusebox-owned instance dir.
    :ok = relax_perms_for_vmm_user(state.name, instance_dir)

    # B-5179: whether this VM's console leaves the host — the control plane's
    # call (deploy option :console_logs), recorded in the instance dir so
    # LogForwarder sees it across fusebox restarts.
    _ =
      Fusebox.VM.LogForwarder.set_console_forwarding(
        instance_dir,
        Keyword.get(state.opts, :console_logs)
      )

    # B-2848: a FRESH per-VM SSH keypair per start, host-side — replaces the
    # fleet-wide exec_key baked into golden images (a committed private key in
    # the ops_center repo granting root@every-VM). The pubkey is injected into
    # the rootfs authorized_keys during the env-inject mount (pre-boot, both
    # zfs-clone and file rootfs); the private half stays in the instance dir
    # (0600, fusebox-owned) and is what Fusebox.SSH.exec authenticates with.
    # All fusebox-local: SSH into any VM works with ops_center completely down.
    ssh_key_dir = Path.join(instance_dir, "ssh")
    File.mkdir_p!(ssh_key_dir)
    per_vm_pubkey_path = Path.join(ssh_key_dir, "id_ed25519.pub")

    generate_per_vm_ssh_key(ssh_key_dir, per_vm_pubkey_path)

    # B-2849: the RESOLVED bundle (from ops_center via the RPC opts) becomes a
    # one-shot fallback file INSIDE the VM's own clone — a boot with ops_center
    # unreachable still delivers secrets (the get-ops-center-back-up path).
    # Never at rest on the host; ops_center_runtime consumes + deletes it at boot.
    bundle_map = Keyword.get(state.opts, :bundle_map)

    inject_rootfs_config(
      vm_rootfs,
      Keyword.get(state.opts, :env_file),
      per_vm_pubkey_path,
      bundle_map
    )

    # B-5166: the bundle is in the rootfs now; nothing else here reads it, so
    # this process stops holding the project's secrets for the VM's lifetime.
    state = drop_secrets(state)

    serial_log = Path.join(instance_dir, "serial.log")
    kernel_path = kernel_path()

    gateway = Fusebox.Config.http_bind_ip()
    ip = state.ip || resolve_ip(state.name, gateway, state.opts)
    tap_device = tap_name(state.name)
    mac_address = generate_mac(state.name)

    boot_args = build_boot_args(ip, gateway, state.name, state.cluster_ip)

    # Create TAP device and attach to bridge before configuring Firecracker.
    # B-2753: owned by the VMM user (non-root mode) so its TUNSETIFF needs no
    # capability.
    with :ok <- ensure_tap(tap_device, Fusebox.Systemd.Run.vmm_user_for(state.name)),
         {:ok, cluster_tap, cluster_mac} <- configure_cluster_tap(state) do
      configure_firecracker(
        state,
        instance_dir,
        vm_rootfs,
        serial_log,
        kernel_path,
        ip,
        tap_device,
        mac_address,
        boot_args,
        cluster_tap,
        cluster_mac
      )
    else
      {:error, reason} ->
        Logger.error("VM network setup failed", vm: state.name, reason: inspect(reason))
        {:stop, reason, state}
    end
  end

  def handle_continue(:start_vm, state) do
    transition(state, :starting)
    Logger.info("Starting VM via systemd scope", vm: state.name)

    fc = state.firecracker
    %{binary: binary, args: args, api_sock: sock, config: config} = Firecracker.dry_run(fc)

    # Write config file if not already set (mirrors Firecracker.start/1 logic)
    {args, config_file} =
      if is_nil(sock) and is_nil(fc.config_file) do
        path = Path.join([System.tmp_dir(), "#{fc.id}.config.json"])
        File.write!(path, :json.encode(config))
        {["--config-file", path | args], path}
      else
        {args, fc.config_file}
      end

    # B-2817: a previous start that failed AFTER firecracker bound the API
    # socket (e.g. a drive-apply error) leaves the socket file behind, and
    # firecracker refuses to bind an existing path — every boot-revival retry
    # then dies with FailedToBindSocket forever and the loop never self-heals.
    # The socket can only exist here if a previous VMM died without cleanup
    # (the stop path unlinks it), so removing it is always safe. Observed live
    # 2026-11-15: the B-2753 canary's retry loop wedged exactly this way until
    # an operator removed the socket by hand.
    if is_binary(sock), do: File.rm(sock)

    # B-2716: the instance dir (api socket, rootfs.ext4, serial.log) is the only
    # path a sandboxed firecracker may write. No socket = config-file mode
    # under System.tmp_dir(), which PrivateTmp would hide, so no sandbox then.
    rw_paths = if is_binary(sock), do: [Path.dirname(sock)], else: []

    case Fusebox.Systemd.Run.start_scope(state.name, binary, args,
           memory: state.memory,
           rw_paths: rw_paths
         ) do
      {:ok, %{unit: unit}} ->
        # Wait for the API socket to appear on disk
        :ok = wait_for_socket(sock, 5_000)

        req = Req.new(base_url: "http://localhost", unix_socket: sock)

        fc = %{
          fc
          | api_sock: sock,
            process: nil,
            config_file: config_file,
            state: :started,
            req: req
        }

        # Apply configuration via HTTP API (drives, network, etc.)
        fc = Firecracker.apply(fc)
        put_serial(req, state.serial_log, state.name)

        # B-5173: the dep records a failed PUT in fc.errors and carries on. A
        # VM without its NIC or a drive must not boot: it would run
        # unreachable (seen: eth0's tap deleted under it, "No route to host").
        case config_errors(fc) do
          :ok ->
            new_state = %{state | firecracker: fc, state: :starting, systemd_unit: unit}
            {:noreply, new_state, {:continue, :boot_vm}}

          {:error, errors} ->
            Logger.error("VM configuration failed, not booting",
              vm: state.name,
              errors: inspect(errors)
            )

            Fusebox.Systemd.Run.stop_scope(state.name)
            {:stop, {:vm_config_failed, errors}, %{state | firecracker: fc, systemd_unit: unit}}
        end

      {:error, reason} ->
        Logger.error("Failed to start VM via systemd",
          vm: state.name,
          reason: inspect(reason)
        )

        {:stop, {:start_failed, inspect(reason)}, state}
    end
  end

  def handle_continue(:boot_vm, state) do
    transition(state, :booting)
    Logger.info("Booting VM", vm: state.name)

    case Firecracker.boot(state.firecracker) do
      {:error, reason} ->
        Logger.error("Failed to boot VM", vm: state.name, reason: inspect(reason))
        {:stop, {:boot_failed, reason}, state}

      %Firecracker{} = fc ->
        new_state = %{
          state
          | firecracker: fc,
            state: :booting,
            started_at: System.monotonic_time(:millisecond)
        }

        # Register in VMRegistry
        register_in_registry(new_state)

        # Start active readiness polling (SSH port check every 2s)
        Process.send_after(self(), :poll_ready, 2_000)

        # Start systemd process monitoring (every 5s)
        Process.send_after(self(), :check_process, 5_000)

        {:noreply, new_state}
    end
  end

  def handle_continue(:adopt, state) do
    Logger.info("Adopting running VM from systemd scope", vm: state.name)

    unit = state.systemd_unit || Fusebox.Systemd.Run.unit_name(state.name)

    if !Fusebox.Systemd.Run.active?(state.name) do
      Logger.error("Cannot adopt VM — systemd scope not active", vm: state.name, unit: unit)
      {:stop, {:adopt_failed, :scope_not_active}, state}
    else
      instance_dir = Path.join(Fusebox.Config.instance_dir(), state.name)
      api_sock = Path.join(instance_dir, "firecracker.sock")

      # B-2817: the socket file is NOT required to adopt. The VMM is proven by
      # kernel truth plus the active systemd scope; the API channel is only
      # needed for post-boot control (balloon resize/stats). firecracker does
      # not recreate a socket while running, so a VM whose socket file was
      # lost — deleted by an operator clearing a stale socket during a wedged
      # retry loop, observed live 2026-11-15 on the B-2753 canary — is healthy
      # in the kernel but was PERMANENTLY un-adoptable: the registry
      # reconciler logged `kernel-only, re-adopting past dwell` every cycle
      # and the process scanner flagged the untracked VMM as
      # `unexpected_process_on_host` every scan. Adopt with a degraded (nil
      # req) channel — the balloon paths already handle a nil req — and log
      # it; a later recycle/restart restores socket and channel.
      #
      # B-726 item 2: keep the surrounding-state capture either way — WHY the
      # socket was missing on 2026-07-24 was never established, and by the time
      # anyone looked the evidence had been `zfs destroy`ed by the very
      # cleanup that failure triggered. A missing socket now adopts, but the
      # next occurrence should still be immediately diagnosable.
      {channel, req} = adopt_api_channel(api_sock)

      unless channel == :socket do
        Logger.warning(
          "Adopting VM WITHOUT the API socket — balloon control degraded until the VMM next restarts",
          vm: state.name,
          sock: api_sock,
          instance_dir_exists: File.exists?(instance_dir),
          instance_dir_contents: inspect(adoption_dir_listing(instance_dir)),
          running_in_kernel: running_in_kernel?(state.name),
          scope_active: true,
          unit: unit
        )

        :telemetry.execute([:fusebox, :vm, :adopt_degraded], %{}, %{
          name: state.name,
          reason: :socket_not_found,
          instance_dir_contents: adoption_dir_listing(instance_dir),
          running_in_kernel: running_in_kernel?(state.name)
        })
      end

      # Build a minimal Firecracker struct for the adopted VM
      firecracker = %Firecracker{
        id: state.name,
        api_sock: api_sock,
        process: nil,
        state: :running,
        req: req
      }

      serial_log = Path.join(instance_dir, "serial.log")

      new_state = %{
        state
        | firecracker: firecracker,
          serial_log: serial_log,
          systemd_unit: unit,
          state: :running,
          started_at: System.monotonic_time(:millisecond)
      }

      # Register in VMRegistry
      register_in_registry(new_state)

      # Start systemd process monitoring
      Process.send_after(self(), :check_process, 5_000)

      Logger.info("VM adopted successfully",
        vm: state.name,
        ip: state.ip,
        unit: unit,
        api_channel: channel
      )

      Fusebox.VM.broadcast_event(state.name, :state_changed, %{from: :adopted, to: :running})

      # B-097 #3: an adopted VM is up — drop any leftover cold-start intent so
      # it isn't seen as "interrupted" on a later restart. (Adoption bypasses
      # signal_ready, where a cold start would otherwise clear it.)
      Fusebox.VM.StartIntent.clear(state.name)

      {:noreply, new_state}
    end
  end

  @impl true
  def handle_call(:get_state, _from, state) do
    reply = %{
      name: state.name,
      state: state.state,
      ip: state.ip,
      cluster_ip: state.cluster_ip,
      cluster_bridge: state.cluster_bridge,
      # cluster_tap MUST be exposed via get_state — Fusebox.Cleanup's
      # orphan-tap sweep uses it to identify live taps. Without this,
      # cluster_tap defaults to nil for every VM in the list and the
      # sweep deletes every c-* tap on disk including the live ones,
      # killing every cluster overlay on the next 5-min reaper tick.
      cluster_tap: state.cluster_tap,
      image: state.image,
      memory: state.memory,
      cpu: state.cpu,
      balloon_mib: state.balloon_mib,
      persistent: state.persistent,
      started_at: state.started_at,
      created_at: state.created_at
    }

    {:reply, {:ok, reply}, state}
  end

  def handle_call({:resize_balloon, amount_mib}, _from, state) do
    cond do
      is_nil(state.balloon_mib) ->
        {:reply, {:error, :no_balloon}, state}

      # B-2817: an adopted VM whose socket file was lost has req: nil — the
      # VMM is running but there is no API channel to PATCH the balloon.
      is_nil(state.firecracker) or is_nil(state.firecracker.req) or state.state != :running ->
        {:reply, {:error, {:no_api_channel, state.state}}, state}

      true ->
        # configure/3 marks the model applied? = false; apply/1 then PATCHes it
        # because the VM is past boot. Errors accumulate on the struct rather
        # than raising, so check them explicitly instead of assuming success.
        fc =
          state.firecracker
          |> Firecracker.configure(:balloon, %{amount_mib: amount_mib})
          |> Firecracker.apply()

        case Enum.filter(fc.errors, fn {key, _} -> key == :balloon end) do
          [] ->
            Logger.info("Balloon resized",
              vm: state.name,
              from_mib: state.balloon_mib,
              to_mib: amount_mib
            )

            {:reply, :ok, %{state | firecracker: fc, balloon_mib: amount_mib}}

          errs ->
            Logger.warning("Balloon resize failed",
              vm: state.name,
              to_mib: amount_mib,
              errors: inspect(errs)
            )

            {:reply, {:error, {:balloon_resize_failed, errs}}, state}
        end
    end
  end

  def handle_call(:balloon_stats, _from, state) do
    cond do
      is_nil(state.balloon_mib) ->
        {:reply, {:error, :no_balloon}, state}

      is_nil(state.firecracker) or is_nil(state.firecracker.req) ->
        {:reply, {:error, {:not_running, state.state}}, state}

      true ->
        {:reply, fetch_balloon_stats(state.firecracker.req), state}
    end
  end

  def handle_call(:get_ip, _from, state) do
    case state.ip do
      nil -> {:reply, {:error, :no_ip}, state}
      ip -> {:reply, {:ok, ip}, state}
    end
  end

  def handle_call({:rename, new_name}, _from, state) do
    old_name = state.name

    # Re-register in the process registry under the new name.
    # Registry requires unregister + register (no atomic rename).
    Registry.unregister(Fusebox.VMInstanceRegistry, old_name)

    case Registry.register(Fusebox.VMInstanceRegistry, new_name, nil) do
      {:ok, _} ->
        Logger.info("VM instance renamed", vm: old_name, new_name: new_name)
        {:reply, :ok, %{state | name: new_name}}

      {:error, {:already_registered, _}} ->
        # Roll back — re-register under old name
        Registry.register(Fusebox.VMInstanceRegistry, old_name, nil)
        {:reply, {:error, :name_taken}, state}
    end
  end

  def handle_call({:wait_ready, _timeout}, _from, %{state: vm_state} = state)
      when vm_state in [:running, :app_ready] do
    {:reply, :ok, state}
  end

  def handle_call({:wait_ready, timeout}, from, state) do
    timer_ref = Process.send_after(self(), {:ready_timeout, from}, timeout)
    new_waiters = [{from, timer_ref} | state.ready_waiters]
    {:noreply, %{state | ready_waiters: new_waiters}}
  end

  def handle_call({:stop, opts}, _from, state) do
    force = Keyword.get(opts, :force, false)
    transition(state, :stopping)
    Logger.info("Stopping VM", vm: state.name, force: force)

    # B-611: capture a final diagnostic (console tail + cgroup/PSI) to a durable,
    # bounded file BEFORE the stop — the serial.log and the cgroup unit vanish the
    # instant the VM is torn down, so a control-plane recreate of an app-dead VM
    # would otherwise destroy the only evidence of why it died (B-594). Fail-soft:
    # never raises, never delays the stop.
    capture_final_diagnostic(state)

    # B-700: bring the guest down cleanly BEFORE asking systemd to stop the unit.
    # Fail-soft and bounded — whatever happens we still call stop_scope below, so
    # the worst case is exactly the old behaviour.
    quiesce_guest(state, force)

    case Fusebox.Systemd.Run.stop_scope(state.name) do
      :ok ->
        # Clean up the API socket manually (Firecracker.stop/1 does this via cleanup_files)
        if state.firecracker.api_sock, do: File.rm_rf(state.firecracker.api_sock)
        if state.firecracker.config_file, do: File.rm_rf(state.firecracker.config_file)

        fc = %{state.firecracker | state: :exited}
        new_state = %{state | firecracker: fc, state: :stopped}
        unregister_from_registry(state.name)
        Fusebox.VM.broadcast_event(state.name, :stopped, %{})
        {:stop, :normal, :ok, new_state}

      {:error, reason} ->
        Logger.error("Failed to stop VM", vm: state.name, reason: inspect(reason))
        {:reply, {:error, reason}, state}
    end
  end

  # --- B-700: graceful guest shutdown before the unit stop (fail-soft) ---

  # Stopping the unit alone is a hard kill of the VM: firecracker does not exit on
  # SIGTERM, so systemd waits out TimeoutStopSec (30s), SIGKILLs it, and records
  # `Result=timeout` — which is what leaves the transient unit `failed`. The guest
  # never gets to shut down, so the BEAM inside is killed mid-flight: open DB
  # transactions are cut, `terminate/2` never runs, Oban jobs are not drained.
  #
  # Do it properly instead. Inside the guest:
  #
  #   1. Kill `heart` FIRST. heart is the only thing that can respawn the BEAM;
  #      kill the BEAM with heart alive and it re-execs HEART_COMMAND immediately
  #      (the 2026-05-11 phantom-daemon loop). This ordering is load-bearing.
  #   2. `bin/<release> stop` — the real OTP shutdown. `:init.stop()` stops
  #      applications in reverse dependency order, so supervisors run their
  #      `terminate/2`, Ecto checks connections back in and finishes in-flight
  #      transactions, and Oban stops accepting work. Bounded, because a mid-boot
  #      BEAM has no distribution listener and `stop` would otherwise block until
  #      the SSH timeout.
  #   3. `sync`, then `poweroff` to halt the guest.
  #
  # On (3), measured on host6 2026-07-23 — firecracker does NOT exit when the
  # guest powers off. `poweroff -f` halts the guest, but the firecracker process
  # stays alive with a dead guest, so do not wait for it to disappear.
  #
  # It still matters, and this is the actual mechanism of the speedup: with the
  # guest halted, the subsequent `systemctl stop` completed in **3s with
  # Result=success**, against the usual **30s ending in Result=timeout** for a
  # live guest. A running guest keeps firecracker's vCPU threads busy so it never
  # services SIGTERM and systemd has to SIGKILL it at the timeout; a halted guest
  # lets it exit promptly. So quiescing both protects the app's data AND turns the
  # hard 30s kill into a fast clean stop — which is what stops the B-700 unit leak
  # at its source rather than reaping it afterwards.
  #
  # Every step is best-effort and time-boxed; `stop_scope` still runs afterwards
  # and remains the thing that actually guarantees the VM is gone. `force: true`
  # skips all of it (that is what force means).
  defp quiesce_guest(_state, true), do: :ok

  defp quiesce_guest(state, _force) do
    if graceful_stop_enabled?() do
      do_quiesce(state)
    else
      :ok
    end
  end

  defp do_quiesce(state) do
    Logger.info("Quiescing guest before stop", vm: state.name)

    case quiesce_exec(state) do
      {:ok, %{exit_code: 0}} ->
        # Deliberately do NOT wait for firecracker to exit — it doesn't, even with
        # the guest halted (measured). Fall straight through to stop_scope, which
        # is now the fast path rather than the 30s one.
        :ok

      other ->
        # An unreachable / already-dead guest is normal here (we may be stopping a
        # VM precisely because it is wedged). Note it and fall through to the hard
        # stop; never escalate.
        # info, not debug: at debug this hid for 2.5 months that the quiesce
        # never ran at all (2026-10-04, see quiesce_exec/2).
        Logger.info("Guest quiesce did not complete cleanly — hard stop",
          vm: state.name,
          result: inspect(other)
        )

        :ok
    end
  rescue
    e ->
      Logger.info("Guest quiesce raised — hard stop", vm: state.name, error: Exception.message(e))
      :ok
  catch
    kind, reason ->
      Logger.info("Guest quiesce threw — hard stop",
        vm: state.name,
        kind: kind,
        reason: inspect(reason)
      )

      :ok
  end

  @doc """
  Run the quiesce script against the guest at `state.ip` (pure over `ssh_fun`).

  It runs INSIDE this Instance's `handle_call({:stop, _})`, so it must not
  resolve the VM by name: `Fusebox.SSH.exec/3` → `Fusebox.VM.ip/1` →
  `Instance.get_ip/1` is a `GenServer.call` to this very process, which exits
  `:calling_self`. `do_quiesce/1`'s catch swallowed that at debug level, so
  from B-700 (2026-07-23) until 2026-10-04 every stop was a hard kill — no
  guest ever ran `terminate/2` (worker_app B-1701's hand-off found it).
  """
  @spec quiesce_exec(map(), (String.t(), String.t(), keyword() -> term())) :: term()
  def quiesce_exec(state, ssh_fun \\ &Fusebox.SSH.ssh_exec/3)

  def quiesce_exec(%{name: name, ip: ip}, ssh_fun) when is_binary(ip) and ip != "" do
    # B-2848 follow-up (B-3321): authenticate with THIS VM's per-VM key.
    # Without key_user_dir, ssh_exec/3 falls back to the retired fleet
    # exec_key dirs, the guest refuses the login, and every "graceful" stop
    # degrades to a hard kill — losing whatever the guest had in flight
    # (2026-11-29 host7: a deploy hard-stopped a gate VM 3 minutes into a
    # compile and left 1077 .beam files empty on the persistent drive).
    # key_user_dir/1 is a pure filesystem lookup: nil when the VM has no
    # per-VM key yet, which flows through to the legacy fallback.
    ssh_fun.(ip, quiesce_command(),
      timeout: @quiesce_timeout_ms,
      key_user_dir: Fusebox.SSH.key_user_dir(name)
    )
  end

  def quiesce_exec(_state, _ssh_fun), do: {:error, :no_ip}

  # The release binary is whatever is in /opt/app/bin that isn't one of the
  # generated helpers — discovered in-guest because the release name is
  # per-project (`project.release_name`) and is not derivable from the VM name.
  #
  # `poweroff` is backgrounded so sshd can return before the kernel goes down;
  # otherwise the connection dies mid-command and we would report failure for a
  # shutdown that actually worked.
  #
  # The background subshell MUST detach all three fds. A `( ... ) &` that inherits
  # stdout/stderr keeps the SSH channel open, so ssh waits for it even though the
  # foreground command has exited — that hung a manual test for two minutes before
  # the guest went down. `</dev/null` likewise stops it competing for stdin.
  defp quiesce_command do
    """
    set +e
    pkill -9 -x heart 2>/dev/null
    RB=$(ls /opt/app/bin 2>/dev/null | grep -vE '\\.bat$|^migrate$|^server$' | head -1)
    if [ -n "$RB" ] && [ -x "/opt/app/bin/$RB" ]; then
      timeout #{div(@release_stop_timeout_ms, 1000)} /opt/app/bin/$RB stop >/dev/null 2>&1
    fi
    sync
    ( sleep 1; poweroff -f || poweroff ) >/dev/null 2>&1 </dev/null &
    exit 0
    """
  end

  defp graceful_stop_enabled?, do: Application.get_env(:fusebox, :graceful_vm_stop, true)

  # --- B-611: pre-stop final diagnostic (fail-soft) ---

  # Capture the guest console tail + cgroup/PSI snapshot to a durable, bounded
  # file OUTSIDE the instance dir (which is reaped on stop), and log a retrievable
  # pointer (→ VictoriaLogs). MUST be fully fail-soft — it can never raise or
  # delay the stop it precedes. Mirrors the save_recovery_state/1 rescue pattern.
  defp capture_final_diagnostic(state) do
    dir = diagnostic_dir()
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{state.name}.diag")

    cgroup = safe_cgroup(state.name)
    tail = console_tail(state.serial_log, @console_tail_bytes)
    File.write!(path, render_diagnostic(state.name, cgroup, tail))

    Logger.info("Fusebox final diagnostic captured",
      vm: state.name,
      diagnostic: path,
      cgroup_oom_kill: Map.get(cgroup, :cgroup_oom_kill),
      cgroup_mem_peak_mb: Map.get(cgroup, :cgroup_mem_peak_mb),
      psi_mem_some_avg10: Map.get(cgroup, :psi_mem_some_avg10)
    )

    :ok
  rescue
    e ->
      Logger.debug("final-diagnostic capture failed (non-fatal): #{inspect(e)}")
      :ok
  catch
    _, _ -> :ok
  end

  defp diagnostic_dir, do: Path.join(Fusebox.Config.firecracker_root(), "diagnostics")

  defp safe_cgroup(vm_name) do
    Fusebox.CgroupReader.read_for_vm(vm_name)
  rescue
    _ -> %{}
  catch
    _, _ -> %{}
  end

  @doc false
  # Last `n` bytes of the console file (seeks — never loads an unbounded log into
  # memory). Returns "" for a nil/missing/unreadable path. A truncation marker is
  # prepended when the file exceeded `n`. Public + pure for tests.
  def console_tail(path, n) when is_binary(path) and is_integer(n) and n > 0 do
    with {:ok, %{size: size}} <- File.stat(path),
         {:ok, io} <- File.open(path, [:read, :binary]) do
      pos = max(size - n, 0)

      data =
        case :file.pread(io, pos, n) do
          {:ok, d} when is_binary(d) -> d
          _ -> ""
        end

      File.close(io)
      prefix = if pos > 0, do: "...[truncated to last #{n}B of #{size}B]...\n", else: ""
      prefix <> data
    else
      _ -> ""
    end
  rescue
    _ -> ""
  catch
    _, _ -> ""
  end

  def console_tail(_path, _n), do: ""

  @doc false
  # Assemble the diagnostic file body: a header + the cgroup/PSI snapshot + the
  # guest serial-console tail. Public + pure for tests.
  def render_diagnostic(vm_name, cgroup, console_tail)
      when is_binary(vm_name) and is_map(cgroup) and is_binary(console_tail) do
    "=== fusebox final diagnostic (B-611) ===\n" <>
      "vm: #{vm_name}\n" <>
      "captured_at: #{DateTime.utc_now() |> DateTime.to_iso8601()}\n" <>
      "cgroup+psi: #{inspect(cgroup)}\n" <>
      "--- guest serial console (tail) ---\n" <>
      console_tail
  end

  @impl true
  def handle_cast(:signal_ready, state) do
    Logger.info("VM ready signal received", vm: state.name, ip: state.ip)
    transition(state, :running)

    new_state = %{state | state: :running}

    # Notify all ready waiters
    for {from, timer_ref} <- state.ready_waiters do
      Process.cancel_timer(timer_ref)
      GenServer.reply(from, :ok)
    end

    new_state = %{new_state | ready_waiters: []}

    # Update registry
    register_in_registry(new_state)

    # Broadcast PubSub event
    Fusebox.VM.broadcast_event(state.name, :state_changed, %{from: :booting, to: :running})

    # Save recovery state immediately so persistent VMs survive BEAM crashes
    save_recovery_state(new_state)

    # B-097 #3: the boot finished — recovery.json is now the durable marker, so
    # drop the in-flight cold-start intent (and reset its attempt counter).
    Fusebox.VM.StartIntent.clear(state.name)

    {:noreply, new_state}
  end

  def handle_cast(:signal_app_ready, state) do
    Logger.info("App ready signal received", vm: state.name)
    transition(state, :app_ready)

    new_state = %{state | state: :app_ready}

    # Notify app_ready waiters
    for {from, timer_ref} <- state.app_ready_waiters do
      Process.cancel_timer(timer_ref)
      GenServer.reply(from, :ok)
    end

    new_state = %{new_state | app_ready_waiters: []}

    # Update registry
    register_in_registry(new_state)

    # Broadcast PubSub event
    Fusebox.VM.broadcast_event(state.name, :app_ready, %{})

    {:noreply, new_state}
  end

  @impl true
  def handle_info(:poll_ready, %{state: :booting, ip: ip} = state) do
    # Active readiness check: try TCP connect to SSH port
    case :gen_tcp.connect(String.to_charlist(ip), 22, [], 1_000) do
      {:ok, sock} ->
        :gen_tcp.close(sock)
        Logger.info("VM reachable via SSH, signaling ready", vm: state.name, ip: ip)
        GenServer.cast(self(), :signal_ready)

      {:error, _} ->
        # Not ready yet, retry
        Process.send_after(self(), :poll_ready, 2_000)
    end

    {:noreply, state}
  end

  def handle_info(:poll_ready, state) do
    # Already past booting state, stop polling
    {:noreply, state}
  end

  def handle_info({:ready_timeout, from}, state) do
    new_waiters =
      Enum.reject(state.ready_waiters, fn {waiter_from, _ref} ->
        waiter_from == from
      end)

    GenServer.reply(from, {:error, :timeout})
    {:noreply, %{state | ready_waiters: new_waiters}}
  end

  def handle_info(:check_process, %{state: vm_state} = state)
      when vm_state in [:starting, :booting, :running, :app_ready] do
    if Fusebox.Systemd.Run.active?(state.name) do
      # Process still running, check again later
      Process.send_after(self(), :check_process, 5_000)
      {:noreply, state}
    else
      # Systemd scope went inactive — VM crashed
      Logger.warning("VM process died (systemd scope inactive)", vm: state.name)
      handle_vm_crash(:scope_inactive, state)
    end
  end

  def handle_info(:check_process, state) do
    # VM is in a terminal state, stop checking
    {:noreply, state}
  end

  def handle_info({:EXIT, _pid, reason}, state) when reason != :normal do
    # Kept for safety (linked processes other than Firecracker)
    Logger.warning("Linked process crashed", vm: state.name, reason: inspect(reason))
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    unregister_from_registry(state.name)

    case reason do
      r when r in [:shutdown, :normal] or (is_tuple(r) and elem(r, 0) == :shutdown) ->
        if state.firecracker.state == :exited do
          # Explicit stop (request_stop already killed the systemd scope).
          # Clean up TAP devices and instance directory so they don't
          # accumulate across rolling deploys.
          Logger.info("Explicit stop — cleaning up instance resources",
            vm: state.name,
            state: state.state
          )

          cleanup_instance(state)
        else
          # Graceful BEAM shutdown (e.g. Fusebox restart).
          # The Firecracker process runs in a systemd scope and will survive
          # the BEAM exit. Save recovery state so we can re-adopt it on restart.
          Logger.info("Graceful shutdown — VM continues in systemd scope",
            vm: state.name,
            state: state.state,
            unit: state.systemd_unit
          )

          save_recovery_state(state)
        end

      _ ->
        # B-726. This used to be an unconditional "kill the VM and full
        # cleanup" for ANY abnormal exit reason. On 2026-07-24 a fusebox restart
        # could not find chat-service's Firecracker API socket, landed here, and
        # stopped the scope, `zfs destroy`d the instance dataset and deleted the
        # tap — of a RUNNING, healthy, traffic-serving VM. 44h silent SPOF. And
        # because the instance dataset held the rendered chat-service.yml, the
        # ERLANG_NODE pin and the TLS cert, it destroyed the node's IDENTITY
        # too: recovery needed a full config re-deploy, not a restart.
        #
        # The verdict is now a decision, not a reflex — see `cleanup_verdict/2`.
        case cleanup_verdict(reason, running_in_kernel?(state.name)) do
          :destroy ->
            Logger.info("Stopping VM and cleaning up", vm: state.name, reason: inspect(reason))
            Fusebox.Systemd.Run.stop_scope(state.name)
            cleanup_instance(state)

          :leave_alone ->
            Logger.error(
              "REFUSING to stop or clean up this VM (B-726) — it is either still " <>
                "running in the kernel or merely un-adoptable. Left alone; fix the " <>
                "cause and restart fusebox to re-adopt.",
              vm: state.name,
              reason: inspect(reason)
            )

            :telemetry.execute([:fusebox, :vm, :cleanup_refused], %{}, %{
              name: state.name,
              reason: reason
            })

            # Keep the recovery record so a later start can try adoption again.
            save_recovery_state(state)
        end
    end

    :ok
  end

  # B-5176: the overlay NIC (eth1), only when the project uses the overlay.
  # The cluster MAC is derived from the VM name + the host's node name, so
  # it's stable across this VM's lifetime AND distinct between the two
  # hosts running the same project. We compute it once here and reuse for
  # (a) the static FDB entry on the host bridge — required because
  # `ensure_cluster_tap` disables MAC learning + flooding on the tap, so
  # without an explicit FDB entry the bridge silently drops unicast to
  # the VM; and (b) the firecracker network_interface "eth1" config below
  # so the in-VM MAC matches the FDB entry.
  defp configure_cluster_tap(state) do
    if state.cluster_bridge && state.cluster_ip do
      ct = cluster_tap_name(state.name)
      cm = generate_mac("#{state.name}-cluster-#{node()}")

      with :ok <-
             ensure_cluster_tap(
               ct,
               state.cluster_bridge,
               cm,
               Fusebox.Systemd.Run.vmm_user_for(state.name)
             ) do
        Logger.info("Cluster network configured",
          vm: state.name,
          bridge: state.cluster_bridge,
          cluster_ip: state.cluster_ip,
          tap: ct,
          mac: cm
        )

        {:ok, ct, cm}
      end
    else
      {:ok, nil, nil}
    end
  end

  defp configure_firecracker(
         state,
         instance_dir,
         vm_rootfs,
         serial_log,
         kernel_path,
         ip,
         tap_device,
         mac_address,
         boot_args,
         cluster_tap,
         cluster_mac
       ) do
    api_sock = Path.join(instance_dir, "firecracker.sock")

    firecracker_base =
      [id: state.name, firecracker_path: firecracker_bin(), api_sock: api_sock]
      |> Firecracker.new()
      |> Firecracker.configure(:boot_source, %{
        kernel_image_path: kernel_path,
        boot_args: boot_args
      })
      |> Firecracker.configure(:machine_config, %{
        vcpu_count: state.cpu,
        mem_size_mib: state.memory
      })
      |> maybe_configure_balloon(state)
      |> Firecracker.add(:drive, "rootfs",
        path_on_host: vm_rootfs,
        is_root_device: true,
        is_read_only: false
      )

    case attach_sidecar_drive(firecracker_base, state) do
      {:ok, firecracker} ->
        firecracker =
          firecracker
          |> Firecracker.add(:network_interface, "eth0",
            host_dev_name: tap_device,
            guest_mac: mac_address
          )
          |> then(fn fc ->
            if cluster_tap do
              # Reuse the cluster_mac already computed (and FDB-installed) above —
              # generating it twice was harmless but obscured the contract that
              # the host-side FDB and the guest-side eth1 MAC MUST match.
              Firecracker.add(fc, :network_interface, "eth1",
                host_dev_name: cluster_tap,
                guest_mac: cluster_mac
              )
            else
              fc
            end
          end)

        new_state = %{
          state
          | firecracker: firecracker,
            ip: ip,
            cluster_tap: cluster_tap,
            serial_log: serial_log
        }

        {:noreply, new_state, {:continue, :start_vm}}

      {:error, reason} ->
        Logger.error("Sidecar drive failed integrity check",
          vm: state.name,
          reason: inspect(reason)
        )

        {:stop, {:sidecar_integrity_check_failed, reason}, state}
    end
  end

  @doc false
  # B-5173: which recorded API errors stop the start. A missing NIC or drive
  # makes an unusable VM; anything else (balloon, ...) is only logged.
  @spec config_errors(Firecracker.t()) :: :ok | {:error, list()}
  def config_errors(%Firecracker{errors: errors}) do
    case Enum.filter(errors, fn {key, _} -> key in [:network_interfaces, :drives] end) do
      [] -> :ok
      fatal -> {:error, fatal}
    end
  end

  @doc false
  # B-5174: Firecracker 1.17 names the field `serial_out_path`; the dep still
  # sends `output_path`, which is rejected, so the serial log is set here.
  def serial_body(path), do: %{serial_out_path: path}

  defp put_serial(_req, nil, _name), do: :ok

  defp put_serial(req, path, name) do
    case Req.put(req, url: "/serial", json: serial_body(path)) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        Logger.warning("Serial log not configured", vm: name, status: status, body: inspect(body))

      {:error, reason} ->
        Logger.warning("Serial log not configured", vm: name, reason: inspect(reason))
    end
  end

  # Private helpers

  defp handle_vm_crash(reason, state) do
    :telemetry.execute([:fusebox, :vm, :crash], %{}, %{
      name: state.name,
      reason: reason
    })

    new_state = %{state | state: :crashed}
    unregister_from_registry(state.name)
    Fusebox.VM.broadcast_event(state.name, :crashed, %{reason: reason})

    # Notify all waiters of crash
    for {from, timer_ref} <- state.ready_waiters do
      Process.cancel_timer(timer_ref)
      GenServer.reply(from, {:error, :vm_crashed})
    end

    {:stop, :normal, %{new_state | ready_waiters: []}}
  end

  defp wait_for_socket(sock_path, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_socket(sock_path, deadline)
  end

  defp do_wait_for_socket(sock_path, deadline) do
    if File.exists?(sock_path) do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        raise "Timed out waiting for API socket at #{sock_path}"
      end

      Process.sleep(50)
      do_wait_for_socket(sock_path, deadline)
    end
  end

  defp transition(state, new_state) do
    :telemetry.execute([:fusebox, :vm, :state_change], %{}, %{
      name: state.name,
      from: state.state,
      to: new_state
    })
  end

  # B-1186: attach the balloon PRE-BOOT when the VM asked for one. Firecracker
  # rejects `PUT /balloon` once the microVM has started ("The requested
  # operation is not supported after starting the microVM."), so a VM that
  # boots without a balloon can never gain one without a restart — which is why
  # this is a boot-time decision and not something the reconciler can retrofit.
  #
  # `deflate_on_oom: true` is not optional: it lets the guest reclaim ballooned
  # memory under its own pressure, so an over-inflated balloon degrades into
  # slack rather than OOM-killing the workload.
  defp maybe_configure_balloon(fc, state) do
    case balloon_config(state.balloon_mib) do
      nil ->
        fc

      config ->
        Logger.info("Attaching balloon device", vm: state.name, balloon_mib: state.balloon_mib)
        Firecracker.configure(fc, :balloon, config)
    end
  end

  @doc """
  The pre-boot balloon device config for a `balloon_mib` setting, or nil for
  "no balloon device". Pure, so the policy is testable without booting a VM.

  `deflate_on_oom: true` is unconditional and must stay that way: it is what
  lets the guest take ballooned memory back under its own pressure, so an
  over-inflated balloon degrades into slack instead of OOM-killing the
  workload. A balloon without it is a loaded gun pointed at the guest.
  """
  @spec balloon_config(non_neg_integer() | nil) :: map() | nil
  def balloon_config(nil), do: nil

  def balloon_config(mib) when is_integer(mib) and mib >= 0 do
    %{
      amount_mib: mib,
      deflate_on_oom: true,
      stats_polling_interval_s: @balloon_stats_interval_s
    }
  end

  defp fetch_balloon_stats(req) do
    case Req.get(req, url: "/balloon/statistics") do
      {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:unexpected_status, status, body}}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp register_in_registry(state) do
    Fusebox.VMRegistry.track(self(), state.name, %{
      node: node(),
      ip: state.ip,
      status: state.state,
      memory: state.memory,
      cpu: state.cpu,
      image: state.image
    })
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp unregister_from_registry(name) do
    Fusebox.VMRegistry.untrack(self(), name)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # Save state to disk so a freshly started Fusebox can re-adopt the running VM.
  # The Firecracker process continues running in its systemd scope — recovery
  # reconnects to it via the API socket rather than starting a fresh VM.
  defp save_recovery_state(state) do
    instance_dir = Path.join(Fusebox.Config.instance_dir(), state.name)

    recovery = %{
      name: state.name,
      ip: state.ip,
      image: state.image,
      memory: state.memory,
      cpu: state.cpu,
      balloon_mib: state.balloon_mib,
      tap: tap_name(state.name),
      persistent: state.persistent,
      api_sock: state.firecracker && state.firecracker.api_sock,
      systemd_unit: state.systemd_unit,
      cluster_bridge: state.cluster_bridge,
      cluster_ip: state.cluster_ip,
      cluster_tap: state.cluster_tap,
      created_at: state.created_at,
      saved_at: DateTime.to_iso8601(DateTime.utc_now())
    }

    recovery_path = Path.join(instance_dir, "recovery.json")
    File.write(recovery_path, Jason.encode!(recovery))
    Logger.info("Saved recovery state", vm: state.name, path: recovery_path)
  rescue
    e ->
      Logger.warning("Failed to save recovery state",
        vm: state.name,
        error: Exception.message(e)
      )
  end

  # B-2848: generate the per-VM SSH keypair (id_ed25519 + .pub, 0600) in the
  # instance dir's ssh/ subdir. Regenerated EVERY start (the key lives exactly
  # as long as the VM); adopted VMs reuse the existing one (generate skips
  # when present so re-adoption keeps the key the VM already trusts).
  @doc """
  B-2848: generate the per-VM SSH keypair (id_ed25519 + .pub) in `ssh_dir`.
  Idempotent on re-adoption: an EXISTING private key is never regenerated
  (the VM already trusts it). The pub copy is normalized to one line for the
  rootfs authorized_keys inject.
  """
  def generate_per_vm_ssh_key(ssh_dir, pub_path) do
    key_path = Path.join(ssh_dir, "id_ed25519")

    unless File.exists?(key_path) do
      {_, 0} =
        System.cmd(
          "ssh-keygen",
          ["-t", "ed25519", "-f", key_path, "-N", "", "-q", "-C", "fusebox-per-vm"],
          stderr_to_stdout: true
        )

      File.chmod!(key_path, 0o600)
    end

    # Normalize the pub copy for the rootfs inject (idempotent on re-adoption).
    pub = File.read!(pub_path)
    File.write!(pub_path, String.trim_trailing(pub) <> "\n")
    File.chmod!(pub_path, 0o644)
    :ok
  end

  # B-2848: the pre-boot rootfs mount now carries BOTH the env file and the
  # per-VM SSH authorized_keys. The mount happens only when at least one of
  # them has content (a nil env_file with a per-VM key still injects).
  @doc """
  B-2848: the pre-boot rootfs inject — writes /etc/app.env (env_file) AND
  /root/.ssh/authorized_keys (pubkey_path) into the rootfs in ONE mount.
  Mounts only when at least one payload is present.
  """
  def inject_rootfs_config(rootfs_path, env_file, pubkey_path, bundle_map \\ nil) do
    env_present? = is_binary(env_file) and env_file != "" and File.exists?(env_file)
    key_present? = is_binary(pubkey_path) and File.exists?(pubkey_path)
    bundle_present? = is_map(bundle_map) and map_size(bundle_map) > 0

    if env_present? or key_present? or bundle_present? do
      inject_into_mounted_rootfs(
        rootfs_path,
        if(env_present?, do: env_file),
        if(key_present?, do: pubkey_path),
        if(bundle_present?, do: bundle_map)
      )
    else
      :ok
    end
  end

  defp inject_into_mounted_rootfs(rootfs_path, env_file, pubkey_path, bundle_map) do
    # B-097 #4: collision-free across overlapping fusebox instances, and
    # unpredictable to other local users: a random 0700 dir. The
    # `fusebox-env-` prefix is preserved for Fusebox.Cleanup's orphan sweep and
    # the sudoers mount/umount rules.
    mount_point = Fusebox.TmpDir.make!("fusebox-env-")

    # B-187: a zfs-clone rootfs is a block device (/dev/zvol/…) — mount it
    # directly; a file rootfs needs `-o loop`. Done pre-boot, before firecracker
    # owns the device, so the 2026-05-22 host-mount rule (never mount while the
    # VM owns it) is respected.
    # The helper applies the same options as injection_mount_args/2.
    try do
      :ok = sudo("mount", [rootfs_path, mount_point])

      try do
        if env_file do
          :ok = refuse_symlinked_path(mount_point, "etc/app.env")
          :ok = sudo("install-file", [env_file, mount_point, "etc/app.env", "0600"])

          Logger.info("Injected env into rootfs",
            rootfs: rootfs_path,
            env_file: env_file
          )
        end

        # B-2848: the per-VM SSH authorized_keys — REPLACES whatever the
        # golden image baked (the fleet exec_key.pub is being retired), so
        # the VM trusts exactly this boot's key. /root/.ssh may not exist in
        # a fresh image layout — create it, copy the pub, lock it down.
        if pubkey_path do
          :ok = refuse_symlinked_path(mount_point, "root/.ssh/authorized_keys")
          :ok = sudo("mkdir-in", [mount_point, "root/.ssh", "0700"])

          :ok =
            sudo("install-file", [pubkey_path, mount_point, "root/.ssh/authorized_keys", "0600"])

          Logger.info("Injected per-VM SSH authorized_keys into rootfs",
            rootfs: rootfs_path
          )
        end

        # B-2849: the one-shot FALLBACK bundle — written INTO the VM's own
        # clone (never at rest on the host); ops_center_runtime consumes it when
        # ops_center is unreachable at this VM's boot and DELETES it after
        # apply. Happy path (ops_center up): the live fetch wins and this
        # file is simply refreshed on the next start (fresh clone every
        # start), never read.
        if bundle_map && map_size(bundle_map) > 0 do
          :ok = refuse_symlinked_path(mount_point, "var/lib/ops/bundle-fallback")
          :ok = refuse_symlinked_path(mount_point, "etc/passwd")
          :ok = sudo("mkdir-in", [mount_point, "var/lib/ops"])

          fallback_tmp =
            Path.join(
              System.tmp_dir!(),
              "b2849-fallback-#{:erlang.unique_integer([:positive])}.json"
            )

          Fusebox.SecureFile.write!(fallback_tmp, Jason.encode!(%{"bundle" => bundle_map}))

          {uid, gid} = rootfs_app_uid_gid(Path.join(mount_point, "etc/passwd"))
          owner = "#{uid}:#{gid}"

          :ok =
            sudo("install-file", [
              fallback_tmp,
              mount_point,
              "var/lib/ops/bundle-fallback",
              "0600",
              owner
            ])

          File.rm!(fallback_tmp)

          # The consumer (ops_center_runtime) runs as the image's `app` user inside
          # the VM, NOT root — a root-owned 0600 file is unreadable AND its
          # one-shot deletion impossible (needs write on the parent dir). The
          # 2026-11-17 live drill: fallback_bundle/0 read failed with eacces.
          # Hand BOTH the dir and the file to the app user.
          :ok = sudo("chown-in", [mount_point, "var/lib/ops", owner])

          Logger.info("Injected fallback bundle into rootfs",
            rootfs: rootfs_path,
            keys: map_size(bundle_map),
            app_uid: uid
          )
        end
      after
        ensure_unmounted(mount_point)
      end
    rescue
      e ->
        ensure_unmounted(mount_point)
        File.rm_rf(mount_point)

        raise "env injection into rootfs failed — refusing to boot a VM without config. rootfs=#{rootfs_path} env_file=#{env_file} error=#{Exception.message(e)}"
    after
      # Ensure unmount THEN rm. Previously `File.rm_rf` ran while the
      # mount was potentially still attached (the inner after discarded
      # `sudo("umount", ...)`'s return), which left both the mount and
      # the now-empty mountpoint directory on disk. After thousands of
      # deploys, the kernel's mount table held thousands of
      # `(deleted)` ext4 loop mounts on `/tmp/fusebox-env-*`, and
      # `os_mon`'s disksup scan became expensive enough that
      # `bin/fusebox stop`'s RPC timed out, leaving zombie BEAMs that
      # held the epmd name registration and broke every subsequent
      # systemd restart of fusebox. Net: every env injection MUST be
      # unmount-clean before we touch the directory.
      ensure_unmounted(mount_point)
      File.rm_rf(mount_point)
    end
  end

  # B-2849: resolve the in-VM app user's uid/gid from the rootfs's OWN
  # /etc/passwd (the fleet images standardize `app` at 10001, but parsing
  # the actual file keeps the inject honest per-image). Falls back to the
  # fleet standard when the file or entry is missing/malformed.
  defp rootfs_app_uid_gid(passwd_path, name \\ "app") do
    default = {10001, 10001}

    case File.read(passwd_path) do
      {:ok, content} ->
        content
        |> String.split("\n", trim: true)
        |> Enum.find(&String.starts_with?(&1, "#{name}:"))
        |> case do
          nil ->
            default

          line ->
            case String.split(line, ":") do
              [_name, _pw, uid_s, gid_s | _] ->
                {parse_uid(uid_s, default), parse_uid(gid_s, default)}

              _ ->
                default
            end
        end

      {:error, _} ->
        default
    end
  end

  defp parse_uid(s, default) do
    case Integer.parse(s) do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end

  # Unmount with proper error handling. Try a normal umount first; if the
  # path is simply not mounted, stop there (B-730); if busy, fall back to
  # `umount -l` (lazy detach). Log and continue on failure rather than
  # letting an unhandled `{:error, ...}` from sudo silently leak the mount.
  # Idempotent: a path that isn't a mount point is success, not failure.
  defp ensure_unmounted(mount_point) do
    first = sudo("umount", [mount_point])

    # B-730: a "not mounted" first failure is the normal idempotent case —
    # Fusebox.Image unmounted at :87/:196/:309 and this is the backstop —
    # so don't spend the `umount -l` round-trip on it.
    lazy =
      case first do
        :ok ->
          :not_attempted

        {:error, reason} ->
          if not_mounted?(reason), do: :not_attempted, else: sudo("umount-lazy", [mount_point])
      end

    case unmount_outcome(first, lazy) do
      :ok ->
        :ok

      {:lazy, first_error} ->
        Logger.warning("Mount was busy; lazy-unmounted instead",
          mount: mount_point,
          first_error: inspect(first_error)
        )

        :ok

      {:error, first_error, lazy_error} ->
        # The only remaining failure is a real leak — the B-649 signal. It
        # must stay rare enough to be meaningful.
        Logger.error("Failed to unmount and lazy-unmount; leaving mount point in place",
          mount: mount_point,
          first_error: inspect(first_error),
          lazy_error: inspect(lazy_error)
        )

        :error
    end
  end

  @doc """
  B-730: the pure decision core of `ensure_unmounted/1`.

  `umount` exits 32 with "not mounted." when the path has no mount — which
  is the *normal* state here, because `Fusebox.Image` unmounts first and
  this is the idempotent backstop. Before B-730 both the plain and the lazy
  umount failed on that path and an ERROR was logged on ~100% of assembles,
  burying the genuine B-649 leak signal.

  Returns:

    * `:ok` — nothing to do: the first umount succeeded, the path was simply
      not mounted, or the mount vanished between the two attempts
    * `{:lazy, first_error}` — mount was busy, lazy unmount rescued it
    * `{:error, first_error, lazy_error}` — a real leak. `lazy_error` is the
      lazy attempt's failure, or `nil` when the lazy attempt was never made.

  Public + pure (B-726 pattern) so the decision is testable without a live
  VM — `ensure_unmounted/1` never pairs `:not_attempted` with a real first
  failure, but this function is total over its spec regardless.
  """
  @spec unmount_outcome(:ok | {:error, term()}, :ok | :not_attempted | {:error, term()}) ::
          :ok | {:lazy, term()} | {:error, term(), term()}
  def unmount_outcome(:ok, _lazy), do: :ok

  def unmount_outcome({:error, first_error}, lazy) do
    cond do
      not_mounted?(first_error) ->
        :ok

      lazy == :ok ->
        {:lazy, first_error}

      match?({:error, _}, lazy) and not_mounted?(elem(lazy, 1)) ->
        # The mount vanished between the plain and the lazy attempt: the
        # lazy "failure" is the same idempotent no-op. Nothing is leaked.
        :ok

      match?({:error, _}, lazy) ->
        {:error, first_error, elem(lazy, 1)}

      # Total over the spec: a real first failure with no lazy attempt.
      # Unreachable from ensure_unmounted/1, but the contract must hold.
      true ->
        {:error, first_error, nil}
    end
  end

  @doc """
  True when a `umount` failure means "there was no mount to remove".

  Requires BOTH the `"(32)"` rc marker that `sudo/2` bakes into the reason
  (locale-independent — that part is ours, not util-linux's) AND the English
  "not mounted" wording, because util-linux also exits 32 for "target is
  busy", which is a real leak. A translated locale defeats the wording match
  and degrades to the pre-B-730 behaviour — one extra lazy attempt and the
  false ERROR — noisy, never silent about a genuine leak.
  """
  def not_mounted?(reason) when is_binary(reason) do
    String.contains?(reason, "(32)") and String.contains?(reason, "not mounted")
  end

  def not_mounted?(_), do: false

  defp cleanup_instance(state) do
    instance_dir = Path.join(Fusebox.Config.instance_dir(), state.name)

    # B-187: reap the zfs-clone rootfs (instant `zfs destroy`). Idempotent — a
    # VM that never used a clone has no instance dataset, so this is a no-op.
    # Only runs on explicit stop / abnormal exit (this path); a graceful fusebox
    # restart saves recovery state and leaves the clone for re-adoption.
    Fusebox.Zfs.destroy_instance(state.name)

    if state.persistent do
      # Persistent VMs keep their rootfs — only clean up transient files
      # (sockets, serial logs) so the accumulated state survives restarts.
      # `start_intent.json` is cleared here too: an explicit stop means the
      # operator/reconciler asked for this VM to be down, so Autostart must
      # NOT relaunch it from a leftover intent (B-097 #3).
      for file <- ["firecracker.sock", "serial.log", "recovery.json", "start_intent.json"] do
        File.rm(Path.join(instance_dir, file))
      end
    else
      # Non-persistent VMs: clean up the entire instance directory
      File.rm_rf(instance_dir)
    end

    # Clean up TAP devices
    tap = tap_name(state.name)
    cleanup_tap(tap)

    if state.cluster_tap do
      cleanup_tap(state.cluster_tap)
    end

    Logger.debug("Cleaned up instance resources", vm: state.name)
  end

  defp via(name) do
    {:via, Registry, {Fusebox.VMInstanceRegistry, name}}
  end

  defp firecracker_bin do
    System.find_executable("firecracker") || "/usr/bin/firecracker"
  end

  defp kernel_path do
    Path.join(Fusebox.Config.image_dir(), "vmlinux")
  end

  defp generate_ip(gateway) do
    prefix =
      case gateway do
        nil ->
          {bridge_prefix, offset} = Fusebox.Config.bridge_network()
          "#{bridge_prefix}.#{offset + 1}"

        gw ->
          gw |> String.split(".") |> Enum.take(3) |> Enum.join(".")
      end

    random_octet = :rand.uniform(200) + 20
    "#{prefix}.#{random_octet}"
  end

  defp resolve_ip(name, gateway, opts) do
    slug = slug_from_vm_name(name)

    cond do
      Keyword.has_key?(opts, :ip) and not is_nil(Keyword.get(opts, :ip)) ->
        Keyword.get(opts, :ip)

      slug != nil ->
        server_name = server_name_from_config()

        case Fusebox.NetworkPool.resolve_ip(slug, server_name, name) do
          {:ok, ip} ->
            Logger.info("NetworkPool assigned IP", vm: name, ip: ip, slug: slug)
            ip

          {:error, _} ->
            Logger.debug("NetworkPool lookup failed for #{slug}, using random IP")
            generate_ip(gateway)
        end

      true ->
        generate_ip(gateway)
    end
  end

  defp server_name_from_config do
    Application.get_env(:fusebox, Fusebox.HeartbeatPump, [])[:server_name] || "unknown"
  end

  defp slug_from_vm_name(name) when is_binary(name) do
    name
    |> String.replace(~r/-v[\d][\d.-]*$/, "")
    |> String.replace(~r/-current$/, "")
    |> String.replace(~r/-[0-9a-f]{6,}$/, "")
    |> String.replace("-", "_")
    |> case do
      "" -> nil
      slug -> slug
    end
  end

  defp slug_from_vm_name(_), do: nil

  defp generate_mac(name) do
    # Generate a deterministic MAC from the VM name
    hash = :erlang.phash2(name, 0xFFFFFF)
    b1 = Bitwise.band(hash, 0xFF)
    b2 = hash |> Bitwise.>>>(8) |> Bitwise.band(0xFF)
    b3 = hash |> Bitwise.>>>(16) |> Bitwise.band(0xFF)

    # Use locally administered, unicast MAC prefix
    "02:FC:00:#{hex(b1)}:#{hex(b2)}:#{hex(b3)}"
  end

  defp hex(byte), do: byte |> Integer.to_string(16) |> String.pad_leading(2, "0")

  defp build_boot_args(ip, gateway, vm_name, cluster_ip) do
    base =
      "console=ttyS0 reboot=k panic=1 pci=off " <>
        "ip=#{ip}::#{gateway}:255.255.255.0::eth0:off " <>
        "APP_NAME=#{vm_name} gateway=#{gateway}"

    if cluster_ip do
      base <> " CLUSTER_IP=#{cluster_ip}"
    else
      base
    end
  end

  # TAP device management — idempotent create/destroy

  @bridge_name Application.compile_env(:fusebox, :bridge_name, "fc-bridge")

  defp attach_sidecar_drive(fc, state) do
    case Keyword.get(state.opts, :sidecar_drive) do
      nil ->
        {:ok, fc}

      path when is_binary(path) ->
        cond do
          !File.exists?(path) ->
            Logger.warning("Sidecar drive not found, skipping", vm: state.name, path: path)
            {:ok, fc}

          true ->
            with :ok <- check_sidecar_filesystem(path, state.name) do
              Logger.info("Attaching sidecar drive", vm: state.name, path: path)

              {:ok,
               Firecracker.add(fc, :drive, "sidecar",
                 path_on_host: path,
                 is_root_device: false,
                 is_read_only: false
               )}
            end
        end
    end
  end

  # B-161: copy the per-instance rootfs sparse-aware. The assembled image is
  # sized to `disk_size_mb` (8 GB apparent for my_app) but mostly holes —
  # only ~2 GB is real data; it sits sparse on disk. A plain `File.cp!` reads
  # AND writes all 8 GB solid (the instance copy lands fully-allocated), ~4 min
  # on the HDD md2 mirror and the IO burst behind the B-115 swap thrash.
  # `cp --sparse=always` writes only the allocated extents, so the copy (and
  # the instance footprint) tracks real data instead of the disk_size_mb
  # envelope. Raises on failure to preserve `File.cp!`'s fail-loud contract.
  defp copy_rootfs_sparse!(src, dst) do
    case System.cmd("cp", ["--sparse=always", src, dst], stderr_to_stdout: true) do
      {_out, 0} ->
        :ok

      {out, code} ->
        raise "sparse rootfs copy failed (cp exit #{code}): #{src} -> #{dst}: #{String.trim(out)}"
    end
  end

  # e2fsck exit-code disposition (pure, tested). Exit codes are a bitmask:
  # 1 = errors corrected · 2 = corrected, reboot advised · 4 = errors LEFT
  # UNCORRECTED · 8 = operational error · 16 = usage · 32 = cancelled.
  #   * `< 4`  → `:ok`       (clean, or `-p` corrected everything)
  #   * `4..7` → `:escalate` (`-p`/preen refused to repair without confirmation)
  #   * `>= 8` → `:fail`     (operational error — not something `-y` can fix)
  @doc false
  @spec fsck_disposition(non_neg_integer()) :: :ok | :escalate | :fail
  def fsck_disposition(code) when code < 4, do: :ok
  def fsck_disposition(code) when code < 8, do: :escalate
  def fsck_disposition(_code), do: :fail

  # B-482: on `4..7`, escalate `-p` → `-fy` instead of stranding the VM. A `-p`
  #
  # B-482: on `4..7`, escalate `-p` → `-fy` instead of stranding the VM. A `-p`
  # exit 4 ("UNEXPECTED INCONSISTENCY; RUN fsck MANUALLY") is repairable — it just
  # needs the yes-to-all a human would give — and every Fusebox sidecar is
  # reconstructible (scratch = re-download, build-agent cache = re-fetch from
  # registries; manifest §1.3), so the only thing the old wedge bought was a
  # multi-hour outage waiting for someone to run the exact same `e2fsck -y`
  # (2026-07-08: the my_app ingest scratch exit-4-wedged `swap_start_new` for
  # ~10h, twice — an unclean stop leaves the ext4 dirty). `>= 8` still fails
  # closed: an operational error is not something `-y` fixes.
  defp check_sidecar_filesystem(path, vm_name) do
    case System.find_executable("e2fsck") do
      nil ->
        Logger.warning("Skipping sidecar fsck; e2fsck not found", vm: vm_name, path: path)
        :ok

      e2fsck ->
        {output, code} = System.cmd(e2fsck, ["-p", path], stderr_to_stdout: true)

        case fsck_disposition(code) do
          :ok ->
            if code != 0 do
              Logger.warning("Sidecar filesystem corrected by e2fsck -p",
                vm: vm_name,
                path: path,
                exit_code: code,
                output: String.trim(output)
              )
            end

            :ok

          :escalate ->
            Logger.warning(
              "Sidecar e2fsck -p left errors uncorrected (exit #{code}) — escalating to -fy (B-482)",
              vm: vm_name,
              path: path,
              output: String.trim(output)
            )

            escalate_sidecar_fsck(e2fsck, path, vm_name)

          :fail ->
            Logger.error("Sidecar filesystem check failed (operational error)",
              vm: vm_name,
              path: path,
              exit_code: code,
              output: String.trim(output)
            )

            {:error, {:sidecar_fsck_failed, code, String.trim(output)}}
        end
    end
  rescue
    e ->
      Logger.error("Sidecar filesystem check raised",
        vm: vm_name,
        path: path,
        error: Exception.message(e)
      )

      {:error, {:sidecar_fsck_raised, Exception.message(e)}}
  end

  # B-482: full auto-repair for a reconstructible sidecar whose `-p` preen
  # refused to finish. `-fy` forces the check and answers yes to every repair —
  # the same recovery the runbook told an operator to run by hand. Succeeds on
  # `< 8` (clean/corrected); a still-`>= 8` result is genuinely unrecoverable and
  # fails closed.
  defp escalate_sidecar_fsck(e2fsck, path, vm_name) do
    {output, code} = System.cmd(e2fsck, ["-fy", path], stderr_to_stdout: true)

    # After a forced yes-to-all repair, only a `>= 8` operational error is
    # genuinely unrecoverable; `< 8` means the filesystem is now consistent.
    if fsck_disposition(code) == :fail do
      Logger.error("Sidecar filesystem UNRECOVERABLE even with e2fsck -fy",
        vm: vm_name,
        path: path,
        exit_code: code,
        output: String.trim(output)
      )

      {:error, {:sidecar_fsck_failed, code, String.trim(output)}}
    else
      Logger.warning("Sidecar filesystem repaired by e2fsck -fy (B-482 auto-recovery)",
        vm: vm_name,
        path: path,
        exit_code: code,
        output: String.trim(output)
      )

      :ok
    end
  end

  # B-2753: when the VMM runs as the dedicated non-root user it cannot create
  # files in a fusebox-owned 0755 instance dir (serial.log, the API socket) or
  # open a fusebox-owned 0644 file rootfs read-write. Make both group-writable:
  # the VMM unit runs with `Group=fusebox` (Fusebox.Systemd.Run), and the
  # fusebox daemon itself is the files' owner. zfs-clone rootfs zvols are
  # root:disk 0660 and covered by the VMM user's `disk` group instead.
  defp relax_perms_for_vmm_user(vm_name, instance_dir) do
    if Fusebox.Systemd.Run.vmm_user_for(vm_name) do
      File.chmod!(instance_dir, 0o770)
      :ok
    else
      :ok
    end
  end

  defp ensure_tap(tap_device, owner), do: setup_tap(tap_device, owner)

  @doc false
  # B-5176: every step returns instead of crashing on a badmatch, so a failed
  # tap setup stops the start with a reason. `opts`: `:sudo` (verb, args ->
  # :ok | {:error, reason}) and `:net_dir` (default /sys/class/net), for tests.
  @spec setup_tap(String.t(), String.t() | nil, keyword()) ::
          :ok | {:error, {:tap_setup_failed, String.t(), term()}}
  def setup_tap(tap_device, owner, opts \\ []) do
    sudo = Keyword.get(opts, :sudo, &sudo/2)
    net_dir = Keyword.get(opts, :net_dir, "/sys/class/net")

    run_steps(sudo, [
      unless(File.exists?(Path.join(net_dir, tap_device)),
        do: {"tap-add", [tap_device | tap_owner_args(owner)]}
      ),
      {"link-master", [tap_device, @bridge_name]},
      {"link-up", [tap_device]}
    ])
  end

  defp run_steps(sudo, steps) do
    steps
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce_while(:ok, fn {verb, args}, :ok ->
      case sudo.(verb, args) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:tap_setup_failed, verb, reason}}}
      end
    end)
  end

  # B-2753: `user <name>` hands the persistent tap to the VMM's user, which
  # lets it TUNSETIFF (open /dev/net/tun + attach by name) with no capability.
  defp tap_owner_args(nil), do: []
  defp tap_owner_args(owner) when is_binary(owner) and owner != "", do: [owner]

  defp ensure_cluster_tap(tap_device, bridge_name, vm_mac, owner),
    do: setup_cluster_tap(tap_device, bridge_name, vm_mac, owner)

  @doc false
  # B-5176: a missing overlay bridge (one the installation never declared) is
  # `{:error, {:cluster_bridge_missing, bridge}}` before any tap exists; any
  # other failed step is `{:error, {:tap_setup_failed, step, reason}}`. Both
  # used to crash the instance process with a badmatch.
  @spec setup_cluster_tap(String.t(), String.t(), String.t(), String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def setup_cluster_tap(tap_device, bridge_name, vm_mac, owner, opts \\ []) do
    sudo = Keyword.get(opts, :sudo, &sudo/2)
    net_dir = Keyword.get(opts, :net_dir, "/sys/class/net")

    if File.exists?(Path.join(net_dir, bridge_name)) do
      with :ok <-
             run_steps(sudo, [
               unless(File.exists?(Path.join(net_dir, tap_device)),
                 do: {"tap-add", [tap_device | tap_owner_args(owner)]}
               ),
               {"link-mtu", [tap_device, to_string(Fusebox.Net.cluster_mtu())]},
               {"link-master", [tap_device, bridge_name]},
               {"link-up", [tap_device]}
             ]) do
        # Disable MAC learning — VXLAN flooding handles unknown MACs via
        # per-peer FDB entries, and bridge learning on the tap was adding
        # noise (entries flapping between local-port and vxlan paths during
        # ARP flood) that confused the L2 path.
        _ = sudo.("bridge-isolate", [tap_device])

        # With learning + flood off, the bridge will silently drop unicast
        # to vm_mac unless we tell it explicitly which port owns that MAC.
        # Before this change, ARP worked (broadcast bypasses flood-off) but
        # all subsequent unicast (ICMP, TCP, Erlang distribution) was
        # dropped at the bridge — breaking every per-project Erlang cluster.
        # Use `replace` so retries on adoption / restart are idempotent.
        _ = sudo.("fdb-replace", [normalize_mac(vm_mac), tap_device])

        :ok
      end
    else
      {:error, {:cluster_bridge_missing, bridge_name}}
    end
  end

  # `bridge fdb` expects lowercase MAC bytes; `generate_mac/1` produces
  # uppercase. Some kernels are case-insensitive but normalising is free
  # and removes one variable from the debugging surface.
  defp normalize_mac(mac) when is_binary(mac), do: String.downcase(mac)

  defp cleanup_tap(tap_device) do
    if File.exists?("/sys/class/net/#{tap_device}") do
      sudo("tap-del", [tap_device])
    end
  end

  @doc false
  # Mount options for writing into a guest root filesystem from the host. The
  # filesystem may have been modified by the guest (persistent rootfs), so the
  # kernel must not follow its symlinks (`nosymfollow`, which also covers the
  # final path component) and must not honour its setuid bits or device nodes.
  def injection_mount_args(rootfs_path, mount_point) do
    opts =
      if String.starts_with?(rootfs_path, "/dev/"),
        do: "nosymfollow,nosuid,nodev",
        else: "loop,nosymfollow,nosuid,nodev"

    ["-t", "ext4", "-o", opts, rootfs_path, mount_point]
  end

  @doc false
  # Refuse a write target inside a mounted guest filesystem when any existing
  # component of `rel_path` below `root` is a symlink. Belt and braces with the
  # `nosymfollow` mount: this check is what the tests can exercise, the mount
  # option is what holds against a race. A component the host cannot stat
  # (EACCES under a 0700 guest dir, or not yet created) ends the walk — the
  # kernel option still applies there.
  def refuse_symlinked_path(root, rel_path) do
    segments = Path.split(rel_path)

    if Enum.any?(segments, &(&1 in [".", ".."])) or Path.type(rel_path) != :relative do
      {:error, {:unsafe_path, rel_path}}
    else
      Enum.reduce_while(segments, {:ok, root}, fn seg, {:ok, acc} ->
        next = Path.join(acc, seg)

        case File.lstat(next) do
          {:ok, %File.Stat{type: :symlink}} -> {:halt, {:error, {:symlink_in_path, next}}}
          {:ok, _} -> {:cont, {:ok, next}}
          {:error, _} -> {:halt, {:ok, next}}
        end
      end)
      |> case do
        {:ok, _} -> :ok
        err -> err
      end
    end
  end

  # Every privileged step is a typed verb of the privileged helper
  # (Fusebox.Priv); the error text keeps the exit code in parentheses, which
  # not_mounted?/1 matches.
  defp sudo(verb, args) do
    case Fusebox.Priv.cmd(verb, args) do
      {_, 0} ->
        :ok

      {output, code} ->
        {:error, "sudo #{verb} #{Enum.join(args, " ")} failed (#{code}): #{output}"}
    end
  end

  @doc """
  Should an abnormally-terminating instance process tear its VM down? (B-726)

  Pure decision core, so the rule is testable without a live VM.

  Two ways to earn `:leave_alone`:

    * **the VM is still running in the kernel** — whatever went wrong is in
      *this process*, not in the VM. Destroying it converts a supervisor
      bookkeeping problem into service loss;
    * **adoption failed** — "I cannot adopt this VM" is an INFORMATION problem.
      It says a socket/scope was not where we expected, which is not evidence
      the VM should die. It is usually evidence the VM predates us.

  Destruction requires *positive* evidence: an abnormal exit AND the kernel
  agreeing the process is gone. Absence of a socket is not evidence.
  """
  @spec cleanup_verdict(term(), boolean()) :: :destroy | :leave_alone
  def cleanup_verdict({:adopt_failed, _why}, _running_in_kernel?), do: :leave_alone
  def cleanup_verdict(_reason, true = _running_in_kernel?), do: :leave_alone
  def cleanup_verdict(_reason, false = _running_in_kernel?), do: :destroy

  # B-726 item 2: what is actually in the instance dir when adoption fails?
  #
  # The one question the 2026-07-24 logs could not answer. Distinguishes "the
  # whole instance dir is gone" from "everything is there except the socket" —
  # which point at completely different causes, and the second is the one that
  # implicates `cleanup_instance/1`'s socket removal running against a VM that
  # kept running.
  @doc """
  B-2817: the API channel for an ADOPTED VM, from its instance dir's
  `firecracker.sock`.

  The socket file is deliberately NOT required: the VMM is proven by kernel
  truth plus the active systemd scope, and the channel is only needed for
  post-boot control (balloon resize/stats). firecracker does not recreate a
  socket while running, so a VM whose socket file was lost must adopt with a
  DEGRADED channel (`{:degraded, nil}`) — refusing made it healthy in the
  kernel but permanently un-adoptable, untrackable by the registry reconciler,
  and flagged as an unexpected process every scan (observed live 2026-11-16 on
  the B-2753 canary). A later recycle/restart of the VMM restores the file and
  the full channel.

  Returns `{:socket, req_client}` when the file exists, `{:degraded, nil}`
  otherwise. Callers that need the channel must already degrade on a nil req
  (the balloon paths do).
  """
  @spec adopt_api_channel(String.t()) :: {:socket, Req.Request.t()} | {:degraded, nil}
  def adopt_api_channel(api_sock) when is_binary(api_sock) do
    if File.exists?(api_sock) do
      {:socket, Req.new(base_url: "http://localhost", unix_socket: api_sock)}
    else
      {:degraded, nil}
    end
  end

  defp adoption_dir_listing(instance_dir) do
    case File.ls(instance_dir) do
      {:ok, entries} -> Enum.sort(entries)
      {:error, reason} -> {:unreadable, reason}
    end
  end

  # B-726: is this VM actually running, according to the kernel?
  #
  # The lowest available source of truth (§1.4) — `/proc`, via KernelTruth, the
  # same scan that proved chat-service was alive two seconds before fusebox
  # destroyed it. Used to gate destruction: we tear a VM down only with positive
  # evidence it is NOT running, never on the absence of a socket or a registry
  # entry.
  #
  # Fails CLOSED (treats the VM as running) if the scan itself raises, because
  # the cost of a wrong "not running" is an irreversible `zfs destroy` while the
  # cost of a wrong "running" is a leaked instance dir that the next start or a
  # reconciler pass cleans up.
  defp running_in_kernel?(vm_name) do
    Fusebox.KernelTruth.scan()
    |> Enum.any?(&(&1.name == vm_name))
  rescue
    e ->
      Logger.warning(
        "KernelTruth scan failed while deciding whether to clean up — assuming RUNNING (B-726)",
        vm: vm_name,
        error: Exception.message(e)
      )

      true
  end

  # Linux interface names are limited to 15 characters (IFNAMSIZ - 1).
  # For short VM names (e.g. pool-base-123) use "tap-<name>" directly.
  # For long names, hash to fit: "t-<first 4>-<6 char hash>".
  defp tap_name(vm_name) do
    candidate = "tap-#{vm_name}"

    if byte_size(candidate) <= 15 do
      candidate
    else
      hash = vm_name |> :erlang.phash2() |> Integer.to_string(36) |> String.slice(0, 6)
      prefix = String.slice(vm_name, 0, 4)
      "t-#{prefix}-#{hash}"
    end
  end

  # Cluster tap name — "cl-" prefix + hash to stay within 15 chars.
  defp cluster_tap_name(vm_name) do
    candidate = "cl-#{vm_name}"

    if byte_size(candidate) <= 15 do
      candidate
    else
      hash = vm_name |> :erlang.phash2() |> Integer.to_string(36) |> String.slice(0, 6)
      prefix = String.slice(vm_name, 0, 4)
      "c-#{prefix}-#{hash}"
    end
  end

  # Resolve image type atoms (e.g. :base) to filesystem paths.
  # String paths are passed through as-is.
  defp resolve_image(image_type) when is_atom(image_type) and not is_nil(image_type) do
    Path.join(Fusebox.Config.image_dir(), "#{image_type}-prebaked.ext4")
  end

  defp resolve_image(path) when is_binary(path), do: path
  defp resolve_image(nil), do: nil
end
