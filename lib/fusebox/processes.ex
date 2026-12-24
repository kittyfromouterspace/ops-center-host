defmodule Fusebox.Processes do
  @moduledoc """
  B-46: declared background processes, supervised inside the VM by `procsup`.

  Core declares a project's processes and calls `apply/4` (through
  `Fusebox.ControlPlane.apply_processes/3`) with the spec for one VM. This
  module validates the spec again (it does not trust core), renders one
  launcher (`<name>.cmd`) and one settings file (`<name>.conf`) per process,
  pushes them and `procsup` into the guest's `/run/ops`, and starts or reloads
  the supervisor. The guest only ever sees single-quoted argv items, integers
  and enum tokens: no declared value reaches a shell unquoted.

  `replicas: one` processes are first removed from every other VM of the same
  project on this host, and their stop is awaited, so a version swap never
  runs them twice.
  """

  require Logger

  @root "/run/ops"
  @procsup_path "/run/ops/procsup"
  @name_re ~r/^[a-z0-9][a-z0-9_-]{0,39}$/
  @user_re ~r/^[a-z_][a-z0-9_-]{0,31}$/
  @signals ~w(TERM INT QUIT HUP USR1 USR2)
  @max_argv 64
  @max_arg_bytes 4096

  @type process :: %{
          name: String.t(),
          argv: [String.t()],
          run_user: String.t() | nil,
          working_dir: String.t(),
          processes: pos_integer(),
          replicas: :all | :one,
          start_seconds: non_neg_integer(),
          stop_seconds: pos_integer(),
          stop_signal: String.t(),
          gen: non_neg_integer()
        }

  @doc "The supervisor script shipped into each VM."
  @spec procsup_script() :: String.t()
  def procsup_script do
    :fusebox |> :code.priv_dir() |> Path.join("procsup/procsup.sh") |> File.read!()
  end

  # --- validation ----------------------------------------------------------------

  @doc """
  Validate a spec `%{hash: String.t(), processes: [map]}`. Returns the
  normalised spec or `{:error, reason}`. Every rule core enforces is enforced
  here again.
  """
  @spec validate(map()) ::
          {:ok, %{hash: String.t(), config_hash: String.t() | nil, processes: [process()]}}
          | {:error, term()}
  def validate(spec) when is_map(spec) do
    hash = get(spec, :hash)
    procs = get(spec, :processes) || []
    config = get(spec, :config_hash)

    with :ok <- check(is_binary(hash) and hash =~ ~r/^[0-9a-f]{8,64}$/, {:bad_hash, hash}),
         :ok <-
           check(
             is_nil(config) or (is_binary(config) and config =~ ~r/^[0-9A-Za-z]{1,64}$/),
             {:bad_config_hash, config}
           ),
         :ok <- check(is_list(procs), :processes_not_a_list),
         {:ok, normalised} <- validate_all(procs),
         :ok <- unique_names(normalised) do
      {:ok,
       %{
         hash: hash,
         config_hash: config,
         processes: Enum.map(normalised, &Map.put(&1, :config_hash, config))
       }}
    end
  end

  def validate(other), do: {:error, {:bad_spec, other}}

  defp validate_all(procs) do
    Enum.reduce_while(procs, {:ok, []}, fn p, {:ok, acc} ->
      case validate_process(p) do
        {:ok, v} -> {:cont, {:ok, acc ++ [v]}}
        err -> {:halt, err}
      end
    end)
  end

  @doc false
  def validate_process(p) when is_map(p) do
    name = get(p, :name)
    argv = get(p, :argv)
    user = get(p, :run_user)
    dir = get(p, :working_dir) || "/opt/app"
    n = get(p, :processes) || 1
    replicas = replicas(get(p, :replicas) || :all)
    start_s = get(p, :start_seconds) || 1
    stop_s = get(p, :stop_seconds) || 30
    sig = to_string(get(p, :stop_signal) || "TERM")
    gen = get(p, :gen) || 0

    with :ok <- check(is_binary(name) and name =~ @name_re, {:bad_name, name}),
         :ok <- valid_argv(argv),
         :ok <- valid_user(user),
         :ok <- valid_dir(dir),
         :ok <- int_in(n, 1, 16, :processes),
         :ok <- check(replicas in [:all, :one], {:bad_replicas, get(p, :replicas)}),
         :ok <- int_in(start_s, 0, 300, :start_seconds),
         :ok <- int_in(stop_s, 1, 3600, :stop_seconds),
         :ok <- check(sig in @signals, {:bad_stop_signal, sig}),
         :ok <- int_in(gen, 0, 1_000_000_000, :gen) do
      {:ok,
       %{
         name: name,
         argv: argv,
         run_user: user,
         working_dir: dir,
         processes: n,
         replicas: replicas,
         start_seconds: start_s,
         stop_seconds: stop_s,
         stop_signal: sig,
         gen: gen
       }}
    end
  end

  def validate_process(other), do: {:error, {:bad_process, other}}

  defp valid_argv(argv) when is_list(argv) and argv != [] and length(argv) <= @max_argv do
    if Enum.all?(
         argv,
         &(is_binary(&1) and &1 != "" and byte_size(&1) <= @max_arg_bytes and String.valid?(&1) and
             not String.contains?(&1, <<0>>))
       ),
       do: :ok,
       else: {:error, :bad_argv}
  end

  defp valid_argv(_), do: {:error, :bad_argv}

  defp valid_user(nil), do: :ok
  defp valid_user("root"), do: {:error, :run_user_root_refused}

  defp valid_user(u) when is_binary(u),
    do: if(u =~ @user_re, do: :ok, else: {:error, {:bad_run_user, u}})

  defp valid_user(u), do: {:error, {:bad_run_user, u}}

  defp valid_dir(d) when is_binary(d) do
    ok? =
      String.starts_with?(d, "/") and byte_size(d) <= 256 and not String.contains?(d, "..") and
        d =~ ~r{^[A-Za-z0-9_./-]+$}

    if ok?, do: :ok, else: {:error, {:bad_working_dir, d}}
  end

  defp valid_dir(d), do: {:error, {:bad_working_dir, d}}

  defp int_in(v, lo, hi, _f) when is_integer(v) and v >= lo and v <= hi, do: :ok
  defp int_in(v, _lo, _hi, f), do: {:error, {:out_of_range, f, v}}

  defp replicas(r) when r in [:all, :one], do: r
  defp replicas("all"), do: :all
  defp replicas("one"), do: :one
  defp replicas(other), do: other

  defp unique_names(procs) do
    names = Enum.map(procs, & &1.name)
    if names == Enum.uniq(names), do: :ok, else: {:error, :duplicate_names}
  end

  defp check(true, _), do: :ok
  defp check(_, reason), do: {:error, reason}

  defp get(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  # --- rendering -----------------------------------------------------------------

  @doc "Single-quote one shell word (`'` becomes `'\\''`)."
  @spec sh_quote(String.t()) :: String.t()
  def sh_quote(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"

  @doc "The launcher for one validated process."
  @spec render_cmd(process()) :: String.t()
  def render_cmd(p) do
    """
    #!/bin/sh
    # #{p.name}: rendered by Fusebox.Processes (B-46). Do not edit.
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    cd #{sh_quote(p.working_dir)} || exit 126
    exec #{Enum.map_join(p.argv, " ", &sh_quote/1)}
    """
  end

  @doc "The settings file for one validated process (integers and tokens only)."
  @spec render_conf(process()) :: String.t()
  def render_conf(p) do
    """
    N=#{p.processes}
    START=#{p.start_seconds}
    STOP=#{p.stop_seconds}
    SIG=#{p.stop_signal}
    GEN=#{p.gen}
    CONFIG=#{Map.get(p, :config_hash) || ""}
    RUNUSER=#{p.run_user || ""}
    """
  end

  @doc """
  The shell command that installs `procs` (already validated) into the guest
  and starts or reloads `procsup`. Files travel base64-encoded, so their
  content never meets the shell.
  """
  @spec install_command([process()], String.t(), String.t()) :: String.t()
  def install_command(procs, hash, root \\ @root) do
    names = Enum.map(procs, & &1.name)
    procsup = root <> "/procsup"

    files =
      [{procsup, procsup_script(), "0755"}] ++
        Enum.flat_map(procs, fn p ->
          [
            {"#{root}/procs.d/#{p.name}.cmd", render_cmd(p), "0755"},
            {"#{root}/procs.d/#{p.name}.conf", render_conf(p), "0644"}
          ]
        end) ++ [{"#{root}/procs.d/.hash", hash <> "\n", "0644"}]

    writes =
      Enum.map_join(files, "", fn {path, content, mode} ->
        "printf '%s' #{sh_quote(Base.encode64(content))} | base64 -d > #{path}.tmp && chmod #{mode} #{path}.tmp && mv #{path}.tmp #{path} || exit 1; "
      end)

    keep = Enum.map_join(names, " ", &sh_quote/1)

    # Remove processes no longer declared (procsup stops their instances).
    "export PROCSUP_ROOT=#{root}; mkdir -p #{root}/procs.d #{root}/procs || exit 1; " <>
      writes <>
      "for f in #{root}/procs.d/*.conf; do [ -f \"$f\" ] || continue; " <>
      "n=$(basename \"$f\" .conf); keep=0; for k in #{keep}; do [ \"$n\" = \"$k\" ] && keep=1; done; " <>
      "[ $keep = 0 ] && rm -f \"$f\" #{root}/procs.d/\"$n\".cmd; done; " <>
      "if [ -f #{root}/procsup.pid ] && kill -0 $(cat #{root}/procsup.pid) 2>/dev/null; then " <>
      "#{procsup} reload; " <>
      "else (command -v setsid >/dev/null 2>&1 && exec setsid #{procsup} run || exec #{procsup} run) " <>
      "</dev/null >/dev/null 2>&1 & fi; exit 0"
  end

  @doc "The guest command `stop_app` runs before the shim's stop."
  @spec stop_all_command() :: String.t()
  def stop_all_command do
    "[ -x #{@procsup_path} ] && #{@procsup_path} stop-all"
  end

  @doc """
  Stop every declared process in `vm_name` gracefully: read the largest
  `stop_seconds` from the guest's settings, then run `procsup stop-all` bounded
  above it (procsup sends each process its `stop_signal`, waits `stop_seconds`,
  then SIGKILLs). Called by `Fusebox.VM.stop_app/2` before the shim's `stop`,
  so workers finish their current job before the app and the VM go away.
  Fail-open: the caller destroys the VM whatever this returns.
  """
  @spec stop_all(String.t(), keyword()) :: :ok | {:error, term()}
  def stop_all(vm_name, opts \\ []) do
    exec = Keyword.get(opts, :exec, &Fusebox.SSH.exec/3)

    read =
      "cat #{@root}/procs.d/*.conf 2>/dev/null | sed -n 's/^STOP=//p' | sort -n | tail -1; exit 0"

    with {:ok, %{exit_code: 0} = r} <- exec.(vm_name, read, timeout: 10_000) do
      out = Map.get(r, :stdout) || Map.get(r, :output) || ""

      case Integer.parse(String.trim(out)) do
        {max_stop, ""} when max_stop > 0 ->
          bound = min(max_stop, 3600) + 10
          cmd = "[ -x #{@procsup_path} ] && timeout #{bound} #{@procsup_path} stop-all; exit 0"

          case exec.(vm_name, cmd, timeout: (bound + 10) * 1000) do
            {:ok, _} -> :ok
            {:error, _} = err -> err
          end

        _ ->
          :ok
      end
    else
      {:ok, other} -> {:error, {:stop_all_read_failed, other}}
      {:error, _} = err -> err
    end
  end

  @doc "The guest command that prints supervisor and instance state."
  @spec state_command() :: String.t()
  def state_command do
    "if [ -f #{@root}/procsup.pid ] && kill -0 $(cat #{@root}/procsup.pid) 2>/dev/null; " <>
      "then echo supervisor=up; else echo supervisor=down; fi; " <>
      "echo hash=$(cat #{@root}/procs.d/.hash 2>/dev/null); " <>
      "for f in #{@root}/procs/*.state; do [ -f \"$f\" ] && { echo '--'; cat \"$f\"; }; done; exit 0"
  end

  @doc """
  Parse `state_command/0` output into
  `%{supervisor: :up | :down, hash: String.t() | nil, instances: [map]}`.
  """
  @spec parse_state(String.t()) :: map()
  def parse_state(out) when is_binary(out) do
    [head | blocks] = String.split(out, "--\n")
    h = kv(head)

    instances =
      blocks
      |> Enum.map(&kv/1)
      |> Enum.filter(&Map.has_key?(&1, "name"))
      |> Enum.map(fn m ->
        %{
          name: m["name"],
          instance: int(m["instance"]),
          running: (m["pid"] || "") != "",
          started_at: int(m["started_at"]),
          restarts: int(m["restarts"]) || 0,
          failed: int(m["failed"]) || 0,
          last_exit: int(m["last_exit"]),
          last_exit_at: int(m["last_exit_at"]),
          flapping: m["flapping"] == "1",
          gen: int(m["gen"]) || 0
        }
      end)

    %{
      supervisor: if(h["supervisor"] == "up", do: :up, else: :down),
      hash: blank_nil(h["hash"]),
      instances: instances
    }
  end

  defp kv(block) do
    block
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(line, "=", parts: 2) do
        [k, v] -> [{k, v}]
        _ -> []
      end
    end)
    |> Map.new()
  end

  defp int(nil), do: nil
  defp int(""), do: nil

  defp int(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp blank_nil(nil), do: nil
  defp blank_nil(""), do: nil
  defp blank_nil(s), do: s

  # --- apply -----------------------------------------------------------------------

  @doc """
  Apply `spec` to `vm_name` (a VM of project `slug` on this host).

  Options (for tests): `:exec` (`fn vm, cmd, opts -> {:ok, %{exit_code: 0}} end`,
  default `Fusebox.SSH.exec/3`), `:siblings` (`fn slug, vm -> [vm_name] end`),
  `:sleep` and `:wait_budget_ms`.
  """
  @spec apply(String.t(), String.t(), map(), keyword()) :: :ok | {:error, term()}
  def apply(slug, vm_name, spec, opts \\ []) do
    exec = Keyword.get(opts, :exec, &Fusebox.SSH.exec/3)
    siblings_fun = Keyword.get(opts, :siblings, &siblings/2)

    with {:ok, %{hash: hash, processes: procs}} <- validate(spec),
         :ok <-
           check(
             Fusebox.HeartbeatPump.slug_from_vm_name(vm_name) == slug,
             {:vm_not_of_project, vm_name, slug}
           ),
         :ok <- stop_one_on_siblings(slug, vm_name, procs, exec, siblings_fun, opts) do
      case exec.(vm_name, install_command(procs, hash), timeout: 30_000) do
        {:ok, %{exit_code: 0}} ->
          :ok

        {:ok, %{exit_code: code} = r} ->
          {:error, {:install_failed, code, Map.get(r, :stderr, "")}}

        {:error, _} = err ->
          err
      end
    end
  end

  # `replicas: one` processes must not run in another VM of the project on this
  # host (a version swap has two). Remove them there and wait for their stop
  # before the target VM may start them.
  defp stop_one_on_siblings(slug, vm_name, procs, exec, siblings_fun, opts) do
    ones = Enum.filter(procs, &(&1.replicas == :one))

    if ones == [] do
      :ok
    else
      names = Enum.map(ones, & &1.name)
      max_stop = ones |> Enum.map(& &1.stop_seconds) |> Enum.max()
      budget = Keyword.get(opts, :wait_budget_ms, (max_stop + 15) * 1000)

      slug
      |> siblings_fun.(vm_name)
      |> Enum.reduce_while(:ok, fn sib, :ok ->
        case stop_on_sibling(sib, names, exec, budget, opts) do
          :ok -> {:cont, :ok}
          err -> {:halt, err}
        end
      end)
    end
  end

  defp stop_on_sibling(sib, names, exec, budget, opts) do
    rm =
      Enum.map_join(names, "", fn n ->
        "rm -f #{@root}/procs.d/#{n}.conf #{@root}/procs.d/#{n}.cmd; "
      end) <> "[ -x #{@procsup_path} ] && #{@procsup_path} reload; exit 0"

    case exec.(sib, rm, timeout: 15_000) do
      {:ok, %{exit_code: 0}} -> wait_stopped(sib, names, exec, budget, opts)
      # A sibling we cannot reach may still run the process: refuse to start it twice.
      other -> {:error, {:sibling_unreachable, sib, other}}
    end
  end

  defp wait_stopped(sib, names, exec, budget, opts) do
    sleep = Keyword.get(opts, :sleep, &Process.sleep/1)
    deadline = System.monotonic_time(:millisecond) + budget
    do_wait(sib, names, exec, deadline, sleep)
  end

  defp do_wait(sib, names, exec, deadline, sleep) do
    case read_state(sib, exec: exec) do
      {:ok, %{instances: inst}} ->
        if Enum.any?(inst, &(&1.name in names)) do
          if System.monotonic_time(:millisecond) >= deadline do
            {:error, {:sibling_still_running, sib, names}}
          else
            sleep.(1000)
            do_wait(sib, names, exec, deadline, sleep)
          end
        else
          :ok
        end

      err ->
        {:error, {:sibling_unreachable, sib, err}}
    end
  end

  @doc "Read supervisor and instance state from a VM."
  @spec read_state(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def read_state(vm_name, opts \\ []) do
    exec = Keyword.get(opts, :exec, &Fusebox.SSH.exec/3)

    case exec.(vm_name, state_command(), timeout: 10_000) do
      {:ok, %{exit_code: 0} = r} ->
        {:ok, parse_state(Map.get(r, :stdout) || Map.get(r, :output) || "")}

      {:ok, other} ->
        {:error, {:state_read_failed, other}}

      {:error, _} = err ->
        err
    end
  end

  @doc false
  def siblings(slug, vm_name) do
    node()
    |> Fusebox.VMRegistry.list_on_node()
    |> Enum.flat_map(fn vm ->
      name = to_string(vm[:name] || Map.get(vm, :name) || "")

      if name != vm_name and name != "" and Fusebox.HeartbeatPump.slug_from_vm_name(name) == slug,
        do: [name],
        else: []
    end)
  rescue
    e ->
      Logger.warning("Processes: sibling lookup failed", slug: slug, error: Exception.message(e))
      # Unknown siblings: the caller cannot prove nothing else runs `one` processes.
      reraise e, __STACKTRACE__
  end
end
