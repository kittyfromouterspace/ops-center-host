defmodule Fusebox.CronCommand do
  @moduledoc """
  B-44: run one declared cron command (a kind B cron) in a VM of a project
  on this host.

  The control plane schedules; this module only executes, and does not trust
  the caller:

  - **The spec is validated here.** `argv` is a list of 1 to 32 strings,
    each 1 to 1024 bytes, with no control characters and no single quote;
    `timeout_s` is 1 to 3600. Anything else is refused before anything runs.
  - **No shell interpolation.** Every argument is single-quoted, so `$`,
    backticks, `;` and the like reach the program verbatim. (The single quote
    itself is refused: the `su` fallback of `run_as` cannot carry it.)
  - **The app's own run user.** The command runs as `APP_RUN_USER` from the
    VM's `/etc/app.env`, exactly like the daemon (`su-exec`, falling back to
    busybox `su`), and as root only when the app itself runs as root. The
    control plane cannot pick a user.
  - **Only the named project's VM.** The VM is found by the project's name
    prefix and the address the control plane chose; anything else is refused.
  - **Bounded.** `timeout -s KILL <timeout_s>` in the guest; the SSH call
    waits 15 s longer, so the bound that fires is the guest's.
  - **Output is discarded** in the guest. It is never returned, stored or
    logged: an app may print personal data. Apps log through their logger.

  ## Result

  - `{:ok, %{exit_code:, timed_out:, interrupted:, duration_ms:}}`: the
    command ran. `timed_out` when it was killed by the timeout (exit 137, or
    124 from GNU `timeout`). `interrupted` when `drain/2` stopped it because
    its VM was being stopped.
  - `{:error, {:not_started, reason}}`: nothing ran (invalid spec, no such
    VM, SSH connect, session or exec request failed). The caller may try
    another replica.
  - `{:error, {:lost, reason}}`: the command was started and its result was
    lost. It may have run; the caller must not run it again.

  ## Stopping a VM with a command running

  Every running command is registered under its VM name. `drain/2`, called
  by `Fusebox.VM.stop_app/2` and `Fusebox.VM.stop/2` before they stop
  anything, sends SIGTERM to each running command's process group (its pid
  file under `/run/opscenter-cron/`) and waits up to the grace period
  (`config :fusebox, :cron_drain_grace_ms`, default 30 s) for it to end.
  The run then reports `interrupted: true`, which the control plane records
  as final and never runs again on another VM.
  """

  require Logger

  @registry Fusebox.CronCommandRegistry
  @pid_dir "/run/opscenter-cron"
  @max_args 32
  @max_arg_bytes 1024
  @max_timeout_s 3600
  @ssh_slack_s 15
  @default_grace_ms 30_000
  # Exit codes of a command killed by `timeout -s KILL`: 137 (128 + 9) from
  # busybox, 124 from GNU coreutils.
  @timeout_exits [124, 137]
  # SSH errors raised before the exec request was accepted: nothing ran.
  @not_started_ssh [:ssh_connect_failed, :channel_failed, :ssh_failed]

  @type spec :: %{argv: [String.t()], timeout_s: pos_integer()}

  @doc "The registry child for `Fusebox.Application`."
  def child_spec(_opts), do: Registry.child_spec(keys: :duplicate, name: @registry)

  @doc "Pure: a normalised spec, or `{:error, {:invalid_spec, why}}`."
  @spec validate(map()) :: {:ok, spec()} | {:error, {:invalid_spec, String.t()}}
  def validate(spec) when is_map(spec) do
    argv = Map.get(spec, :argv, Map.get(spec, "argv"))
    timeout = Map.get(spec, :timeout_s, Map.get(spec, "timeout_s"))

    cond do
      not is_list(argv) ->
        invalid("argv must be a list of strings, not a shell string")

      argv == [] or length(argv) > @max_args ->
        invalid("argv must have 1 to #{@max_args} items")

      not Enum.all?(argv, &valid_arg?/1) ->
        invalid(
          "every argv item must be 1 to #{@max_arg_bytes} bytes of UTF-8 without control characters or single quotes"
        )

      not (is_integer(timeout) and timeout >= 1 and timeout <= @max_timeout_s) ->
        invalid("timeout_s must be an integer from 1 to #{@max_timeout_s}")

      true ->
        {:ok, %{argv: argv, timeout_s: timeout}}
    end
  end

  def validate(_), do: invalid("the spec must be a map")

  defp invalid(why), do: {:error, {:invalid_spec, why}}

  defp valid_arg?(a) when is_binary(a) do
    byte_size(a) in 1..@max_arg_bytes and String.valid?(a) and
      not String.contains?(a, "'") and not Regex.match?(~r/[\x00-\x1f\x7f]/u, a)
  end

  defp valid_arg?(_), do: false

  @doc """
  Pure: the guest command line for a validated argv. Public for tests.

  `run_as` mirrors the launch shim's (`Fusebox.VM.nonroot_launch_shim/0`)
  user switch, without its chowns: those belong to app start, not to a job
  that may run every minute.
  """
  @spec command_line([String.t()], pos_integer(), String.t()) :: String.t()
  def command_line(argv, timeout_s, token) do
    pidfile = "#{@pid_dir}/#{token}.pid"
    args = Enum.map_join(argv, " ", &quote_arg/1)

    "mkdir -p #{@pid_dir} && chmod 1777 #{@pid_dir}; " <>
      "cd /opt/app || exit 125; " <>
      "APP_RUN_USER=$(. /etc/app.env 2>/dev/null; printf '%s' \"$APP_RUN_USER\"); " <>
      "run_as() { " <>
      "if [ -z \"$APP_RUN_USER\" ]; then \"$@\"; return $?; fi; " <>
      "if command -v su-exec >/dev/null 2>&1; then su-exec \"$APP_RUN_USER\" \"$@\"; return $?; fi; " <>
      "_q=''; for _a in \"$@\"; do _q=\"$_q '$_a'\"; done; " <>
      "su -s /bin/sh \"$APP_RUN_USER\" -c \"$_q\"; }; " <>
      "set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a; " <>
      "run_as setsid sh -c 'echo $$ > \"$0\"; exec \"$@\"' '#{pidfile}' " <>
      "timeout -s KILL #{timeout_s} #{args} >/dev/null 2>&1; " <>
      "rc=$?; rm -f '#{pidfile}'; exit $rc"
  end

  defp quote_arg(a), do: "'" <> a <> "'"

  @doc """
  Run a declared command in `slug`'s VM at `vm_ip`. See the moduledoc for
  the result. Options (tests): `:list_vms`, `:exec`, `:token`.
  """
  @spec run(String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, {:not_started | :lost, term()}}
  def run(slug, vm_ip, spec, opts \\ []) do
    list_vms = Keyword.get(opts, :list_vms, &Fusebox.VM.list/0)
    exec = Keyword.get(opts, :exec, &Fusebox.VM.exec/3)

    with {:ok, %{argv: argv, timeout_s: t}} <- not_started(validate(spec)),
         {:ok, vm} <- not_started(find_vm(slug, vm_ip, list_vms)) do
      token =
        Keyword.get_lazy(opts, :token, fn ->
          Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
        end)

      {:ok, _} = Registry.register(@registry, vm, token)
      started = System.monotonic_time(:millisecond)

      try do
        result = exec.(vm, command_line(argv, t, token), timeout: (t + @ssh_slack_s) * 1000)
        interrupted = interrupted?(token)
        duration = System.monotonic_time(:millisecond) - started

        Logger.info("cron command finished",
          vm: vm,
          result: summary(result),
          interrupted: interrupted
        )

        classify(result, interrupted, duration)
      after
        Registry.unregister_match(@registry, vm, token)
      end
    end
  end

  defp not_started({:error, reason}), do: {:error, {:not_started, reason}}
  defp not_started(ok), do: ok

  defp find_vm(slug, vm_ip, list_vms) do
    prefix = String.replace(slug, "_", "-") <> "-"

    with {:ok, vms} <- list_vms.(),
         %{name: name} <-
           Enum.find(
             vms,
             &(&1.ip == vm_ip and is_binary(&1.name) and String.starts_with?(&1.name, prefix))
           ) do
      {:ok, name}
    else
      _ -> {:error, :vm_not_found}
    end
  end

  defp interrupted?(token) do
    receive do
      {:cron_interrupted, ^token} -> true
    after
      0 -> false
    end
  end

  defp classify({:ok, %{exit_code: code}}, interrupted, duration) do
    {:ok,
     %{
       exit_code: code,
       timed_out: not interrupted and code in @timeout_exits,
       interrupted: interrupted,
       duration_ms: duration
     }}
  end

  defp classify({:error, _}, true, duration),
    do: {:ok, %{exit_code: nil, timed_out: false, interrupted: true, duration_ms: duration}}

  defp classify({:error, {kind, _} = reason}, false, _) when kind in @not_started_ssh,
    do: {:error, {:not_started, reason}}

  defp classify({:error, reason}, false, _), do: {:error, {:lost, reason}}

  # Never the output: exit code or error only.
  defp summary({:ok, %{exit_code: code}}), do: "exit #{code}"
  defp summary({:error, reason}), do: "error #{inspect(reason)}"

  @doc """
  Stop the cron commands running in `vm_name`, before the VM is stopped:
  SIGTERM to each command's process group, then wait up to the grace period
  for them to end. Returns `:ok` either way; never raises, so it can't block
  a VM stop. Options (tests): `:exec`, `:grace_ms`.
  """
  @spec drain(String.t(), keyword()) :: :ok
  def drain(vm_name, opts \\ []) do
    case Registry.lookup(@registry, vm_name) do
      [] ->
        :ok

      entries ->
        exec = Keyword.get(opts, :exec, &Fusebox.VM.exec/3)

        grace =
          Keyword.get(
            opts,
            :grace_ms,
            Application.get_env(:fusebox, :cron_drain_grace_ms, @default_grace_ms)
          )

        for {pid, token} <- entries, do: send(pid, {:cron_interrupted, token})

        Logger.warning("stopping #{length(entries)} running cron command(s) before the VM stops",
          vm: vm_name
        )

        term =
          "for f in #{@pid_dir}/*.pid; do [ -f \"$f\" ] && kill -TERM -\"$(cat \"$f\")\" 2>/dev/null; done; exit 0"

        try do
          exec.(vm_name, term, timeout: 10_000)
        rescue
          e -> Logger.warning("cron drain: TERM failed: #{Exception.message(e)}", vm: vm_name)
        catch
          kind, reason ->
            Logger.warning("cron drain: TERM failed: #{inspect({kind, reason})}", vm: vm_name)
        end

        wait_gone(vm_name, System.monotonic_time(:millisecond) + grace)
    end
  end

  defp wait_gone(vm_name, deadline) do
    cond do
      Registry.lookup(@registry, vm_name) == [] ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        Logger.warning(
          "cron drain: command still running after the grace period; stopping the VM",
          vm: vm_name
        )

        :ok

      true ->
        Process.sleep(100)
        wait_gone(vm_name, deadline)
    end
  end
end
