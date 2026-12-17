defmodule Fusebox.HostReboot do
  @delay_s 60
  @unit "fusebox-host-reboot"
  @moduledoc """
  B-1539 slice 4b: reboot the bare-metal host, as the LAST rung of an approved
  maintenance plan. ops_center's `Maintenance.Dispatcher.reboot_host/2` owns
  every precondition (the plan, the Patroni leader, single-homed downtime, the
  human prerequisites, the fleet lease); this module is the narrow actuator.

    * **Scheduled, not immediate.** `systemctl reboot` runs from a transient
      `#{@unit}` unit #{@delay_s}s out (`systemd-run --on-active=#{@delay_s}`),
      so this RPC returns — and ops_center records the dispatch — before the
      host goes down. Same shape as fusebox's own self-restart.
    * **Once.** A reboot already pending (the `#{@unit}` timer/service exists)
      is a refusal, never a second schedule.
    * **Provable.** `schedule/0` returns the current `boot_id`; ops_center's
      verification compares it against `boot_facts/0` after the host returns.
      A changed boot_id is the only proof a reboot actually happened — uptime
      and "fusebox answers again" are both satisfied by a fusebox restart.

  ## Sudoers

  One exact-argument grant (infrastructure/roles/fusebox/templates/sudoers.j2):

      fusebox ALL=(root) NOPASSWD: /usr/bin/systemd-run --on-active=#{@delay_s} --unit=#{@unit} systemctl reboot

  No wildcard: the grant can schedule this one reboot and nothing else.
  """

  require Logger

  # B-1705: let the RPC caller (possibly the ops_center VM on THIS host) record
  # the dispatch before its guest is stopped.
  @quiesce_after_ms 5_000
  @quiesce_timeout_ms 30_000

  @doc "The fixed schedule delay in seconds."
  def delay_s, do: @delay_s

  @doc """
  Facts that prove whether a reboot happened: `boot_id`, `kernel_release`,
  `uptime_s`. Read-only, no sudo.
  """
  @spec boot_facts() :: {:ok, map()} | {:error, term()}
  def boot_facts do
    with {:ok, boot_id} <- read("/proc/sys/kernel/random/boot_id"),
         {:ok, kernel} <- read("/proc/sys/kernel/osrelease"),
         {:ok, uptime} <- read("/proc/uptime") do
      {:ok,
       %{
         boot_id: boot_id,
         kernel_release: kernel,
         uptime_s: uptime |> String.split(" ") |> hd() |> parse_float()
       }}
    end
  end

  @doc """
  Schedule the reboot #{@delay_s}s out. Returns `{:ok, %{boot_id, kernel_release,
  delay_s}}` (the pre-reboot facts, for verification) or `{:error, reason}`.
  """
  @spec schedule() :: {:ok, map()} | {:error, term()}
  def schedule do
    with :ok <- not_pending(),
         {:ok, facts} <- boot_facts() do
      case run_cmd([
             "sudo",
             "systemd-run",
             "--on-active=#{@delay_s}",
             "--unit=#{@unit}",
             "systemctl",
             "reboot"
           ]) do
        {_out, 0} ->
          Logger.warning(
            "HostReboot: reboot scheduled in #{@delay_s}s (boot_id #{facts.boot_id})"
          )

          quiesce_guests_later()
          {:ok, Map.put(facts, :delay_s, @delay_s)}

        {out, code} ->
          {:error, {:schedule_failed, code, String.slice(out, 0, 300)}}
      end
    end
  end

  # B-1705: `systemctl reboot` alone hard-kills every guest — systemd stops the
  # fusebox-vm-* units, firecracker ignores SIGTERM, the guest dies at the stop
  # timeout, and no app runs terminate/2 (worker_app's job hand-off, DB pool
  # close). Inside the 60 s window, give each running guest the same orderly
  # quiesce a VM stop gets (release stop -> sync -> poweroff). Background and
  # best-effort: the reboot is already armed and happens regardless.
  defp quiesce_guests_later do
    Task.Supervisor.start_child(Fusebox.TaskSupervisor, fn ->
      Process.sleep(@quiesce_after_ms)

      case Fusebox.VM.list() do
        {:ok, vms} -> quiesce_guests(vms)
        other -> Logger.warning("HostReboot: could not list VMs to quiesce: #{inspect(other)}")
      end
    end)

    :ok
  rescue
    e ->
      Logger.warning("HostReboot: guest quiesce not started: #{Exception.message(e)}")
      :ok
  end

  @doc """
  Quiesce every guest in `vms` (each a map with `:name` and `:ip`) in parallel.
  Returns `[{name, result}]`. `quiesce_fun` is injectable for tests.
  """
  @spec quiesce_guests([map()], (map() -> term())) :: [{String.t(), term()}]
  def quiesce_guests(vms, quiesce_fun \\ &Fusebox.VM.Instance.quiesce_exec/1) do
    targets = Enum.filter(vms, &(is_binary(Map.get(&1, :ip)) and Map.get(&1, :ip) != ""))

    # nolink: one guest's crash must not take the other quiesces down with it.
    results =
      Fusebox.TaskSupervisor
      |> Task.Supervisor.async_stream_nolink(
        targets,
        fn vm -> {vm.name, quiesce_fun.(%{ip: vm.ip})} end,
        max_concurrency: 16,
        timeout: @quiesce_timeout_ms,
        on_timeout: :kill_task
      )
      |> Enum.zip(targets)
      |> Enum.map(fn
        {{:ok, result}, _vm} -> result
        {{:exit, reason}, vm} -> {vm.name, {:error, {:quiesce_timeout, reason}}}
      end)

    ok = Enum.count(results, &match?({_, {:ok, %{exit_code: 0}}}, &1))

    Logger.warning(
      "HostReboot: quiesced #{ok}/#{length(targets)} guest(s) before the reboot " <>
        inspect(for {name, r} <- results, not match?({:ok, %{exit_code: 0}}, r), do: {name, r})
    )

    results
  end

  # A transient unit that exists at all (timer or service, any state) means a
  # reboot was already scheduled on this boot.
  defp not_pending do
    case run_cmd(["systemctl", "list-units", "--all", "--no-legend", "#{@unit}*"]) do
      {out, 0} ->
        if String.contains?(out, @unit), do: {:error, :reboot_already_pending}, else: :ok

      {out, code} ->
        {:error, {:pending_check_failed, code, String.slice(out, 0, 200)}}
    end
  end

  defp read(path) do
    case read_override() do
      nil ->
        case File.read(path) do
          {:ok, s} -> {:ok, String.trim(s)}
          {:error, e} -> {:error, {:read_failed, path, e}}
        end

      fun when is_function(fun, 1) ->
        fun.(path)
    end
  end

  defp parse_float(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  # ------------------------------------------------------------------ seams --

  defp run_cmd([program | args]) do
    case cmd_override() do
      nil -> System.cmd(program, args, stderr_to_stdout: true)
      fun when is_function(fun, 2) -> fun.(program, args)
    end
  end

  defp cmd_override, do: Application.get_env(:fusebox, __MODULE__, [])[:cmd]
  defp read_override, do: Application.get_env(:fusebox, __MODULE__, [])[:read]
end
