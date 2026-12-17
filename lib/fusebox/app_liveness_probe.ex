defmodule Fusebox.AppLivenessProbe do
  @moduledoc """
  Host-side attestation that the app inside each local VM is answering — over a
  path that touches no HAProxy, no DNS, and no `/etc/hosts` (B-982).

  ## Why this exists

  `recreate_app_dead` in OpsCenter judges one field: `ReplicaState.app_last_heartbeat_at`.
  That field is written **only** by the guest's own in-VM `HeartbeatSender`, which
  posts to `HEARTBEAT_ENDPOINT` = `https://<ops-center-domain>/...`. Every guest
  image pins that hostname (`Fusebox.Net.ops_center_domain/0`) to its own host's
  fc-bridge gateway (`Fusebox.Image` /etc/hosts entry, B-078), so
  it resolves to **this host's HAProxy `be_ops_center`** — one backend, no
  fallback, shared by every VM on the host.

  Break that backend and every application on the host goes silent at the same
  instant, and OpsCenter reads the silence as "every app here is dead". It has
  done so three times (2026-06-25, 2026-06-29, 2026-08-07); on 2026-08-07 it
  stopped all six healthy projects on host5 within twenty seconds, and each
  recreate re-armed the condition because the new VM reported through the same
  dead edge.

  Note what is NOT the problem. `Fusebox.HeartbeatPump` already bypasses that
  backend (B-142: it posts direct to each local ops_center VM's fc-bridge IP,
  with the vhost only as a last resort). That bypass works, and it is precisely
  *why* the false verdict is constructible: OpsCenter's `cond` reaches the
  `recreate_app_dead` branch only when the **pump** heartbeat is fresh and
  `health: :ok`. The pump was heard throughout. The guest was not.

  ## What this does

  Every `@default_interval_ms` we ask each local VM's app, directly on the
  fc-bridge, whether it is serving — the same question the guest heartbeat
  answers, asked over a channel that cannot be taken down by the edge the guest
  reports through. The result is cached in an ETS table and attached to the
  pump's per-VM heartbeat, which already rides the B-142 bypass.

  ## What this is NOT

  **Not a second source of truth for "the app is alive."** The guest heartbeat
  remains the sole positive authority: nothing here can make a replica
  `:converged`, advance `app_last_heartbeat_at`, or satisfy B-284. OpsCenter
  admits this reading in exactly one direction — it may **refute** a `:dead`
  verdict, never assert one. Absent, stale, or negative readings leave the
  existing behaviour byte-identical, so a host's liveness is never *less*
  reportable than it was before this module existed.

  ## Deliberately its own process

  The probe does not run on the pump's tick. A hung HTTP probe stalling the
  liveness pump would be the same class of coupling this module exists to
  remove — and `Fusebox.HostFactsPump` already carries that doctrine ("keep
  additive work off the liveness path; the 2026-06-08/09 control-plane blackouts
  all traced to the heartbeat path"). Readers touch ETS, never this GenServer,
  so a wedged prober degrades to "no reading" rather than to a blocked pump.

  ## Configuration

      config :fusebox, Fusebox.AppLivenessProbe,
        enabled: true,
        interval_ms: 30_000,
        timeout_ms: 2_000,
        freshness_ms: 90_000,
        port: 4000,
        path: "/health"
  """

  use GenServer

  require Logger

  @table :fusebox_app_liveness

  @default_interval_ms 30_000
  # Short on purpose: we are asking a question on a local bridge. An app that
  # needs longer than this to answer /health is not evidence of liveness we
  # should be vetoing a recreate on.
  @default_timeout_ms 2_000
  # A reading older than this is not evidence about NOW. Past it the pump stops
  # sending the field at all, so OpsCenter's copy ages out and the veto lapses
  # on its own — a wedged or dead prober can never pin a stale "it's fine".
  @default_freshness_ms 90_000
  @default_port 4000
  @default_path "/health"
  @max_concurrency 8

  # Same exclusions as the pump: `pool-` VMs are warm spares with no app, and
  # `fusebox-` VMs are pre-bare-metal leftovers.
  @skip_patterns [~r/^pool-/, ~r/^fusebox-/]

  @type status :: :ok | :http_error | :unreachable | :no_ip

  ## Client

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  The latest reading for a VM, or `nil` when there is none or it is too old to
  be evidence about now.

  Reads ETS directly — never blocks on the GenServer, and returns `nil` rather
  than raising when the table does not exist (prober disabled, or a test that
  never started it).
  """
  @spec reading(String.t()) :: %{status: status(), age_ms: non_neg_integer()} | nil
  def reading(vm_name) when is_binary(vm_name) do
    case :ets.lookup(@table, vm_name) do
      [{^vm_name, status, at_ms}] ->
        age = System.monotonic_time(:millisecond) - at_ms
        if age <= freshness_ms(), do: %{status: status, age_ms: age}, else: nil

      _ ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  def reading(_), do: nil

  @doc """
  Probe every local VM now and return the readings. Exposed for `fusebox-ctl`
  and tests; the periodic tick calls the same code.
  """
  @spec probe_now() :: %{String.t() => status()}
  def probe_now do
    targets()
    |> probe_targets()
    |> Map.new()
  end

  ## Server

  @impl true
  def init(opts) do
    if enabled?() do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
      schedule_tick(Keyword.get(opts, :interval_ms, interval_ms()))
      {:ok, %{interval: Keyword.get(opts, :interval_ms, interval_ms())}}
    else
      Logger.debug("AppLivenessProbe: disabled")
      :ignore
    end
  end

  @impl true
  def handle_info(:tick, %{interval: interval} = state) do
    tick_safe()
    schedule_tick(interval)
    {:noreply, state}
  end

  defp schedule_tick(ms), do: Process.send_after(self(), :tick, ms)

  defp tick_safe do
    now = System.monotonic_time(:millisecond)

    targets()
    |> probe_targets()
    |> Enum.each(fn {name, status} -> :ets.insert(@table, {name, status, now}) end)

    prune(now)
  rescue
    e -> Logger.warning("AppLivenessProbe tick crashed: #{inspect(e)}")
  catch
    kind, reason -> Logger.warning("AppLivenessProbe tick threw: #{kind} #{inspect(reason)}")
  end

  # Drop readings for VMs that no longer exist, so a reaped VM's last "ok" can
  # never be handed to a heartbeat for its replacement.
  defp prune(now) do
    cutoff = now - freshness_ms() * 2

    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
  end

  ## Probing

  @doc false
  # `{vm_name, ip, port}` for every local VM that could plausibly serve an app.
  # `Fusebox.KernelTruth.scan/0` is the authoritative running set and already
  # carries `ip` (from the instance's recovery.json), so this needs no registry
  # read and cannot report a phantom (manifest §1.4, the 2026-05-03 lesson).
  @spec targets() :: [{String.t(), String.t() | nil, pos_integer()}]
  def targets do
    Fusebox.KernelTruth.scan()
    |> Enum.reject(fn %{name: name} -> Enum.any?(@skip_patterns, &Regex.match?(&1, name)) end)
    |> Enum.map(fn %{name: name} = vm -> {name, Map.get(vm, :ip), port_for(name)} end)
  rescue
    e ->
      Logger.warning("AppLivenessProbe.targets crashed: #{inspect(e)}")
      []
  end

  # The app's HTTP port from THIS VM's per-placement env file — the same file
  # the pump reads for CONFIG_HASH and PLACEMENT_NAME (B-409). Every project on
  # the fleet is PORT=4000 today; reading it means a project that isn't does not
  # silently probe the wrong socket and report a live app as unreachable.
  defp port_for(vm_name) do
    with {slug, placement} <- Fusebox.HeartbeatPump.slug_and_placement_from_vm_name(vm_name),
         path = Fusebox.HeartbeatPump.env_file_path(slug, placement),
         {:ok, contents} <- File.read(path),
         port when is_binary(port) <- parse_port(contents),
         {n, ""} <- Integer.parse(port) do
      n
    else
      _ -> default_port()
    end
  end

  # B-1484: decode through the env-file codec rather than reading the raw bytes.
  # Post-B-1456 the line is `PORT='4000'`, which `Integer.parse/1` rejects — the
  # probe then silently fell back to the default port for every project.
  defp parse_port(contents), do: Fusebox.Env.value_from(contents, "PORT")

  @doc false
  # Public for tests. B-1550: until 2026-10-01 a killed probe came back as
  # `{nil, :unreachable}` and was then filtered out, so a VM whose probe ran
  # past the task timeout got NO reading at all — and a VM with nothing
  # listening on its port always did, because Req retried the refused
  # connection with backoff (~7s) past the 4s task timeout. Every worker
  # placement (my_app ingest/compute/build, build_agent) went unreported
  # for weeks, and OpsCenter kept showing a frozen `no_ip` from an older build.
  # `zip_input_on_exit` keeps the name, and `retry: false` makes a refused port
  # answer `:unreachable` immediately.
  def probe_targets([]), do: []

  def probe_targets(targets) do
    timeout = timeout_ms()

    targets
    |> Task.async_stream(&probe_one(&1, timeout),
      max_concurrency: @max_concurrency,
      # One slow VM must not delay the readings for its neighbours, and must
      # never leave the prober blocked past its own tick.
      timeout: timeout * 2,
      on_timeout: :kill_task,
      zip_input_on_exit: true,
      ordered: false
    )
    |> Enum.map(fn
      {:ok, result} -> result
      # A killed probe is not knowledge either way — report it as unreachable,
      # which (see the moduledoc) vetoes nothing and changes no behaviour.
      {:exit, {{name, _ip, _port}, _reason}} -> {name, :unreachable}
    end)
  end

  defp probe_one({name, nil, _port}, _timeout), do: {name, :no_ip}
  defp probe_one({name, "", _port}, _timeout), do: {name, :no_ip}

  defp probe_one({name, ip, port}, timeout) do
    url = "http://#{ip}:#{port}#{probe_path()}"

    case Fusebox.Health.http_check(url, timeout: timeout, retry: false) do
      # The app answered and is serving. This is the ONLY reading OpsCenter
      # treats as evidence; everything below leaves its behaviour unchanged.
      {:ok, %{status: status}} when status in 200..399 -> {name, :ok}
      # It answered, but not healthily. It is reachable — but a 5xx /health is
      # not something to hold a recreate on, so this is deliberately not :ok.
      {:ok, %{}} -> {name, :http_error}
      {:error, _reason} -> {name, :unreachable}
    end
  rescue
    _ -> {name, :unreachable}
  catch
    _, _ -> {name, :unreachable}
  end

  ## Config

  defp cfg, do: Application.get_env(:fusebox, __MODULE__, [])
  defp enabled?, do: Keyword.get(cfg(), :enabled, true)
  defp interval_ms, do: Keyword.get(cfg(), :interval_ms, @default_interval_ms)
  defp timeout_ms, do: Keyword.get(cfg(), :timeout_ms, @default_timeout_ms)
  defp freshness_ms, do: Keyword.get(cfg(), :freshness_ms, @default_freshness_ms)
  defp default_port, do: Keyword.get(cfg(), :port, @default_port)
  defp probe_path, do: Keyword.get(cfg(), :path, @default_path)
end
