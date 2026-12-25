defmodule Fusebox.VM do
  @moduledoc """
  Public API for Firecracker VM lifecycle management.

  Each operation wraps VM.Instance/VM.Supervisor operations with
  LockManager for safe concurrent access.
  """

  alias Fusebox.VM.Instance
  alias Fusebox.VM.LogStreamer

  require Logger

  # Upper bound on how much of a serial log logs/2 reads.
  @logs_tail_bytes 1024 * 1024

  @vm_events_topic_prefix "vm_events:"
  @vm_events_all_topic "vm_events:all"

  # How much longer than a VM's boot_timeout the {:vm, name} start lock waits, so a
  # concurrent second starter outlasts the holder's boot instead of timing out
  # mid-boot and churning the start (ops_center host5, 2026-06-19).
  @vm_start_lock_margin_ms 60_000

  # B-445 §C9: `restart_app`'s shell emits "<prefix> <phase> <uptime_seconds>"
  # on stdout at each boundary; the host parses them into per-phase spans.
  @mark_prefix "__FBMARK__"

  # B-5146: the exit code both restart scripts use when `bin/migrate` fails.
  # `restart_result/1` maps it to `{:migrate_failed, tail}`.
  @migrate_failed_exit 86

  # The canonical boundary order. Spans are formed between ADJACENT PRESENT
  # marks, so a release with no `bin/migrate` (no `migrated`/`migrate_settled`)
  # yields `app_daemon_spawn` measured straight from `stopped` instead of a
  # hole — and a run that died partway still contributes the phases it reached.
  @mark_order ~w(begin stopped migrated migrate_settled daemon_spawned beam_appeared stable)

  # Each span is named for the boundary that ENDS it.
  @mark_span_names %{
    "stopped" => :app_stop_sweep,
    "migrated" => :app_migrate,
    "migrate_settled" => :app_migrate_settle,
    "daemon_spawned" => :app_daemon_spawn,
    "beam_appeared" => :app_beam_appear,
    "stable" => :app_stability
  }

  @doc """
  Subscribe to lifecycle events for all VMs.

  The caller receives the same messages as `subscribe/1`, for every VM on this host:
    - `{:vm_event, name, :state_changed, %{from: old, to: new}}`
    - `{:vm_event, name, :crashed, %{reason: reason}}`
    - `{:vm_event, name, :stopped, %{}}`
    - `{:vm_event, name, :app_ready, %{}}`
  """
  @spec subscribe_all() :: :ok | {:error, term()}
  def subscribe_all do
    Phoenix.PubSub.subscribe(Fusebox.PubSub, @vm_events_all_topic)
  end

  @doc """
  Subscribe to lifecycle events for a specific VM.

  The caller (or specified PID) receives messages:
    - `{:vm_event, name, :state_changed, %{from: old, to: new}}`
    - `{:vm_event, name, :crashed, %{reason: reason}}`
    - `{:vm_event, name, :stopped, %{}}`
    - `{:vm_event, name, :app_ready, %{}}`

  Works across BEAM distribution — remote callers receive events via PubSub.
  """
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(name) do
    Phoenix.PubSub.subscribe(Fusebox.PubSub, "#{@vm_events_topic_prefix}#{name}")
  end

  @doc "Unsubscribe from VM lifecycle events."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(name) do
    Phoenix.PubSub.unsubscribe(Fusebox.PubSub, "#{@vm_events_topic_prefix}#{name}")
  end

  @doc false
  def broadcast_event(name, event, payload \\ %{}) do
    message = {:vm_event, name, event, payload}

    Phoenix.PubSub.broadcast(
      Fusebox.PubSub,
      "#{@vm_events_topic_prefix}#{name}",
      message
    )

    Phoenix.PubSub.broadcast(
      Fusebox.PubSub,
      @vm_events_all_topic,
      message
    )
  end

  @doc """
  Start a Firecracker VM. Acquires a lock on the VM name.

  ## Options

    * `:image` - Path to rootfs image (required)
    * `:memory` - Memory in MiB (default: 512)
    * `:cpu` - vCPU count (default: 1)
    * `:ip` - Static IP address
    * `:persistent` - Whether VM survives host restart (default: false)
    * `:cluster_bridge` - VXLAN cluster bridge name
    * `:cluster_ip` - VXLAN cluster IP

  """
  @spec start(String.t(), keyword()) :: {:ok, %{ip: String.t()}} | {:error, term()}
  def start(name, opts \\ []) do
    start_time = System.monotonic_time(:microsecond)

    Logger.info("VM start requested", vm: name, image: Keyword.get(opts, :image))

    boot_timeout = Keyword.get(opts, :boot_timeout, 120_000)

    # The {:vm, name} lock must outlast a concurrent starter's FULL boot, otherwise
    # a second starter (e.g. OpsCenterWatchdog racing the reconciler to start
    # ops_center) gives up on the lock mid-boot and the start churns — the failure
    # that kept ops_center off host5 on 2026-06-19 (60 s lock < 120 s boot →
    # "start_vm_for_version failed :timeout" every tick). Wait boot + margin so the
    # waiter outlives the holder's boot, then finds the VM up and no-ops.
    lock_timeout = boot_timeout + @vm_start_lock_margin_ms

    Fusebox.LockManager.with_lock({:vm, name}, lock_timeout, fn ->
      Logger.info("VM lock acquired, spawning instance", vm: name)

      case Fusebox.VM.Supervisor.start_instance(name, opts) do
        {:ok, _pid} ->
          Logger.info("VM instance spawned, waiting for ready",
            vm: name,
            boot_timeout: boot_timeout
          )

          case Instance.wait_ready(name, boot_timeout) do
            :ok ->
              {:ok, ip} = Instance.get_ip(name)
              duration = System.monotonic_time(:microsecond) - start_time

              :telemetry.execute([:fusebox, :vm, :start], %{duration: duration}, %{
                name: name,
                image: Keyword.get(opts, :image),
                memory: Keyword.get(opts, :memory, 512),
                cpu: Keyword.get(opts, :cpu, 1)
              })

              Logger.info("VM started",
                vm: name,
                ip: ip,
                image: Keyword.get(opts, :image),
                duration_ms: div(duration, 1_000)
              )

              {:ok, %{ip: ip}}

            {:error, reason} ->
              duration_ms = div(System.monotonic_time(:microsecond) - start_time, 1_000)

              Logger.error("VM failed to reach ready state",
                vm: name,
                reason: inspect(reason),
                duration_ms: duration_ms
              )

              stop(name, force: true)
              {:error, reason}
          end

        {:error, reason} ->
          Logger.error("VM instance failed to spawn", vm: name, reason: inspect(reason))
          {:error, reason}
      end
    end)
  end

  @doc """
  Recover VMs from a previous shutdown.

  First discovers running systemd scopes (VMs that survived the BEAM restart)
  and re-adopts them. Then checks recovery.json files for any VMs whose scopes
  are no longer active and fresh-starts those.

  Called on Fusebox startup.
  """
  @spec recover_instances() :: {:ok, non_neg_integer()}
  def recover_instances do
    instance_dir = Fusebox.Config.instance_dir()

    if !File.exists?(instance_dir) do
      {:ok, 0}
    else
      # Phase 0: Discover running systemd scopes and adopt them
      active_scopes = Fusebox.Systemd.Run.list_vm_scopes()
      adopted = adopt_running_scopes(active_scopes, instance_dir)
      adopted_names = MapSet.new(Enum.map(adopted, & &1.name))

      # Phase 1: Handle recovery.json files for VMs not already adopted
      recovery_files =
        instance_dir
        |> File.ls!()
        |> Enum.map(fn dir -> {dir, Path.join([instance_dir, dir, "recovery.json"])} end)
        |> Enum.filter(fn {dir, path} -> File.exists?(path) and dir not in adopted_names end)

      fresh_started =
        Enum.count(recovery_files, fn {_dir, path} ->
          case revive_or_release(path) do
            :ok ->
              true

            {:error, :left_to_owner} ->
              false

            {:error, reason} ->
              Logger.warning("Recovery failed", path: path, reason: inspect(reason))
              false
          end
        end)

      total = length(adopted) + fresh_started

      if total > 0 do
        Logger.info(
          "Recovered #{total} VM(s): #{length(adopted)} adopted, #{fresh_started} fresh-started"
        )
      end

      {:ok, total}
    end
  end

  @doc """
  Re-adopt specific running VMs by name (B-1059).

  `recover_instances/0` above is the boot-time sweep. This is the same phase-0
  adoption narrowed to a caller-supplied set, so `Fusebox.RegistryReconciler`
  can converge the kernel-only side of its divergence *while fusebox is up* —
  the case boot recovery structurally cannot reach.

  It has to exist because losing tracking is not only a restart event. On
  2026-08-11 host4 adopted all 8 of its VMs cleanly at the 13:33 restart, ran
  correctly for ~17 h, and then lost all 8 from the registry at 06:19 in a single
  step while every VM kept running. Nothing noticed for 21 h, and in that window
  the reap (B-1057) and the cleanup sweep (B-1058) both acted on the belief that
  those VMs were gone.

  Only names the KERNEL confirms are running are adopted — this re-establishes
  bookkeeping for a VM that exists, and must never start one. A name whose
  instance directory (and therefore `recovery.json`) has been deleted is
  reported as unrecoverable rather than adopted with fabricated metadata: an
  adoption with `memory: 512` and no `cluster_tap` would leak the tap on stop
  and misreport the VM's shape for the rest of its life. Say what is broken;
  do not paper over it.

  Returns `{adopted_names, unrecoverable_names}`.
  """
  @spec adopt_running_by_name([String.t()]) :: {[String.t()], [String.t()]}
  def adopt_running_by_name([]), do: {[], []}

  def adopt_running_by_name(names) when is_list(names) do
    instance_dir = Fusebox.Config.instance_dir()
    wanted = MapSet.new(names)
    running = MapSet.new(Fusebox.KernelTruth.scan(), & &1.name)

    {recoverable, unrecoverable} =
      Fusebox.Systemd.Run.list_vm_scopes()
      |> Enum.filter(&(MapSet.member?(wanted, &1.name) and MapSet.member?(running, &1.name)))
      |> Enum.split_with(&File.exists?(Path.join([instance_dir, &1.name, "recovery.json"])))

    adopted =
      recoverable
      |> adopt_running_scopes(instance_dir)
      |> Enum.map(& &1.name)

    {adopted, Enum.map(unrecoverable, & &1.name)}
  end

  defp adopt_running_scopes(scopes, instance_dir) do
    Enum.flat_map(scopes, fn %{name: name} = scope ->
      recovery_path = Path.join([instance_dir, name, "recovery.json"])

      # Read recovery data if available for metadata (IP, image, memory, etc.)
      recovery_data =
        case File.read(recovery_path) do
          {:ok, json} ->
            case Jason.decode(json) do
              {:ok, data} -> data
              _ -> %{}
            end

          _ ->
            %{}
        end

      # Propagate cluster_bridge / cluster_ip / cluster_tap from recovery.json
      # into the adopted GenServer's state. Before this, adopted VMs had
      # state.cluster_tap == nil, so when the VM eventually stopped the
      # cleanup path `if state.cluster_tap, do: cleanup_tap(...)` was a
      # no-op and the tap leaked onto br-<slug>. Over many fusebox restarts
      # this accumulated to hundreds of dead taps per bridge.
      created_at =
        cond do
          recovery_data["created_at"] != nil ->
            recovery_data["created_at"]

          true ->
            estimate_created_at(instance_dir, name)
        end

      opts = [
        ip: recovery_data["ip"],
        image: recovery_data["image"],
        memory: recovery_data["memory"] || 512,
        cpu: recovery_data["cpu"] || 1,
        persistent: recovery_data["persistent"] == true,
        systemd_unit: scope.unit,
        cluster_bridge: recovery_data["cluster_bridge"],
        cluster_ip: recovery_data["cluster_ip"],
        cluster_tap: recovery_data["cluster_tap"],
        created_at: created_at
      ]

      Logger.info("Adopting running VM from systemd scope",
        vm: name,
        unit: scope.unit,
        ip: recovery_data["ip"]
      )

      case Fusebox.VM.Supervisor.adopt_instance(name, opts) do
        {:ok, _pid} ->
          # Keep recovery.json — it's needed for future restarts
          [scope]

        {:error, reason} ->
          Logger.warning("Failed to adopt VM", vm: name, reason: inspect(reason))
          []
      end
    end)
  end

  # Maximum age (in seconds) for recovery.json files. Older files are stale
  # and likely from a previous deployment — skip them to avoid resurrecting old VMs.
  @max_recovery_age_seconds 3600

  # B-1705: a VM whose scope is gone (host reboot) is NOT fresh-started from
  # recovery.json by default. That revival carries only image/memory/cpu/ip —
  # no env_file, no sidecar_drive, and no start_app (guest init never starts
  # the release; the control plane does it over SSH) — so it booted an EMPTY
  # guest that fusebox then reported as running at the desired version. The
  # reconciler read that as converged (worker_app/host7, 2026-10-04: ~11 min
  # dark) and OpsCenterWatchdog, which only acts when NO ops-center VM exists,
  # would be blocked by one. Every VM here has an owner that recreates it
  # faithfully — the reconciler (project VMs) or the watchdog (ops_center) —
  # so release the marker and let it. `config :fusebox, :lossy_boot_revival,
  # true` restores the old fresh-start.
  @doc false
  def revive_or_release(recovery_path) do
    if Application.get_env(:fusebox, :lossy_boot_revival, false) do
      recover_instance_fresh(recovery_path)
    else
      name = recovery_path |> Path.dirname() |> Path.basename()

      Logger.info(
        "Not reviving VM after its scope was lost (host reboot) — left to its owner (reconciler / OpsCenterWatchdog) for a faithful start (B-1705)",
        vm: name
      )

      File.rm(recovery_path)
      {:error, :left_to_owner}
    end
  end

  defp recover_instance_fresh(recovery_path) do
    with {:ok, json} <- File.read(recovery_path),
         {:ok, data} <- Jason.decode(json),
         :ok <- validate_recovery_freshness(recovery_path, data),
         :ok <- validate_recovery_image(data) do
      name = data["name"]
      ip = data["ip"]
      image = data["image"]
      memory = data["memory"] || 512
      cpu = data["cpu"] || 1

      Logger.info("Fresh-starting VM (scope not running)", vm: name, ip: ip)

      # Clean up the recovery file — we're handling it now
      File.rm(recovery_path)

      # Start a fresh VM with the same name, IP, and existing rootfs copy
      opts =
        [image: image, memory: memory, cpu: cpu, ip: ip]
        |> maybe_add(:cluster_bridge, data["cluster_bridge"])
        |> maybe_add(:cluster_ip, data["cluster_ip"])
        |> maybe_add(:created_at, data["created_at"])

      case start(name, opts) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp estimate_created_at(instance_dir, vm_name) do
    vm_dir = Path.join(instance_dir, vm_name)

    rootfs = Path.join(vm_dir, "rootfs.ext4")

    case File.stat(rootfs) do
      {:ok, %File.Stat{ctime: ctime}} when is_tuple(ctime) ->
        System.convert_time_unit(
          :calendar.datetime_to_gregorian_seconds(ctime) -
            :calendar.datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}}),
          :second,
          :millisecond
        )

      _ ->
        nil
    end
  end

  defp validate_recovery_freshness(recovery_path, data) do
    # Check saved_at timestamp if present
    case data["saved_at"] do
      nil ->
        # No timestamp — check file mtime instead
        case File.stat(recovery_path) do
          {:ok, %{mtime: mtime}} ->
            age =
              System.os_time(:second) - :calendar.datetime_to_gregorian_seconds(mtime) +
                :calendar.datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}})

            if age > @max_recovery_age_seconds do
              Logger.info("Skipping stale recovery.json (age: #{age}s)", path: recovery_path)
              File.rm(recovery_path)
              {:error, :stale_recovery}
            else
              :ok
            end

          _ ->
            :ok
        end

      saved_at_str ->
        case DateTime.from_iso8601(saved_at_str) do
          {:ok, saved_at, _} ->
            age = DateTime.diff(DateTime.utc_now(), saved_at, :second)

            if age > @max_recovery_age_seconds do
              Logger.info("Skipping stale recovery.json (age: #{age}s, saved: #{saved_at_str})",
                path: recovery_path
              )

              File.rm(recovery_path)
              {:error, :stale_recovery}
            else
              :ok
            end

          _ ->
            :ok
        end
    end
  end

  defp validate_recovery_image(data) do
    image = data["image"]

    cond do
      is_nil(image) ->
        {:error, :no_image_in_recovery}

      not File.exists?(image) ->
        Logger.info("Skipping recovery — image no longer exists", image: image, vm: data["name"])
        {:error, :image_not_found}

      true ->
        :ok
    end
  end

  @doc """
  Stop a running VM.

  ## Options

    * `:force` - Force stop without graceful shutdown (default: false)

  """
  @spec stop(String.t(), keyword()) :: :ok | {:error, term()}
  def stop(name, opts \\ []) do
    # B-44: end a running cron command cleanly (TERM, grace) before the VM goes.
    :ok = Fusebox.CronCommand.drain(name)
    start_time = System.monotonic_time(:microsecond)

    Fusebox.LockManager.with_lock({:vm, name}, 30_000, fn ->
      case Instance.request_stop(name, opts) do
        :ok ->
          duration = System.monotonic_time(:microsecond) - start_time

          :telemetry.execute([:fusebox, :vm, :stop], %{duration: duration}, %{
            name: name,
            force: Keyword.get(opts, :force, false)
          })

          Logger.info("VM stopped",
            vm: name,
            force: Keyword.get(opts, :force, false)
          )

          :ok

        {:error, :not_found} ->
          Logger.debug("VM not found for stop", vm: name)
          {:error, :not_found}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  @doc "List all VMs on this host."
  @spec list() :: {:ok, [map()]}
  def list do
    instances =
      Fusebox.VM.Supervisor.list_instances()
      |> Enum.map(fn pid ->
        try do
          {:ok, state} = GenServer.call(pid, :get_state, 5_000)
          state
        catch
          :exit, _ -> nil
        end
      end)
      |> Enum.reject(&is_nil/1)

    {:ok, instances}
  end

  @doc "Get status of a specific VM."
  @spec status(String.t()) :: {:ok, map()} | {:error, :not_found}
  def status(name) do
    Instance.get_state(name)
  end

  @doc "Get a VM's IP address."
  @spec ip(String.t()) :: {:ok, String.t()} | {:error, term()}
  def ip(name) do
    Instance.get_ip(name)
  end

  @doc """
  Resize a VM's virtio-balloon (B-1186), in MiB.

  Inflating returns guest memory to the host; deflating hands it back to the
  guest. This is the only way to shrink a running VM's footprint — Firecracker
  fixes `mem_size_mib` at boot and has no memory hotplug, so guest memory is
  otherwise a ratchet: the host commits pages as the guest first touches them
  and never gets them back, even when the guest goes idle.

  `{:error, :no_balloon}` means the VM booted without a balloon device. That
  cannot be fixed in place — Firecracker rejects an attach after boot — so the
  VM must be restarted with `balloon_mib` set.
  """
  @spec resize_balloon(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  def resize_balloon(name, amount_mib) do
    Instance.resize_balloon(name, amount_mib)
  end

  @doc """
  Guest-reported balloon statistics (B-1186).

  The only truthful view of what a guest is actually using. The host-side
  number (Firecracker RSS) is a high-water mark: a guest that has freed 18 GiB
  looks exactly like one still using it, which is how host7's memory budget
  came to under-count two VMs by 40 GiB (B-1183).
  """
  @spec balloon_stats(String.t()) :: {:ok, map()} | {:error, term()}
  def balloon_stats(name) do
    Instance.balloon_stats(name)
  end

  @doc "Rename a running VM."
  @spec rename(String.t(), String.t()) :: :ok | {:error, term()}
  def rename(old_name, new_name) do
    Instance.rename(old_name, new_name)
  end

  @doc """
  Execute a command inside a VM via SSH.

  Returns `{:ok, %{output: String.t(), exit_code: integer()}}` or `{:error, term()}`.
  """
  @spec exec(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def exec(name, command, opts \\ []) do
    Fusebox.SSH.exec(name, command, opts)
  end

  @doc "Execute a detached (fire-and-forget) command inside a VM via SSH."
  @spec exec_detached(String.t(), String.t()) :: :ok | {:error, term()}
  def exec_detached(name, command) do
    # Run in background with nohup, discard output
    case Fusebox.SSH.exec(name, "nohup #{command} > /dev/null 2>&1 &", timeout: 5_000) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Get VM logs (serial console output).

  Returns the last N lines from the VM's serial console log.
  """
  @spec logs(String.t(), pos_integer()) :: {:ok, String.t()} | {:error, term()}
  def logs(name, lines \\ 100) do
    with {:ok, name} <- Fusebox.Validate.vm_name(name) do
      serial_log = Path.join([Fusebox.Config.instance_dir(), name, "serial.log"])

      case read_tail(serial_log, @logs_tail_bytes) do
        {:ok, content} ->
          tail =
            content
            |> String.trim_trailing("\n")
            |> String.split("\n")
            |> Enum.take(-lines)
            |> Enum.join("\n")

          {:ok, tail}

        {:error, :enoent} ->
          {:error, :not_found}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # The serial log is guest-controlled: read at most `max` bytes from its end.
  defp read_tail(path, max) do
    with {:ok, %{size: size}} <- File.stat(path),
         {:ok, device} <- File.open(path, [:read, :binary]) do
      start = max(size - max, 0)
      {:ok, _} = :file.position(device, start)
      data = IO.binread(device, size - start)
      File.close(device)

      case data do
        :eof -> {:ok, ""}
        bin when is_binary(bin) -> {:ok, String.replace(bin, <<0>>, "")}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Start a VM with environment variables pre-injected, waiting for app readiness.

  Combines VM start, env push, and health check into a single atomic operation.
  Returns only after the application inside the VM is healthy.

  ## Options

  All options from `start/2` plus:

    * `:env` - Map of environment variables to inject (required)
    * `:health_port` - Port for health check (default: 4000)
    * `:health_path` - Path for health check (default: "/health")
    * `:health_timeout` - How long to wait for app health in ms (default: 120_000)
    * `:health_interval` - Polling interval for health check in ms (default: 2_000)
    * `:env_opts` - Options passed to `Fusebox.Env.push_to_vm/3` (e.g. `:remote_path`, `:post_push`)

  """
  @spec start_with_env(String.t(), keyword(), map()) ::
          {:ok, %{ip: String.t()}} | {:error, term()}
  def start_with_env(name, opts \\ [], env) when is_map(env) do
    start_time = System.monotonic_time(:microsecond)
    health_port = Keyword.get(opts, :health_port, 4000)
    health_path = Keyword.get(opts, :health_path, "/health")
    health_timeout = Keyword.get(opts, :health_timeout, 120_000)
    health_interval = Keyword.get(opts, :health_interval, 2_000)
    env_opts = Keyword.get(opts, :env_opts, [])

    with {:ok, %{ip: ip}} <- start(name, opts),
         :ok <- push_env_to_vm(name, env, env_opts),
         :ok <- wait_for_health(name, health_port, health_path, health_timeout, health_interval) do
      duration = System.monotonic_time(:microsecond) - start_time

      :telemetry.execute([:fusebox, :vm, :start_with_env], %{duration: duration}, %{
        name: name,
        image: Keyword.get(opts, :image),
        env_keys: Map.keys(env),
        health_port: health_port
      })

      Logger.info("VM started with env and healthy",
        vm: name,
        ip: ip,
        duration_ms: div(duration, 1_000)
      )

      {:ok, %{ip: ip}}
    else
      {:error, reason} ->
        # Cleanup: stop the VM if it was started but env/health failed
        stop(name, force: true)
        {:error, reason}
    end
  end

  @doc """
  Wait for a VM to reach ready state.

  Blocks until the VM signals readiness or the timeout expires.
  """
  @spec wait_ready(String.t(), pos_integer()) :: :ok | {:error, :timeout}
  def wait_ready(name, timeout \\ 120_000) do
    start_time = System.monotonic_time(:microsecond)

    result = Instance.wait_ready(name, timeout)

    duration = System.monotonic_time(:microsecond) - start_time

    :telemetry.execute([:fusebox, :vm, :wait_ready], %{duration: duration}, %{
      name: name
    })

    result
  end

  @doc """
  Start streaming serial console logs for a VM.

  The caller receives `{:vm_log, name, line}` messages for each new line.
  Streaming stops when all subscribers disconnect or `stop_streaming/1` is called.

  ## Options

    * `:caller` - PID to receive messages (default: self())
    * `:backlog` - Number of existing lines to send first (default: 50)

  """
  @spec stream_logs(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def stream_logs(name, opts \\ []) do
    caller = Keyword.get(opts, :caller, self())
    backlog = Keyword.get(opts, :backlog, 50)

    # Send backlog first
    if backlog > 0 do
      case logs(name, backlog) do
        {:ok, content} ->
          for line <- String.split(content, "\n", trim: true) do
            send(caller, {:vm_log, name, line})
          end

        _ ->
          :ok
      end
    end

    # Start or attach to existing streamer
    case LogStreamer.lookup(name) do
      nil ->
        DynamicSupervisor.start_child(
          Fusebox.VM.Supervisor,
          {LogStreamer, name: name, caller: caller}
        )

      _pid ->
        LogStreamer.add_subscriber(name, caller)
        {:ok, LogStreamer.lookup(name)}
    end
  end

  @doc "Stop streaming logs for a VM."
  @spec stop_streaming(String.t()) :: :ok
  def stop_streaming(name) do
    LogStreamer.stop_streaming(name)
  end

  @doc """
  Shut the guest application down ORDERLY, so `terminate/2` runs (B-1004).

  `bin/<release> stop` calls `:init.stop()`, which walks the supervision tree
  terminating children in reverse start order and runs each `terminate/2`. That
  is the contract an Erlang/Elixir application and its libraries are written
  against: `Ecto.Repo` closes its pool's sockets, `Oban` stops accepting and
  drains, GenServers flush. Destroying the VM instead skips all of it.

  The measured cost was PgBouncer: a killed VM's client sockets are never FIN'd,
  so the pooler holds them `ESTABLISHED` forever. host4 accumulated ~796 dead
  slots over 57 days, hit 1000/1000 `max_client_conn`, and 503'd myapp.com.
  Passive recovery cannot fix that — 2026-08-10 measurement showed the dead
  peers' keepalive probes are never even transmitted, because the ARP entry for
  a departed VM goes `INCOMPLETE` and a probe that is never sent can never go
  unanswered (`timer:(keepalive,1min7sec,0)`, retry counter stuck at 0). The
  close has to come from the guest.

  HEART IS KILLED FIRST. heart re-execs `HEART_COMMAND` when the BEAM dies, so
  stopping the app with heart alive would resurrect it — and a resurrected app
  immediately re-opens its pool, re-leaking the slots we just recovered, in the
  window before the VM is destroyed. Same ordering as `restart_app/2`, and for
  the same reason (the 2026-05-11 phantom-daemon loop).

  BOUNDED AND FAIL-OPEN. `bin/<release> stop` blocks on an Erlang-distribution
  acknowledgement, and a mid-boot BEAM has no listener, so it is wrapped in
  `timeout`. Every failure returns `{:error, _}` and the caller proceeds to
  destroy the VM anyway — an unreachable or wedged guest must never be able to
  block a reap. Recovering slots is a best-effort improvement on the current
  behaviour, not a new precondition for it.
  """
  @spec stop_app(String.t(), keyword()) :: :ok | {:error, term()}
  def stop_app(vm_name, opts \\ []) do
    # B-44: a running cron command ends (TERM, grace) before the app stops.
    :ok = Fusebox.CronCommand.drain(vm_name)
    slug = vm_name_to_slug(vm_name)
    release_name = Keyword.get(opts, :release_name, slug)
    budget_ms = Keyword.get(opts, :timeout, Fusebox.Config.app_stop_budget_ms())
    budget_s = max(div(budget_ms, 1000), 1)

    # B-46: declared background processes first, with their own stop signal and
    # grace (a queue worker finishes its current job), before the app goes away.
    # Fail-open like the rest of this function.
    _ = Fusebox.Processes.stop_all(vm_name, Keyword.take(opts, [:exec]))

    command =
      "pkill -x heart 2>/dev/null; " <>
        "timeout #{budget_s} /opt/app/bin/#{release_name} stop 2>/dev/null; " <>
        "exit 0"

    # The SSH timeout is deliberately larger than the in-guest `timeout` so the
    # bound that fires is the guest's (which yields a clean exit) rather than the
    # channel's (which yields an ambiguous teardown).
    exec = Keyword.get(opts, :exec, &Fusebox.SSH.exec/3)

    case exec.(vm_name, command, timeout: budget_ms + 5_000) do
      {:ok, _} ->
        Logger.info("Guest app stopped orderly before VM destroy (B-1004)",
          vm: vm_name,
          release: release_name
        )

        :ok

      {:error, reason} = err ->
        Logger.warning("Orderly guest app stop failed — destroying VM anyway (B-1004)",
          vm: vm_name,
          reason: inspect(reason)
        )

        err
    end
  rescue
    e ->
      Logger.warning("Orderly guest app stop raised — destroying VM anyway (B-1004)",
        vm: vm_name,
        error: Exception.message(e)
      )

      {:error, {:stop_app_raised, Exception.message(e)}}
  end

  @doc """
  Restart the application inside a running VM.

  Pushes a fresh env file to the VM, gracefully stops the BEAM, then starts
  the release in daemon mode with the updated environment.

  ## Options

    * `:release_name` - Release binary name (default: derived from VM name)
    * `:env_file` - Host-side env file to push (default: `/etc/firecracker/{slug}.env`)
    * `:boot_token` - Optional one-shot bootstrap token. When set, also
      pushed to `/run/ops/boot-token` (mode 0600) before the daemon
      starts so the in-VM ops_center_runtime bootstrap can fetch the
      sealed env bundle from OpsCenter. See
      `Fusebox.Env.push_boot_token/2`.
    * `:ops_center_url` - Optional OpsCenter callback URL. When set,
      pushed to `/run/ops/endpoint` so the in-VM bootstrap can
      discover where to fetch the bundle. See
      `Fusebox.Env.push_endpoint/2`.
    * `:timeout` - SSH command timeout in ms (default: 600_000). The
      cleanup sequence (graceful stop + two-phase pkill + settle +
      migrate) can take ~30s on a wedged VM, and the post-daemon
      stability check waits up to 28s for beam.smp to appear and
      stabilize. B-284: a version swap that jumps many migrations can
      make `migrate` alone run minutes (the 2026-06-19 ingest pin ran
      ~3 min); the old 120_000 default tore the SSH channel down
      mid-migrate, which (a) crashed the migrate BEAM with an `epipe`
      while logging to the now-closed stderr — masquerading as a
      `Config.Reader` failure — and (b) left start_app reported failed
      so the daemon never started. The default now covers a worst-case
      migrate so the whole stop→migrate→daemon→stability sequence
      completes in one SSH exec. start_vm_for_version is per-slug locked
      + idempotent (vm_already_running? short-circuits), so a long hold
      cannot run a concurrent restart that would kill the in-flight
      migrate; it only serialises that slug. Callers must not lower it
      below 90_000.

  """
  @spec restart_app(String.t(), keyword()) :: :ok | {:error, term()}
  def restart_app(vm_name, opts \\ []) do
    slug = vm_name_to_slug(vm_name)
    release_name = Keyword.get(opts, :release_name, slug)
    # B-4732: non-Elixir stacks use generic_restart_cmd (shim contract).
    stack = Keyword.get(opts, :stack, :phoenix)
    env_file = Keyword.get(opts, :env_file, "/etc/firecracker/#{slug}.env")
    boot_token = Keyword.get(opts, :boot_token)
    ops_center_url = Keyword.get(opts, :ops_center_url)
    timeout = Keyword.get(opts, :timeout, 600_000)

    # B-445 §C9 increment 2: time the SSH/SCP preamble too.
    #
    # Increment 1 instrumented the inside of the restart shell and its
    # sum-of-parts check IMMEDIATELY FAILED in prod (2026-07-28): the six
    # in-script phases summed to a near-constant 36.9-43.6s across BOTH the
    # ~39s and ~122s bands, while start_app itself ranged 40.4s -> 144.4s. So
    # 78-106s was being spent OUTSIDE the shell command — in exactly this
    # region, which is four separate SSH/SCP round-trips to a just-booted VM
    # (env push, boot token, endpoint, and ship_migrate_log after) plus the
    # main exec's own connect overhead. That is what the self-check was for.
    # B-445 §C9: prefer the control-plane slug when supplied; `slug` here is
    # derived from the VM name and disagrees for co-located placements.
    ctx = phase_ctx(vm_name, Keyword.get(opts, :project_slug) || slug, opts)

    # B-445 §C9: does this VM need to run `bin/migrate`?
    #
    # DEFAULT TRUE — every caller that does not pass the flag (reboot recovery,
    # Autostart, manual fusebox-ctl, any older ops_center) behaves exactly as
    # before. Only the reconciler, which can prove a peer is already healthy on
    # this exact version, ever sets it false. Skipping is an optimisation that
    # must fail toward "migrate anyway".
    run_migrations? = Keyword.get(opts, :run_migrations, true)

    # Push the latest env file into the VM, then (optionally) the
    # one-shot boot token + OpsCenter endpoint used by the
    # ops_center_runtime bootstrap.
    with :ok <- timed_app(:app_push_env, ctx, fn -> Fusebox.Env.push_to_vm(vm_name, env_file) end),
         :ok <-
           timed_app(:app_push_token, ctx, fn -> maybe_push_boot_token(vm_name, boot_token) end),
         :ok <-
           timed_app(:app_push_endpoint, ctx, fn ->
             maybe_push_endpoint(vm_name, ops_center_url)
           end) do
      # Graceful stop, then SIGKILL any survivor. `release stop`
      # silently fails when the BEAM is mid-boot — its distribution
      # port isn't bound yet, so the stop RPC times out and the
      # caller would otherwise proceed to spawn a *second* daemon.
      # Heart then restarts whichever loses the EPMD-name race,
      # producing the crash loop we hit on 2026-05-09 with
      # ops_center: three BEAMs, three hearts, all colliding on the
      # same `-name` registration in epmd.
      #
      # Heart is killed first — kill BEAM with heart still alive and
      # heart re-execs HEART_COMMAND, recreating the very process we
      # just killed. With heart dead, the BEAM kill is final.
      #
      # `release stop` is bounded to 10s. The default has no timeout
      # and waits for the BEAM to acknowledge over Erlang
      # distribution; a mid-boot BEAM has no listener, so stop
      # blocks until the SSH timeout (60s). The whole sequence then
      # never reaches pkill, leaving the duplicate BEAM alive (the
      # 2026-05-09 ops_center crash loop). 10s is plenty for a
      # responsive BEAM and short enough that the SIGKILL fallback
      # always runs.
      #
      # The cleanup is two-phased to close the heart-respawn race
      # observed on 2026-05-11 (ops_center phantom-daemon loop):
      #
      #   Phase 1 — kill heart in a tight loop until it's gone. heart
      #   is the only process that can spawn a new daemon, so once
      #   eliminated the chain can't restart itself.
      #
      #   Phase 2 — settle. When heart receives SIGKILL it dies
      #   instantly, but any HEART_COMMAND child it had already
      #   forked is now an *orphaned* shell adopted by init, running
      #   independently. That shell will exec `/opt/app/bin/<release>`
      #   → run_erl → beam.smp. Until the chain reaches beam.smp the
      #   process appears as comm=sh/erl/run_erl/<release> at various
      #   stages, none of which our previous single-loop pgrep would
      #   detect, so the loop would exit thinking everything was
      #   clean while a daemon was still bootstrapping. Spawn the
      #   fresh daemon now and the just-finalized child takes the
      #   `-name` registration first → fresh BEAM enters its own
      #   heart-respawn loop. 5s is enough for any fork → execve
      #   chain to reach a visible beam.smp (the chain itself runs
      #   in milliseconds; the buffer is for kernel scheduling).
      #
      #   Phase 3 — sweep beam.smp/run_erl/epmd (and any heart
      #   stragglers, defensively). Now that no respawn engine
      #   exists and any in-flight chain has finalized, pgrep -x
      #   actually sees what's running and the loop terminates only
      #   when the process table is genuinely empty.
      #
      # Migrations run BEFORE daemon (used to be in /sbin/init, but
      # init no longer auto-starts anything — Fusebox owns the start
      # path end to end now, so the migrate hook moved here).
      #
      # `/opt/app/bin/migrate` execs `bin/<release> eval
      # OpsCenter.Release.migrate`, which spawns a transient BEAM that
      # inherits the release's vm.args — including `-heart`. When that
      # BEAM exits cleanly, heart waits ~5s then fires HEART_COMMAND
      # (`bin/<release> daemon`), spawning a daemon that races the one
      # we're about to spawn ourselves. Whichever loses the EPMD
      # `-name` registration enters the phantom-respawn loop. Observed
      # 2026-05-11 on host2 after multiple manual restart_app calls:
      # the script's daemon won, but heart-of-migrate's HEART_COMMAND
      # spawned a phantom 5s later, and the phantom's own heart kept
      # the loop alive indefinitely.
      #
      # Mitigation: kill heart immediately after migrate's BEAM exits
      # (the 5s grace window is what we exploit), then settle and
      # sweep any in-flight HEART_COMMAND chain before our own daemon
      # spawn. The order matters — kill heart first so no respawn can
      # start; sleep so any already-forked HEART_COMMAND child reaches
      # beam.smp; sweep visible beam.smp/run_erl/epmd; THEN spawn the
      # daemon. The structural fix lives in the release: only the
      # `daemon`/`start` modes enable heart, via a `case $RELEASE_COMMAND`
      # gate in rel/env.sh.eex. That SHIPPED — manifest §5.1 #18, live for
      # ops_center, build_agent, fusebox, my_app, docs_site, tenant
      # (was marked #TODO here until 2026-08-04, which is why the runtime
      # belt below was never revisited). The runtime guard still belongs
      # here for legacy images that bake unconditional `-heart`, but it is
      # now gated on a heart actually being present (B-912) rather than
      # paid unconditionally on every start.
      # Post-daemon stability check: `daemon` forks and returns 0
      # immediately, so a BEAM that rejects a startup flag (e.g.
      # the 2026-05-14 "+sdio 128" typo) or whose runtime.exs
      # crashes (e.g. econnrefused on secrets bootstrap) is
      # invisible to this SSH command unless we look.
      #
      # The daemon spawn chain is: daemon script → run_erl (sets up
      # FIFOs, log files) → exec beam.smp. On Phoenix apps with
      #       large dependency trees (wiki, ops_center) run_erl
      # takes ~5-10s before beam.smp is observable in `pgrep -x`,
      # so an immediate check is a false positive — observed
      # 2026-05-17 wiki cycling every ~2 min because the previous
      # 2s check caught the run_erl window before beam.smp had
      # appeared. Wait up to 30s for first appearance, then verify
      # the PID stays stable for 6s (3 samples 2s apart). Heavy-
      # boot apps (ops_center) can take 15-25s; 30s gives headroom
      # without masking genuine startup failures.
      # Gate on -f (present), not -x (executable). A project that
      # commits rel/overlays/bin/migrate with mode 0644 (e.g.
      # cafemanager, 2026-06-03) ships a non-executable
      # /opt/app/bin/migrate; an `[ -x ]` test silently skips
      # migrations on every deploy with no signal anywhere. Invoke
      # via `sh` so the exec bit is irrelevant — the script's
      # `#!/bin/sh` shebang is bypassed — and warn loudly so the
      # missing exec bit gets fixed in the repo rather than masked
      # here forever. Well-formed overlays `cd` to their own dir,
      # so `sh /opt/app/bin/migrate` resolves the relative release
      # binary correctly.
      # B-051 follow-up: run pending DB migrations before every daemon
      # restart. bin/migrate is a release overlay script that execs
      # `./<release> eval Release.migrate` — a short-lived BEAM that
      # exits cleanly after running Ecto migrations. If the script is
      # absent (pre-2026-06-02 releases), it fails silently.
      # B-284: stream migrate output to a file on the VM, NOT the SSH pipe.
      # A long migrate that outlives the SSH channel must not have its BEAM
      # crash writing to a closed stderr (the 2026-06-19 `epipe` masked as a
      # Config.Reader failure). On failure, surface the tail to stderr — the
      # channel is open again once migrate has exited.
      # B-284/B-315: run migrate to a fresh file (epipe-proof — a long migrate
      # that outlives the SSH channel must not crash its BEAM writing to a
      # closed stderr). The transcript is shipped to VictoriaLogs host-side by
      # ship_migrate_log/2 after this exec (the transient migrate BEAM loads no
      # logger handlers, and there's no serial.log to tail). On failure also
      # surface the tail to the SSH result so it lands in last_swap_error.
      # B-367: 60s appearance window (was 30s). The loop breaks the instant
      # beam.smp shows, so a fast (root) boot is unaffected — this only delays
      # declaring a GENUINE non-appearance. The non-root path (su-exec/su drop
      # + first-boot `chown -R /opt/app`) pushes a cold Phoenix boot just past
      # 30s (wiki canary 2026-06-23: app booted + served as the app user, but
      # restart_app false-failed at 30s → the reconciler would restart-loop a
      # working VM). 60s covers it without masking a real failure.
      # B-367: match beam.smp/run_erl WITHOUT `-x` (here and in the sweeps
      # above). Under a non-root launch the daemon is started via a wrapper
      # (busybox `su -c`/su-exec) and the kernel records beam.smp's argv0 as
      # the absolute path, so busybox `pgrep -x beam.smp` (exact) misses it
      # while plain `pgrep beam.smp` matches — confirmed on the wiki canary
      # (2026-06-23): the app booted + served as the app user but restart_app
      # false-failed "never appeared", which on the reconciler path would
      # restart-loop a healthy VM. beam.smp/run_erl are unique on a one-app
      # VM, so dropping `-x` is safe and also fixes cleanup of su-launched
      # beams. heart/epmd keep `-x` (spawned by the beam, short comm, exact).
      # B-445 §C9: emit a monotonic timestamp at each phase boundary so
      # host-side can decompose this one opaque SSH command.
      #
      # `start_app` measured p50 121.7s on 2026-07-28 — ~85% of `swap_start_new`,
      # which is itself ~85-90% of a whole swap. It is also strikingly BIMODAL
      # (~39s or ~122s, nothing between, tracking neither project nor host), and
      # the delta is a constant ~83s. Nothing below the whole-call span could say
      # which of stop / migrate / settle / daemon / beam-boot owns it.
      #
      # /proc/uptime rather than `date`: it is monotonic (immune to the clock
      # steps a just-booted guest takes when NTP first syncs), sub-second, and
      # always present, whereas busybox `date` format support varies. Markers go
      # to stdout; the exit code still comes from the final `[ "$ok" = 1 ]`, so
      # this cannot change the command's success semantics.
      restart_cmd =
        if stack in [:phoenix, :otp] do
          elixir_restart_cmd(release_name, run_migrations?)
        else
          generic_restart_cmd(release_name, run_migrations?)
        end

      # `app_ssh_exec` is the whole exec; subtracting the in-script phases from
      # it isolates the SSH transport/connect overhead, which the in-script
      # markers structurally cannot see.
      exec_result =
        timed_app(:app_ssh_exec, ctx, fn ->
          Fusebox.SSH.exec(vm_name, restart_cmd, timeout: timeout)
        end)

      # B-445 §C9: decompose before mapping to the caller's result, so a FAILED
      # start still contributes its phase timings — the slow cases are exactly
      # the ones worth measuring, and dropping them would bias the series toward
      # the fast path.
      emit_app_phase_spans(exec_result, ctx)

      result = restart_result(exec_result)
      if result == :ok, do: Logger.info("App restarted in VM", vm: vm_name, release: release_name)

      # B-315: ship the migrate transcript to VictoriaLogs regardless of outcome
      # (especially useful on failure). Best-effort; never changes `result`.
      # B-445 §C9 inc2: this is a FIFTH SSH round-trip inside start_app's span,
      # so it is timed like the rest — a slow `cat` over a fresh connection is
      # indistinguishable from a slow boot without it.
      timed_app(:app_ship_log, ctx, fn -> ship_migrate_log(vm_name, slug) end)
      result
    end
  end

  @doc """
  The restart exec's outcome as `restart_app/2` returns it.

  B-5146: exit #{@migrate_failed_exit} means `bin/migrate` failed and the
  daemon was never started; stderr carries the migrate.log tail. The caller
  treats it like any failed start: the new version does not go live.
  """
  @spec restart_result({:ok, map()} | {:error, term()}) :: :ok | {:error, term()}
  def restart_result({:ok, %{exit_code: 0}}), do: :ok

  def restart_result({:ok, %{exit_code: @migrate_failed_exit, stderr: stderr}}),
    do: {:error, {:migrate_failed, stderr}}

  def restart_result({:ok, %{exit_code: code, stderr: stderr}}),
    do: {:error, {:restart_failed, "exit #{code}: #{stderr}"}}

  def restart_result({:error, reason}), do: {:error, reason}

  # B-367: optionally drop the app from root to a non-root service user at launch.
  #
  # The entire shim is gated at RUNTIME on `$APP_RUN_USER`, read from the VM's
  # `/etc/app.env` (an operator opts a project in by setting `Project.config`
  # `APP_RUN_USER`, which rides the existing env → desired_config_hash → clean-swap
  # plumbing). When the var is empty — every project today — `run_as cmd…` reduces
  # to `cmd…`, so the emitted restart command is behaviourally identical to the
  # pre-B-367 root path (proven inert; see vm_test). When it is set, migrate +
  # daemon (and therefore run_erl/beam.smp/heart, which inherit the uid) run as that
  # user. erlexec then auto-starts non-root, which is what unblocks DuckDB (B-366).
  #
  # `run_as` prefers Alpine's `su-exec` (clean setuid+exec, env-preserving) and
  # falls back to busybox `su` (always present) so the canary needs no base rebuild;
  # `su-exec` is baked into the base image by Ansible as a follow-up for cleanliness.
  # The user is created on demand (idempotent) and `/opt/app` + `/tmp/app` + `$HOME`
  # are chowned to it — all gated, all idempotent, all no-ops when the var is empty.

  # The BEAM restart script (B-4732 extraction). B-5146: a failed migrate
  # still runs the settle sweep (its BEAM and heart must not linger), then
  # exits before the daemon. Public for tests.
  @doc false
  def elixir_restart_cmd(release_name, run_migrations?) do
    mark_helper_sh() <>
      "__m begin; " <>
      heart_probe_sh("had_heart") <>
      "timeout 10 /opt/app/bin/#{release_name} stop 2>/dev/null; " <>
      "sleep 1; " <>
      "for _i in 1 2 3 4 5; do " <>
      "  pkill -KILL -x heart 2>/dev/null; " <>
      "  sleep 1; " <>
      "  if ! pgrep -x heart >/dev/null; then break; fi; " <>
      "done; " <>
      heart_grace_sh("had_heart", 5) <>
      "for _i in 1 2 3 4 5; do " <>
      "  pkill -KILL -x heart 2>/dev/null; " <>
      "  pkill -KILL beam.smp 2>/dev/null; " <>
      "  pkill -KILL run_erl 2>/dev/null; " <>
      "  pkill -KILL -x epmd 2>/dev/null; " <>
      "  sleep 1; " <>
      "  if ! pgrep -x heart >/dev/null && " <>
      "     ! pgrep beam.smp >/dev/null && " <>
      "     ! pgrep run_erl >/dev/null && " <>
      "     ! pgrep -x epmd >/dev/null; then break; fi; " <>
      "done; " <>
      "__m stopped; " <>
      "export RELEASE_TMP=/tmp/app && mkdir -p /tmp/app && " <>
      "rm -rf /tmp/app/pipe /tmp/app/log && " <>
      "migrate_failed=0; " <>
      nonroot_launch_shim() <>
      guest_swap_shim() <>
      migrate_block(run_migrations?, release_name) <>
      "  if [ ! -x /opt/app/bin/migrate ]; then echo 'fusebox: WARN /opt/app/bin/migrate present but not executable; running via sh. Fix the repo exec bit: git update-index --chmod=+x rel/overlays/bin/migrate' >&2; fi; " <>
      "  if ! run_as sh /opt/app/bin/migrate > \"$RELEASE_TMP\"/migrate.log 2>&1; then " <>
      "    echo 'fusebox: migrate failed — tail of $RELEASE_TMP/migrate.log:' >&2; " <>
      "    tail -n 40 \"$RELEASE_TMP\"/migrate.log >&2 2>/dev/null; " <>
      "    migrate_failed=1; " <>
      "  fi; " <>
      "  __m migrated; " <>
      "  " <>
      heart_probe_sh("had_heart_m") <>
      "  pkill -KILL -x heart 2>/dev/null; " <>
      "  " <>
      heart_grace_sh("had_heart_m", 8) <>
      "  for _i in 1 2 3 4 5; do " <>
      "    pkill -KILL -x heart 2>/dev/null; " <>
      "    pkill -KILL beam.smp 2>/dev/null; " <>
      "    pkill -KILL run_erl 2>/dev/null; " <>
      "    sleep 1; " <>
      "    if ! pgrep -x heart >/dev/null && " <>
      "       ! pgrep beam.smp >/dev/null && " <>
      "       ! pgrep run_erl >/dev/null; then break; fi; " <>
      "  done; " <>
      "  __m migrate_settled; " <>
      "fi; " <>
      "if [ \"$migrate_failed\" = 1 ]; then exit #{@migrate_failed_exit}; fi; " <>
      "run_as /opt/app/bin/#{release_name} daemon; " <>
      "__m daemon_spawned; " <>
      "appeared=0; first_pid=; " <>
      "for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do " <>
      "  cur_pid=$(pgrep beam.smp 2>/dev/null | head -1); " <>
      "  if [ -n \"$cur_pid\" ]; then " <>
      "    appeared=1; first_pid=$cur_pid; break; " <>
      "  fi; " <>
      "  sleep 2; " <>
      "done; " <>
      "if [ \"$appeared\" = 0 ]; then " <>
      "  echo \"beam.smp never appeared within 60s of daemon spawn\" >&2; " <>
      "  exit 1; " <>
      "fi; " <>
      "__m beam_appeared; " <>
      "sleep 2; " <>
      "prev_pid=$first_pid; ok=1; " <>
      "for _i in 1 2 3; do " <>
      "  cur_pid=$(pgrep beam.smp 2>/dev/null | head -1); " <>
      "  if [ -z \"$cur_pid\" ]; then " <>
      "    echo \"beam.smp disappeared after appearing as $prev_pid (crash)\" >&2; " <>
      "    ok=0; break; " <>
      "  fi; " <>
      "  if [ \"$prev_pid\" != \"$cur_pid\" ]; then " <>
      "    echo \"beam.smp pid changed $prev_pid -> $cur_pid (heart-respawn loop)\" >&2; " <>
      "    ok=0; break; " <>
      "  fi; " <>
      "  sleep 2; " <>
      "done; " <>
      "__m stable; " <>
      "[ \"$ok\" = 1 ]"
  end

  # B-4732: generic (non-BEAM) restart script implementing the guest
  # shim contract: `bin/<release> stop|daemon`, `bin/migrate`,
  # `bin/prestart`, pidfile at /run/app.pid. Stability = pidfile pid
  # appears and does not change (the beam.smp analogue).
  #
  # B-5299: every step is bounded and the daemon gets no stdio of the SSH exec.
  # A daemon whose process keeps the exec's stdout/stderr open holds the exec
  # open (BEAM's run_erl detaches; a shim need not): on 2026-12-24 two of three
  # apply_config attempts on a generic-stack project hung after the env push
  # until the control plane's 300 s RPC gave up. `bin/migrate` keeps the most
  # room (a migration may legitimately run minutes, B-284).
  @generic_migrate_timeout_s 480
  @generic_prestart_timeout_s 240
  @generic_daemon_timeout_s 60

  @doc false
  def generic_restart_cmd(release_name, run_migrations?) do
    migrate =
      if run_migrations? do
        # A failed migration stops the start (like prestart): new code must
        # not run against a schema it was not written for. The tail lands
        # in last_swap_error. Same exit code as the BEAM script (B-5146).
        "if [ -f /opt/app/bin/migrate ]; then " <>
          "  if ! run_as timeout #{@generic_migrate_timeout_s} sh /opt/app/bin/migrate </dev/null > \"$RELEASE_TMP\"/migrate.log 2>&1; then " <>
          "    echo 'fusebox: migrate failed — tail of $RELEASE_TMP/migrate.log:' >&2; " <>
          "    tail -n 40 \"$RELEASE_TMP\"/migrate.log >&2 2>/dev/null; exit #{@migrate_failed_exit}; " <>
          "  fi; " <>
          "fi; "
      else
        ""
      end

    mark_helper_sh() <>
      "__m begin; " <>
      "export RELEASE_TMP=/tmp/app && mkdir -p /tmp/app && " <>
      "rm -rf /tmp/app/log; " <>
      nonroot_launch_shim() <>
      guest_swap_shim() <>
      "if [ -x /opt/app/bin/#{release_name} ]; then timeout 15 /opt/app/bin/#{release_name} stop 2>/dev/null; fi; " <>
      "sleep 1; " <>
      "if [ -f /run/app.pid ]; then oldpid=$(cat /run/app.pid 2>/dev/null); [ -n \"$oldpid\" ] && kill -9 $oldpid 2>/dev/null; rm -f /run/app.pid; fi; " <>
      "__m stopped; " <>
      migrate <>
      "__m migrated; " <>
      "if [ -x /opt/app/bin/prestart ]; then " <>
      "  if ! run_as timeout #{@generic_prestart_timeout_s} /opt/app/bin/prestart </dev/null > \"$RELEASE_TMP\"/prestart.log 2>&1; then " <>
      "    echo 'fusebox: prestart failed — tail of $RELEASE_TMP/prestart.log:' >&2; " <>
      "    tail -n 40 \"$RELEASE_TMP\"/prestart.log >&2 2>/dev/null; exit 1; " <>
      "  fi; " <>
      "fi; " <>
      "run_as timeout #{@generic_daemon_timeout_s} /opt/app/bin/#{release_name} daemon </dev/null > \"$RELEASE_TMP\"/daemon.log 2>&1; " <>
      "__m daemon_spawned; " <>
      "appeared=0; first_pid=; " <>
      "for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do " <>
      "  if [ -f /run/app.pid ]; then cur_pid=$(cat /run/app.pid 2>/dev/null); " <>
      "    if [ -n \"$cur_pid\" ] && kill -0 $cur_pid 2>/dev/null; then appeared=1; first_pid=$cur_pid; break; fi; " <>
      "  fi; sleep 2; done; " <>
      "if [ \"$appeared\" = 0 ]; then echo \"app pid never appeared within 60s of daemon spawn\" >&2; exit 1; fi; " <>
      "__m app_appeared; sleep 2; prev_pid=$first_pid; ok=1; " <>
      "for _i in 1 2 3; do " <>
      "  cur_pid=$(cat /run/app.pid 2>/dev/null); " <>
      "  if [ -z \"$cur_pid\" ] || ! kill -0 $cur_pid 2>/dev/null; then echo \"app pid disappeared after appearing as $prev_pid (crash)\" >&2; ok=0; break; fi; " <>
      "  if [ \"$prev_pid\" != \"$cur_pid\" ]; then echo \"app pid changed $prev_pid -> $cur_pid (crash loop)\" >&2; ok=0; break; fi; " <>
      "  sleep 2; done; " <>
      "__m stable; " <>
      "[ \"$ok\" = 1 ]"
  end

  @spec nonroot_launch_shim() :: String.t()
  def nonroot_launch_shim do
    # The release's env.sh sources /etc/app.env (0600 root) on every launch —
    # the app user must own it or the daemon dies `can't open '/etc/app.env':
    # Permission denied` before reading a single secret (caught on the wiki
    # canary, 2026-06-23). chown (not chmod) keeps it 0600 — the secrets file
    # is never world-readable, it just changes owner root -> app. Same for the
    # OpsCenter one-shot boot token + endpoint under /run/ops (present only on a
    # full version-swap start, absent on a bare apply_config) and the app's log
    # dir. All guarded so a missing path is a no-op.
    # Project-specific persisted/writable dirs the app owns at runtime: the
    # host-mounted sidecar (SIDECAR_MOUNT — e.g. my_app_ingest scratch) plus
    # any extra paths a project declares via APP_WRITABLE_PATHS in its env
    # (Project.config, space-separated — e.g. a Meilisearch data.ms). Re-mounted
    # root-owned on every VM recreate, so chowning here (not at assembly) is what
    # makes ownership survive recycle/snapshot-restore (the B-094/B-279 concern).
    # The `stat %U` guard skips the recursive chown when the dir is ALREADY
    # app-owned, so a big data.ms isn't walked on every restart — only on the
    # first non-root boot (or after a fresh recreate). It also looks one level
    # down: a sidecar mounted AT /home/app is chowned non-recursively above, so
    # its mount point is app-owned while what a root-run release wrote inside
    # (an agent's ~/.asdf) is not; that must still be chowned (B-18).
    # The env values are read by SOURCING /etc/app.env in a command-substitution
    # subshell, never by grep|cut|tr: B-1456 switched the file to a literal
    # single-quote codec (every value, always), which only round-trips when the
    # file is sourced. The old grep reader returned the quotes as part of the
    # value (`APP_RUN_USER='app'`), so adduser/addgroup died on the illegal
    # character and `su` looked up a user literally named 'app' — every non-root
    # launch failed and the recreate breaker took worker_app down (2026-09-11).
    # Sourcing is byte-exact for the new codec AND backwards-compatible with
    # legacy double-quoted/bare values; the subshell confines the file's vars.
    # APP_ENV_FILE is a test seam (the shim tests can't write /etc).
    "APP_ENV_FILE=${APP_ENV_FILE:-/etc/app.env}; " <>
      "APP_RUN_USER=$(. \"$APP_ENV_FILE\" 2>/dev/null; printf '%s' \"$APP_RUN_USER\"); " <>
      "run_as() { " <>
      "if [ -z \"$APP_RUN_USER\" ]; then \"$@\"; return $?; fi; " <>
      "if command -v su-exec >/dev/null 2>&1; then su-exec \"$APP_RUN_USER\" \"$@\"; return $?; fi; " <>
      "_q=''; for _a in \"$@\"; do _q=\"$_q '$_a'\"; done; " <>
      "su -s /bin/sh \"$APP_RUN_USER\" -c \"$_q\"; }; " <>
      "if [ -n \"$APP_RUN_USER\" ]; then " <>
      "  if ! id \"$APP_RUN_USER\" >/dev/null 2>&1; then " <>
      "    addgroup -g 10001 \"$APP_RUN_USER\" 2>/dev/null || true; " <>
      "    adduser -D -H -u 10001 -G \"$APP_RUN_USER\" -h /home/app -s /bin/sh \"$APP_RUN_USER\" 2>/dev/null || true; " <>
      "  fi; " <>
      "  mkdir -p /home/app && chown \"$APP_RUN_USER\":\"$APP_RUN_USER\" /home/app 2>/dev/null || true; " <>
      "  export HOME=/home/app; " <>
      "  chown -R \"$APP_RUN_USER\":\"$APP_RUN_USER\" /opt/app /tmp/app 2>/dev/null || true; " <>
      "  chown \"$APP_RUN_USER\":\"$APP_RUN_USER\" /etc/app.env 2>/dev/null || true; " <>
      "  [ -d /run/ops ] && chown -R \"$APP_RUN_USER\":\"$APP_RUN_USER\" /run/ops 2>/dev/null; " <>
      "  [ -d /var/log/app ] && chown -R \"$APP_RUN_USER\":\"$APP_RUN_USER\" /var/log/app 2>/dev/null; " <>
      "  _wp=$(. \"$APP_ENV_FILE\" 2>/dev/null; printf '%s %s' \"$SIDECAR_MOUNT\" \"$APP_WRITABLE_PATHS\"); " <>
      "  for _d in $_wp; do " <>
      "    if [ -n \"$_d\" ] && [ -e \"$_d\" ] && { [ \"$(stat -c %U \"$_d\" 2>/dev/null)\" != \"$APP_RUN_USER\" ] || " <>
      "      [ -n \"$(find \"$_d\" -mindepth 1 -maxdepth 1 ! -user \"$APP_RUN_USER\" 2>/dev/null | head -n 1)\" ]; }; then " <>
      "      echo \"fusebox: chown -R $_d -> $APP_RUN_USER (B-367)\" >&2; " <>
      "      chown -R \"$APP_RUN_USER\":\"$APP_RUN_USER\" \"$_d\" 2>/dev/null || true; " <>
      "    fi; " <>
      "  done; " <>
      "  echo \"fusebox: launching app as $APP_RUN_USER (non-root, B-367)\" >&2; " <>
      "fi; "
  end

  # B-2295: optional swap file on the VM's persistent sidecar, so a memory
  # spike degrades to swapping instead of the OOM killer (worker_app's harness
  # gate: a target repo's dialyzer needs ~3 GB on top of the release).
  #
  # Gated at RUNTIME on `$APP_SWAP_MB` from the VM's env file (set per project
  # in Project.config); empty means the step does nothing. It needs
  # `$SIDECAR_MOUNT` too: the file lives at `$SIDECAR_MOUNT/.swapfile` so it
  # survives VM recreation and is written once, not on every boot. Runs as root
  # (before the app drops privileges) and is idempotent: an active swap file is
  # left alone, a file of the wrong size is rebuilt, and every failure is
  # logged and swallowed, never failing the launch. Must follow
  # `nonroot_launch_shim/0`, which sets `APP_ENV_FILE`. `SWAPS_FILE` is a
  # test seam for /proc/swaps.
  @doc false
  @spec guest_swap_shim() :: String.t()
  def guest_swap_shim do
    "SWAPS_FILE=${SWAPS_FILE:-/proc/swaps}; " <>
      "_swap_mb=$(. \"$APP_ENV_FILE\" 2>/dev/null; printf '%s' \"$APP_SWAP_MB\"); " <>
      "_swap_dir=$(. \"$APP_ENV_FILE\" 2>/dev/null; printf '%s' \"$SIDECAR_MOUNT\"); " <>
      "if [ -n \"$_swap_mb\" ] && [ -n \"$_swap_dir\" ] && [ -d \"$_swap_dir\" ]; then " <>
      "  _sf=\"$_swap_dir/.swapfile\"; " <>
      "  if awk -v f=\"$_sf\" '$1 == f { found = 1 } END { exit !found }' \"$SWAPS_FILE\" 2>/dev/null; then :; else " <>
      "    _have=$(( $(stat -c %s \"$_sf\" 2>/dev/null || echo 0) / 1048576 )); " <>
      "    if [ \"$_have\" != \"$_swap_mb\" ]; then " <>
      "      rm -f \"$_sf\"; " <>
      "      if dd if=/dev/zero of=\"$_sf\" bs=1M count=\"$_swap_mb\" 2>/dev/null && chmod 600 \"$_sf\" && mkswap \"$_sf\" >/dev/null 2>&1; then :; " <>
      "      else echo \"fusebox: could not create $_sf (B-2295)\" >&2; rm -f \"$_sf\"; fi; " <>
      "    fi; " <>
      "    if [ -f \"$_sf\" ] && swapon \"$_sf\" 2>/dev/null; then " <>
      "      echo \"fusebox: swap ${_swap_mb}MB on $_sf (B-2295)\" >&2; " <>
      "    else echo \"fusebox: swapon $_sf failed (B-2295)\" >&2; fi; " <>
      "  fi; " <>
      "fi; "
  end

  # B-315: ship the in-VM migrate transcript to VictoriaLogs via fusebox's own VL
  # client — the proven path (fusebox's own logs reach VL this way). The transient
  # `bin/migrate eval` BEAM loads no logger handlers and there is no serial.log to
  # tail, so console/serial forwarding doesn't deliver it. Reads the file the
  # restart_cmd wrote and pushes each line tagged `service:<slug> source:migrate`,
  # mirroring Fusebox.VM.LogForwarder's entry shape. Fully best-effort: any
  # failure (VM unreachable, empty/missing file) is a no-op and never affects the
  # restart result.
  @doc """
  B-445 §C9: the `if` that opens the migrate block, or a guard that skips it.

  When migrations are to be skipped we still emit a shell `if` that is FALSE,
  rather than omitting the block — so the surrounding `fi;` and the marker
  vocabulary stay structurally identical and the only difference is whether
  the body runs. The `-f /opt/app/bin/migrate` test is preserved inside, so a
  release without the overlay behaves as before.

  `[ 1 = 0 ]` rather than `false`: busybox `ash` has `false`, but a literal
  test is unambiguous across every /bin/sh this runs under.

  Public for tests: whether a deploy runs migrations is a correctness
  property, so the emitted text is asserted directly.
  """
  @spec migrate_block(boolean(), String.t()) :: String.t()
  def migrate_block(true, _release_name), do: "if [ -f /opt/app/bin/migrate ]; then "

  def migrate_block(false, _release_name),
    do:
      "echo 'fusebox: skipping migrate — a peer replica is already healthy on this version (B-445)' >&2; " <>
        "if [ 1 = 0 ]; then "

  @doc """
  B-912: sample whether an Erlang `heart` process exists, into shell var `var`.

  Must be emitted BEFORE anything that kills or stops the app, or the answer is
  always "no" and the grace window it gates is always skipped. Pairs with
  `heart_grace_sh/2`.
  """
  @spec heart_probe_sh(String.t()) :: String.t()
  def heart_probe_sh(var) do
    "#{var}=0; if pgrep -x heart >/dev/null 2>&1; then #{var}=1; fi; "
  end

  @doc """
  B-912: pay the heart respawn-grace wait only when there was a heart to respawn.

  `heart` re-execs `HEART_COMMAND` (`bin/<release> daemon`) roughly 5 s after the
  BEAM it watches dies. The sweeps in `restart_app` need that child to have
  reached `beam.smp` before they can see and kill it — otherwise it surfaces
  afterwards and races the legitimate daemon into the EPMD-name respawn loop
  (2026-05-11 ops_center phantom-respawn outage).

  This wait therefore CANNOT be replaced by a poll that breaks once the process
  set is clean: at t=0 the child has not appeared yet, so such a poll exits
  immediately and misses exactly what it exists to catch. Gating on "was there a
  heart at entry" is the sound reduction instead — no heart means no
  `HEART_COMMAND` can be in flight, so there is nothing to wait for.

  Why it now almost always skips: manifest §5.1 #18 moved `-heart` out of
  `rel/vm.args.eex` into `rel/env.sh.eex` behind `case $RELEASE_COMMAND in
  daemon*|start*)`. `bin/migrate` execs `<release> eval`, so the migrate BEAM
  never receives `-heart` at all. Verified 2026-08-04 against the DEPLOYED
  `/opt/app/releases/*/env.sh` on the live my_app and ops_center VMs, not
  just the repos.

  A legacy image that still bakes unconditional `-heart` probes 1 and gets the
  full wait, so the guard's protective envelope is unchanged where it still
  applies.

  Measured before this gate (2026-08-04, `vm_start_steps`, 7 d): `app_stop_sweep`
  p50 13.4 s over 2017 runs with a floor of 8.7 s even on a cold VM with nothing
  to sweep, and `app_migrate_settle` p50 9.0 s / stddev 0.04 over 1637 runs —
  i.e. a hardcoded constant, not work. Together ~55 min/day fleet-wide.
  """
  @spec heart_grace_sh(String.t(), pos_integer()) :: String.t()
  def heart_grace_sh(var, seconds) do
    "if [ \"$#{var}\" = 1 ]; then sleep #{seconds}; fi; "
  end

  @doc """
  B-445 §C9: the shell helper that writes a phase marker.

  Public so the emitted text is asserted directly rather than grepped out of
  the source — this string and `parse_marks/1` are two halves of one contract,
  and a drift on either side yields no spans at all, which is indistinguishable
  from "start_app has no phases".

  Writes to **stdout** deliberately: stderr is surfaced into `last_swap_error`,
  so markers there would pollute every control-plane failure message.
  """
  @spec mark_helper_sh() :: String.t()
  def mark_helper_sh do
    "__m() { read _fbu _fbr < /proc/uptime; echo \"#{@mark_prefix} $1 $_fbu\"; }; "
  end

  @doc """
  B-445 §C9: parse `#{@mark_prefix}` lines into `{phase, seconds}` pairs.

  Public for tests — the shell/Elixir marker format is a contract between
  `restart_cmd` and this parser, and a silent format drift would look exactly
  like "the app had no phases", which is the failure mode this whole ticket
  exists to stop.
  """
  @spec parse_marks(String.t() | nil) :: %{String.t() => float()}
  def parse_marks(stdout) when is_binary(stdout) do
    stdout
    |> String.split("\n")
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(String.trim(line), " ", trim: true) do
        [@mark_prefix, phase, ts] ->
          case Float.parse(ts) do
            {seconds, _rest} -> Map.put(acc, phase, seconds)
            :error -> acc
          end

        _ ->
          acc
      end
    end)
  end

  def parse_marks(_), do: %{}

  @doc """
  B-445 §C9: the spans implied by a set of marks, as `{name, duration_ms}`.

  Adjacent-present-pairs, so missing boundaries collapse rather than vanish.
  A negative delta (a guest clock that went backwards — should be impossible
  with /proc/uptime, but the parser must not invent nonsense) is dropped.
  """
  @spec spans_from_marks(%{String.t() => float()}) :: [{atom(), non_neg_integer()}]
  def spans_from_marks(marks) when map_size(marks) < 2, do: []

  def spans_from_marks(marks) do
    @mark_order
    |> Enum.filter(&Map.has_key?(marks, &1))
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn [from, to] ->
      case {Map.fetch!(marks, to) - Map.fetch!(marks, from), Map.fetch(@mark_span_names, to)} do
        {delta, {:ok, name}} when delta >= 0 -> [{name, trunc(delta * 1000)}]
        _ -> []
      end
    end)
  end

  # B-445 §C9: emit one [:fusebox, :vm, :start_app_step] per phase.
  #
  # Best-effort throughout: a missing/garbled marker set yields no spans rather
  # than a raise, and telemetry failures cannot reach the caller. Instrumentation
  # must never break the start path it measures.
  @doc false
  # Test hook for the slug-attribution rule (B-445 §C9) — the resolution order
  # is a cross-repo contract with ops_center's vm_start_steps grouping.
  def phase_ctx_for_test(vm_name, slug, opts),
    do: phase_ctx(vm_name, Keyword.get(opts, :project_slug) || slug, opts)

  # B-445 §C9: shared identity for every phase span of one restart_app.
  defp phase_ctx(vm_name, slug, opts) do
    %{
      project_slug: slug,
      vm_name: vm_name,
      placement_name: Keyword.get(opts, :placement_name) || "default",
      server_name:
        Application.get_env(:fusebox, Fusebox.HeartbeatPump, [])[:server_name] ||
          System.get_env("SERVER_NAME")
    }
  end

  # B-445 §C9 inc2: time one HOST-SIDE step of restart_app (an SSH/SCP
  # round-trip), emit its span, and return its result UNTOUCHED so the caller's
  # `with` short-circuits exactly as before. A raise propagates after the span
  # is emitted — a crashed step is a real failure and must not become a silent
  # one, nor a hole in the series.
  defp timed_app(step, ctx, fun) do
    t0 = System.monotonic_time(:millisecond)

    try do
      result = fun.()
      emit_app_span(step, ctx, System.monotonic_time(:millisecond) - t0, outcome_of(result))
      result
    rescue
      e ->
        emit_app_span(
          step,
          ctx,
          System.monotonic_time(:millisecond) - t0,
          {:error, Exception.message(e)}
        )

        reraise e, __STACKTRACE__
    end
  end

  defp outcome_of(:ok), do: {:ok, nil}
  defp outcome_of({:ok, _}), do: {:ok, nil}
  defp outcome_of({:error, reason}), do: {:error, inspect(reason)}
  defp outcome_of(_other), do: {:ok, nil}

  defp emit_app_span(step, ctx, duration_ms, {outcome, reason}) do
    :telemetry.execute(
      [:fusebox, :vm, :start_app_step],
      %{duration_ms: duration_ms},
      Map.merge(ctx, %{step: step, outcome: outcome, reason: reason})
    )
  catch
    _, _ -> :ok
  end

  defp emit_app_phase_spans(exec_result, ctx) do
    stdout =
      case exec_result do
        {:ok, %{stdout: out}} -> out
        _ -> nil
      end

    stdout
    |> parse_marks()
    |> spans_from_marks()
    |> Enum.each(fn {name, duration_ms} ->
      emit_app_span(name, ctx, duration_ms, {:ok, nil})
    end)

    :ok
  rescue
    e ->
      Logger.warning("restart_app: could not emit phase spans: #{Exception.message(e)}",
        vm: ctx[:vm_name]
      )

      :ok
  catch
    _, _ -> :ok
  end

  defp ship_migrate_log(vm_name, slug) do
    case Fusebox.SSH.exec(vm_name, "cat /tmp/app/migrate.log 2>/dev/null", timeout: 15_000) do
      {:ok, %{exit_code: 0, stdout: out}} when is_binary(out) ->
        out
        |> String.split("\n", trim: true)
        |> Enum.each(fn line ->
          %{
            "_msg" => line,
            "_time" => DateTime.utc_now() |> DateTime.to_iso8601(),
            "level" => migrate_line_level(line),
            "service" => slug,
            "host" => to_string(node()),
            "vm" => vm_name,
            "source" => "migrate"
          }
          # B-313: same artifact_hash correlation key as serial lines
          |> Fusebox.VM.LogForwarder.put_artifact_hash(vm_name)
          |> Fusebox.VictoriaLogs.LogShipper.push()
        end)

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp migrate_line_level(line) do
    l = String.downcase(line)

    cond do
      String.contains?(l, "error") or String.contains?(l, "** (") or
          String.contains?(l, "failed") ->
        "error"

      String.contains?(l, "warn") ->
        "warning"

      true ->
        "info"
    end
  end

  defp maybe_push_boot_token(_vm_name, nil), do: :ok
  defp maybe_push_boot_token(_vm_name, ""), do: :ok

  defp maybe_push_boot_token(vm_name, token) when is_binary(token) do
    Fusebox.Env.push_boot_token(vm_name, token)
  end

  defp maybe_push_endpoint(_vm_name, nil), do: :ok
  defp maybe_push_endpoint(_vm_name, ""), do: :ok

  defp maybe_push_endpoint(vm_name, url) when is_binary(url) do
    Fusebox.Env.push_endpoint(vm_name, url)
  end

  # Derive project slug from VM name (e.g. "ops-center-v123" -> "ops_center").
  #
  # Modern VM names append a 12-char artifact-hash suffix (per the
  # content-addressed naming scheme in Fusebox.ControlPlane.vm_name/2),
  # so strip those too — otherwise "ops-center-2f879d791031" becomes
  # "ops_center_2f879d791031" and any env-file lookup at
  # /etc/firecracker/<slug>.env fails with :enoent.
  defp vm_name_to_slug(name) do
    name
    |> String.replace(~r/-v\d+$/, "")
    |> String.replace(~r/-current$/, "")
    |> String.replace(~r/-[0-9a-f]{12}$/, "")
    |> String.replace("-", "_")
  end

  # Private helpers for start_with_env

  defp push_env_to_vm(_name, env, _env_opts) when map_size(env) == 0, do: :ok

  defp push_env_to_vm(name, env, env_opts) do
    content =
      Enum.map_join(env, "\n", fn {key, value} -> "#{key}=#{value}" end)

    slug = "vm-#{name}"

    with {:ok, %{path: env_path}} <- Fusebox.Env.write(slug, content) do
      Fusebox.Env.push_to_vm(name, env_path, env_opts)
    end
  end

  defp wait_for_health(name, port, path, timeout, interval) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for_health(name, port, path, deadline, interval)
  end

  defp do_wait_for_health(name, port, path, deadline, interval) do
    now = System.monotonic_time(:millisecond)

    if now >= deadline do
      {:error, :health_timeout}
    else
      case Fusebox.Health.vm_health(name, port: port, path: path, timeout: 5_000) do
        {:ok, %{healthy: true}} ->
          Instance.signal_app_ready(name)
          :ok

        _ ->
          Process.sleep(interval)
          do_wait_for_health(name, port, path, deadline, interval)
      end
    end
  end

  defp maybe_add(opts, _key, nil), do: opts
  defp maybe_add(opts, _key, ""), do: opts
  defp maybe_add(opts, key, value), do: Keyword.put(opts, key, value)
end
