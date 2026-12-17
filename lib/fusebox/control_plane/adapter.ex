defmodule Fusebox.ControlPlane.Adapter do
  @moduledoc """
  Behaviour for the side-effecting primitives `Fusebox.ControlPlane`
  composes. Decoupled so tests can inject a fake without touching real
  VMs / images / HAProxy.

  See `Fusebox.ControlPlane.DefaultAdapter` for the production
  implementation that delegates to the existing
  `Fusebox.{VM, Image, Env, HAProxy, Health}` modules.
  """

  @type slug :: String.t()
  @type hash :: String.t()
  @type vm :: %{optional(any()) => any(), name: String.t(), image: String.t() | nil}

  @doc """
  Find the running VM for a project, if any. Returns `{:ok, vm}` with
  at minimum `name` and `image` fields, or `:not_found`.
  """
  @callback find_vm_for_project(slug()) :: {:ok, vm()} | :not_found | {:error, term()}

  @doc "Synchronously stop a VM by name. `:ok` even if already stopped."
  @callback stop_vm(String.t()) :: :ok | {:error, term()}

  @doc """
  Start a new VM with the given name, project slug, and artifact path.
  Returns when the VM is `:running` (not yet app-ready). Health check
  is a separate primitive.
  """
  @callback start_vm(name :: String.t(), slug(), artifact_path :: String.t(), keyword()) ::
              {:ok, vm()} | {:error, term()}

  @doc """
  Inject env into the artifact image so the VM picks up the right
  config on boot. May be a no-op for adapters whose VMs read env from
  outside the image.
  """
  @callback inject_image(slug(), hash(), artifact_path :: String.t(), keyword()) ::
              {:ok, term()} | {:error, term()}

  @doc "Write the project's env file to the host filesystem."
  @callback write_env(slug(), keyword()) :: :ok | {:error, term()}

  @doc "Restart a running VM in place, picking up the new env file."
  @callback restart_vm(name :: String.t(), keyword()) :: :ok | {:error, term()}

  @doc """
  Start the OTP release inside a freshly-booted VM. The VM kernel is
  up but the application has not been started — this callback pushes
  the env file into the VM and runs `bin/<release> daemon`. Must be
  idempotent: a re-call on a running app is allowed to no-op or to
  do a clean restart.
  """
  @callback start_app(name :: String.t(), slug(), keyword()) :: :ok | {:error, term()}

  @doc """
  Run a single health check. Caller wraps with retry/backoff. Return
  `:ok` only on successful 2xx response from the project's health
  endpoint; `{:error, term}` otherwise.
  """
  @callback health_check(name :: String.t(), keyword()) :: :ok | {:error, term()}

  @doc """
  Register the running VM as an HAProxy backend. On failure, must
  return `{:error, :haproxy_reload_failed}` so the caller can roll
  back rather than advance with an unrouted VM.
  """
  @callback register_haproxy(slug(), name :: String.t(), keyword()) :: :ok | {:error, term()}

  @doc """
  True if a VM with exactly this name is running right now, observed
  from kernel reality (not a cache). Names are content-addressed
  (`<slug>-<hash12>`), so a running VM with this name IS this artifact.

  Used by `start_vm_for_version` to honour its documented idempotency
  contract (manifest §3.4.1): a re-dispatch for an already-running VM
  returns `:ok` without rm-rf'ing + re-copying the rootfs (B-115 — the
  2026-06-07 retry-copy thrash). Optional: adapters that don't
  implement it are treated as "unknown → proceed" by the caller.
  """
  @callback vm_running?(name :: String.t()) :: boolean()

  @doc """
  Shut the guest application down ORDERLY, before the VM is destroyed (B-1004).

  Optional. A VM is killed abruptly on every swap, so the guest BEAM never runs
  its shutdown sequence: supervisors do not terminate their children, `terminate/2`
  never runs, and anything holding an external resource never releases it. The
  measured cost was PgBouncer client slots — a killed VM's sockets are never
  FIN'd, so the pooler holds them `ESTABLISHED` forever (host4 reached
  1000/1000 `max_client_conn` over 57 days and 503'd myapp.com). But the
  general defect is larger than one pooler: `terminate/2` is the contract an
  Erlang/Elixir application and its libraries are written against, and killing
  the VM breaks it for every library at once.

  Implementations must be BOUNDED and FAIL-OPEN: the caller proceeds to
  `stop_vm/1` regardless of the outcome, so a hung or unreachable guest can
  never block a reap.
  """
  @callback stop_app(name :: String.t(), slug(), keyword()) :: :ok | {:error, term()}

  @optional_callbacks vm_running?: 1, stop_app: 3
end
