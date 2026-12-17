defmodule Fusebox.OpsCenterWatchdog do
  @moduledoc """
  Periodically checks that the OpsCenter control-plane VM is running and
  starts it if missing.

  This breaks the bootstrap deadlock: the reconciler (inside OpsCenter) is
  responsible for starting everyone else's VMs, but it cannot start itself.
  When OpsCenter dies — whether from a crash, a botched deploy, or a host
  reboot — this watchdog on the bare-metal Fusebox host detects the absence
  and re-creates the VM from the env-file state, without waiting for a human
  to SSH in.

  ## How it works

    1. Every `@check_interval_ms` (30 s) reads kernel truth via
       `Fusebox.KernelTruth.scan/0`.
    2. If a VM whose name starts with `ops-center-` is found, does nothing.
    3. If missing, reads `/etc/firecracker/ops_center.env` for the last-known
       artifact hash, config hash, server name, and cluster IP.
    4. Calls `Fusebox.ControlPlane.start_vm_for_version/4` with sensible
       defaults for the control plane VM (2048 MB, 1 CPU, 172.20.1.12,
       port 4000, `/health` probe).
    5. After the VM starts, polls its `/health` endpoint for up to
       `@health_timeout_ms` (90 s). If the app fails to become healthy,
       the VM will be re-attempted on the next check cycle.

  ## Telemetry

  Emits `[:fusebox, :ops_center_watchdog, :recovery]` with the outcome
  (`:ok`, `:health_failed`, or `:start_failed`) so OpsCenter can surface
  repeated recovery attempts on /drift or via alerts.

  ## Configuration

  The watchdog is registered in the supervision tree unconditionally but
  skips all checks until the env file exists. This means hosts that do
  NOT run OpsCenter (e.g. a future host3 before it's promoted) simply
  log a one-line debug message each cycle instead of spamming errors.
  """

  use GenServer

  require Logger

  @check_interval_ms :timer.seconds(30)
  @health_timeout_ms :timer.seconds(90)
  @health_retry_ms 2_000
  # ops_center is a heavy boot (Ash/Oban/endpoint + on-boot migrations); give the
  # VM readiness wait generous headroom so a slow boot isn't cut short (and, with
  # the boot+margin {:vm,name} lock in Fusebox.VM, a racing starter waits it out).
  @boot_timeout_ms :timer.seconds(240)

  # OpsCenter-specific defaults (mirrors the Project row from the DB).
  @slug "ops_center"
  @env_path "/etc/firecracker/ops_center.env"
  @memory 2048
  @cpu 1
  @port 4000
  @health_path "/health"
  @release_name "ops_center"

  @doc false
  def start_link(opts \\ []) do
    interval = Keyword.get(opts, :check_interval, @check_interval_ms)
    GenServer.start_link(__MODULE__, interval, name: __MODULE__)
  end

  @impl true
  def init(interval) do
    schedule_check(interval)
    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_info(:check, state) do
    check_and_recover()
    schedule_check(state.interval)
    {:noreply, state}
  end

  defp schedule_check(interval) do
    Process.send_after(self(), :check, interval)
  end

  defp check_and_recover do
    unless File.exists?(@env_path) do
      Logger.debug("OpsCenterWatchdog: env file not found at #{@env_path}, skipping")
      :ok
    else
      vms = Fusebox.KernelTruth.scan()

      running? =
        Enum.any?(vms, fn vm ->
          name = Map.get(vm, :name, "")
          String.starts_with?(name, "ops-center")
        end)

      if running? do
        :ok
      else
        Logger.warning("OpsCenterWatchdog: VM not found in kernel truth, attempting recovery")

        recover_ops_center()
      end
    end
  end

  defp recover_ops_center do
    with {:ok, env} <- read_env(@env_path),
         {:ok, artifact_hash} <- fetch_env(env, "ARTIFACT_HASH"),
         {:ok, config_hash} <- fetch_env(env, "CONFIG_HASH") do
      server_name = Map.get(env, "SERVER_NAME") || local_hostname()

      # If a recovery.json exists from a previous VM start, reuse its IP so
      # that HAProxy backends remain valid. Only fall back to the configured
      # IP when there is no prior state (cold boot / new host).
      vm_ip = recover_vm_ip(server_name, artifact_hash)
      recover_with_ip(vm_ip, server_name, env, artifact_hash, config_hash)
    else
      {:error, reason} ->
        Logger.error("OpsCenterWatchdog: cannot read env: #{inspect(reason)}")
    end
  end

  defp local_hostname do
    {:ok, name} = :inet.gethostname()
    to_string(name)
  end

  defp recover_with_ip(nil, _server_name, _env, _artifact_hash, _config_hash) do
    Logger.error(
      "OpsCenterWatchdog: no recovery.json and FUSEBOX_CONTROL_PLANE_VM_IP unset — not recovering"
    )

    telemetry(:start_failed, extra: %{reason: "no_vm_ip"})
  end

  defp recover_with_ip(vm_ip, server_name, env, artifact_hash, config_hash) do
    cluster_ip = Map.get(env, "CLUSTER_IP")

    begin_recovery(vm_ip, server_name, cluster_ip, artifact_hash, config_hash)
  end

  defp begin_recovery(vm_ip, server_name, cluster_ip, artifact_hash, config_hash) do
    # cluster_bridge is meaningless without cluster_ip — only attach a
    # cluster tap if the env file actually has a CLUSTER_IP (i.e. the
    # project still has a non-nil network_id). Once ops_center migrates
    # off the per-project VXLAN (network_id=nil), CLUSTER_IP disappears
    # from the env and the watchdog stops creating br-ops-center taps.
    cluster_bridge = if cluster_ip, do: "br-ops-center", else: nil

    opts =
      [
        server_name: server_name,
        ip: vm_ip,
        cluster_bridge: cluster_bridge,
        cluster_ip: cluster_ip,
        memory: @memory,
        cpu: @cpu,
        health_port: @port,
        health_path: @health_path,
        release_name: @release_name,
        boot_timeout: @boot_timeout_ms
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    case Fusebox.ControlPlane.start_vm_for_version(@slug, artifact_hash, config_hash, opts) do
      :ok ->
        Logger.info("OpsCenterWatchdog: VM started, verifying health...")

        case await_health() do
          :ok ->
            Logger.info("OpsCenterWatchdog: VM healthy")
            telemetry(:ok)

          {:error, reason} ->
            Logger.error(
              "OpsCenterWatchdog: VM started but health check failed: #{inspect(reason)}"
            )

            telemetry(:health_failed)
        end

      {:error, {:already_started, _pid}} ->
        Logger.info("OpsCenterWatchdog: VM already starting, skipping")
        telemetry(:already_started)

      {:error, reason} ->
        Logger.error("OpsCenterWatchdog: recovery failed: #{inspect(reason)}")
        telemetry(:start_failed, extra: %{reason: inspect(reason)})
    end
  end

  # Poll the VM's health endpoint until it responds 200 or we time out.
  # The reconciler's phased swap does this as phase 2 (health_check_vm),
  # but the watchdog path has no reconciler follow-up — if start succeeds
  # and the app immediately crash-loops, we need to surface it here.
  defp await_health do
    vm_name = Fusebox.ControlPlane.vm_name(@slug, artifact_hash_from_env())
    deadline = System.monotonic_time(:millisecond) + @health_timeout_ms

    do_await_health(vm_name, deadline)
  end

  defp do_await_health(vm_name, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:error, :health_timeout}
    else
      case Fusebox.Health.vm_health(vm_name,
             port: @port,
             path: @health_path,
             timeout: 5_000
           ) do
        {:ok, %{healthy: true}} ->
          :ok

        _ ->
          Process.sleep(@health_retry_ms)
          do_await_health(vm_name, deadline)
      end
    end
  end

  # Read artifact hash from env without crashing. This is called from
  # await_health after start_vm_for_version succeeded, and the env must
  # be present (we checked it earlier), so a read failure is unexpected
  # and treated as a timeout.
  defp artifact_hash_from_env do
    with {:ok, env} <- read_env(@env_path),
         {:ok, hash} <- fetch_env(env, "ARTIFACT_HASH") do
      hash
    else
      _ -> "unknown"
    end
  end

  # The host-local address of the control-plane VM slot
  # (`FUSEBOX_CONTROL_PLANE_VM_IP`). Not derived from host names: an address
  # guessed from a naming convention booted VMs on the wrong subnet before.
  # nil when unconfigured — the watchdog then refuses to invent one.
  @doc false
  def compute_vm_ip(_server_name), do: Application.get_env(:fusebox, :control_plane_vm_ip)

  # Reuse the IP from an existing recovery.json so that HAProxy backends
  # remain valid after a watchdog recovery. Falls back to compute_vm_ip/1
  # when there is no prior state.
  defp recover_vm_ip(server_name, artifact_hash) do
    vm_name = Fusebox.ControlPlane.vm_name(@slug, artifact_hash)
    recovery_path = Path.join(["/var/lib/firecracker/instances", vm_name, "recovery.json"])

    case File.read(recovery_path) do
      {:ok, raw} ->
        case Jason.decode(raw) do
          {:ok, %{"ip" => ip}} when is_binary(ip) ->
            Logger.info("OpsCenterWatchdog: reusing IP #{ip} from recovery.json")
            ip

          _ ->
            compute_vm_ip(server_name)
        end

      {:error, _} ->
        compute_vm_ip(server_name)
    end
  end

  defp telemetry(event, extra \\ []) do
    :telemetry.execute(
      [:fusebox, :ops_center_watchdog, :recovery],
      %{count: 1},
      Map.new(extra)
    )

    :telemetry.execute(
      [:fusebox, :ops_center_watchdog, event],
      %{count: 1},
      %{}
    )
  end

  defp read_env(path) do
    case File.read(path) do
      {:ok, content} -> {:ok, parse_env(content)}
      {:error, reason} -> {:error, reason}
    end
  end

  # B-1484: values are DECODED through the env-file codec, not taken raw. This
  # map feeds `recover_ops_center/0` — the last-resort restart of the control
  # plane's own VM — so a raw `ARTIFACT_HASH='abc…'` would have it look for a
  # golden image whose path contains literal quotes, on the one code path that
  # runs when nothing else can fix things.
  defp parse_env(content) do
    content
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" || String.starts_with?(&1, "#")))
    |> Enum.map(&String.split(&1, "=", parts: 2))
    |> Enum.filter(fn parts -> length(parts) == 2 end)
    |> Map.new(fn [k, v] -> {k, Fusebox.Env.decode_value(v)} end)
  end

  defp fetch_env(env, key) do
    case Map.get(env, key) do
      nil -> {:error, "missing env key #{key}"}
      "" -> {:error, "empty env key #{key}"}
      value -> {:ok, value}
    end
  end
end
