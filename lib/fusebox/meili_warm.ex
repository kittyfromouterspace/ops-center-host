defmodule Fusebox.MeiliWarm do
  @moduledoc """
  B-1958: carry the Meilisearch page cache across a clone-adopt.

  Every activation (`Fusebox.Zfs.adopt_meili/2`) clones a fresh snapshot. A
  clone is new inodes, so the page cache starts empty and the first searches
  fault the index in from disk one page at a time, at queue depth 1. Measured on
  the B-1939 trial: p99 44-53 s right after adopt on a 1 ms volume against
  ~0.5 s warm; 4.5 s on host5's NVMe.

  The work is done by the root helper `/usr/local/sbin/meili-warm` (installed by
  the ops_center `fusebox` Ansible role; Meili's files are root 0600):

    * `capture/1`: `meili-warm map`, run just BEFORE the outgoing Meili stops,
      records which pages of each `data.mdb` are resident.
    * `start/1`: `meili-warm warm` in a transient `meili-prewarm` unit, started
      just after the new clone is mounted, reads the same ranges of the new
      files with a small thread pool. Async, so the adopt RPC returns at once.
    * `status/1`: is the prewarm unit still running, plus the helper's last
      status JSON. The ops_center activation controller keeps the host out of
      the search pool while it runs (`MeiliReplication`, ready gate).

  Everything here is **fail-open**: no helper, a failed map or a failed start
  logs and returns, and the activation proceeds exactly as before. Warming is
  an optimisation, never a reason to keep a host out of serving.

  `opts[:cmd_fun]` / `opts[:helper?]` / `opts[:status_path]` are test seams.
  """

  require Logger

  @helper "/usr/local/sbin/meili-warm"
  @unit "meili-prewarm"
  @status_path "/var/lib/meili-warm/status.json"

  # Must match the sudoers grant (ops_center roles/fusebox/templates/sudoers.j2)
  # byte for byte: sudo matches the whole argv.
  @start_argv [
    "systemd-run",
    "--unit=#{@unit}",
    "--collect",
    "--property=Nice=10",
    "--property=IOSchedulingClass=best-effort",
    "--property=IOSchedulingPriority=7",
    "--property=RuntimeMaxSec=1800",
    @helper,
    "warm"
  ]

  @doc "The exact `sudo` argv `start/1` runs (asserted against the sudoers grant in tests)."
  @spec start_argv() :: [String.t()]
  def start_argv, do: @start_argv

  @doc "Is the helper installed on this host?"
  @spec available?(keyword()) :: boolean()
  def available?(opts \\ []),
    do: Keyword.get_lazy(opts, :helper?, fn -> File.exists?(@helper) end)

  @doc """
  Record the outgoing clone's resident pages. Call while Meili still runs.
  Returns `:ok` or `{:skip, reason}`; never an error the caller must handle.
  """
  @spec capture(keyword()) :: :ok | {:skip, term()}
  def capture(opts \\ []) do
    if available?(opts) do
      case cmd(opts, ["sudo", "-n", @helper, "map"]) do
        {out, 0} ->
          Logger.info("meili_warm.capture", result: String.trim(out))
          :ok

        {out, code} ->
          Logger.warning("meili_warm.capture failed — adopt proceeds unwarmed",
            exit: code,
            output: String.trim(out)
          )

          {:skip, {:map_failed, code}}
      end
    else
      {:skip, :helper_absent}
    end
  end

  @doc """
  Start warming the incoming clone in the background. Call after the new clone
  is mounted. Returns `:ok` or `{:skip, reason}`.
  """
  @spec start(keyword()) :: :ok | {:skip, term()}
  def start(opts \\ []) do
    if available?(opts) do
      case cmd(opts, ["sudo", "-n" | @start_argv]) do
        {_out, 0} ->
          Logger.info("meili_warm.start", unit: @unit)
          :ok

        {out, code} ->
          Logger.warning("meili_warm.start failed — adopt proceeds unwarmed",
            exit: code,
            output: String.trim(out)
          )

          {:skip, {:start_failed, code}}
      end
    else
      {:skip, :helper_absent}
    end
  end

  @doc """
  The prewarm's state for the activation controller:

    * `state` — `:running` while the `meili-prewarm` unit is active; otherwise
      the helper's last recorded outcome (`:done` / `:failed`), or `:absent` if
      it has never run (or the helper is not installed).
    * `status` — the helper's status JSON, decoded (`%{}` if unreadable).

  Read-only and cheap (one `systemctl is-active`, one small file read).
  """
  @spec status(keyword()) :: %{state: :running | :done | :failed | :absent, status: map()}
  def status(opts \\ []) do
    status = read_status(opts)

    state =
      cond do
        not available?(opts) -> :absent
        unit_active?(opts) -> :running
        status["state"] == "done" -> :done
        status["state"] == "failed" -> :failed
        # A status file left mid-run by a killed unit reads as "running" though
        # nothing is: report it as failed rather than blocking on it.
        status["state"] == "running" -> :failed
        true -> :absent
      end

    %{state: state, status: status}
  end

  defp unit_active?(opts) do
    case cmd(opts, ["systemctl", "is-active", @unit]) do
      {out, _} -> String.trim(out) in ["active", "activating"]
    end
  end

  defp read_status(opts) do
    path = Keyword.get(opts, :status_path, @status_path)

    with {:ok, body} <- File.read(path),
         {:ok, %{} = decoded} <- Jason.decode(body) do
      decoded
    else
      _ -> %{}
    end
  end

  defp cmd(opts, [exe | args]) do
    fun = Keyword.get(opts, :cmd_fun, &System.cmd/3)
    fun.(exe, args, stderr_to_stdout: true)
  rescue
    e -> {Exception.message(e), 127}
  end
end
