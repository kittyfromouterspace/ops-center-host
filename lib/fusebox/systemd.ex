defmodule Fusebox.Systemd do
  @moduledoc """
  Systemd service management via System.cmd("systemctl", ...).

  The one exception to the "no shell" rule. Service names are validated
  against an allowlist to prevent arbitrary service manipulation.
  """

  require Logger

  # The blast-radius fence: the complete set of host services the control plane
  # may drive. Keep it minimal and keep it TRUE — a name here for something that
  # does not exist is not harmless, it is a fence that has stopped describing the
  # thing it guards, and it invites the next reader to assume the rest is current.
  #
  # B-850: `firecracker-network`, `consul`, `traefik` and `vmagent` removed —
  # measured absent on all four hosts 2026-07-30, with no caller in either repo.
  # Consul was superseded by the reconciler, Traefik by HAProxy, and `vmagent` by
  # B-170's retirement of the VictoriaMetrics query path (the same retirement that
  # left node_exporter running for nothing until B-836 found it).
  @allowed_services [
    "haproxy",
    "patroni",
    "pgbouncer",
    "victorialogs",
    "fusebox",
    # `build-agent` is the canonical name after the 2026-05-18 rename (matches the
    # Elixir app, the repo, and the OpsCenter project slug). No unit file exists on
    # any host today; kept because `ControlPlane.apply_version_bare_metal/3`
    # restarts BY SLUG, so this is the name build_agent would use if it returned to
    # a bare-metal deploy. The project is live; only that mode is dormant.
    #
    # `build-vm` — its pre-rename alias — was removed under B-1049: no unit file on
    # any host, no caller in either repo, and unreachable even in principle via the
    # slug path, because slugs are UNDERSCORED (`build_agent`) and would never
    # match a hyphenated entry. A fence entry for something that cannot be reached
    # has stopped describing what it guards.
    "build-agent",
    # B-194: the meili container, restarted by Fusebox.Zfs.adopt_meili/2 onto a
    # freshly-cloned received snapshot (clone-adopt replica).
    "meilisearch",
    # `prebake-images` was here and was removed under B-1049. The units DO exist
    # (`prebake-images.timer` enabled on every host, `.service` static), but nothing
    # in fusebox has ever driven them — systemd's own timer does, at 3 AM — and
    # B-827 puts `:timer` deliberately out of the converger's scope, because
    # re-running a failed periodic job automatically can mask a real fault. So the
    # entry granted the control plane standing permission to fire a job it has no
    # business firing. Alert on a stale prebake; do not re-trigger it.
    # B-850: declared `:host_unit` on every Firecracker host and carries the
    # control-plane read path; restarting it is routine and already done by hand
    # during incidents. Added so `Convergers.ManagedUnit` can act on it.
    "pg-replica-proxy",
    # B-1567 (B-1539 slice 2): the two units `needrestart` actually names on
    # every host after routine library upgrades — the fleet's standing
    # `restart_units` debt. Restarting either is low-blast: fail2ban drops its
    # ban table for seconds, and podman.service is the REST API — containers
    # (meilisearch) run under their own conmon and do NOT bounce with it.
    # Added for the approved-maintenance-step path
    # (OpsCenter.Maintenance.Dispatcher), not for autonomous convergence.
    "fail2ban",
    "podman"
    # Deployment-specific units (e.g. site tunnels) are added through
    # `config :fusebox, :extra_allowed_services` — see candidate_services/0.
  ]

  @unit_name ~r/\A[a-zA-Z0-9][a-zA-Z0-9@._-]{0,127}\z/

  @allowed_actions [:start, :stop, :restart, :reload, :is_active, :status, :enable, :disable]

  # B-1049: `allowed_services/0` probes sudo, so cache it briefly — ops_center
  # calls it once per host per ManagedUnit tick from every node. Short enough that
  # an Ansible run widening sudoers takes effect within a minute without a
  # fusebox restart; long enough that the probe is not per-request.
  @permitted_cache_key {__MODULE__, :sudo_permitted_services}
  @permitted_cache_ttl_ms 60_000

  @doc """
  The services fusebox is WILLING to drive — `action/2`'s fence, and the candidate
  set `allowed_services/0` probes against (B-1049).

  This is a policy statement about blast radius: a unit absent here is refused by
  `validate_service/1` no matter what sudoers says. A unit present here is
  *considered*, and sudo still decides. Two independent fences, in that order.
  """
  @spec candidate_services() :: [String.t()]
  def candidate_services do
    extra =
      :fusebox
      |> Application.get_env(:extra_allowed_services, [])
      |> List.wrap()
      |> Enum.filter(&(is_binary(&1) and Regex.match?(@unit_name, &1)))

    Enum.uniq(@allowed_services ++ extra)
  end

  @doc """
  The services this host will actually let the control plane RESTART.

  Exposed so ops_center can ask rather than MIRROR (B-850). `Convergers.ManagedUnit`
  needs to know, before it acts, whether a divergence is one it may converge —
  and it originally answered that from a copy of this list kept in ops_center
  source. That copy was wrong within a day.

  ## B-1049: asking an authority that is itself guessing

  B-850 removed the ops_center mirror, which was right. But what it started
  asking was `@allowed_services` — a hardcoded list in THIS file that *claims* to
  describe what sudoers permits, and was wrong in exactly the same way one layer
  down. Measured 2026-08-10, identically on all four hosts:

      unit               @allowed_services   sudoers
      haproxy            restartable         DENIED (reload only)
      pgbouncer          restartable         DENIED
      victorialogs       restartable         DENIED
      pg-replica-proxy   restartable         DENIED
      meilisearch        restartable         permitted

  So the converger's only executable target was `meilisearch` — the unit whose
  restarts were all spurious (B-1043) — while `/drift` showed `convergeable: true`
  for units that could never be restarted. haproxy, the B-698 unit that sat
  `failed` for a week and motivated the whole epic, was never recoverable.

  This function therefore **probes sudo** instead of asserting. `@allowed_services`
  remains the set fusebox is WILLING to attempt (and remains `action/2`'s fence);
  sudo is what will actually work; and what we advertise is the intersection. The
  two can no longer drift, because only one of them is now a claim.

  Fails toward DECLINING: a unit we cannot prove is permitted is not advertised.
  `Convergers.ManagedUnit` already renders an unadvertised unit as "down, and this
  converger may not act", which is the honest answer — unlike the previous
  behaviour, which was to claim coverage and then fail three times.
  """
  @spec allowed_services() :: [String.t()]
  def allowed_services do
    case :persistent_term.get(@permitted_cache_key, nil) do
      {services, cached_at} when is_list(services) ->
        if now_ms() - cached_at < @permitted_cache_ttl_ms,
          do: services,
          else: refresh_permitted()

      _ ->
        refresh_permitted()
    end
  rescue
    # Never let a probe fault break the RPC — an empty list reads as "cannot
    # converge here", which is the safe direction.
    e ->
      Logger.warning("Systemd.allowed_services probe failed: #{Exception.message(e)}")
      []
  end

  defp refresh_permitted do
    services = Enum.filter(candidate_services(), &sudo_permits_restart?/1)
    :persistent_term.put(@permitted_cache_key, {services, now_ms()})
    services
  end

  # `sudo -n -l <cmd>` exits 0 iff the invoking user may run exactly that command
  # without a password. `-n` guarantees it never blocks on a prompt.
  defp sudo_permits_restart?(service) do
    case System.cmd("sudo", ["-n", "-l", "/usr/bin/systemctl", "restart", service],
           stderr_to_stdout: true
         ) do
      {_, 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  @doc """
  Manage a systemd service on the host.

  Actions: :start, :stop, :restart, :is_active, :status
  Service names are validated against an allowlist.
  """
  @spec action(atom(), String.t()) :: :ok | {:ok, :active | :inactive} | {:error, term()}
  def action(action, service) when action in @allowed_actions do
    start_time = System.monotonic_time(:microsecond)

    with :ok <- validate_service(service) do
      result = do_action(action, service)
      duration = System.monotonic_time(:microsecond) - start_time

      :telemetry.execute([:fusebox, :systemd, :action], %{duration: duration}, %{
        action: action,
        service: service
      })

      result
    end
  end

  def action(action, _service) do
    {:error, {:invalid_action, action}}
  end

  defp validate_service(service) do
    # Allow exact matches or services matching allowed patterns
    if service in candidate_services() || String.starts_with?(service, "fusebox") do
      :ok
    else
      Logger.warning("Systemd service not in allowlist", service: service)
      {:error, {:service_not_allowed, service}}
    end
  end

  defp do_action(:is_active, service) do
    case System.cmd("systemctl", ["is-active", service], stderr_to_stdout: true) do
      {"active\n", 0} -> {:ok, :active}
      {_, _} -> {:ok, :inactive}
    end
  rescue
    # No systemctl binary on this host (dev container, non-systemd VM): the unit
    # cannot be reported active, but the caller only needs an answer, not a
    # crash — behave like the {_, _} arm above. The allowlist fence probes every
    # candidate with :is_active, so it must stay usable where systemd is absent.
    _ -> {:ok, :inactive}
  end

  defp do_action(:status, service) do
    case System.cmd("systemctl", ["status", service], stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, _} -> {:ok, output}
    end
  end

  defp do_action(action, service) when action in [:restart, :stop] and service == "fusebox" do
    # B-099: gate a self-RESTART on host load (a stop is never gated — stopping a
    # saturated host is fine; it's restarting *into* one that's dangerous). If the
    # host is too loaded to bring fusebox back cleanly, DEFER (don't abandon): the
    # caller gets {:error, {:host_busy, …}}, the deploy step surfaces it on /drift,
    # and the reconciler retries next tick. Once load subsides the gate passes.
    with :gate_ok <- maybe_admit_self_restart(action) do
      schedule_self_action(action, service)
    end
  end

  defp do_action(action, service) do
    action_str = to_string(action)

    case System.cmd("sudo", ["systemctl", action_str, service], stderr_to_stdout: true) do
      {_output, 0} ->
        Logger.info("Systemd action completed", action: action, service: service)
        :ok

      {output, exit_code} ->
        Logger.error("Systemd action failed",
          action: action,
          service: service,
          exit_code: exit_code,
          output: output
        )

        {:error, {:systemctl_failed, exit_code, output}}
    end
  end

  # Self-restart admission (only :restart is gated; a :stop is always allowed).
  defp maybe_admit_self_restart(:restart) do
    # Two gates, both must pass. B-099 load gate first (don't restart INTO a
    # saturated host), then B-097 single-flight/circuit-break (don't stack
    # restarts / don't loop). Either returning {:error, …} defers the deploy.
    with :gate_ok <- load_gate(), do: self_restart_guard()
  end

  defp maybe_admit_self_restart(:stop), do: :gate_ok

  defp load_gate do
    case Fusebox.HostLoad.admit_deploy() do
      :ok ->
        :gate_ok

      {:error, {:host_busy, info}} = err ->
        Logger.warning(
          "Deferring fusebox self-restart — host busy (loadavg_1m=#{info.loadavg_1m} > " <>
            "threshold=#{info.threshold} = #{info.load_factor}×#{info.cores} cores). " <>
            "Deploy will retry next reconciler tick."
        )

        :telemetry.execute(
          [:fusebox, :deploy, :deferred],
          %{loadavg_1m: info.loadavg_1m, threshold: info.threshold, cores: info.cores},
          %{service: "fusebox", reason: :host_busy}
        )

        err
    end
  end

  defp self_restart_guard do
    case Fusebox.SelfRestartGuard.admit() do
      :ok -> :gate_ok
      {:error, _} = err -> err
    end
  end

  defp schedule_self_action(action, service) do
    # Self-action: schedule via systemd-run so the RPC can return before we die.
    # The 2-second delay gives time for the response to reach the caller.
    timer = if action == :restart, do: "2", else: "1"

    case System.cmd(
           "sudo",
           ["systemd-run", "--on-active=#{timer}", "systemctl", to_string(action), service],
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        Logger.info("Systemd self-#{action} scheduled", service: service)
        :ok

      {output, exit_code} ->
        Logger.error("Systemd self-#{action} scheduling failed",
          service: service,
          exit_code: exit_code,
          output: output
        )

        {:error, {:systemctl_failed, exit_code, output}}
    end
  end
end
