defmodule Fusebox.Systemd.Run do
  @moduledoc """
  Spawn and manage processes as systemd transient service units.

  Firecracker VMs are started via `systemd-run` (transient services) so they
  survive BEAM restarts. The unit name is derived from the VM name:
  `fusebox-vm-{name}.service`.

  We use transient services (not scopes) because `systemd-run --scope` blocks
  until the command exits, while transient services return immediately after
  systemd starts the process.

  All commands use `sudo` — see docs/SYSTEMD_PERMISSIONS.md for the
  required sudoers entries.
  """

  require Logger

  @unit_prefix "fusebox-vm-"
  @unit_suffix ".service"

  # B-2753: the dedicated, non-root identity the VMM runs as when the uid drop
  # is enabled. The `firecracker` system user already exists on every
  # firecracker host (the firecracker Ansible role creates it — it owns the
  # image store — and is in the `kvm` group for /dev/kvm); the same role grants
  # it the `disk` group so clone rootfs + sidecar zvols (root:disk 0660) are
  # group-accessible. Running the VMM as `Group=fusebox` (see
  # `sandbox_properties/2`) puts its created files — the API socket — in the
  # fusebox daemon's own group.
  @vmm_user "firecracker"
  @vmm_group "fusebox"

  # B-100: confine every Firecracker tenant VM to the capped systemd slice the
  # `control_plane_isolation` Ansible role declares. The slice carries a low
  # CPUWeight/IOWeight relative to `control-plane.slice` (fusebox, Patroni,
  # PgBouncer, HAProxy), so a tenant CPU/IO storm — the 2026-06-06 B-094
  # indexing burst that drove a host to load ~24/8 cores — can no longer starve
  # the daemons' scheduling or the Patroni Raft heartbeat (B-098). Falls back
  # cleanly: if the slice unit is absent, systemd creates it implicitly with
  # defaults. The slice is set by the privileged helper's `vm-start` verb
  # (`vm_slice` in its config, default firecracker.slice).

  @doc """
  Start a process as a systemd transient service unit.

  `systemd-run` (without --scope) tells systemd to start the process and
  returns immediately. The process is fully managed by systemd.

  ## Options

    * `:memory` - Memory limit in MiB (sets MemoryMax property)

  """
  @spec start_service(String.t(), String.t(), [String.t()], keyword()) ::
          {:ok, %{unit: String.t(), pid: pos_integer()}} | {:error, term()}
  def start_service(name, binary, args, opts \\ []) do
    unit = unit_name(name)
    memory = Keyword.get(opts, :memory)

    # The unit name, slice and description are fixed by the privileged helper
    # (`vm-start`), which also allowlists every property below and pins the
    # VMM binary; see docs/security.md.
    properties =
      [
        "--property=Type=exec",
        "--property=KillSignal=SIGTERM",
        "--property=TimeoutStopSec=30",
        "--property=Restart=no"
      ]
      |> maybe_add_memory(memory)
      |> maybe_add_sandbox(name, Keyword.get(opts, :rw_paths, []))

    vm_start_args = [name | properties] ++ ["--", binary | args]

    Logger.info("Starting systemd transient service", unit: unit, binary: binary)

    # A prior VM start that failed (or a same-name recreate) leaves the transient
    # unit lingering in `failed` state, and `systemd-run --unit=X` then refuses
    # with "Unit X was already loaded or has a fragment file" — a self-perpetuating
    # start loop (every retry sees the stale unit). Clear it first so a same-name
    # restart is robust + self-healing. Idempotent: a missing unit → no-op.
    _ = System.cmd("sudo", ["systemctl", "reset-failed", unit], stderr_to_stdout: true)

    case Fusebox.Priv.cmd("vm-start", vm_start_args) do
      {output, 0} ->
        Logger.info("Systemd service started", unit: unit, output: String.trim(output))

        # Brief wait for systemd to register the unit and start the process
        Process.sleep(200)

        case main_pid(name) do
          {:ok, pid} ->
            Logger.info("Systemd service running", unit: unit, pid: pid)
            {:ok, %{unit: unit, pid: pid}}

          {:error, _} = error ->
            Logger.error("Service started but failed to get PID", unit: unit)
            error
        end

      {output, exit_code} ->
        Logger.error("Failed to start systemd service",
          unit: unit,
          exit_code: exit_code,
          output: String.trim(output)
        )

        {:error, {:systemd_run_failed, exit_code, String.trim(output)}}
    end
  end

  # B-700: garbage-collect the transient unit after stopping it.
  #
  # Firecracker does not exit on SIGTERM, so `systemctl stop` waits out
  # TimeoutStopSec (30s), SIGKILLs it, and records `Result=timeout` — which
  # leaves the unit loaded in `failed` state even though the VM is gone and
  # ExecMainStatus is 0.
  #
  # `start_service/4` already resets a lingering unit, but only for the SAME
  # name, so that only helps a same-name restart. VM units are named
  # `<slug>-<placement>-<hash12>` and are therefore never reused: a stopped VM's
  # unit lingers forever. Transient units are memory-only, so they accumulate
  # until the host reboots — host6 had 20 of them, the oldest failed since
  # 2026-06-30, one per my_app build/parse deploy since those roles moved off
  # that host.
  #
  # Idempotent and best-effort: a missing unit is a no-op, and a failure here
  # must never turn a successful stop into an error.
  defp reap_unit(unit) do
    _ = System.cmd("sudo", ["systemctl", "reset-failed", unit], stderr_to_stdout: true)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc "Stop a systemd service unit. Sends SIGTERM to the main process."
  @spec stop_service(String.t()) :: :ok | {:error, term()}
  def stop_service(name) do
    unit = unit_name(name)
    Logger.info("Stopping systemd service", unit: unit)

    case System.cmd("sudo", ["systemctl", "stop", unit], stderr_to_stdout: true) do
      {_output, 0} ->
        Logger.info("Systemd service stopped", unit: unit)
        reap_unit(unit)
        :ok

      {output, exit_code} ->
        # Exit code 5 = unit not found (already stopped/cleaned up)
        if exit_code == 5 do
          Logger.debug("Service already stopped/not found", unit: unit)
          :ok
        else
          Logger.error("Failed to stop systemd service",
            unit: unit,
            exit_code: exit_code,
            output: String.trim(output)
          )

          {:error, {:systemctl_failed, exit_code, String.trim(output)}}
        end
    end
  end

  @doc "Check if a service unit is active."
  @spec active?(String.t()) :: boolean()
  def active?(name) do
    unit = unit_name(name)

    case System.cmd("sudo", ["systemctl", "is-active", unit], stderr_to_stdout: true) do
      {"active\n", 0} -> true
      _ -> false
    end
  end

  @doc "Get the main PID of a service unit."
  @spec main_pid(String.t()) :: {:ok, pos_integer()} | {:error, :not_found}
  def main_pid(name) do
    unit = unit_name(name)

    case System.cmd("sudo", ["systemctl", "show", "-p", "MainPID", "--value", unit],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        case Integer.parse(String.trim(output)) do
          {pid, _} when pid > 0 -> {:ok, pid}
          _ -> {:error, :not_found}
        end

      _ ->
        {:error, :not_found}
    end
  end

  @doc """
  List all active fusebox-vm-* service units.

  Returns a list of maps with `:unit`, `:name`, and `:pid` keys.
  """
  @spec list_vm_services() :: [%{unit: String.t(), name: String.t(), pid: pos_integer()}]
  def list_vm_services do
    case System.cmd(
           "sudo",
           [
             "systemctl",
             "list-units",
             "--type=service",
             "--state=active",
             "--plain",
             "--no-legend",
             "#{@unit_prefix}*"
           ],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        output
        |> String.split("\n", trim: true)
        |> Enum.flat_map(&parse_unit_line/1)

      _ ->
        []
    end
  end

  @doc "Derive the service unit name from a VM name."
  @spec unit_name(String.t()) :: String.t()
  def unit_name(vm_name), do: @unit_prefix <> vm_name <> @unit_suffix

  @doc "Extract the VM name from a service unit name."
  @spec vm_name_from_unit(String.t()) :: String.t() | nil
  def vm_name_from_unit(unit) do
    case unit do
      <<@unit_prefix, rest::binary>> ->
        case String.trim_trailing(rest, @unit_suffix) do
          ^rest -> nil
          name -> name
        end

      _ ->
        nil
    end
  end

  # Keep old function names as delegates for callers that haven't been updated
  defdelegate start_scope(name, binary, args, opts \\ []), to: __MODULE__, as: :start_service
  defdelegate stop_scope(name), to: __MODULE__, as: :stop_service
  defdelegate list_vm_scopes(), to: __MODULE__, as: :list_vm_services

  # Private

  defp parse_unit_line(line) do
    # systemctl list-units --plain --no-legend format:
    # "fusebox-vm-myvm.service loaded active running Firecracker VM: myvm"
    case String.split(line, " ", parts: 5, trim: true) do
      [unit | _] ->
        case vm_name_from_unit(unit) do
          nil ->
            []

          name ->
            pid =
              case main_pid(name) do
                {:ok, pid} -> pid
                _ -> 0
              end

            [%{unit: unit, name: name, pid: pid}]
        end

      _ ->
        []
    end
  end

  # B-2716 (ops_center platform-hardening epic B-2709, finding H4).
  defp maybe_add_sandbox(args, name, rw_paths) do
    cond do
      not sandbox_enabled?(name, Fusebox.Config.vm_sandbox()) ->
        # Unsanboxed root VMM: fusebox (non-root) needs to connect to the API
        # socket, so UMask=0000 keeps it world-accessible.
        args ++ ["--property=UMask=0000"]

      rw_paths == [] ->
        Logger.warning("VM sandbox requested but no writable instance dir; starting unsandboxed",
          vm: name
        )

        args ++ ["--property=UMask=0000"]

      true ->
        nonroot = uid_drop_enabled?(name)

        if nonroot do
          Logger.info("Starting VM sandboxed as a non-root VMM (B-2753)", vm: name)
        else
          Logger.info("Starting VM with systemd sandbox (B-2716)", vm: name)
        end

        args ++ sandbox_properties(rw_paths, nonroot)
    end
  end

  @doc """
  Whether the B-2716 systemd sandbox applies to `vm_name` under `mode`
  (`Fusebox.Config.vm_sandbox/0`, from `FUSEBOX_VM_SANDBOX`):

    * `:off` (default): never.
    * `:all`: every VM.
    * `{:prefixes, ["my-app-compute", ...]}`: VMs whose name starts with one
      of the prefixes. This is how the rollout canaries one VM class at a time.
  """
  @spec sandbox_enabled?(String.t(), :off | :all | {:prefixes, [String.t()]}) :: boolean()
  def sandbox_enabled?(_name, :all), do: true

  def sandbox_enabled?(name, {:prefixes, prefixes}),
    do: Enum.any?(prefixes, &String.starts_with?(name, &1))

  def sandbox_enabled?(_name, _off), do: false

  @doc """
  Whether the B-2753 uid drop applies to `vm_name`: the `FUSEBOX_VM_SANDBOX_UID`
  mode (`Fusebox.Config.vm_sandbox_uid/0`) selects it AND the B-2716 sandbox is
  enabled for the same VM — a non-root VMM without the confinement properties
  would just be "some uid with the disk group", not the boundary this closes.
  """
  @spec uid_drop_enabled?(String.t()) :: boolean()
  def uid_drop_enabled?(name) do
    mode = Fusebox.Config.vm_sandbox_uid()
    mode != :off and sandbox_enabled?(name, mode)
  end

  @doc """
  The OS user the VMM runs as for `vm_name` (the dedicated `firecracker` user
  when the B-2753 uid drop is enabled, `nil` when it stays root). Tap devices
  are created owned by this user (`ip tuntap add ... user <user>`) so the VMM
  can TUNSETIFF without CAP_NET_ADMIN — see `Fusebox.VM.Instance.ensure_tap/2`.
  """
  @spec vmm_user_for(String.t()) :: String.t() | nil
  def vmm_user_for(name), do: if(uid_drop_enabled?(name), do: @vmm_user, else: nil)

  @doc """
  systemd `--property` args that confine a firecracker VMM (B-2716).

  Without the jailer, firecracker runs as root with every capability
  (measured on host6 2026-11-14: `CapEff 000001ffffffffff`), so a guest →
  VMM escape is host root. When `nonroot` is false (B-2716 default), this keeps
  uid 0 (dropping it is the B-2753 step) but takes nearly everything else away:

    * capabilities: only `CAP_NET_ADMIN` (TUNSETIFF to attach the pre-created,
      ownerless tap) and `CAP_DAC_OVERRIDE` (rootfs.ext4 is fusebox-owned 0644);
    * the filesystem is read-only except the instance dir (`rw_paths`);
    * devices: only /dev/kvm, /dev/net/tun and zvol block devices (golden
      rootfs + sidecars), plus systemd's default pseudo-devices;
    * no new privileges, no SUID/SGID, no namespaces, no kernel tunables,
      modules, logs or clock, no realtime, only AF_UNIX sockets (the API
      socket);
    * firecracker's own seccomp filter stays on (it is never passed
      `--no-seccomp`).

  When `nonroot` is true (B-2753, `FUSEBOX_VM_SANDBOX_UID`), the VMM runs as
  the dedicated `firecracker` user and the remaining two capabilities go too:

    * the API socket is created `firecracker:fusebox 0660` (UMask=0007 with the
      process group forced to `fusebox`) — the fusebox daemon connects through
      its own group instead of a world-accessible socket, so UMask=0000 is gone;
    * taps are pre-created owned by the `firecracker` user
      (`ip tuntap add ... user firecracker`), so TUNSETIFF needs no
      CAP_NET_ADMIN;
    * clone rootfs + sidecar zvols are root:disk 0660 and the `firecracker`
      user carries the `disk` group (firecracker Ansible role), and file
      rootfs/instance dirs are made group-writable by `Fusebox.VM.Instance`,
      so CAP_DAC_OVERRIDE is not needed either;
    * `CapabilityBoundingSet=` (empty) — the VMM runs with NO capabilities;
    * `/dev/kvm` comes from the user's `kvm` group membership, which systemd
      applies automatically for `User=`.
  """
  @spec sandbox_properties([String.t()], boolean()) :: [String.t()]
  def sandbox_properties(rw_paths, nonroot \\ false)

  def sandbox_properties(rw_paths, false) when is_list(rw_paths) and rw_paths != [] do
    [
      "--property=UMask=0000",
      "--property=CapabilityBoundingSet=CAP_NET_ADMIN CAP_DAC_OVERRIDE"
      | confinement_properties(rw_paths)
    ]
  end

  def sandbox_properties(rw_paths, true) when is_list(rw_paths) and rw_paths != [] do
    [
      "--property=User=#{@vmm_user}",
      # The API socket is created by the VMM inside its instance dir; group
      # `fusebox` + UMask=0007 makes it 0660 firecracker:fusebox — reachable by
      # the fusebox daemon (which connects over it) and NOT world-accessible.
      "--property=Group=#{@vmm_group}",
      "--property=UMask=0007",
      # No capabilities at all. Taps are pre-created owned by the VMM user and
      # every device/file it opens is group-accessible (see doc above).
      "--property=CapabilityBoundingSet="
      | confinement_properties(rw_paths)
    ]
  end

  # The properties shared by both B-2716 confinement modes.
  defp confinement_properties(rw_paths) do
    [
      "--property=NoNewPrivileges=yes",
      "--property=ProtectSystem=strict",
      "--property=ReadWritePaths=#{Enum.join(rw_paths, " ")}",
      "--property=ProtectHome=yes",
      "--property=PrivateTmp=yes",
      "--property=ProtectKernelTunables=yes",
      "--property=ProtectKernelModules=yes",
      "--property=ProtectKernelLogs=yes",
      "--property=ProtectControlGroups=yes",
      "--property=ProtectClock=yes",
      "--property=ProtectHostname=yes",
      "--property=RestrictSUIDSGID=yes",
      "--property=RestrictNamespaces=yes",
      "--property=RestrictRealtime=yes",
      "--property=LockPersonality=yes",
      "--property=RestrictAddressFamilies=AF_UNIX",
      "--property=DevicePolicy=closed",
      "--property=DeviceAllow=/dev/kvm rw",
      "--property=DeviceAllow=/dev/net/tun rw",
      "--property=DeviceAllow=block-zvol rw"
    ]
  end

  defp maybe_add_memory(args, nil), do: args
  defp maybe_add_memory(args, guest_mib), do: args ++ cgroup_memory_properties(guest_mib)

  # Minimum hard headroom (MiB) above guest RAM for the firecracker cgroup.
  @cgroup_headroom_min_mib 256

  @doc """
  systemd `--property` args sizing the firecracker service's memory cgroup for a
  VM with `guest_mib` of guest RAM.

  The cgroup accounts THREE things, not just the guest RAM:

    1. the guest RAM itself (anonymous-backed, **unreclaimable**),
    2. firecracker's own host-side overhead (process heap, the guest's page
       tables, KVM/vhost buffers, the relayed serial console),
    3. reclaimable host **page cache** for the VM's block-device (rootfs +
       sidecar) I/O.

  The old behaviour set `MemoryMax = guest_mib` exactly — zero slack. A busy
  guest sitting at its RAM ceiling (e.g. the ops_center control-plane BEAM,
  which lives near 2 GiB) then pushed the cgroup (guest anon + firecracker
  overhead) past the limit, and since the anon portion is unreclaimable the
  host OOM-killed firecracker (2026-06-22: both ops_center VMs ran pinned at
  `MemoryCurrent ≈ MemoryMax = 2 GiB`; a swap-load spike killed host4's).

  Fix: size the cgroup at `guest + max(256 MiB, 12.5%)` (hard `MemoryMax`) with
  a soft `MemoryHigh` half-way up, so the kernel reclaims page cache / throttles
  before the hard OOM. The guest RAM (`mem_size_mib`) is unchanged — only the
  cgroup ceiling grows.
  """
  @spec cgroup_memory_properties(pos_integer()) :: [String.t()]
  def cgroup_memory_properties(guest_mib) when is_integer(guest_mib) and guest_mib > 0 do
    headroom = max(@cgroup_headroom_min_mib, div(guest_mib, 8))

    [
      "--property=MemoryHigh=#{guest_mib + div(headroom, 2)}M",
      "--property=MemoryMax=#{guest_mib + headroom}M"
    ]
  end
end
