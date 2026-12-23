defmodule Fusebox.HAProxy do
  @moduledoc """
  HAProxy configuration management via file provider + reload.

  Writes per-service config snippets to `/etc/haproxy/services.d/`,
  assembles them with the static base config into `/etc/haproxy/haproxy.cfg`,
  validates the result, and gracefully reloads HAProxy.

  Replaces `Fusebox.Traefik` — same public API, different backend.
  """

  require Logger

  @services_dir "/etc/haproxy/services.d"
  @base_config "/etc/haproxy/haproxy-base.cfg"
  @assembled_config "/etc/haproxy/haproxy.cfg"
  @pending_config "/etc/haproxy/haproxy.cfg.pending"
  @certs_dir "/etc/haproxy/certs"

  @doc """
  Register a service by writing an HAProxy config snippet and reloading.

  Accepts the same service_def map as `Fusebox.Traefik.register_service/1`:

    * `id` — Unique service identifier (e.g. `"ops_center-host1"`)
    * `name` — Service name, used as backend name in HAProxy
    * `servers` — List of backend URLs, or use `address` + `port` for single backend
    * `domains` — List of domain names for Host-based routing
    * `tls` — Whether the frontend uses TLS (informational; TLS is on the frontend)
    * `health_check` — Optional map with `path`, `interval`, and `timeout`

  ## Examples

      Fusebox.HAProxy.register_service(%{
        id: "ops_center-host1",
        name: "ops_center",
        servers: ["http://172.20.1.12:4000", "http://172.20.2.12:4000"],
        domains: ["ops-center.example.com"],
        tls: true,
        health_check: %{path: "/health", interval: "5s", timeout: "3s"}
      })

  """
  @spec register_service(map()) :: :ok | {:error, term()}
  def register_service(service_def) do
    id = service_def[:id] || service_def["id"]
    name = service_def[:name] || service_def["name"]

    case validate_service_def(id, name, service_def) do
      :ok -> do_register(service_def, id, name)
      {:error, _} = err -> err
    end
  end

  @doc false
  # Every value below lands in a file path or a rendered HAProxy config line
  # (a newline in a domain or health path would inject directives).
  def validate_service_def(id, name, service_def) do
    domains = service_def[:domains] || service_def["domains"] || []
    health_check = service_def[:health_check] || service_def["health_check"]

    health_path =
      if is_map(health_check), do: health_check[:path] || health_check["path"], else: nil

    Fusebox.Validate.all(
      [{:vm_name, id}, {:slug, name}] ++
        Enum.map(List.wrap(domains), &{:route_domain, &1}) ++
        if(health_path, do: [{:http_path, health_path}], else: [])
    )
  end

  defp do_register(service_def, id, name) do
    if static_edge_tenant?(name) do
      # B-621: under the static edge, fusebox owns each tenant `be_<slug>` as an
      # Ansible-declared `server-template` slot pool filled over the runtime socket
      # (B-603). The DEPLOY pipeline still calls register_service on every VM swap
      # (deploy_orchestrator / default_adapter build a `service_def` with concrete
      # `server` URLs). Writing a file snippet for a static tenant is CATASTROPHIC:
      # it reverts that `be_<slug>` from the slot pool to a file backend AND the
      # ensuing assemble_and_reload empties EVERY OTHER tenant's slots (a restart /
      # reload can't restore socket-set template addrs) → a multi-tenant 503 (the
      # 2026-07-15 B-605 failure). So for a static-edge tenant, DON'T touch files or
      # reload — drive membership over the socket via TenantBackendAuthor (which
      # slot-syncs from kernel truth, make-before-break). Idempotent + immediate, so
      # a swap's new VM is picked up without waiting for the 30s author tick. The
      # file model (static edge off) and non-tenant backends (ops_center, etc.) fall
      # through to the normal file+reload path unchanged.
      Logger.debug(
        "HAProxy register_service: static-edge tenant #{name} — socket slot-fill, no file/reload"
      )

      :telemetry.execute([:fusebox, :haproxy, :register_static_slot], %{count: 1}, %{
        service_name: name
      })

      Fusebox.TenantBackendAuthor.maybe_author(name)
    else
      register_service_file(service_def, id, name)
    end
  end

  @doc false
  # A tenant backend that the static edge owns over the socket — skip the file
  # snippet path for it. False in the file model and for non-tenant backends
  # (ops_center, build_agent). Public for tests.
  @spec static_edge_tenant?(term()) :: boolean()
  def static_edge_tenant?(name) when is_binary(name),
    do: static_edge?() and name in Fusebox.TenantBackendAuthor.authored_backends()

  def static_edge_tenant?(_), do: false

  defp register_service_file(service_def, id, name) do
    start_time = System.monotonic_time(:microsecond)

    servers = resolve_servers(service_def)
    domains = service_def[:domains] || service_def["domains"] || []
    health_check = service_def[:health_check] || service_def["health_check"]

    path = snippet_path(id)

    # B-229/B-324 (Part D): NEVER overwrite a backend that currently has servers
    # with an empty one. A momentary "no live replicas" (all observed_ip absent
    # during a swap, a heartbeat gap, a transient DB read) would otherwise render
    # `backend be_<slug>` with zero `server` lines → HAProxy returns 503 for the
    # whole host with no slot to redispatch to. That is exactly the 73s both-edge
    # outage class (2026-06-22). Keep the last-good snippet instead; a real
    # decommission goes through deregister_service/1, not an empty register.
    if servers == [] and current_snippet_has_servers?(path) do
      Logger.warning(
        "HAProxy register_service refused empty server set — keeping last-good backend",
        service_id: id,
        service_name: name
      )

      :telemetry.execute(
        [:fusebox, :haproxy, :register_empty_refused],
        %{count: 1},
        %{service_id: id, service_name: name}
      )

      :ok
    else
      do_register_service(id, name, servers, domains, health_check, path, start_time)
    end
  end

  defp do_register_service(id, name, servers, domains, health_check, path, start_time) do
    snippet = build_service_config(name, servers, domains, health_check)
    backend_name = "be_#{name}"

    # Codify one snippet per backend: prune any OTHER services.d file that
    # declares the same `backend be_<name>` — e.g. a legacy no-suffix
    # `<slug>.cfg` left from before the per-server `<slug>-<server>.cfg`
    # scheme. Two files defining the same backend make `haproxy -c` reject
    # the assembled config, which silently froze haproxy.cfg and 503'd
    # swaps (2026-06-03). Pruning at the source keeps services.d
    # self-consistent (the assembler de-dup is the backstop). If anything
    # was pruned we must re-assemble even when this snippet is unchanged.
    pruned? = prune_other_backend_files(name, path)

    # Content-diff: skip the file write + HAProxy reload if the snippet
    # is byte-identical to what's already on disk. Without this guard,
    # OpsCenter's HAProxyDeriver — which is PubSub-driven and fires on
    # every heartbeat — caused HAProxy to reload ~3-5 times per second
    # on 2026-05-03, dropping in-flight connections each cycle and
    # making the public domain serve 503s. Reads from the actual file
    # (kernel truth, manifest §1.4) — not from any in-memory cache.
    #
    # B-979: the file is NOT the freshness reference any more. This guard was
    # written when the only writer was a file+reload, so "file matches" implied
    # "HAProxy is serving it". The no-reload Runtime API path broke that: it
    # persists the snippet to disk whether or not the socket op landed, so the
    # file can claim a convergence the RUNNING process does not have — and this
    # guard, whose only reference was that file, then short-circuits every retry
    # in silence. That is the 10 minutes of nothing in host5's journal between
    # 10:03:43 and 10:13:48 on 2026-08-07: the self-heal disabled itself at the
    # exact moment it was needed, because the one state it could not see was the
    # one that had diverged. So: same snippet AND the running HAProxy agrees →
    # no-op (the steady state, one socket read, still no reload). Same snippet
    # but the process disagrees → repair over the socket, still no reload.
    case current_snippet(path) do
      {:ok, ^snippet} when not pruned? ->
        unchanged_snippet(id, name, backend_name, snippet, path, start_time)

      _other ->
        Logger.info("Registering HAProxy service",
          service_id: id,
          service_name: name
        )

        # Hybrid approach: if the backend already exists and only servers
        # changed (domains are the same), use the Runtime API to sync
        # servers without a reload. If domains changed or the backend is
        # new, fall through to file write + reload.
        if can_use_runtime_api?(backend_name, current_snippet(path), snippet) and not pruned? do
          case sync_servers_via_runtime(backend_name, servers, health_check) do
            :ok ->
              # Runtime API succeeded — write the snippet to disk for
              # persistence across HAProxy restarts, but skip the reload.
              duration = System.monotonic_time(:microsecond) - start_time

              :telemetry.execute(
                [:fusebox, :haproxy, :register_runtime],
                %{duration: duration},
                %{service_id: id, service_name: name}
              )

              # Persist to disk (best-effort, no reload)
              Fusebox.FS.write_file(path, snippet)

              Logger.info("HAProxy service registered via Runtime API",
                service_id: id,
                service_name: name,
                duration_ms: div(duration, 1_000)
              )

              verify_took(id, name, backend_name, snippet)

            {:error, {:deferred, held}} ->
              # B-979: the never-drop-last-UP guard held these ops back — the
              # runtime is NOT at the desired set. Do NOT persist the snippet:
              # an on-disk file that describes a state HAProxy is not in makes
              # the content-diff guard above suppress every future retry, which
              # is precisely how a 30s self-heal turned into a 17-minute
              # blackout. Leave the file describing the world HAProxy is
              # actually in, so the next tick still sees a diff and tries again.
              # Falling back to a reload here would be worse than useless: a
              # reload resets every server to checking-DOWN, which is the exact
              # zero-UP outcome the deferral exists to prevent.
              Logger.warning(
                "HAProxy service NOT registered — runtime sync deferred by never-drop-last-UP; " <>
                  "snippet deliberately NOT persisted so the next tick retries (B-979)",
                service_id: id,
                service_name: name,
                held: inspect(held)
              )

              did_not_take(id, name, backend_name, %{deferred: held})

            {:error, reason} ->
              # Runtime API failed — fall back to file + reload
              Logger.warning(
                "HAProxy Runtime API failed, falling back to reload",
                service_id: id,
                reason: inspect(reason)
              )

              with :ok <- Fusebox.FS.write_file(path, snippet),
                   :ok <- assemble_and_reload() do
                duration = System.monotonic_time(:microsecond) - start_time

                :telemetry.execute(
                  [:fusebox, :haproxy, :register],
                  %{duration: duration},
                  %{service_id: id, service_name: name}
                )

                Logger.info("HAProxy service registered (fallback reload)",
                  service_id: id,
                  path: path,
                  duration_ms: div(duration, 1_000)
                )

                verify_took(id, name, backend_name, snippet)
              end
          end
        else
          with :ok <- Fusebox.FS.write_file(path, snippet),
               :ok <- assemble_and_reload() do
            duration = System.monotonic_time(:microsecond) - start_time

            :telemetry.execute(
              [:fusebox, :haproxy, :register],
              %{duration: duration},
              %{service_id: id, service_name: name}
            )

            Logger.info("HAProxy service registered",
              service_id: id,
              path: path,
              duration_ms: div(duration, 1_000)
            )

            verify_took(id, name, backend_name, snippet)
          end
        end
    end
  end

  # B-979: the on-disk snippet already says what we want. Whether that means
  # "converged" depends on the RUNNING HAProxy, which is the one thing the old
  # content-diff never consulted.
  defp unchanged_snippet(id, name, backend_name, snippet, path, start_time) do
    case runtime_drift(backend_name, snippet) do
      {:drift, drift} ->
        Logger.error(
          "HAProxy #{backend_name}: on-disk snippet is UNCHANGED but the running HAProxy " <>
            "disagrees — #{describe_drift(drift)}. The file is not the live source of truth; " <>
            "repairing over the runtime socket (no reload) (B-979).",
          service_id: id,
          service_name: name,
          path: path
        )

        emit_drift(backend_name, name, :noop_guard, drift)

        # Address-only drift is exactly what `set server addr` fixes, with no
        # reload and no health reset for the untouched slots. A MEMBERSHIP drift
        # (a label present on one side only) is not repaired here on purpose:
        # the only file-side repair is a forced reload, which resets every
        # server to checking-DOWN, and doing that on a 30s tick that may never
        # converge is the 2026-05-03 reload storm with extra steps. Surface it
        # and let the control plane hold the swap (manifest §1.6).
        if address_only_drift?(drift) do
          case repair_via_runtime(backend_name, snippet) do
            :ok -> verify_took(id, name, backend_name, snippet)
            {:error, reason} -> did_not_take(id, name, backend_name, %{repair_failed: reason})
          end
        else
          did_not_take(id, name, backend_name, %{membership_drift: drift})
        end

      _converged_or_unverifiable ->
        # Identical content, and HAProxy agrees (or cannot be asked).
        # No file write, no reload — the 2026-05-03 guard, intact.
        duration = System.monotonic_time(:microsecond) - start_time

        :telemetry.execute(
          [:fusebox, :haproxy, :register_noop],
          %{duration: duration},
          %{service_id: id, service_name: name}
        )

        Logger.debug("HAProxy service unchanged — skipping reload",
          service_id: id,
          path: path
        )

        :ok
    end
  end

  # ── B-979: verify a register against the RUNNING HAProxy ────────────────────
  #
  # Manifest §2.12: a converge whose return is `:ok` but which did NOT take never
  # silently reports success. B-886 built that for `be_ops_center` — but it
  # compared the intended member list against the FILE, and the file is written
  # by the same call whose effect is in question. On 2026-08-07 that verifier
  # passed (file == intent) while the running HAProxy carried two dead addresses,
  # and `haproxy_converge` handed `:ok` back over RPC to OpsCenter's swap gate,
  # which reaped the last serving VM behind host5's edge.
  #
  # The only reference that can settle the question is `show servers state`. It is
  # one Unix-socket read, it is what `HAProxyRuntime.list_servers/1` already does,
  # and it is the same thing an operator is told to read when diagnosing a backend
  # (the config file on host4 that day was a day stale while its runtime was
  # current).
  #
  # Deliberately NOT an error: an unreadable socket or a backend the runtime does
  # not know yet (a first deploy, before any reload) returns `:unverifiable` and
  # the caller's `:ok` stands. "I could not look" must not masquerade as "it
  # failed" any more than it may masquerade as "it worked" — but it IS logged and
  # emitted, so a host that has stopped being able to check itself is visible.
  @verify_attempts 3
  @verify_backoff_ms 400

  @typedoc false
  @type drift_entry :: %{label: String.t(), expected: String.t(), observed: String.t() | :absent}

  defp verify_took(id, name, backend_name, snippet) do
    case runtime_drift(backend_name, snippet, @verify_attempts) do
      {:drift, drift} ->
        Logger.error(
          "HAProxy #{backend_name}: register returned OK but the running HAProxy did NOT take it " <>
            "— #{describe_drift(drift)}. Reporting failure rather than certifying an edge that is " <>
            "not serving what was asked for (B-979).",
          service_id: id,
          service_name: name
        )

        emit_drift(backend_name, name, :post_write_verify, drift)
        {:error, {:did_not_take, %{backend: backend_name, drift: drift}}}

      :unverifiable ->
        Logger.warning(
          "HAProxy #{backend_name}: could not read `show servers state` to verify the register — " <>
            "reporting the write's own result unchanged, but this host cannot currently check " <>
            "its own edge (B-979).",
          service_id: id,
          service_name: name
        )

        :telemetry.execute(
          [:fusebox, :haproxy, :verify_unavailable],
          %{count: 1},
          %{backend: backend_name, service_name: name}
        )

        :ok

      :converged ->
        :ok
    end
  end

  # Push the runtime back onto what the (already-correct) on-disk snippet says.
  # Drives from the snippet rather than re-running `sync_servers_via_runtime`'s
  # derivation: the snippet is that derivation's OUTPUT, already dedup'd by label
  # against a health probe on this tick. Re-deriving would probe a second time and
  # could legitimately pick a different member than the file names — repairing the
  # runtime into disagreement with the file we just declared correct.
  defp repair_via_runtime(backend_name, snippet) do
    desired =
      snippet
      |> snippet_endpoints()
      |> Enum.map(fn {label, host, port} -> %{name: label, address: host, port: port} end)

    Fusebox.HAProxyRuntime.sync_servers(backend_name, desired)
  end

  defp did_not_take(id, name, backend_name, detail) do
    emit_drift(backend_name, name, :not_applied, detail)

    Logger.error(
      "HAProxy #{backend_name}: NOT converged — #{inspect(detail)} (service_id=#{id}, B-979)"
    )

    {:error, {:did_not_take, Map.put(detail, :backend, backend_name)}}
  end

  # Read `show servers state <backend>` and compare it to what the snippet says
  # HAProxy should be serving. Retries because a reload's new worker can be a
  # beat behind on the socket — a verifier that cries wolf gets switched off.
  @spec runtime_drift(String.t(), String.t(), pos_integer()) ::
          :converged | :unverifiable | {:drift, [drift_entry()]}
  defp runtime_drift(backend_name, snippet, attempts \\ 2) do
    intended = snippet_endpoints(snippet)

    retry_drift(backend_name, intended, attempts)
  end

  defp retry_drift(backend_name, intended, attempts) do
    case observe_drift(backend_name, intended) do
      {:drift, drift} when attempts > 1 ->
        Process.sleep(@verify_backoff_ms)

        case retry_drift(backend_name, intended, attempts - 1) do
          # A later look that cannot see anything does not overturn the first.
          :unverifiable -> {:drift, drift}
          later -> later
        end

      result ->
        result
    end
  end

  defp observe_drift(backend_name, intended) do
    case Fusebox.HAProxyRuntime.list_servers(backend_name) do
      {:ok, live} when live != [] ->
        case drift_between(intended, live) do
          [] -> :converged
          drift -> {:drift, drift}
        end

      _ ->
        # Socket down, or a backend HAProxy has never loaded (a first deploy,
        # before any reload). Neither proves the write failed.
        :unverifiable
    end
  end

  @doc false
  # Pure: the `{label, addr, port}` triples a rendered snippet declares.
  @spec snippet_endpoints(String.t()) :: [{String.t(), String.t(), non_neg_integer()}]
  def snippet_endpoints(snippet) do
    snippet
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&String.starts_with?(&1, "server "))
    |> Enum.flat_map(fn line ->
      case String.split(line) do
        ["server", label, endpoint | _] ->
          case String.split(endpoint, ":") do
            [addr, port] ->
              case Integer.parse(port) do
                {p, ""} -> [{label, addr, p}]
                _ -> []
              end

            _ ->
              []
          end

        _ ->
          []
      end
    end)
  end

  @doc false
  # Pure: for every server the snippet declares, does the live runtime slot of
  # that name carry the same address:port? Slots present in the runtime but not
  # in the snippet are IGNORED — they are pending removals (a `plan_sync` del
  # deferred by never-drop-last-UP is a correct transient state, not drift), and
  # flagging them would make every mid-swap tick look broken.
  @spec drift_between([{String.t(), String.t(), non_neg_integer()}], [map()]) :: [drift_entry()]
  def drift_between(intended, live) do
    by_name = Map.new(live, &{&1.name, &1})

    Enum.flat_map(intended, fn {label, addr, port} ->
      case Map.get(by_name, label) do
        nil ->
          [%{label: label, expected: "#{addr}:#{port}", observed: :absent}]

        %{addr: ^addr, port: ^port} ->
          []

        %{addr: live_addr, port: live_port} ->
          [%{label: label, expected: "#{addr}:#{port}", observed: "#{live_addr}:#{live_port}"}]
      end
    end)
  end

  @doc false
  # Every drifted slot exists in the runtime and only has the wrong address —
  # repairable by `set server addr` alone (no reload, no health reset elsewhere).
  @spec address_only_drift?([drift_entry()]) :: boolean()
  def address_only_drift?(drift),
    do: drift != [] and Enum.all?(drift, &(&1.observed != :absent))

  defp describe_drift(drift) do
    drift
    |> Enum.map_join(", ", fn
      %{label: l, expected: e, observed: :absent} -> "#{l} should be #{e} but is ABSENT"
      %{label: l, expected: e, observed: o} -> "#{l} should be #{e} but is #{o}"
    end)
    |> then(&"runtime disagrees on #{length(drift)} server(s): #{&1}")
  end

  # B-979 item 3. A host logged a control-plane-route error every 30 s for 19
  # minutes on 2026-08-07 and nothing consumed it, because the only consumer of
  # fusebox's logs and telemetry is OpsCenter — which fusebox reaches THROUGH the
  # backend that had just broken. So emit locally (journald → host-local
  # VictoriaLogs, unaffected) AND, when the broken backend is the control plane's
  # own route, ask the peer fusebox to re-emit it over the WireGuard mesh so it
  # arrives via an edge that still works. The mesh is the only path that does not
  # depend on the thing being reported.
  defp emit_drift(backend_name, service_name, phase, detail) do
    measurements = %{count: 1}

    metadata = %{
      backend: backend_name,
      service_name: service_name,
      phase: phase,
      detail: inspect(detail),
      host: to_string(node())
    }

    :telemetry.execute([:fusebox, :haproxy, :write_did_not_take], measurements, metadata)

    if backend_name == "be_ops_center", do: relay_to_peers(measurements, metadata)

    :ok
  end

  defp relay_to_peers(measurements, metadata) do
    Node.list()
    |> Enum.filter(&String.starts_with?(Atom.to_string(&1), "fusebox@"))
    |> Enum.each(fn peer ->
      :rpc.cast(peer, :telemetry, :execute, [
        [:fusebox, :haproxy, :write_did_not_take],
        measurements,
        Map.put(metadata, :relayed_for, metadata.host)
      ])
    end)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp current_snippet(path) do
    case Fusebox.FS.read_file(path) do
      {:ok, content} -> {:ok, content}
      _ -> :missing
    end
  end

  # Does the on-disk snippet currently declare at least one `server` line?
  # Used by the Part D empty-overwrite guard: a missing/serverless snippet is
  # safe to (re)write empty; one that already has servers must not be blanked.
  @doc false
  @spec current_snippet_has_servers?(String.t()) :: boolean()
  def current_snippet_has_servers?(path) do
    case current_snippet(path) do
      {:ok, content} -> extract_server_labels(content) != []
      _ -> false
    end
  end

  # Delete every services.d snippet other than `keep_path` that declares
  # `backend be_<name>`. Returns true if anything was removed, so the
  # caller forces a re-assemble. This makes the per-service snippet the
  # single source of truth for its backend and retires legacy duplicates
  # (e.g. a no-suffix `<slug>.cfg` alongside `<slug>-host1.cfg`).
  defp prune_other_backend_files(name, keep_path) do
    backend = "be_#{name}"
    keep = Path.basename(keep_path)

    case Fusebox.FS.list_dir(@services_dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".cfg"))
        |> Enum.reject(&(&1 == keep))
        |> Enum.filter(fn f ->
          case Fusebox.FS.read_file(Path.join(@services_dir, f)) do
            {:ok, content} -> declares_backend?(content, backend)
            _ -> false
          end
        end)
        |> Enum.reduce(false, fn f, _acc ->
          Logger.info("HAProxy: pruning stale snippet declaring #{backend}", file: f)
          File.rm(Path.join(@services_dir, f))
          true
        end)

      _ ->
        false
    end
  end

  defp declares_backend?(content, backend) do
    content
    |> String.split("\n")
    |> Enum.any?(&Regex.match?(~r/^\s*backend\s+#{Regex.escape(backend)}\s*$/, &1))
  end

  @doc """
  Deregister a service by removing its config snippet and reloading.
  """
  @spec deregister_service(String.t()) :: :ok | {:error, term()}
  def deregister_service(service_id) do
    with {:ok, _} <- Fusebox.Validate.vm_name(service_id) do
      do_deregister_service(service_id)
    end
  end

  defp do_deregister_service(service_id) do
    path = snippet_path(service_id)

    Logger.info("Deregistering HAProxy service", service_id: service_id)

    start_time = System.monotonic_time(:microsecond)

    result =
      if Fusebox.FS.exists?(path) do
        case File.rm(path) do
          :ok -> assemble_and_reload()
          {:error, reason} -> {:error, reason}
        end
      else
        :ok
      end

    case result do
      :ok ->
        duration = System.monotonic_time(:microsecond) - start_time

        :telemetry.execute(
          [:fusebox, :haproxy, :deregister],
          %{duration: duration},
          %{service_id: service_id}
        )

        :ok

      {:error, reason} ->
        Logger.error("Failed to deregister HAProxy service",
          service_id: service_id,
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  @doc """
  Distribute a renewed TLS cert to peer Fusebox hosts over BEAM
  distribution and reload their HAProxy.

  Called from the certbot deploy-hook on the ACME *authority* host (the
  single host that runs `certbot` — see `infrastructure/roles/haproxy`).
  Round-robin DNS + Let's Encrypt multi-perspective validation means one
  host issues every cert; this is how the peer gets it. Replaces the old
  inter-host root-SSH + rsync `cert-sync` (which silently rotted when the
  SSH trust was lost), reusing the same `Fusebox.FileTransfer.send_to_peer`
  primitive that `ControlPlane.distribute_artifact` uses.

  Reads `/etc/haproxy/certs/<domain>.pem` locally, streams it to every
  connected peer fusebox node, fixes ownership to `root:fusebox 0640`
  (so HAProxy can read it), and triggers an HAProxy reassemble+reload on
  the peer. A single-node host (no peers) is a no-op `:ok`.

  Returns `:ok` if every peer succeeded, else `{:error, [{node, reason}, …]}`.
  """
  @spec distribute_cert(String.t()) :: :ok | {:error, [{node(), term()}]}
  def distribute_cert(domain) when is_binary(domain) do
    path = Path.join(@certs_dir, "#{domain}.pem")

    if File.exists?(path) do
      results =
        peer_fusebox_nodes()
        |> Enum.map(fn peer -> {peer, distribute_cert_to_peer(peer, path)} end)

      Enum.each(results, fn
        {peer, :ok} ->
          Logger.info("HAProxy cert distributed to peer", domain: domain, peer: peer)

        {peer, err} ->
          Logger.error("HAProxy cert distribution failed",
            domain: domain,
            peer: peer,
            reason: inspect(err)
          )
      end)

      case Enum.filter(results, fn {_peer, r} -> r != :ok end) do
        [] -> :ok
        failures -> {:error, failures}
      end
    else
      Logger.error("HAProxy cert distribution: local pem missing", domain: domain, path: path)
      {:error, [{node(), {:cert_not_found, path}}]}
    end
  end

  # All connected peer Fusebox nodes (the other bare-metal host(s)). Each
  # is named `fusebox@<wireguard-ip>`; VM app nodes and build_agent are
  # excluded by the name prefix.
  defp peer_fusebox_nodes do
    Node.list()
    |> Enum.filter(&(&1 |> Atom.to_string() |> String.starts_with?("fusebox@")))
  end

  defp distribute_cert_to_peer(peer, path) do
    with {:ok, _stat} <- Fusebox.FileTransfer.send_to_peer(peer, path, path),
         :ok <- fix_peer_cert_perms(peer, path),
         :ok <- reload_peer_haproxy(peer) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      {:badrpc, reason} -> {:error, {:rpc_failed, reason}}
      other -> {:error, other}
    end
  end

  # Match the local cert perms (root:fusebox 0640) on the peer so HAProxy
  # (fusebox group) can read it. chgrp by name avoids a gid lookup.
  defp fix_peer_cert_perms(peer, path) do
    _ = :rpc.call(peer, System, :cmd, ["chgrp", ["fusebox", path]], 10_000)

    case :rpc.call(peer, File, :chmod, [path, 0o640], 10_000) do
      :ok -> :ok
      {:error, reason} -> {:error, {:remote_chmod_failed, reason}}
      {:badrpc, reason} -> {:error, {:rpc_failed, reason}}
    end
  end

  defp reload_peer_haproxy(peer) do
    # force: a cert refresh changed the pem file but NOT the config text, so the
    # diff-guard (B-617) would otherwise skip the reload and the peer would keep
    # serving the stale cert.
    case :rpc.call(peer, __MODULE__, :assemble_and_reload, [[force: true]], 30_000) do
      :ok -> :ok
      {:error, reason} -> {:error, {:remote_reload_failed, reason}}
      {:badrpc, reason} -> {:error, {:rpc_failed, reason}}
    end
  end

  @doc """
  B-080 #2: re-point the LOCAL server's entry in `be_ops_center` to a
  freshly-started ops_center VM, host-side, without waiting for the new
  in-VM `HAProxyDeriver` to boot + sync.

  During ops_center's own swap the old VM (and its deriver) is reaped while
  the new VM's deriver hasn't booted/synced yet (compounded by heartbeat
  lag), so `be_ops_center` can sit pinned at the reaped backend IP for
  minutes → edge 503s (measured 2m42s on 2026-06-03). Fusebox just started
  the new VM and knows its IP immediately, so it pre-stages the backend.
  HAProxy's own health check still gates traffic, so registering the address
  before the app is confirmed healthy is safe.

  Preserves the PEER server's backend entry (read from the current on-disk
  snippet) so cross-server failover is not dropped, and preserves the
  configured domains (from the snippet's `# ROUTE:` comments). Reuses
  `register_service/1` (content-diff, dedup, validate-before-reload), so it
  is a no-op when the snippet already matches.

  Called from `Fusebox.ControlPlane.start_vm_for_version` for the
  `ops_center` slug — the single choke point both the reconciler swap and
  `Fusebox.OpsCenterWatchdog` go through.
  """
  @spec register_ops_center_local(String.t(), String.t()) :: :ok | {:error, term()}
  def register_ops_center_local(server_name, new_local_url)
      when is_binary(server_name) and is_binary(new_local_url) do
    case local_subnet_prefix(server_name) do
      nil ->
        Logger.warning("register_ops_center_local: unknown server #{server_name}, skipping")
        :ok

      prefix ->
        id = "ops_center-#{server_name}"

        {existing_servers, existing_domains} =
          case current_snippet(snippet_path(id)) do
            {:ok, content} -> parse_backend_snippet(content)
            _ -> {[], []}
          end

        servers = merge_local_server(existing_servers, prefix, new_local_url)

        domains =
          if existing_domains == [],
            do: [Fusebox.Net.ops_center_domain()],
            else: existing_domains

        register_service(%{
          id: id,
          name: "ops_center",
          servers: servers,
          domains: domains,
          tls: true,
          health_check: %{path: "/health", interval: "5s", timeout: "3s"}
        })
    end
  end

  @doc false
  # Replace the local server's backend URL (the one on this server's
  # fc-bridge subnet) with `new_url`, keeping every peer entry. Deduped.
  # Pure — unit-tested.
  @spec merge_local_server([String.t()], String.t(), String.t()) :: [String.t()]
  def merge_local_server(existing_urls, local_prefix, new_url) do
    existing_urls
    |> Enum.reject(&host_has_prefix?(&1, local_prefix))
    |> Kernel.++([new_url])
    |> Enum.uniq()
  end

  @doc false
  # Extract `{server_urls, domains}` from a be_<svc> snippet: `server`
  # lines → "http://host:port", `# ROUTE: <domain> -> ...` → domain. Pure.
  @spec parse_backend_snippet(String.t()) :: {[String.t()], [String.t()]}
  def parse_backend_snippet(content) do
    lines = String.split(content, "\n")

    servers =
      lines
      |> Enum.map(&Regex.run(~r/^\s*server\s+\S+\s+([^\s:]+):(\d+)/, &1))
      |> Enum.filter(& &1)
      |> Enum.map(fn [_, host, port] -> "http://#{host}:#{port}" end)
      |> Enum.uniq()

    domains =
      lines
      |> Enum.map(&Regex.run(~r/^#\s*ROUTE:\s*(\S+)\s*->/, &1))
      |> Enum.filter(& &1)
      |> Enum.map(fn [_, domain] -> domain end)
      |> Enum.uniq()

    {servers, domains}
  end

  defp host_has_prefix?(url, prefix) do
    case URI.parse(url).host do
      host when is_binary(host) -> String.starts_with?(host, prefix)
      _ -> false
    end
  end

  @doc false
  # fc-bridge /24 per server (`Fusebox.Config.bridge_network/0`, host index =
  # the trailing digits of the name). A backend URL on this subnet is "ours".
  @spec local_subnet_prefix(String.t()) :: String.t() | nil
  def local_subnet_prefix(server_name) do
    case Regex.run(~r/(\d+)$/, server_name) do
      [_, n] ->
        {prefix, offset} = Fusebox.Config.bridge_network()
        "#{prefix}.#{offset + String.to_integer(n)}."

      _ ->
        nil
    end
  end

  # B-087: the in-VM ops_center Phoenix port HAProxy health-checks + proxies to.
  @ops_center_http_port 4000

  @doc """
  B-087: author `be_ops_center` from Fusebox's own cluster ground truth.

  Gathers the running ops_center VM IPs on THIS host (local `KernelTruth.scan`)
  plus the peer host (RPC to the peer fusebox's `KernelTruth.scan`) and writes
  the backend snippet under the single id `"ops_center"`. This makes Fusebox the
  sole writer of `be_ops_center` — the OpsCenter `HAProxyDeriver` no longer
  authors it (manifest §2.8 amendment) — so the backend no longer depends on
  heartbeat-sourced `observed_ip` and renders symmetrically on both edges the
  instant a VM boots. Fix for the 2026-06-09 asymmetric/stale-backend class
  (host2's edge listing only its local replica) and the self-deploy deadlock
  ([[B-142]] / B-087): the new VM's IP reaches HAProxy with no heartbeat round-trip.

  Peer-RPC failure is tolerated — the peer's last-known entries are preserved
  from the on-disk snippet so cross-server failover is never dropped over a
  transient blip. Called periodically by `Fusebox.OpsCenterBackendPump` and once
  per ops_center VM start (`start_vm_for_version`). Reuses `register_service/1`
  (content-diff, prune-other-backend, validate-before-reload), so it is a no-op
  when the snippet already matches and self-prunes the legacy per-host
  `ops_center-<server>.cfg` snippets.
  """
  @spec register_ops_center_cluster() :: :ok | {:error, term()}
  def register_ops_center_cluster do
    local = ops_center_urls(local_ops_center_ips())
    peer = ops_center_urls(peer_ops_center_ips())
    id = "ops_center"

    {existing_servers, existing_domains} =
      case current_snippet(snippet_path(id)) do
        {:ok, content} -> parse_backend_snippet(content)
        _ -> {[], []}
      end

    servers = ops_center_server_set(local, peer, existing_servers)

    domains =
      if existing_domains == [],
        do: [Fusebox.Net.ops_center_domain()],
        else: existing_domains

    if servers == [] do
      Logger.warning(
        "register_ops_center_cluster: no ops_center VMs found locally or on peer — leaving be_ops_center unchanged"
      )

      :ok
    else
      case register_service(%{
             id: id,
             name: "ops_center",
             servers: servers,
             domains: domains,
             tls: true,
             health_check: %{path: "/health", interval: "5s", timeout: "3s"}
           }) do
        :ok ->
          :ok

        {:error, {:did_not_take, detail}} = err ->
          Logger.error(
            "register_ops_center_cluster: be_ops_center did NOT converge — #{inspect(detail)}. " <>
              "This is the control plane's OWN route: a stale member stalls ops_center swaps at " <>
              ":swap_wait_haproxy, and if the outgoing VM is then reaped this host loses its " <>
              "heartbeat/telemetry channel entirely (B-886/B-979, incident 2026-08-07)."
          )

          err

        err ->
          err
      end
    end
  end

  @doc false
  # Pure: which intended backend members are absent from what was rendered.
  #
  # B-886 used this as the §2.12 verify. B-979 RETIRED it from that role, because
  # it compared the wrong two things and was wrong in both directions:
  #
  #   * FALSE POSITIVE — `intended` is the PRE-dedup member list. During any
  #     ops_center swap a host runs two VMs on one fc-bridge /24, i.e. one stable
  #     label, and `dedup_by_label/3` deliberately renders only the serving one.
  #     So `intended -- rendered` was non-empty by construction on every swap.
  #     host5's journal on 2026-08-07 carries the resulting `write did NOT take`
  #     error at 10:01:04, 10:01:34, 10:02:04, 10:02:42, 10:03:13 — for a write
  #     that took exactly what the renderer decided. An alarm that fires on every
  #     healthy deploy is why nobody was watching this one when it mattered.
  #
  #   * FALSE NEGATIVE — `rendered` was re-read from the FILE, which the same call
  #     had just written. At 10:03:43 file and intent agreed, this verify passed,
  #     and the running HAProxy was carrying two addresses whose VMs were dead.
  #     A check whose reference is the artefact it produced cannot fail usefully.
  #
  # The live check is `drift_between/2` against `show servers state`. Kept public
  # because the set-difference itself is still a correct, tested primitive.
  @spec missing_members([String.t()], [String.t()]) :: [String.t()]
  def missing_members(intended, rendered), do: intended -- rendered

  @tenant_http_port 4000

  @doc """
  B-087 Phase 2: author a TENANT backend `be_<slug>` from Fusebox's own cluster
  ground truth — the durable single-writer end-state that retires the OpsCenter
  `HAProxyDeriver` for this slug. Generalizes `register_ops_center_cluster/0`.

  Gathers the running WEB (default-placement) VM IPs for `slug` on THIS host +
  the peer (reusing `Fusebox.BackendRepointer.local_web_ips/0`, which filters to
  `{slug, "default"}` and excludes heartbeat-only ingest/build/parse), then
  renders the FULL backend (cookie affinity + `check` + every healthy replica
  across both hosts) via `register_service/1` under the single id `slug` —
  pruning the deriver's per-server `<slug>-<server>.cfg`.

  Domains + port + health path are OpsCenter-owned ROUTING facts, read from the
  existing on-disk snippet: seeded by the deriver's last write before cutover,
  then self-perpetuating (fusebox reads back its own `# ROUTE:`/`server`/`httpchk`
  lines). Until routing is established (no snippet, or no domains), this is a
  no-op — a slug is only taken over once the deriver has published its routing,
  so cutover never blanks a backend. Peer-RPC failure preserves the peer's
  existing entries (via `cluster_server_set/3`), so a transient blip never drops
  cross-host failover.

  Gated by the caller: only slugs in `:fusebox_authored_backends` are authored
  (see `Fusebox.TenantBackendAuthor`); the OpsCenter deriver excludes the same
  set, so there is exactly one writer per backend.
  """
  @spec register_tenant_cluster(String.t()) :: :ok | {:error, term()}
  def register_tenant_cluster("ops_center"), do: :ok

  def register_tenant_cluster(slug) when is_binary(slug) do
    # Seed from whichever snippet currently declares `backend be_<slug>`, by
    # CONTENT not filename: pre-cutover the deriver writes `<slug>-<server>.cfg`
    # while fusebox writes `<slug>.cfg`, so a fixed-name lookup misses the
    # deriver's snippet and never takes over. register_service(id: slug) then
    # writes the single `<slug>.cfg` and prunes the per-server file.
    case existing_backend_content(slug) do
      {:ok, content} ->
        {existing_servers, existing_domains} = parse_backend_snippet(content)
        author_tenant(slug, content, existing_servers, existing_domains)

      :not_found ->
        # No routing established yet — leave it to the deriver.
        :ok
    end
  end

  # First services.d snippet whose content declares `backend be_<slug>` (any
  # filename). Returns `{:ok, content}` or `:not_found`.
  defp existing_backend_content(slug) do
    backend = "be_#{slug}"

    case Fusebox.FS.list_dir(@services_dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".cfg"))
        |> Enum.map(&Path.join(@services_dir, &1))
        |> Enum.find_value(:not_found, fn path ->
          case Fusebox.FS.read_file(path) do
            {:ok, content} -> if declares_backend?(content, backend), do: {:ok, content}
            _ -> nil
          end
        end)

      _ ->
        :not_found
    end
  end

  defp author_tenant(_slug, _content, _existing_servers, [] = _no_domains), do: :ok

  defp author_tenant(slug, content, existing_servers, domains) do
    port = port_from_urls(existing_servers, @tenant_http_port)
    # B-598 (make-before-break): keep this host's SERVING web VM in the local
    # slot; don't hand it to a still-booting new VM mid-swap (mirrors
    # `local_ops_center_ips`). Otherwise the render can drop the serving old for
    # a not-yet-listening new, and under a simultaneous cross-host swap the whole
    # backend reaches zero UP members → 503 (the 2026-07-14 12:57 myapp event).
    # The peer slot stays HAProxy-check-gated, exactly as be_ops_center does.
    #
    # B-3511: and pick ONE per host here, newest serving first, rather than
    # handing several same-host VMs to `dedup_by_label/3`. That dedup keeps the
    # first healthy member in SORTED order, so when old and new were both healthy
    # it kept the old VM on every re-author while the reaper waited for the new
    # one: a deadlock (host5, 2026-12-08). `local_web_ips/0` lists IPs newest
    # first, and the peer answers from its own host the same way.
    serving? = &tenant_ip_serving?(&1, port)

    local = tenant_web_urls(one_per_host(safe_local_web_ips(slug), serving?), port)
    peer = tenant_web_urls(one_per_host(tenant_peer_web_ips(slug), serving?), port)
    servers = cluster_server_set(local, peer, existing_servers)

    if servers == [] do
      Logger.warning(
        "register_tenant_cluster(#{slug}): no web VMs found locally or on peer — leaving be_#{slug} unchanged"
      )

      :ok
    else
      register_service(%{
        id: slug,
        name: slug,
        servers: servers,
        domains: domains,
        tls: true,
        health_check: %{path: health_path_from(content), interval: "5s", timeout: "3s"}
      })
    end
  end

  defp tenant_web_urls(ips, port), do: Enum.map(ips, &"http://#{&1}:#{port}")

  @doc false
  # Pure (public for testing), B-3511: reduce candidate VM IPs to one per host,
  # where a host is its fc-bridge /24 (the same thing `server_label/2` keys on).
  # `ips` must be in preference order, newest VM first (`local_web_ips/0`). Per
  # host keep the first that is `serving?`; if none is, keep the first (newest)
  # — HAProxy's own check still gates traffic, so an inconclusive probe must not
  # empty the slot. A host with a single candidate is never probed. Hosts come
  # back in first-seen order; IPs outside the fc-bridge scheme pass through.
  @spec one_per_host([String.t()], (String.t() -> boolean())) :: [String.t()]
  def one_per_host(ips, serving?) do
    ips
    |> Enum.uniq()
    |> group_in_order()
    |> Enum.flat_map(fn
      {nil, members} -> members
      {_host, [single]} -> [single]
      {_host, members} -> [members |> prefer_healthy(serving?) |> hd()]
    end)
  end

  defp group_in_order(ips) do
    keys = ips |> Enum.map(&host_key/1) |> Enum.uniq()
    groups = Enum.group_by(ips, &host_key/1)
    Enum.map(keys, &{&1, Map.fetch!(groups, &1)})
  end

  defp host_key(ip), do: fc_bridge_server_ordinal(ip)

  # This host's running web IPs for `slug` (reuses the BackendRepointer filter:
  # {slug, "default"} placement, excludes heartbeat-only siblings + ops_center).
  defp safe_local_web_ips(slug) do
    Fusebox.BackendRepointer.local_web_ips() |> Map.get(slug, [])
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  # B-598: is a tenant web VM's app bound and responding? `match?({:ok, _}, …)` is
  # deliberate — a *booted* app answers (a force_ssl app like my_app 301s the
  # plain probe, still `{:ok, _}`), while a *booting* app refuses the connection
  # (`{:error, …}`). So this distinguishes "serving" from "still coming up", which
  # is exactly what make-before-break needs. Fail-safe to false on any raise.
  defp tenant_ip_serving?(ip, port) do
    match?({:ok, _}, Fusebox.Health.http_check("http://#{ip}:#{port}/health", timeout: 2_000))
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  # The peer host answers from its OWN kernel truth + env files (RPC).
  defp tenant_peer_web_ips(slug) do
    Node.list()
    |> Enum.filter(&(&1 |> Atom.to_string() |> String.starts_with?("fusebox@")))
    |> Enum.flat_map(fn node ->
      case :rpc.call(node, Fusebox.BackendRepointer, :local_web_ips, [], 5_000) do
        m when is_map(m) -> Map.get(m, slug, [])
        _ -> []
      end
    end)
  end

  @doc false
  @spec port_from_urls([String.t()], pos_integer()) :: pos_integer()
  def port_from_urls([url | _], default) do
    case URI.parse(url) do
      %URI{port: p} when is_integer(p) and p > 0 -> p
      _ -> default
    end
  end

  def port_from_urls(_, default), do: default

  @doc false
  @spec health_path_from(String.t()) :: String.t()
  def health_path_from(content) do
    case Regex.run(~r/option\s+httpchk\s+\w+\s+(\S+)/, content) do
      [_, path] -> path
      _ -> "/health"
    end
  end

  @doc false
  # Generic name for the local+peer+existing merge (identical to the tested
  # ops_center_server_set/3); used by register_tenant_cluster.
  @spec cluster_server_set([String.t()], [String.t()], [String.t()]) :: [String.t()]
  def cluster_server_set(local, peer, existing), do: ops_center_server_set(local, peer, existing)

  @doc false
  # Pure: combine local + peer ops_center backend URLs into the be_ops_center
  # server set. When the peer scan is empty (peer fusebox unreachable), preserve
  # the existing non-local entries from the on-disk snippet so failover isn't
  # dropped on a transient RPC blip. Sorted so both edges render byte-identical.
  @spec ops_center_server_set([String.t()], [String.t()], [String.t()]) :: [String.t()]
  def ops_center_server_set(local, peer, existing) do
    peer_part =
      if peer == [] do
        local_set = MapSet.new(local)
        Enum.reject(existing, &MapSet.member?(local_set, &1))
      else
        peer
      end

    (local ++ peer_part) |> Enum.uniq() |> Enum.sort()
  end

  defp ops_center_urls(ips), do: Enum.map(ips, &"http://#{&1}:#{@ops_center_http_port}")

  # B-151 #3: prefer the *serving* local ops_center VM for the be_ops_center
  # slot. During ops_center's own swap the host briefly runs TWO ops_center VMs
  # (old + new), both on the same /24 → the same stable label (s1/s2), of which
  # `dedup_by_label/2` keeps only one. Picking the still-booting new VM would
  # pin this host's only local slot at a VM that fails /health, forcing the edge
  # to lean entirely on the peer for the boot window. So when more than one local
  # ops_center VM is up, probe /health and keep the serving one(s).
  #
  # B-3511 (generalised): and pick ONE per host, newest serving first, like the
  # tenant backends. `prefer_healthy` alone kept every healthy VM and left the
  # choice to `dedup_by_label/3`, which takes the first in SORTED order — the old
  # VM whenever both are healthy. That deadlocked my_app's swap on host5
  # twice on 2026-12-08; be_ops_center had the same shape.
  defp local_ops_center_ips do
    Fusebox.BackendRepointer.local_ips_newest_first("ops_center")
    |> case do
      [] -> safe_scan_local() |> ops_center_ips_from()
      ips -> ips
    end
    |> one_per_host(&ops_center_ip_healthy?/1)
  end

  @doc false
  # Pure: from the candidate local ops_center IPs keep the serving one(s). Empty
  # and single-VM short-circuit with NO probe (zero added latency in steady
  # state, the 30s pump's common case). With >1 candidate, keep those passing
  # `health?`; if NONE pass, keep all — HAProxy's own check still gates traffic,
  # so an inconclusive probe must not empty the backend.
  @spec prefer_healthy([term()], (term() -> boolean())) :: [term()]
  def prefer_healthy([], _health?), do: []
  def prefer_healthy([single], _health?), do: [single]

  def prefer_healthy(many, health?) do
    case Enum.filter(many, health?) do
      [] -> many
      healthy -> healthy
    end
  end

  defp ops_center_ip_healthy?(ip) do
    match?(
      {:ok, _},
      Fusebox.Health.http_check("http://#{ip}:#{@ops_center_http_port}/health", timeout: 2_000)
    )
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  # B-886: the SAME serving-member filter `local_ops_center_ips/0` applies. It was
  # added for the local half by B-151 #3 and never mirrored here, so a PEER
  # mid-swap — which likewise runs two ops_center VMs on one /24, i.e. one stable
  # label — offered both and let `dedup_by_label/3` choose without preference.
  #
  # That asymmetry is what left `s5` pointed at a dead address on BOTH edges
  # after an ops_center swap on 2026-08-03, while `s4` (local, filtered) tracked
  # its new VM correctly every time. Consequences were worse than a stale entry:
  # the phased swap holds at `:swap_wait_haproxy` until routing shows the new
  # replica, so the deploy stalled indefinitely at full redundancy with a healthy
  # edge and nothing alerting.
  # B-3511: ask each peer for its OWN newest-first order (start times are per
  # host). A peer still on a fusebox without `local_ips_newest_first/1` (a rolling
  # deploy) answers `{:badrpc, _}`; fall back to its kernel-truth scan, unordered.
  defp peer_ops_center_ips do
    Node.list()
    |> Enum.filter(&String.starts_with?(Atom.to_string(&1), "fusebox@"))
    |> Enum.flat_map(fn node ->
      case :rpc.call(
             node,
             Fusebox.BackendRepointer,
             :local_ips_newest_first,
             ["ops_center"],
             5_000
           ) do
        ips when is_list(ips) and ips != [] ->
          ips

        _ ->
          case :rpc.call(node, Fusebox.KernelTruth, :scan, [], 5_000) do
            vms when is_list(vms) -> ops_center_ips_from(vms)
            _ -> []
          end
      end
    end)
    |> one_per_host(&ops_center_ip_healthy?/1)
  end

  defp ops_center_ips_from(vms) do
    vms
    |> Enum.filter(fn vm ->
      Fusebox.HeartbeatPump.slug_from_vm_name(Map.get(vm, :name, "")) == "ops_center"
    end)
    |> Enum.map(&Map.get(&1, :ip))
    |> Enum.reject(&(&1 in [nil, ""]))
  end

  defp safe_scan_local do
    Fusebox.KernelTruth.scan()
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  List all registered service config snippets.
  """
  @spec list_services() :: {:ok, [String.t()]} | {:error, term()}
  def list_services do
    case Fusebox.FS.list_dir(@services_dir) do
      {:ok, files} ->
        services =
          files
          |> Enum.filter(&String.ends_with?(&1, ".cfg"))
          |> Enum.map(&String.trim_trailing(&1, ".cfg"))
          |> Enum.sort()

        {:ok, services}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # -- Config generation --

  # Build an HAProxy backend config snippet for one service.
  #
  # Each snippet file contains:
  # 1. A `# ROUTE: domain -> backend` comment per domain (parsed by assembler)
  # 2. A full `backend` block with servers, health checks, and sticky sessions
  @doc false
  def build_service_config(name, servers, domains, health_check) do
    backend_name = "be_#{name}"

    # Route directives — the assembler reads these to build frontend ACLs
    route_lines =
      Enum.map(domains, fn domain ->
        "# ROUTE: #{domain} -> #{backend_name}"
      end)

    lines =
      route_lines ++
        [
          "backend #{backend_name}",
          "    balance roundrobin"
        ]

    # Sticky sessions when multiple backends — pins LiveView long-poll/websocket to one server
    lines =
      if length(servers) > 1 do
        lines ++ ["    cookie srv_id insert indirect nocache httponly"]
      else
        lines
      end

    # Health checks
    lines =
      if health_check do
        path = health_check[:path] || health_check["path"] || "/health"
        # Default to 1s checks + 2 failures = ~2s detection. The legacy
        # 5s/3 default meant a dead replica took ~15s to drop out of
        # rotation; during that window HAProxy returned 503 to a chunk
        # of requests when DNS round-robin hit the affected host. Per
        # 2026-04-30 fail-over test for ops_center.
        interval = health_check[:interval] || health_check["interval"] || "1s"
        timeout = health_check[:timeout] || health_check["timeout"] || "2s"
        fall = health_check[:fall] || health_check["fall"] || 2
        rise = health_check[:rise] || health_check["rise"] || 2

        # Convert "5s" → "5000" (ms) for HAProxy
        interval_ms = duration_to_ms(interval)
        timeout_ms = duration_to_ms(timeout)

        lines ++
          [
            "    option httpchk GET #{path}",
            # HAProxy terminates TLS and forwards HTTP to the VM, so the health
            # check must present as HTTPS like real proxied traffic does —
            # otherwise a `force_ssl`/`Plug.SSL` app 301-redirects the check and
            # the backend is wrongly marked down (shop 503, 2026-07-06).
            "    http-check send hdr X-Forwarded-Proto https",
            "    http-check expect status 200",
            "    timeout check #{timeout_ms}",
            # `retries` + `retry-on` + `option redispatch`: a request that
            # races a server going down (address just changed, connection
            # refused, or an empty/partial response mid-restart) is retried
            # inside HAProxy against another healthy member instead of
            # returning 503. Combined with shorter inter/fall this gives a
            # sub-2s fail-over. Defense-in-depth for the swap window (B-598) —
            # it CANNOT save a backend with ZERO UP members (that needs the
            # make-before-break rotation); it only widens the net for the
            # single-slot gap. `all-retryable-errors` requires HAProxy 2.4+
            # (fleet runs 2.8).
            "    retries 3",
            "    retry-on all-retryable-errors",
            "    option redispatch",
            "    default-server inter #{interval_ms} fall #{fall} rise #{rise}"
          ]
      else
        lines
      end

    # Server lines — reject nil URLs (e.g., paused project with no replicas)
    # so a single bad project doesn't crash the entire deriver batch.
    has_cookie = length(servers) > 1
    nil_count = Enum.count(servers, &is_nil/1)

    if nil_count > 0 do
      Logger.warning(
        "HAProxy build_service_config project=#{name} rejected #{nil_count} nil server URL(s)"
      )
    end

    server_lines =
      servers
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&parse_server_url/1)
      |> reject_invalid_endpoints(name)
      |> Enum.with_index()
      |> Enum.map(fn {{host, port}, idx} -> {server_label(host, idx), host, port} end)
      |> dedup_by_label(name, health_check_path(health_check))
      |> Enum.map(fn {label, host, port} ->
        cookie_part = if has_cookie, do: " cookie #{label}", else: ""
        check_part = if health_check, do: " check", else: ""
        "    server #{label} #{host}:#{port}#{check_part}#{cookie_part}"
      end)

    lines = lines ++ server_lines

    Enum.join(lines, "\n") <> "\n"
  end

  # A rendered `server` line MUST carry a real host:port. HAProxy rejects the
  # ENTIRE assembled config as fatal on a single portless/zero-port server
  # ("neither service port nor check port nor tcp_check rule 'connect'"), so ONE
  # bad backend wedges every reload on the host — the my_app swap stall +
  # fleet-wide stale-backend 503 (2026-07-09), whose source was a swap merge
  # building `http://addr:0` from a Runtime-API slot reporting a `-` (→ 0) port.
  # Drop such endpoints here as a backstop so no upstream (a swap merge, a
  # malformed URL) can ever emit a fatal line. The "never overwrite a live
  # backend with zero servers" guard (register_service) keeps a fully-dropped
  # backend from blanking a serving one.
  defp reject_invalid_endpoints(endpoints, name) do
    {ok, bad} = Enum.split_with(endpoints, fn {host, port} -> valid_endpoint?(host, port) end)

    if bad != [] do
      Logger.warning(
        "HAProxy build_service_config project=#{name} dropped #{length(bad)} server(s) with no valid host:port — #{inspect(bad)}"
      )
    end

    ok
  end

  defp valid_endpoint?(host, port),
    do: is_binary(host) and host not in ["", "-"] and is_integer(port) and port > 0

  @doc false
  # B-145: a stable, IP-free server label. The fc-bridge /24 a backend URL sits
  # on identifies the host, so the label — and therefore the sticky-cookie value
  # and the runtime server-slot name — stay constant across a deploy even though
  # the VM's IP changes. This keeps the internal IP out of the client cookie AND
  # lets a swap update the slot in place (`set server be_<svc>/s4 addr <newip>`,
  # no reload, affinity kept) instead of an add+remove that resets every sticky
  # session. Falls back to the positional index for any unexpected subnet.
  #
  # B-229: the fc-bridge subnet of host N is `<prefix>.(host_offset+N).0/24`
  # (`Fusebox.Config.bridge_network/0`), so the label is a PURE FUNCTION of the
  # third octet — `s<octet-host_offset>`. Two same-host VMs in a swap window
  # must collide on one label (a slot update in place); positional fallbacks
  # turned every swap into an add/remove membership change.
  @spec server_label(String.t(), non_neg_integer()) :: String.t()
  def server_label(host, idx) do
    case fc_bridge_server_ordinal(host) do
      nil -> "srv#{idx}"
      n -> "s#{n}"
    end
  end

  # Host ordinal from an fc-bridge IP `<prefix>.(host_offset+N).x`, or nil for
  # any address outside that scheme (then server_label uses the index).
  defp fc_bridge_server_ordinal(host) do
    {prefix, offset} = Fusebox.Config.bridge_network()
    prefix_parts = String.split(prefix, ".")
    n_prefix = length(prefix_parts)

    with parts when length(parts) == 4 <- String.split(host, "."),
         {^prefix_parts, [third | _]} <- Enum.split(parts, n_prefix),
         {octet, ""} <- Integer.parse(third),
         n when n in 1..254 <- octet - offset do
      n
    else
      _ -> nil
    end
  end

  # B-145: HAProxy requires unique server names within a backend, but a swap can
  # transiently place two VMs from the same host in the list — both the old and
  # new VM during a project's own swap, on the same /24, mapping to the same
  # label — and HAProxy requires one server per name.
  #
  # B-229: keeping the *first sorted* member here repointed the slot onto the
  # NEW, still-booting VM and dropped the old serving one, so HAProxy's own
  # check failed it for the ~rise*inter window (~10s) → user-facing 503s on
  # tenant backends (myapp.com, 2026-06-16). This generalizes B-151 #3's
  # `prefer_healthy` (which had only covered `be_ops_center` via
  # `local_ops_center_ips`) to EVERY backend: when a label collides, probe
  # `/health` and keep a member that is actually serving. A single member per
  # label (the steady state) short-circuits with NO probe, so this adds latency
  # only inside the transient swap window. If none answer, keep the first —
  # HAProxy's own check still gates traffic, so an inconclusive probe must not
  # empty the slot.
  defp dedup_by_label(labeled, backend_name, health_path) do
    label_order = labeled |> Enum.map(fn {label, _host, _port} -> label end) |> Enum.uniq()
    groups = Enum.group_by(labeled, fn {label, _host, _port} -> label end)

    kept =
      Enum.map(label_order, fn label ->
        case Map.fetch!(groups, label) do
          [single] -> single
          members -> pick_serving(members, health_path)
        end
      end)

    Enum.each(labeled -- kept, fn dropped ->
      Logger.warning(
        "HAProxy #{backend_name}: dropped duplicate server label #{inspect(dropped)} " <>
          "— transient same-host swap window (kept serving member)"
      )
    end)

    kept
  end

  # B-229: from the >1 same-label members keep one that passes its `/health`
  # check; fall back to the first when there is no health path or none answer.
  defp pick_serving(members, nil), do: hd(members)

  defp pick_serving(members, health_path) do
    members
    |> prefer_healthy(fn {_label, host, port} -> server_healthy?(host, port, health_path) end)
    |> hd()
  end

  defp server_healthy?(host, port, path) do
    match?(
      {:ok, _},
      Fusebox.Health.http_check("http://#{host}:#{port}#{path}", timeout: 2_000)
    )
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  # The path HAProxy (and this prefer-healthy probe) checks for a backend; nil
  # when the service declares no health check (then prefer-healthy is skipped).
  defp health_check_path(nil), do: nil
  defp health_check_path(hc), do: hc[:path] || hc["path"] || "/health"

  @doc """
  Re-assemble HAProxy config from base + all services.d snippets,
  validate, and reload. Safe to call at any time — idempotent and
  locked against concurrent writes.

  Reloads ONLY when the freshly-assembled config differs from what haproxy is
  already running (B-617) — a no-op reload is skipped. Pass `force: true` when a
  reload is required despite unchanged config text (a cert refresh: the pem file
  changed, the config did not).
  """
  def assemble_and_reload(opts \\ []) do
    :global.set_lock({:haproxy_config, node()}, [node()])

    try do
      do_assemble_and_reload(Keyword.get(opts, :force, false))
    after
      :global.del_lock({:haproxy_config, node()}, [node()])
    end
  end

  defp do_assemble_and_reload(force?) do
    with {:ok, base} <- Fusebox.FS.read_file(@base_config),
         {:ok, snippets} <- read_all_snippets(),
         full_config = assemble_config(base, snippets),
         :ok <- Fusebox.FS.write_file(@pending_config, full_config),
         :ok <- validate_config(@pending_config) do
      # B-617: reload ONLY when the assembled config actually changed (or a caller
      # forces it). A no-op reload is NOT free in the static edge: it re-inits every
      # server-template slot and, coinciding with fusebox's startup slot-fill,
      # stalled a haproxy thread past the exit-on-failure watchdog → haproxy was
      # KILLED, and server-template slots (whose socket-set addr does NOT survive a
      # RESTART — only a reload preserves it, via worker inheritance) came up empty
      # → a ~30s tenant outage (2026-07-15). The startup Task + periodic pump ticks
      # re-assemble an IDENTICAL config almost every time; skipping those reloads
      # keeps a fusebox restart from ever touching haproxy. `changed?` is computed
      # BEFORE overwriting @assembled_config (which is what haproxy loads on reload).
      changed? = force? or haproxy_config_changed?(full_config)

      with :ok <- Fusebox.FS.write_file(@assembled_config, full_config) do
        if changed? do
          # 2026-06-25 (myapp outage amplifier): dump the LIVE server states to
          # the state file just before the reload, so the reloaded process inherits
          # healthy backends' UP state (`server-state-file` + `load-server-state-
          # from-file global`). Without this a reload resets every server to "down
          # until rise 2", knocking healthy peers out of rotation → both edges 503.
          _ = save_server_state()
          Fusebox.Systemd.action(:reload, "haproxy")
        else
          :telemetry.execute([:fusebox, :haproxy, :assemble_noop], %{count: 1}, %{})
          :ok
        end
      end
    end
  end

  # True when the freshly-assembled config differs from the one on disk (what
  # haproxy is running). Kernel truth, not a cache; a read error / missing file
  # counts as changed so a genuinely-new or first-boot config always reloads.
  defp haproxy_config_changed?(full_config) do
    case Fusebox.FS.read_file(@assembled_config) do
      {:ok, ^full_config} -> false
      _ -> true
    end
  end

  @haproxy_server_state_file "/var/lib/haproxy/server-state"

  @doc """
  Save HAProxy's live server state (`show servers state`) to the state file, so
  the next reload starts every server in the state it is in now instead of DOWN
  until its checks pass (`load-server-state-from-file global`).

  B-5194: this is the one save for every reload. The haproxy unit's
  `ExecReload` calls it over `fusebox-ctl eval` before the reload, whoever
  starts it (Ansible's handler, the certbot hook, an operator, or Fusebox's own
  `assemble_and_reload`, which also calls it first for hosts whose unit does not
  carry it yet). It is a plain function, not a GenServer call: the unit's RPC
  arrives while `assemble_and_reload` waits on `systemctl reload`.

  Returns `:ok` or `{:error, reason}` and never raises. A failure leaves the
  state file as it was; the reload then starts with fresh checks.

  Uses `Fusebox.HAProxyRuntime.exec/1` (`:gen_tcp` on the Runtime API socket;
  the hosts have no socat). Writes a temp file and renames it, so HAProxy never
  reads a partial dump. Only a real dump (version line `1`) is written.

  B-613: in the static edge a raw dump would overwrite the StaticEdgeCutover
  seed (server-template `srvN` lines with live addresses for a config not yet
  reloaded, or slots the socket has already assigned) with `0.0.0.0 disabled`
  slot lines, and the reload would restore empty slots (503). So under the
  static edge the dump is merged with the existing file: an unassigned live
  slot never replaces a line with a real address, and a slot that exists only
  in the file is kept. A reload must never leave a server-template slot empty.
  """
  @spec save_server_state() :: :ok | {:error, term()}
  def save_server_state do
    state_file =
      Application.get_env(:fusebox, :haproxy_server_state_file, @haproxy_server_state_file)

    tmp = state_file <> ".tmp." <> Integer.to_string(System.unique_integer([:positive]))

    result =
      try do
        with {:ok, output} <- Fusebox.HAProxyRuntime.exec("show servers state"),
             :ok <- check_state_dump(output),
             content = maybe_merge_state(output, state_file),
             :ok <- File.write(tmp, content),
             :ok <- File.rename(tmp, state_file) do
          :ok
        else
          {:error, reason} -> {:error, reason}
        end
      rescue
        e -> {:error, {:exception, Exception.message(e)}}
      catch
        kind, reason -> {:error, {kind, reason}}
      end

    case result do
      :ok ->
        :telemetry.execute([:fusebox, :haproxy, :server_state_saved], %{count: 1}, %{})
        :ok

      {:error, reason} ->
        _ = File.rm(tmp)
        Logger.warning("HAProxy server state not saved before reload: #{inspect(reason)}")

        :telemetry.execute([:fusebox, :haproxy, :server_state_failed], %{count: 1}, %{
          reason: reason
        })

        {:error, reason}
    end
  end

  # A `show servers state` dump starts with the format version line "1". An
  # empty answer or an error text ("Permission denied", "Unknown command") must
  # never replace the file HAProxy is about to load.
  defp check_state_dump("1\n" <> _), do: :ok
  defp check_state_dump(""), do: {:error, :empty_state_dump}
  defp check_state_dump(_other), do: {:error, :not_a_state_dump}

  # In static edge, merge the live dump with the existing state file (B-613);
  # otherwise dump the live state verbatim (legacy file model — B-025). Reading
  # the existing file best-effort: a missing/unreadable file merges as empty.
  defp maybe_merge_state(live_dump, state_file) do
    if static_edge?() do
      existing =
        case File.read(state_file) do
          {:ok, prev} -> prev
          _ -> ""
        end

      merge_state_dump(live_dump, existing)
    else
      live_dump
    end
  end

  defp static_edge?, do: Application.get_env(:fusebox, :fusebox_static_edge, false)

  @doc false
  # B-613: MERGE a live `show servers state` dump with the existing state file so a
  # static-edge reload can NEVER regress a server-template tenant slot to an empty
  # line. Keyed by (backend, server):
  #
  #   * a live line with a REAL address always wins (steady-state socket truth —
  #     this is what keeps B-025 check-preservation working across reloads);
  #   * a live UNASSIGNED line (addr `0.0.0.0` or `-`) does NOT overwrite an
  #     existing real-address line — the seed / already-assigned line is kept;
  #   * a slot present only in the existing file (a seeded `srvN` for a config not
  #     yet loaded) is preserved — `load-server-state-from-file` ignores lines for
  #     servers absent from the running config, so keeping them is safe.
  #
  # Header (version + `# field names`) is taken from the live dump (freshest
  # format). Live lines keep their order; file-only lines are appended. Pure;
  # public for tests. An unparseable/empty live dump falls back to the raw dump.
  @spec merge_state_dump(String.t(), String.t()) :: String.t()
  def merge_state_dump(live_dump, existing_file) do
    {header, live_data} = split_state_lines(live_dump)
    {_ex_header, ex_data} = split_state_lines(existing_file)

    if header == [] do
      live_dump
    else
      existing = Map.new(ex_data, &{state_line_key(&1), &1})
      live_keys = MapSet.new(live_data, &state_line_key/1)

      merged_live =
        Enum.map(live_data, fn line ->
          key = state_line_key(line)

          case Map.get(existing, key) do
            nil -> line
            prev -> if unassigned_slot?(line) and not unassigned_slot?(prev), do: prev, else: line
          end
        end)

      # seed / assigned lines for slots the running config doesn't know yet.
      file_only =
        for line <- ex_data, not MapSet.member?(live_keys, state_line_key(line)), do: line

      Enum.join(header ++ merged_live ++ file_only, "\n") <> "\n"
    end
  end

  # version line ("1") + "# field names" comment = header; the rest are data.
  defp split_state_lines(dump) do
    dump
    |> String.split("\n")
    |> Enum.reject(&(&1 == ""))
    |> Enum.split_while(&(&1 == "1" or String.starts_with?(&1, "#")))
  end

  # Identity of a state-file line = (be_name field 1, srv_name field 3) — the pair
  # `load-server-state-from-file` matches on. Falls back to the whole line.
  defp state_line_key(line) do
    case String.split(line) do
      [_be_id, be_name, _srv_id, srv_name | _] -> {be_name, srv_name}
      _ -> {:raw, line}
    end
  end

  # A slot with no assigned address (srv_addr field 4 = "0.0.0.0" or "-") — a
  # never-filled `server-template` slot, i.e. the empty state we must not persist
  # over a real seed/assignment.
  defp unassigned_slot?(line) do
    case String.split(line) do
      [_be_id, _be_name, _srv_id, _srv_name, addr | _] -> addr in ["0.0.0.0", "-"]
      _ -> false
    end
  end

  defp read_all_snippets do
    case Fusebox.FS.list_dir(@services_dir) do
      {:ok, files} ->
        snippets =
          files
          |> Enum.filter(&String.ends_with?(&1, ".cfg"))
          |> Enum.sort()
          |> Enum.map(fn file ->
            path = Path.join(@services_dir, file)

            case Fusebox.FS.read_file(path) do
              {:ok, content} -> content
              {:error, _} -> ""
            end
          end)
          |> Enum.reject(&(&1 == ""))

        {:ok, snippets}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Combine the base config with all service snippets.
  #
  # Parses `# ROUTE: domain -> backend` directives from snippets to build
  # the frontend `use_backend` rules, then appends all backend blocks.
  #
  # Public (`@doc false`) only so the B-068 de-dup behaviour is unit-testable
  # without a real services.d dir + haproxy binary; not part of the API.
  @doc false
  def assemble_config(base, snippets) do
    # Extract route directives from all snippets
    routes =
      snippets
      |> Enum.flat_map(fn snippet ->
        snippet
        |> String.split("\n")
        |> Enum.filter(&String.starts_with?(&1, "# ROUTE:"))
        |> Enum.map(fn line ->
          # "# ROUTE: ops-center.example.com -> be_ops_center"
          [_, rest] = String.split(line, "# ROUTE: ", parts: 2)
          [domain, backend] = String.split(rest, " -> ", parts: 2)
          {String.trim(domain), String.trim(backend)}
        end)
      end)

    # Build frontend use_backend rules
    frontend_rules =
      routes
      |> Enum.group_by(fn {_domain, backend} -> backend end)
      |> Enum.sort_by(fn {backend, _} -> backend end)
      |> Enum.flat_map(fn {backend, domain_pairs} ->
        domains = domain_pairs |> Enum.map(fn {d, _} -> d end) |> Enum.uniq()
        acl_name = "host_#{backend}"

        # A `*.<base>` domain becomes a suffix match (`-m end .<base>`) so a
        # project can claim every subdomain of its zone in one route — e.g.
        # shop routes `*.shop.example.com` to its backend and the
        # app's URLMapper plug resolves primary (www) vs community (<tag>) hosts.
        # Note `-m end .<base>` matches `www.<base>`/`<tag>.<base>` but NOT the
        # bare apex, so register the apex (`<base>`, exact `-i`) alongside it.
        # Multiple acl lines with the same name OR together.
        acl_conditions =
          domains
          |> Enum.map(fn
            "*." <> base -> "    acl #{acl_name} hdr(host) -m end .#{base}"
            domain -> "    acl #{acl_name} hdr(host) -i #{domain}"
          end)

        acl_conditions ++ ["    use_backend #{backend} if #{acl_name}", ""]
      end)

    # Strip backend blocks from snippets (keep only the `backend ...` sections)
    backend_blocks =
      snippets
      |> Enum.map(fn snippet ->
        snippet
        |> String.split("\n")
        |> Enum.reject(&String.starts_with?(&1, "# ROUTE:"))
        |> Enum.join("\n")
        |> String.trim()
      end)
      |> Enum.reject(&(&1 == ""))
      |> dedupe_backend_blocks()

    # Assemble: base config + frontend routing rules + backend blocks
    [
      String.trim_trailing(base),
      "",
      "    # -- Service routing (managed by Fusebox) --",
      Enum.join(frontend_rules, "\n"),
      "# -- Service backends (managed by Fusebox) --",
      Enum.join(backend_blocks, "\n\n"),
      ""
    ]
    |> Enum.join("\n")
  end

  # B-068/B-080: two snippets can declare the same `backend be_<name>` — e.g. a
  # legacy `<slug>.cfg` (register_service id=slug) alongside the per-server
  # `<slug>-host1.cfg` (id=slug-server). HAProxy rejects duplicate backend
  # names, so `validate_config` failed and the whole assemble aborted —
  # `haproxy.cfg` then froze at its last-good content while every register_service
  # update went only to services.d and never reached the loaded config (stale
  # backends → 503 after swaps, fixed by hand 3× on 2026-06-03). De-dup by
  # backend name, keeping the most complete block (most `server` lines — the
  # per-server snippet carries every backend + cookies; a stale single-server
  # leftover is dropped). Deterministic order by backend name.
  defp dedupe_backend_blocks(blocks) do
    blocks
    |> Enum.group_by(&backend_name_of/1)
    |> Enum.map(fn {name, dups} -> {name, Enum.max_by(dups, &server_line_count/1)} end)
    |> Enum.sort_by(fn {name, _} -> name end)
    |> Enum.map(fn {_name, block} -> block end)
  end

  defp backend_name_of(block) do
    block
    |> String.split("\n")
    |> Enum.find_value("", fn line ->
      case Regex.run(~r/^\s*backend\s+(\S+)/, line) do
        [_, name] -> name
        _ -> nil
      end
    end)
  end

  defp server_line_count(block) do
    block |> String.split("\n") |> Enum.count(&Regex.match?(~r/^\s*server\s+/, &1))
  end

  defp validate_config(path) do
    case System.cmd("haproxy", ["-c", "-f", path], stderr_to_stdout: true) do
      {_output, 0} ->
        :ok

      {output, _exit_code} ->
        # B-068 point 3: a validation failure freezes the assembler — HAProxy
        # keeps the last-good haproxy.cfg and every subsequent reload is a
        # silent no-op, so swaps go stale and the edge 503s (2026-06-03, 2.5h).
        # The de-dup backstop above should keep duplicate backends from ever
        # reaching here, but if validation fails for ANY reason it must be
        # loud, not a buried log line: name the duplicate backends explicitly
        # (operators previously had to diff services.d by hand) and emit a
        # telemetry event so a frozen assembler is observable.
        dups = duplicate_backends(path)

        :telemetry.execute(
          [:fusebox, :haproxy, :validate_failed],
          %{duplicate_backend_count: length(dups)},
          %{duplicate_backends: dups, host: node()}
        )

        Logger.error("HAProxy config validation failed — assembler frozen, reload skipped",
          duplicate_backends: dups,
          output: output
        )

        {:error, {:config_invalid, output}}
    end
  end

  # Scan an assembled config for `backend <name>` declarations that appear
  # more than once. Returns the offending names (sorted, unique) so a
  # validation failure can point straight at the cruft.
  defp duplicate_backends(path) do
    case Fusebox.FS.read_file(path) do
      {:ok, content} ->
        content
        |> String.split("\n")
        |> Enum.flat_map(fn line ->
          case Regex.run(~r/^\s*backend\s+(\S+)/, line) do
            [_, name] -> [name]
            _ -> []
          end
        end)
        |> Enum.frequencies()
        |> Enum.filter(fn {_name, count} -> count > 1 end)
        |> Enum.map(fn {name, _count} -> name end)
        |> Enum.sort()

      _ ->
        []
    end
  end

  # -- Runtime API integration --

  # Determine if we can use the Runtime API for this registration.
  # Returns true when:
  #   1. The Runtime API socket is available
  #   2. The backend already exists in HAProxy
  #   3. The domains (ROUTE lines) haven't changed — only servers differ
  defp can_use_runtime_api?(backend_name, old_snippet_result, new_snippet) do
    with true <- Fusebox.HAProxyRuntime.available?(),
         {:ok, backends} <- Fusebox.HAProxyRuntime.list_backends(),
         true <- backend_name in backends,
         {:ok, old_snippet} <- old_snippet_result,
         true <- extract_domains(old_snippet) == extract_domains(new_snippet),
         # B-229: only take the no-reload fast path when JUST server addresses
         # change (same set of stable labels). Adding or removing a server label
         # must go through a file reassemble + reload — a runtime `add server`
         # lands in `maint` with no health check (haproxy_runtime add_server has
         # no `check`/`state ready`), so a slot restored that way never serves.
         # That is the "backend stuck at one target after a roll" symptom: the
         # second replica's slot, dropped during the swap window, was re-added
         # via the runtime API and sat dead. A reload renders the full
         # `server … check` line and brings the restored slot up healthy. The
         # deriver re-fires every heartbeat, so once both replicas report :ok the
         # 2-server snippet differs from the on-disk 1-server set → reload →
         # both targets live again.
         true <- extract_server_labels(old_snippet) == extract_server_labels(new_snippet) do
      true
    else
      _ -> false
    end
  end

  # Stable server labels (s1/s2/srv<n>) declared in a snippet, sorted. Used to
  # decide whether a change is a pure address repoint (runtime fast path, no
  # reload) or a membership change (must reload — see can_use_runtime_api?/3).
  # Public (@doc false) only so the B-229 membership-vs-address distinction is
  # unit-testable; not part of the API.
  @doc false
  @spec extract_server_labels(String.t()) :: [String.t()]
  def extract_server_labels(snippet) do
    snippet
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&String.starts_with?(&1, "server "))
    |> Enum.map(fn line -> line |> String.split() |> Enum.at(1) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
  end

  # Extract domain list from ROUTE comment lines in a snippet.
  defp extract_domains(snippet) do
    snippet
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "# ROUTE:"))
    |> Enum.map(fn line ->
      [_, rest] = String.split(line, "# ROUTE: ", parts: 2)
      [domain, _] = String.split(rest, " -> ", parts: 2)
      String.trim(domain)
    end)
    |> Enum.sort()
  end

  # Sync servers for a backend via the Runtime API.
  # Builds the desired server list and calls HAProxyRuntime.sync_servers/2.
  defp sync_servers_via_runtime(backend_name, servers, health_check) do
    desired =
      servers
      |> Enum.reject(&is_nil/1)
      |> Enum.with_index()
      |> Enum.map(fn {url, idx} ->
        {host, port} = parse_server_url(url)
        {server_label(host, idx), host, port}
      end)
      # B-145 + B-229: same prefer-healthy dedup-by-label as the snippet path, so
      # the runtime server set matches the rendered snippet AND a transient
      # same-host swap window repoints `set server addr` onto the SERVING VM, not
      # the still-booting one. This path is the actual `set server addr` repoint
      # that raced HAProxy's check and 503'd tenant backends (2026-06-16).
      |> dedup_by_label(backend_name, health_check_path(health_check))
      |> Enum.map(fn {label, host, port} -> %{name: label, address: host, port: port} end)

    Fusebox.HAProxyRuntime.sync_servers(backend_name, desired)
  end

  # -- Helpers --

  defp resolve_servers(service_def) do
    servers = service_def[:servers] || service_def["servers"]

    cond do
      is_list(servers) && servers != [] ->
        servers

      # `servers: []` means no live replicas — return empty rather than
      # falling back to the address/port path with a nil address, which
      # produces "http://:port" → URI.parse gives host: nil → crash in
      # build_service_config at String.replace(nil, ...).
      is_list(servers) ->
        []

      true ->
        address = service_def[:address] || service_def["address"]
        port = service_def[:port] || service_def["port"]
        ["http://#{address}:#{port}"]
    end
  end

  defp parse_server_url(url) do
    uri = URI.parse(url)
    {uri.host, uri.port || 80}
  end

  defp snippet_path(service_id) do
    Path.join(@services_dir, "#{service_id}.cfg")
  end

  # Convert duration string like "5s" or "3s" to milliseconds for HAProxy.
  defp duration_to_ms(str) when is_binary(str) do
    cond do
      String.ends_with?(str, "ms") ->
        str

      String.ends_with?(str, "s") ->
        seconds = str |> String.trim_trailing("s") |> String.to_integer()
        "#{seconds * 1000}"

      String.ends_with?(str, "m") ->
        minutes = str |> String.trim_trailing("m") |> String.to_integer()
        "#{minutes * 60_000}"

      true ->
        str
    end
  end

  defp duration_to_ms(val), do: to_string(val)
end
