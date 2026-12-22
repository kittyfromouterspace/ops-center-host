defmodule Fusebox.HAProxyRuntime do
  @moduledoc """
  HAProxy Runtime API client via Unix domain socket.

  Allows adding/removing backend servers and changing their state
  without a full HAProxy reload. Used by `Fusebox.HAProxy` for
  incremental backend changes.

  HAProxy 2.8+ required. Socket path configured via
  `Application.get_env(:fusebox, :haproxy_runtime_socket, "/var/run/haproxy.sock")`.
  """

  require Logger

  @doc """
  Execute a raw command against the HAProxy Runtime API socket.
  Returns `{:ok, response}` or `{:error, reason}`.
  """
  @spec exec(String.t()) :: {:ok, String.t()} | {:error, term()}
  def exec(command) do
    socket_path = socket_path()

    try do
      # B-303: `timeout` is the 4th arg of connect/4, NOT a socket option. Passing it
      # in the options list made `:gen_tcp.connect/3` raise `:badarg` on EVERY call →
      # the B-280 meili pool ops silently failed. Options list = socket opts only.
      :gen_tcp.connect(
        {:local, socket_path},
        0,
        [active: false, packet: :raw, mode: :binary],
        5000
      )
      |> case do
        {:ok, sock} ->
          :gen_tcp.send(sock, "#{command}\n")
          result = recv_all(sock, "")
          :gen_tcp.close(sock)
          {:ok, result}

        {:error, reason} ->
          {:error, {:socket_connect_failed, reason}}
      end
    catch
      kind, reason ->
        {:error, {:socket_error, kind, reason}}
    end
  end

  @doc """
  Check if the Runtime API socket is reachable.
  """
  @spec available?() :: boolean()
  def available? do
    case exec("show info") do
      {:ok, _} -> true
      _ -> false
    end
  end

  @doc """
  List all backends known to HAProxy.
  Returns `{:ok, [backend_name]}` or `{:error, reason}`.
  """
  @spec list_backends() :: {:ok, [String.t()]} | {:error, term()}
  def list_backends do
    with {:ok, output} <- exec("show backend") do
      backends =
        output
        |> String.split("\n", trim: true)
        |> Enum.map(fn line ->
          # Format: "be_name 0 0 0"
          line
          |> String.split()
          |> List.first()
        end)
        |> Enum.reject(&is_nil/1)

      {:ok, backends}
    end
  end

  @doc """
  List servers in a backend.
  Returns `{:ok, [%{name: name, addr: addr, port: port, state: state}]}` or `{:error, reason}`.
  """
  @spec list_servers(String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_servers(backend) do
    with {:ok, output} <- exec("show servers state #{backend}") do
      servers =
        output
        |> String.split("\n", trim: true)
        |> Enum.reject(&String.starts_with?(&1, "#"))
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(&parse_server_line/1)
        |> Enum.reject(&is_nil/1)

      {:ok, servers}
    end
  end

  @doc false
  # Parse one `show servers state` data line into `%{name, addr, port, state}`.
  #
  # Field order (HAProxy state-file format v1):
  #   0 be_id · 1 be_name · 2 srv_id · 3 srv_name · 4 srv_addr · 5 srv_op_state ·
  #   6 srv_admin_state · 7 srv_uweight · 8 srv_iweight · 9 srv_time_since_last_change ·
  #   10 srv_check_status · 11 srv_check_result · 12 srv_check_health ·
  #   13 srv_check_state · 14 srv_agent_state · 15 bk_f_forced_id ·
  #   16 srv_f_forced_id · 17 srv_fqdn · 18 SRV_PORT · …
  #
  # srv_op_state (field 5) is the OPERATIONAL state — 0=STOPPED(down) 1=STARTING
  # 2=RUNNING(up) 3=STOPPING(drain). It NEVER encodes maintenance: a server in
  # maintenance is op_state 0 (STOPPED). Maintenance lives in srv_admin_state
  # (field 6), a bitfield.
  #
  # B-612: a `server-template … disabled` slot (the static-edge free pool) dumps
  # as op_state=0 with maintenance bits in admin_state — NEVER op_state=4. Deriving
  # `state` from op_state alone parsed every free slot as `:down`, so
  # `plan_slots`/`free_shortfall?` (which read `:maint` = FREE) saw ZERO free slots
  # and could never fill the pool → empty be_<slug> → 503.
  #
  # BUT free-detection reads the FMAINT bit (0x01) SPECIFICALLY, not the whole
  # maint mask. Verified live on HAProxy 3.2.9 against a real disabled pool:
  #   * FREE (fresh `disabled`):      op=0 admin=5 (FMAINT 0x01 | CMAINT 0x04)
  #   * SERVING (socket addr+ready):  op=2 admin=4 (CMAINT only — FMAINT cleared)
  #   * RELEASED (`set state maint`):  op=0 admin=5 (FMAINT | CMAINT)
  # A server-template `disabled` slot keeps CMAINT (0x04) for its ENTIRE life —
  # even while serving — so a mask that includes CMAINT would classify a live,
  # serving slot as FREE, and `plan_slots` would re-assign/duplicate it (the
  # 2026-07-14 canary's "duplicated a slot" churn). FMAINT is the true
  # free/serving discriminator: set on free + released, cleared on serving.
  #
  # srv_port is absolute field 18; after the head match peels the first 6, that is
  # `rest` index 12 (and srv_admin_state is `rest` index 0). A prior
  # `Enum.at(rest, 16)` read srv_check_addr (abs 22, "-"), so EVERY healthy server
  # parsed as port 0 — which made `resolvable_peer?` drop healthy peers from swap
  # merges (be_<slug> collapsing to one server mid-swap) and blinded the B-087
  # BackendRepointer (its `port > 0` guard skipped everything). Verified against a
  # live `show servers state be_my_app` dump.
  @spec parse_server_line(String.t()) :: map() | nil
  def parse_server_line(line) when is_binary(line) do
    case String.split(line) do
      [_be_id, _be_name, _srv_id, srv_name, srv_addr, srv_op_state | rest] ->
        %{
          name: srv_name,
          addr: srv_addr,
          port: parse_port(Enum.at(rest, 12)),
          state: slot_state(srv_op_state, Enum.at(rest, 0))
        }

      _ ->
        nil
    end
  end

  def parse_server_line(_), do: nil

  # ---- B-633: connection-aware drain (scur) ----

  @drain_poll_ms 500

  @doc """
  B-633: gracefully drain the server in `backend` currently serving `ip`, then
  wait until its in-flight sessions (`scur`) reach 0 or `budget_ms` elapses.

  Puts the server into HAProxy `:drain` (stops NEW traffic, keeps existing
  connections) and polls `scur`. Host-local (this HAProxy). Idempotent and
  no-op-safe: an unknown IP returns `:not_present`, an unreadable socket returns
  `:timeout` (never blocks past the budget, never blocks forever).

  Returns `:drained | :timeout | :not_present`.
  """
  @spec drain_ip(String.t(), String.t(), non_neg_integer()) ::
          :drained | :timeout | :not_present
  def drain_ip(backend, ip, budget_ms) do
    case server_name_for_ip(backend, ip) do
      nil ->
        :not_present

      name ->
        _ = set_server_state(backend, name, :drain)
        wait_drained(backend, name, budget_ms, System.monotonic_time(:millisecond))
    end
  end

  defp server_name_for_ip(backend, ip) do
    case list_servers(backend) do
      {:ok, servers} -> Enum.find_value(servers, fn s -> if s.addr == ip, do: s.name end)
      _ -> nil
    end
  end

  defp wait_drained(backend, name, budget_ms, started_at) do
    case server_scur(backend, name) do
      {:ok, 0} ->
        :drained

      {:ok, _n} ->
        if System.monotonic_time(:millisecond) - started_at >= budget_ms do
          :timeout
        else
          Process.sleep(@drain_poll_ms)
          wait_drained(backend, name, budget_ms, started_at)
        end

      {:error, _} ->
        # Can't observe sessions — don't block; proceed to reap (as today).
        :timeout
    end
  end

  @doc """
  Current session count (`scur`) for one server via `show stat`. `{:ok, 0}` when
  the server is absent from the dump (nothing to drain).
  """
  @spec server_scur(String.t(), String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def server_scur(backend, name) do
    with {:ok, output} <- exec("show stat") do
      scur =
        output
        |> String.split("\n", trim: true)
        |> Enum.find_value(0, &parse_stat_scur(&1, backend, name))

      {:ok, scur}
    end
  end

  @doc false
  # scur (current sessions) for the (backend, svname) row of a `show stat` CSV
  # dump, else nil. Field order: 0 pxname · 1 svname · 2 qcur · 3 qmax · 4 scur.
  # Public for tests.
  @spec parse_stat_scur(String.t(), String.t(), String.t()) :: non_neg_integer() | nil
  def parse_stat_scur(line, backend, svname) do
    case String.split(line, ",") do
      [^backend, ^svname, _qcur, _qmax, scur | _] ->
        case Integer.parse(scur) do
          {n, _} when n >= 0 -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # HAProxy srv_admin_state FMAINT bit (include/haproxy/server-t.h): "the server
  # was explicitly forced into maintenance". This is the FREE-slot marker — set on
  # a free/released server-template slot, cleared once the slot is socket-assigned
  # and serving. CMAINT (0x04, config `disabled`) is deliberately NOT in the mask:
  # it stays set on a server-template slot for life (incl. while serving), so
  # including it would mis-flag a live slot as FREE. DRAIN/RMAINT/HMAINT are also
  # excluded (a drained/DNS-broken slot is still ASSIGNED, not free).
  @srv_admf_fmaint 0x01

  # A slot forced into maintenance (FMAINT) is FREE (`:maint`), whatever its
  # op_state; otherwise the operational state governs.
  defp slot_state(op_state, admin_state) do
    if slot_free?(admin_state), do: :maint, else: server_state(op_state)
  end

  defp slot_free?(admin_state) when is_binary(admin_state) do
    case Integer.parse(admin_state) do
      {n, _} -> Bitwise.band(n, @srv_admf_fmaint) != 0
      :error -> false
    end
  end

  defp slot_free?(_), do: false

  # srv_port is "-" for a slot mid-`add server` (before it is configured); treat
  # that (and anything non-numeric) as 0 so `resolvable_peer?` still drops a
  # genuinely-transient peer.
  defp parse_port(p) when is_binary(p) do
    case Integer.parse(p) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp parse_port(_), do: 0

  @doc """
  Check if a server exists in a backend.
  """
  @spec server_exists?(String.t(), String.t()) :: boolean()
  def server_exists?(backend, server_name) do
    case list_servers(backend) do
      {:ok, servers} -> Enum.any?(servers, &(&1.name == server_name))
      _ -> false
    end
  end

  @doc """
  Add a server to a backend via Runtime API.

  ## Options

    * `:address` — Server IP/hostname (required)
    * `:port` — Server port (required)

  Returns `:ok` or `{:error, reason}`.
  """
  @spec add_server(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def add_server(backend, server_name, opts) do
    address = Keyword.fetch!(opts, :address)
    port = Keyword.fetch!(opts, :port)

    # HAProxy runtime `add server` takes the address POSITIONALLY (`<addr>:<port>`);
    # `addr <ip> port <port>` are `set server` keywords and made `add server` fail
    # with "unknown keyword" — so the runtime add path never worked and every
    # membership add fell back to a reload. A BARE add is also unsafe: it omits the
    # health check + per-server cookie the file carries (`server sN <ip> check
    # cookie sN`), so the new server would take traffic UNCHECKED (route to a
    # dead/booting VM) and break sticky affinity (the B-087 cafemanager sign-in
    # loop origin). Add it FULLY configured: `check` (inherits the backend's
    # `option httpchk` + `default-server inter/fall/rise`, so it stays DOWN until
    # it passes) and `cookie <name>`. Success ack is "New server registered.".
    cmd = "add server #{backend}/#{server_name} #{address}:#{port} check cookie #{server_name}"

    with {:ok, response} <- exec(cmd) do
      if server_op_ok?(response, "registered") do
        Logger.info(
          "HAProxyRuntime: added server #{backend}/#{server_name} at #{address}:#{port}"
        )

        :ok
      else
        {:error, {:add_server_failed, response}}
      end
    end
  end

  @doc """
  Remove a server from a backend via Runtime API.
  Returns `:ok` or `{:error, reason}`.
  """
  @spec del_server(String.t(), String.t()) :: :ok | {:error, term()}
  def del_server(backend, server_name) do
    cmd = "del server #{backend}/#{server_name}"

    with {:ok, response} <- exec(cmd) do
      # HAProxy acks a successful `del server` with "Server deleted." (not
      # "Done"/empty). Match the specific phrase: a del ERROR like "Only servers
      # in maintenance mode can be deleted." also contains the word "deleted".
      if server_op_ok?(response, "Server deleted") do
        Logger.info("HAProxyRuntime: removed server #{backend}/#{server_name}")
        :ok
      else
        {:error, {:del_server_failed, response}}
      end
    end
  end

  @doc """
  Set a server's state.

  States: `:ready`, `:drain`, `:maint`
  Returns `:ok` or `{:error, reason}`.
  """
  @spec set_server_state(String.t(), String.t(), :ready | :drain | :maint) ::
          :ok | {:error, term()}
  def set_server_state(backend, server_name, state) do
    state_str = Atom.to_string(state)
    cmd = "set server #{backend}/#{server_name} state #{state_str}"

    with {:ok, response} <- exec(cmd) do
      # HAProxy 3.2.9 acks a successful `set server state` with a bare newline —
      # trim before the empty check (the old `response == ""` rejected "\n" and
      # made every socket slot assign report {:set_state_failed, "\n"} even though
      # the state DID change → sync_slots spuriously errored every tick). B-612.
      if String.trim(response) == "" || String.contains?(response, "Done") do
        Logger.debug("HAProxyRuntime: set #{backend}/#{server_name} state=#{state}")
        :ok
      else
        {:error, {:set_state_failed, response}}
      end
    end
  end

  @doc """
  Set a server's address (for live address changes without reload).
  Returns `:ok` or `{:error, reason}`.
  """
  @spec set_server_address(String.t(), String.t(), String.t(), pos_integer()) ::
          :ok | {:error, term()}
  def set_server_address(backend, server_name, address, port) do
    cmd = "set server #{backend}/#{server_name} addr #{address} port #{port}"

    with {:ok, response} <- exec(cmd) do
      if address_change_ok?(response) do
        Logger.info("HAProxyRuntime: updated #{backend}/#{server_name} to #{address}:#{port}")

        :ok
      else
        {:error, {:set_address_failed, response}}
      end
    end
  end

  @doc false
  # HAProxy acknowledges a successful `set server <b>/<s> addr` with
  # "IP changed from '<old>' to '<new>' by 'stats socket command'" — NOT "Done"
  # or an empty string. The old `"Done" || ""` check therefore classified a
  # SUCCESSFUL address change as a failure: the B-087 BackendRepointer logged a
  # false warning on repoints that actually landed, and — worse — `sync_servers`
  # propagated the false error so `register_service` fell back to a full HAProxy
  # reload during swaps (a reload resets every backend's servers to checking-DOWN
  # for ~rise*inter → the transient both-domain 503 blip class). Accept the
  # addr-change ack (and still tolerate "Done"/empty for forward-compat). A real
  # failure ("No such server", "not found", …) carries none of these.
  #
  # B-621: HAProxy replies "nothing changed\n\n" when the addr is ALREADY the
  # target — an idempotent SUCCESS, not a failure. This bites the static-edge
  # slot re-fill: on a same-IP swap/recycle, fusebox RELEASES a slot (set maint)
  # but the slot RETAINS its old addr, so re-assigning that same IP replies
  # "nothing changed"; the old error classification aborted `apply_slot_op` before
  # `set server state ready`, leaving the slot stuck in MAINT with a healthy VM
  # behind it (host5 wiki recycle, 2026-07-15). Treat it as OK so the assign
  # proceeds to enable the slot.
  @spec address_change_ok?(String.t()) :: boolean()
  def address_change_ok?(response) when is_binary(response),
    do: server_op_ok?(response, "IP changed") or String.contains?(response, "nothing changed")

  @doc false
  # A HAProxy Runtime API server op succeeded. Success acks are inconsistent per
  # command — empty, "Done.", "New server registered.", "Server deleted.",
  # "IP changed …" — so each caller passes its command's specific success phrase.
  # Empty and "Done" are accepted for forward-compat; a real error ("No such
  # server", "unknown keyword", "already used", …) matches none of these. The
  # phrase must be specific enough not to appear in an error (e.g. "Server
  # deleted", not the bare word "deleted").
  @spec server_op_ok?(String.t(), String.t()) :: boolean()
  def server_op_ok?(response, success_phrase)
      when is_binary(response) and is_binary(success_phrase) do
    trimmed = String.trim(response)

    trimmed == "" or String.contains?(trimmed, "Done") or
      String.contains?(trimmed, success_phrase)
  end

  @doc """
  Set a server's weight.
  Returns `:ok` or `{:error, reason}`.
  """
  @spec set_server_weight(String.t(), String.t(), non_neg_integer()) ::
          :ok | {:error, term()}
  def set_server_weight(backend, server_name, weight) do
    cmd = "set server #{backend}/#{server_name} weight #{weight}"

    with {:ok, response} <- exec(cmd) do
      # trim before the empty check — HAProxy 3.2.9 acks with a bare newline (B-612).
      if String.trim(response) == "" || String.contains?(response, "Done") do
        Logger.debug("HAProxyRuntime: set #{backend}/#{server_name} weight=#{weight}")
        :ok
      else
        {:error, {:set_weight_failed, response}}
      end
    end
  end

  @doc """
  Sync the server list for a backend to match the desired servers.

  Given a list of desired servers `[%{name: name, address: addr, port: port}]`,
  this will:
  1. Add servers that don't exist
  2. Update addresses of existing servers that changed
  3. Remove servers that are no longer desired

  Returns `:ok` or `{:error, reason}`.
  """
  # B-979: a plan the never-drop-last-UP guard DEFERRED is work this call did not
  # do. Returning a bare `:ok` for it is what wedged `be_ops_center` on host5 on
  # 2026-08-07: both slots needed an in-place flip in the same tick, `plan_sync`
  # correctly held both (no untouched UP survivor), the empty op list produced
  # `:ok` in 1 ms with no log line at all — and `register_service` then persisted
  # the new snippet to disk as if it had landed. From that point the on-disk file
  # claimed a convergence the running HAProxy did not have, and the content-diff
  # no-op guard suppressed every one of the next 20 retries. Deferral is the right
  # DECISION; reporting it as success is the defect. Say so, and let the caller
  # decide (it must not persist the snippet, and it must not tell OpsCenter the
  # edge converged).
  @spec sync_servers(String.t(), [map()]) :: :ok | {:error, term()}
  def sync_servers(backend, desired_servers) do
    with {:ok, existing} <- list_servers(backend) do
      {ops, deferred} = plan_sync_deferred(existing, desired_servers)

      applied =
        ops
        |> Enum.map(&apply_sync_op(backend, &1))
        |> Enum.find(:ok, &match?({:error, _}, &1))

      case {applied, deferred} do
        {:ok, []} ->
          :ok

        {:ok, held} ->
          Logger.warning(
            "HAProxyRuntime.sync_servers: #{backend} DEFERRED #{length(held)} op(s) " <>
              "#{inspect(held)} — applying them would have left zero UP servers " <>
              "(never-drop-last-UP, B-598). The backend is NOT at the desired set; " <>
              "the caller must retry rather than record this as converged (B-979)."
          )

          {:error, {:deferred, held}}

        {{:error, _} = err, _} ->
          err
      end
    end
  end

  @typedoc false
  @type sync_op ::
          {:add, String.t(), String.t(), non_neg_integer()}
          | {:update, String.t(), String.t(), non_neg_integer()}
          | {:del, String.t()}

  @doc false
  # Pure make-before-break planner (B-598). Given the CURRENT server slots (each
  # with a `:state` atom from `show servers state`) and the DESIRED set, returns
  # the ordered runtime ops to apply.
  #
  # Invariant — NEVER-DROP-LAST-UP: never REMOVE or in-place-FLIP the last
  # currently-UP server. An in-place `set server addr` resets the slot's health
  # check (it goes DOWN until it passes `rise`), so flipping the last UP slot is
  # as dangerous as deleting it — under a burst where every host's slot is
  # touched at once the backend hits zero UP → `NOSRV` 503 (the 2026-07-14 12:57
  # myapp event). Adds are pure capacity and always proceed; removes/flips
  # that would strand zero UP are DEFERRED to a later tick (the caller reconciles
  # periodically + idempotently, so once a replacement comes UP the old slot is
  # reaped then). Ordered add → update → del so a new member is registered before
  # an old one is disturbed.
  @spec plan_sync([map()], [map()]) :: [sync_op()]
  def plan_sync(existing, desired), do: existing |> plan_sync_deferred(desired) |> elem(0)

  @doc false
  # B-979: the same planner, but returning `{ops_to_apply, ops_held_back}` so the
  # caller can tell "nothing to do" from "I declined to do it this tick". Both are
  # an empty op list; only one of them means the backend is converged.
  @spec plan_sync_deferred([map()], [map()]) :: {[sync_op()], [sync_op()]}
  def plan_sync_deferred(existing, desired) do
    existing_map = Map.new(existing, &{&1.name, &1})
    desired_map = Map.new(desired, &{&1.name, &1})

    to_add =
      desired
      |> Enum.reject(&Map.has_key?(existing_map, &1.name))
      |> Enum.map(&{:add, &1.name, &1.address, &1.port})

    to_update =
      desired
      |> Enum.filter(fn srv ->
        case existing_map[srv.name] do
          %{addr: addr, port: port} -> addr != srv.address or port != srv.port
          _ -> false
        end
      end)
      |> Enum.map(&{:update, &1.name, &1.address, &1.port})

    to_remove =
      existing
      |> Enum.reject(&Map.has_key?(desired_map, &1.name))
      |> Enum.map(&{:del, &1.name})

    up_names = for s <- existing, s.state == :up, into: MapSet.new(), do: s.name
    disturbed = MapSet.new(Enum.map(to_update ++ to_remove, &op_name/1))
    survivors = MapSet.difference(up_names, disturbed)

    # Would this plan touch EVERY currently-UP server, leaving no untouched UP
    # survivor? Then hold the UP-touching removes/flips this tick (defer them).
    strand? = MapSet.size(up_names) > 0 and MapSet.size(survivors) == 0

    {kept_update, kept_remove, held} =
      if strand? do
        {held_update, ok_update} =
          Enum.split_with(to_update, &MapSet.member?(up_names, op_name(&1)))

        {held_remove, ok_remove} =
          Enum.split_with(to_remove, &MapSet.member?(up_names, op_name(&1)))

        {ok_update, ok_remove, held_update ++ held_remove}
      else
        {to_update, to_remove, []}
      end

    {to_add ++ kept_update ++ kept_remove, held}
  end

  defp op_name({:add, name, _addr, _port}), do: name
  defp op_name({:update, name, _addr, _port}), do: name
  defp op_name({:del, name}), do: name

  defp apply_sync_op(backend, {:add, name, addr, port}),
    do: add_server(backend, name, address: addr, port: port)

  defp apply_sync_op(backend, {:update, name, addr, port}),
    do: set_server_address(backend, name, addr, port)

  defp apply_sync_op(backend, {:del, name}), do: del_server(backend, name)

  # ── B-603: server-template slot membership (the static-edge runtime model) ───
  #
  # In the static edge (B-602), each tenant `be_<slug>` is a fixed pool of
  # `server-template` slots (`srv1..srvN`) declared in the Ansible config,
  # initially DISABLED (state `:maint`). fusebox never writes the file or reloads
  # haproxy; it only ASSIGNS live VM IPs to free slots and RELEASES slots whose VM
  # is gone, over the runtime socket. A swap is then a socket op (no reload) and a
  # fusebox restart is a re-sync (no haproxy restart) — the B-599 goal.
  #
  # Unlike `plan_sync`, there is NO in-place address flip: a new VM takes a FREE
  # slot (assign), a gone VM's slot is freed (release). So a serving slot's health
  # is never reset. Make-before-break + never-drop-last-UP are preserved.

  @typedoc false
  @type slot_op :: {:assign, String.t(), String.t()} | {:release, String.t()}

  @doc """
  Sync a tenant backend's server-template slots to `desired_ips` over the runtime
  socket: assign each desired IP to a free (`:maint`) slot and release slots whose
  IP is no longer desired — make-before-break, never dropping the last UP slot.
  No file write, no reload.
  """
  @spec sync_slots(String.t(), [String.t()], non_neg_integer()) :: :ok | {:error, term()}
  def sync_slots(backend, desired_ips, port) do
    with {:ok, slots} <- list_servers(backend) do
      if free_shortfall?(slots, desired_ips) do
        Logger.warning(
          "HAProxyRuntime.sync_slots: #{backend} has no free slot for a new VM — " <>
            "server-template pool too small (raise haproxy_backend_slots)"
        )
      end

      slots
      |> plan_slots(desired_ips)
      |> Enum.map(&apply_slot_op(backend, &1, port))
      |> Enum.find(:ok, &match?({:error, _}, &1))
    end
  end

  @doc false
  # Pure make-before-break planner for server-template slots. `slots` is the full
  # pool (`list_servers`: name/addr/state); a `:maint` slot is FREE, any other
  # state is ASSIGNED to its addr. `:maint` reflects the srv_admin_state MAINT bit
  # (B-612) — a `disabled` config slot parses `:maint`, not `:down`. `desired_ips`
  # is the health-gated live web-VM
  # set. Returns ordered ops (assigns FIRST): a desired IP with no slot takes a
  # free slot; a slot whose IP is not desired is released — UNLESS releasing it
  # would leave the backend with zero UP slots (defer to a later tick so a
  # replacement comes UP first). No in-place addr change.
  @spec plan_slots([map()], [String.t()]) :: [slot_op()]
  def plan_slots(slots, desired_ips) do
    desired = MapSet.new(desired_ips)

    # B-621: DEDUP first. Repeated deploy churn + concurrent sync_slots (the 30s
    # tick, the VM-start hook, and haproxy_converge can all fire close together)
    # can leave MORE THAN ONE non-maint slot pointing at the same addr — the fixed
    # pool then leaks slots to stale copies (observed be_my_app with .104.66 on
    # srv2/srv3/srv4). Keep ONE slot per addr (prefer an UP one), release the rest.
    live = for s <- slots, s.state != :maint, do: s
    {kept, dup_releases} = dedup_slots(live)

    assigned = for s <- kept, into: %{}, do: {s.addr, s.name}
    free = for s <- slots, s.state == :maint, do: s.name
    up_ips = MapSet.new(for s <- kept, s.state == :up, do: s.addr)

    new_ips =
      desired_ips
      |> Enum.uniq()
      |> Enum.reject(&Map.has_key?(assigned, &1))

    {assigns, _left} =
      Enum.reduce(new_ips, {[], free}, fn ip, {ops, free_slots} ->
        case free_slots do
          [slot | rest] -> {[{:assign, slot, ip} | ops], rest}
          [] -> {ops, []}
        end
      end)

    stale = for {ip, name} <- assigned, not MapSet.member?(desired, ip), do: {ip, name}
    stale_ips = MapSet.new(for {ip, _name} <- stale, do: ip)

    # never-drop-last-UP: if EVERY currently-UP slot is stale, hold the UP ones.
    strand? = MapSet.size(up_ips) > 0 and MapSet.size(MapSet.difference(up_ips, stale_ips)) == 0

    releases =
      for {ip, name} <- stale, not (strand? and MapSet.member?(up_ips, ip)), do: {:release, name}

    Enum.reverse(assigns) ++ releases ++ dup_releases
  end

  # Group non-maint slots by addr; keep the best (an UP one, else the first) per
  # addr, and return `{kept_slots, [{:release, name}]}` for every extra copy. A
  # single slot per addr → no releases (unchanged behaviour). Releasing a duplicate
  # never strands the backend: the kept slot (preferring UP) stays.
  defp dedup_slots(live) do
    live
    |> Enum.group_by(& &1.addr)
    |> Enum.reduce({[], []}, fn {_addr, group}, {kept, rel} ->
      case group do
        [single] ->
          {[single | kept], rel}

        many ->
          best = Enum.find(many, hd(many), &(&1.state == :up))
          extras = for s <- many, s.name != best.name, do: {:release, s.name}
          {[best | kept], extras ++ rel}
      end
    end)
  end

  defp free_shortfall?(slots, desired_ips) do
    assigned = for s <- slots, s.state != :maint, into: MapSet.new(), do: s.addr
    free = Enum.count(slots, &(&1.state == :maint))
    needed = Enum.count(Enum.uniq(desired_ips), &(not MapSet.member?(assigned, &1)))
    needed > free
  end

  # assign = point a FREE slot at the IP, THEN enable it (health-checks the new
  # addr, comes UP on its own). release = maintenance (frees the slot for reuse).
  defp apply_slot_op(backend, {:assign, slot, ip}, port) do
    with :ok <- set_server_address(backend, slot, ip, port) do
      set_server_state(backend, slot, :ready)
    end
  end

  defp apply_slot_op(backend, {:release, slot}, _port),
    do: set_server_state(backend, slot, :maint)

  # ── B-604: runtime domain → backend routing MAP ─────────────────────────────
  #
  # In the static edge the frontend routes with `use_backend … map(domains.map)`.
  # ops_center keeps the map current over the socket (no per-domain snippet file,
  # no reload) via `sync_domain_map/2`: reconcile the live map to the desired
  # `domain => be_<slug>` set. A domainless project simply has no entries.

  @typedoc false
  @type map_op ::
          {:add, String.t(), String.t()} | {:set, String.t(), String.t()} | {:del, String.t()}

  @doc """
  Read a runtime map file's entries as `%{key => value}`.
  """
  @spec list_map(String.t()) :: {:ok, %{optional(String.t()) => String.t()}} | {:error, term()}
  def list_map(mapfile) do
    with {:ok, output} <- exec("show map #{mapfile}") do
      entries =
        output
        |> String.split("\n", trim: true)
        |> Enum.reduce(%{}, fn line, acc ->
          # "<ref> <key> <value>" — ref is a 0x… pointer id
          case String.split(line, " ", parts: 3) do
            [_ref, key, value] -> Map.put(acc, key, String.trim(value))
            _ -> acc
          end
        end)

      {:ok, entries}
    end
  end

  @doc """
  Reconcile a map to `desired` (`key => backend`): persist it to the map file,
  then add new keys, update changed values and delete removed keys over the
  socket. No reload.

  B-13: the file is written first, and even when the socket is down. HAProxy
  reads the file on every reload (every deploy on the file-model edge); a
  runtime-only map came back empty until the next sync.
  """
  @spec sync_domain_map(String.t(), [{String.t(), String.t()}] | map()) :: :ok | {:error, term()}
  def sync_domain_map(mapfile, desired) do
    desired = Map.new(desired)

    with :ok <- persist_map(mapfile, desired),
         {:ok, current} <- list_map(mapfile) do
      current
      |> plan_map(desired)
      |> Enum.map(&apply_map_op(mapfile, &1))
      |> Enum.find(:ok, &match?({:error, _}, &1))
    end
  end

  # In place, like haproxy.cfg: fusebox owns the map file, root owns
  # /etc/haproxy (no tmp + rename there). Unchanged content is not rewritten.
  defp persist_map(mapfile, desired) do
    content = map_file_content(desired)

    with :ok <- Fusebox.FS.validate_path(mapfile) do
      case File.read(mapfile) do
        {:ok, ^content} -> :ok
        _ -> Fusebox.FS.write_file(mapfile, content)
      end
    end
  end

  @doc false
  # Pure: the map file body, sorted by key. Public for tests.
  @spec map_file_content(map()) :: String.t()
  def map_file_content(desired) do
    body = for {k, v} <- Enum.sort(desired), do: "#{k} #{v}\n"

    IO.iodata_to_binary([
      "# key -> backend (maintained by fusebox for ops_center; do not edit)\n" | body
    ])
  end

  @doc false
  # Pure: reconcile `current` map entries to `desired`. Adds/sets before dels.
  # Public for tests.
  @spec plan_map(map(), map()) :: [map_op()]
  def plan_map(current, desired) do
    adds = for {k, v} <- desired, not Map.has_key?(current, k), do: {:add, k, v}
    sets = for {k, v} <- desired, Map.get(current, k) not in [nil, v], do: {:set, k, v}
    dels = for {k, _v} <- current, not Map.has_key?(desired, k), do: {:del, k}
    adds ++ sets ++ dels
  end

  defp apply_map_op(mapfile, {:add, k, v}), do: run_map("add map #{mapfile} #{k} #{v}")
  defp apply_map_op(mapfile, {:set, k, v}), do: run_map("set map #{mapfile} #{k} #{v}")
  defp apply_map_op(mapfile, {:del, k}), do: run_map("del map #{mapfile} #{k}")

  defp run_map(cmd) do
    with {:ok, response} <- exec(cmd) do
      case String.trim(response) do
        "" -> :ok
        r -> if String.contains?(r, "Done"), do: :ok, else: {:error, {:map_op_failed, cmd, r}}
      end
    end
  end

  @doc """
  Path to the HAProxy Runtime API Unix socket.
  """
  @spec socket_path() :: String.t()
  def socket_path do
    Application.get_env(:fusebox, :haproxy_runtime_socket, "/var/run/haproxy.sock")
  end

  # -- Internal helpers --

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2000) do
      {:ok, data} -> recv_all(sock, acc <> data)
      {:error, :closed} -> acc
      {:error, :timeout} -> acc
      {:error, _} -> acc
    end
  end

  defp server_state("0"), do: :down
  defp server_state("1"), do: :going_down
  defp server_state("2"), do: :up
  defp server_state("3"), do: :drain
  defp server_state("4"), do: :maint
  defp server_state("5"), do: :new
  defp server_state(_), do: :unknown
end
