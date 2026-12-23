defmodule Fusebox.SSH do
  @moduledoc """
  Execute commands inside VMs via Erlang's built-in :ssh and :ssh_connection modules.

  No shelling out to the ssh binary. Uses native Erlang SSH client
  for secure, typed command execution.
  """

  require Logger

  @default_timeout 120_000
  @connect_timeout 10_000

  @doc """
  Execute a command inside a running VM via SSH.

  Connects to the VM by its IP address (looked up from VM.Instance),
  executes the command, and returns stdout, stderr, and exit code.

  ## Options

    * `:timeout` - Command execution timeout in ms (default: 120_000)
    * `:user` - SSH user (default: "root")

  """
  @spec exec(String.t(), String.t(), keyword()) ::
          {:ok, %{stdout: String.t(), stderr: String.t(), exit_code: integer()}}
          | {:error, term()}
  def exec(vm_name, command, opts \\ []) do
    start_time = System.monotonic_time(:microsecond)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    user = Keyword.get(opts, :user, "root")

    with {:ok, ip} <- Fusebox.VM.ip(vm_name) do
      result =
        ssh_exec(ip, command, user: user, timeout: timeout, key_user_dir: key_user_dir(vm_name))

      duration = System.monotonic_time(:microsecond) - start_time

      exit_code =
        case result do
          {:ok, %{exit_code: code}} -> code
          _ -> -1
        end

      :telemetry.execute([:fusebox, :ssh, :exec], %{duration: duration}, %{
        vm: vm_name,
        command: command,
        exit_code: exit_code
      })

      result
    end
  end

  @doc """
  Execute a command with streaming output sent to the caller process.

  The caller receives messages directly via `send/2` over BEAM distribution:
    - `{:fusebox_output, ref, :stdout, line}` — each line of stdout
    - `{:fusebox_output, ref, :stderr, line}` — each line of stderr
    - `{:fusebox_output, ref, :complete, %{exit_code: integer()}}` — command finished

  ## Options

    * `:ref` - Caller-provided ref or auto-generated (default: make_ref())
    * `:timeout` - Command execution timeout in ms (default: 120_000)
    * `:caller` - PID to receive messages (default: self(), captured from RPC context)
    * `:user` - SSH user (default: "root")

  """
  @spec exec_streaming(String.t(), String.t(), keyword()) ::
          {:ok, %{ref: reference()}} | {:error, term()}
  def exec_streaming(vm_name, command, opts \\ []) do
    ref = Keyword.get(opts, :ref, make_ref())
    caller = Keyword.get(opts, :caller, self())
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    user = Keyword.get(opts, :user, "root")

    :telemetry.execute([:fusebox, :ssh, :exec_streaming], %{}, %{
      vm: vm_name,
      command: command,
      ref: ref
    })

    with {:ok, ip} <- Fusebox.VM.ip(vm_name) do
      Task.Supervisor.start_child(Fusebox.TaskSupervisor, fn ->
        start_time = System.monotonic_time(:microsecond)

        result =
          ssh_exec_streaming(ip, command, caller, ref,
            user: user,
            timeout: timeout,
            key_user_dir: key_user_dir(vm_name)
          )

        duration = System.monotonic_time(:microsecond) - start_time
        exit_code = if match?({:ok, _}, result), do: elem(result, 1), else: -1

        :telemetry.execute([:fusebox, :ssh, :exec_streaming], %{duration: duration}, %{
          vm: vm_name,
          command: command,
          exit_code: exit_code,
          ref: ref
        })
      end)

      {:ok, %{ref: ref}}
    end
  end

  @doc """
  Copy a local file into a running VM via SSH/SFTP.

  Connects to the VM by name (IP looked up from VM.Instance),
  opens an SFTP channel, and writes the file.
  """
  @spec scp_to(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def scp_to(vm_name, local_path, remote_path, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    user = Keyword.get(opts, :user, "root")

    with {:ok, ip} <- Fusebox.VM.ip(vm_name),
         {:ok, data} <- File.read(local_path) do
      ip_charlist = String.to_charlist(ip)
      user_charlist = String.to_charlist(user)

      ssh_opts =
        [
          {:user, user_charlist},
          {:user_interaction, false},
          {:connect_timeout, connect_timeout(timeout)}
        ] ++
          host_key_opts(key_user_dir(vm_name)) ++
          ssh_key_opts(key_user_dir: key_user_dir(vm_name))

      case :ssh.connect(ip_charlist, 22, ssh_opts) do
        {:ok, conn} ->
          try do
            case :ssh_sftp.start_channel(conn, timeout: timeout) do
              {:ok, channel} ->
                try do
                  # Ensure remote directory exists (best-effort, /tmp always exists)
                  remote_dir = Path.dirname(remote_path)

                  unless remote_dir in ["/", "."] do
                    :ssh_sftp.make_dir(channel, String.to_charlist(remote_dir))
                  end

                  case :ssh_sftp.write_file(channel, String.to_charlist(remote_path), data) do
                    :ok ->
                      Logger.info(
                        "SCP to #{vm_name}: #{local_path} -> #{remote_path} (#{byte_size(data)} bytes)"
                      )

                      :ok

                    {:error, reason} ->
                      {:error, {:sftp_write_failed, reason}}
                  end
                after
                  :ssh_sftp.stop_channel(channel)
                end

              {:error, reason} ->
                {:error, {:sftp_channel_failed, reason}}
            end
          after
            :ssh.close(conn)
          end

        {:error, reason} ->
          Logger.error("SSH connection failed for SCP", ip: ip, reason: inspect(reason))
          {:error, {:ssh_connect_failed, reason}}
      end
    end
  end

  # B-2848 test hook (public, undocumented): the per-VM key call site lives
  # HERE, and the B-2848 loopback regression test pins it via this function —
  # see test/fusebox/vm/per_vm_ssh_key_test.exs. The 2026-11-17 live failure:
  # a bare ssh_key_opts() dropped the caller's key_user_dir, so every
  # fusebox-ctl ssh fell back to the retired fleet exec_key.
  @doc false
  @spec ssh_exec(String.t(), String.t(), keyword()) ::
          {:ok, %{stdout: String.t(), stderr: String.t(), exit_code: integer()}}
          | {:error, term()}
  def ssh_exec(ip, command, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    user = Keyword.get(opts, :user, "root")
    port = Keyword.get(opts, :port, 22)
    ip_charlist = String.to_charlist(ip)
    user_charlist = String.to_charlist(user)

    ssh_opts =
      [
        {:user, user_charlist},
        {:user_interaction, false},
        {:connect_timeout, connect_timeout(timeout)}
      ] ++
        host_key_opts(Keyword.get(opts, :key_user_dir)) ++
        ssh_key_opts(key_user_dir: Keyword.get(opts, :key_user_dir))

    case :ssh.connect(ip_charlist, port, ssh_opts) do
      {:ok, conn} ->
        try do
          exec_on_connection(conn, command, timeout)
        after
          :ssh.close(conn)
        end

      {:error, reason} ->
        Logger.error("SSH connection failed", ip: ip, reason: inspect(reason))
        {:error, {:ssh_connect_failed, reason}}
    end
  end

  defp exec_on_connection(conn, command, timeout) do
    case :ssh_connection.session_channel(conn, timeout) do
      {:ok, channel} ->
        case :ssh_connection.exec(conn, channel, String.to_charlist(command), timeout) do
          :success -> collect_output(conn, channel, timeout)
          _ -> {:error, {:ssh_failed, :could_not_log_in}}
        end

      {:error, reason} ->
        {:error, {:channel_failed, reason}}
    end
  end

  defp ssh_exec_streaming(ip, command, caller, ref, opts) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    user = Keyword.get(opts, :user, "root")
    ip_charlist = String.to_charlist(ip)
    user_charlist = String.to_charlist(user)

    ssh_opts =
      [
        {:user, user_charlist},
        {:user_interaction, false},
        {:connect_timeout, connect_timeout(timeout)}
      ] ++
        host_key_opts(Keyword.get(opts, :key_user_dir)) ++
        ssh_key_opts(key_user_dir: Keyword.get(opts, :key_user_dir))

    case :ssh.connect(ip_charlist, 22, ssh_opts) do
      {:ok, conn} ->
        try do
          case :ssh_connection.session_channel(conn, timeout) do
            {:ok, channel} ->
              case :ssh_connection.exec(conn, channel, String.to_charlist(command), timeout) do
                :success -> stream_output(conn, channel, timeout, caller, ref, nil)
                _ -> {:error, {:ssh_failed, :could_not_log_in}}
              end

            {:error, reason} ->
              send(caller, {:fusebox_output, ref, :complete, %{exit_code: -1, error: reason}})
              {:error, {:channel_failed, reason}}
          end
        after
          :ssh.close(conn)
        end

      {:error, reason} ->
        send(caller, {:fusebox_output, ref, :complete, %{exit_code: -1, error: reason}})
        {:error, {:ssh_connect_failed, reason}}
    end
  end

  defp stream_output(conn, channel, timeout, caller, ref, exit_code) do
    receive do
      {:ssh_cm, ^conn, {:data, ^channel, 0, data}} ->
        for line <- String.split(data, "\n", trim: true) do
          send(caller, {:fusebox_output, ref, :stdout, line})
        end

        stream_output(conn, channel, timeout, caller, ref, exit_code)

      {:ssh_cm, ^conn, {:data, ^channel, 1, data}} ->
        for line <- String.split(data, "\n", trim: true) do
          send(caller, {:fusebox_output, ref, :stderr, line})
        end

        stream_output(conn, channel, timeout, caller, ref, exit_code)

      {:ssh_cm, ^conn, {:exit_status, ^channel, code}} ->
        stream_output(conn, channel, timeout, caller, ref, code)

      {:ssh_cm, ^conn, {:eof, ^channel}} ->
        stream_output(conn, channel, timeout, caller, ref, exit_code)

      {:ssh_cm, ^conn, {:closed, ^channel}} ->
        code = exit_code || 0
        send(caller, {:fusebox_output, ref, :complete, %{exit_code: code}})
        {:ok, code}
    after
      timeout ->
        :ssh_connection.close(conn, channel)
        send(caller, {:fusebox_output, ref, :complete, %{exit_code: -1, error: :timeout}})
        {:error, :timeout}
    end
  end

  defp collect_output(conn, channel, timeout) do
    collect_output(conn, channel, timeout, "", "", nil)
  end

  defp collect_output(conn, channel, timeout, stdout, stderr, exit_code) do
    receive do
      {:ssh_cm, ^conn, {:data, ^channel, 0, data}} ->
        collect_output(conn, channel, timeout, stdout <> data, stderr, exit_code)

      {:ssh_cm, ^conn, {:data, ^channel, 1, data}} ->
        collect_output(conn, channel, timeout, stdout, stderr <> data, exit_code)

      {:ssh_cm, ^conn, {:exit_status, ^channel, code}} ->
        collect_output(conn, channel, timeout, stdout, stderr, code)

      {:ssh_cm, ^conn, {:eof, ^channel}} ->
        collect_output(conn, channel, timeout, stdout, stderr, exit_code)

      {:ssh_cm, ^conn, {:closed, ^channel}} ->
        {:ok,
         %{
           stdout: stdout,
           stderr: stderr,
           exit_code: exit_code || 0
         }}
    after
      timeout ->
        :ssh_connection.close(conn, channel)
        {:error, :timeout}
    end
  end

  # B-2848: the per-VM key dir (instances/<vm>/ssh — the key pair generated at
  # that VM's start, injected into its rootfs) wins when present; VMs started
  # before the per-VM change (or adopted without one) fall back to the legacy
  # chain: the fleet exec_key dirs. Resolution is by VM NAME at call time, so
  # both exec and the operator's fusebox-ctl ssh inherit it.
  @doc """
  B-2848: the per-VM SSH key dir for `vm_name` — instances/<vm>/ssh when the
  per-VM key exists (generated at that VM's start), nil otherwise (legacy
  fallback to the fleet exec_key dirs).
  """
  def key_user_dir(vm_name) do
    dir = Path.join([Fusebox.Config.instance_dir(), vm_name, "ssh"])

    if File.exists?(Path.join(dir, "id_ed25519")), do: dir
  end

  @pin_file "known_host_fingerprint"

  @doc false
  # Host-key policy. With a per-VM ssh dir (regenerated on every VM start):
  # trust on first use for the VM's lifetime — the first fingerprint is pinned
  # in that dir and a different key afterwards is refused, so a guest that
  # takes over another VM's IP cannot impersonate it. Without one (legacy
  # fleet-key path, bare-metal targets) host keys are not verified; see
  # docs/security.md.
  def host_key_opts(nil), do: [{:silently_accept_hosts, true}]

  def host_key_opts(dir) when is_binary(dir) do
    [{:silently_accept_hosts, {:sha256, fn peer, fp -> host_key_accept?(dir, peer, fp) end}}]
  end

  @doc false
  def host_key_accept?(dir, peer, fingerprint) do
    pin = Path.join(dir, @pin_file)
    fp = to_string(fingerprint)

    case File.read(pin) do
      {:ok, ^fp} ->
        true

      {:ok, _other} ->
        Logger.error("SSH host key mismatch — refusing connection",
          peer: to_string(peer),
          pin: pin
        )

        false

      {:error, :enoent} ->
        Fusebox.SecureFile.write(pin, fp) == :ok

      {:error, _} ->
        false
    end
  end

  # B-5178: OTP's ssh applies connect_timeout to the TCP connect AND the
  # handshake. A fixed 10 s made a caller asking for 1 s wait 10 s on a peer
  # that never answers; never wait longer than the caller's own timeout.
  defp connect_timeout(timeout), do: min(@connect_timeout, timeout)

  defp ssh_key_opts(opts) do
    key_dir =
      Keyword.get(opts, :key_user_dir) ||
        Application.get_env(:fusebox, :ssh_key_dir) ||
        priv_ssh_dir() ||
        "/root/.ssh"

    [{:user_dir, String.to_charlist(key_dir)}]
  end

  defp priv_ssh_dir do
    dir = Path.join(:code.priv_dir(:fusebox), "ssh")
    if File.dir?(dir), do: dir
  end
end
