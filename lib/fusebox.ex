defmodule Fusebox do
  @moduledoc """
  Fusebox - BEAM-native host daemon for Firecracker VM orchestration.

  Replaces fc-hostd (Python HTTP daemon) and firecracker-ctl (bash script)
  with a single Elixir OTP application that runs on bare metal, joins the
  distributed Erlang cluster, and exposes a typed API to OpsCenter and
  Build Agent via standard BEAM distribution.

  ## Key Modules

  - `Fusebox.VM` - VM lifecycle (start, stop, list, status, logs)
  - `Fusebox.SSH` - Execute commands in VMs via Erlang :ssh
  - `Fusebox.Image` - Image injection and prebaking
  - `Fusebox.FS` - Path-validated filesystem operations
  - `Fusebox.Env` - Environment file management
  - `Fusebox.Health` - HTTP health checks
  - `Fusebox.FileTransfer` - Cross-node file operations
  - `Fusebox.Scheduler` - Cluster-wide VM placement
  - `Fusebox.Pool` - Pre-booted VM pool
  - `Fusebox.Client` - Caller-side RPC abstraction
  - `Fusebox.Systemd` - systemctl operations
  - `Fusebox.Cleanup` - Housekeeping
  - `Fusebox.LockManager` - Named operation locks
  - `Fusebox.Deploy` - Post-deploy orchestration (inject + pool refresh)
  - `Fusebox.CallbackClient` - Push deploy status/logs back to OpsCenter
  """

  @version "0.1.0"

  @doc "Return the current Fusebox version."
  @spec version() :: String.t()
  def version, do: @version

  # Delegations for commonly used operations

  defdelegate start_vm(name, opts \\ []), to: Fusebox.VM, as: :start
  defdelegate start_vm_with_env(name, opts \\ [], env), to: Fusebox.VM, as: :start_with_env
  defdelegate stop_vm(name, opts \\ []), to: Fusebox.VM, as: :stop
  defdelegate list_vms(), to: Fusebox.VM, as: :list
  defdelegate vm_status(name), to: Fusebox.VM, as: :status
  defdelegate vm_ip(name), to: Fusebox.VM, as: :ip
  defdelegate vm_logs(name, lines \\ 100), to: Fusebox.VM, as: :logs
  defdelegate subscribe_vm(name), to: Fusebox.VM, as: :subscribe
  defdelegate unsubscribe_vm(name), to: Fusebox.VM, as: :unsubscribe

  defdelegate stream_vm_logs(name, opts \\ []), to: Fusebox.VM, as: :stream_logs
  defdelegate stop_vm_streaming(name), to: Fusebox.VM, as: :stop_streaming

  defdelegate claim_and_configure_pool_vm(image_type, timeout \\ 15_000, opts \\ []),
    to: Fusebox.Pool,
    as: :claim_and_configure

  defdelegate deploy(project, opts), to: Fusebox.Deploy, as: :run
  defdelegate deploy_cluster(project, opts), to: Fusebox.Deploy, as: :run_cluster
end
