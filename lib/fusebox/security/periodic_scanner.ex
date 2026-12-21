defmodule Fusebox.Security.PeriodicScanner do
  @moduledoc """
  Single GenServer that runs five security scan functions every 60 seconds.

  Scans:
  1. process_scan/1 — diff KernelTruth.scan/0 against whitelist
  2. network_scan/0 — parse /proc/net/tcp{,6} for unexpected listeners
  3. file_integrity_scan/1 — SHA-256 hash critical files vs Mnesia baseline
  4. ssh_auth_scan/1 — parse /var/log/auth.log for brute-force detection
  5. config_drift_scan/2 — compare on-disk config to declared reference

  All scan functions emit SecurityEvent structs to EventBuffer.
  State persisted in Mnesia (FIM baseline, SSH auth offsets).
  """

  use GenServer

  require Logger

  alias Fusebox.DB
  alias Fusebox.KernelTruth
  alias Fusebox.Security.Event
  alias Fusebox.Security.EventBuffer

  @tick_interval_ms 60_000
  @whitelist_path "/etc/fusebox/security/process_whitelist.json"
  @declared_state_dir "/etc/fusebox/security/declared_state"
  @baseline_version_path "/etc/fusebox/security/baseline_version"
  @auth_log_path "/var/log/auth.log"

  # B-148: `/etc/haproxy/haproxy.cfg` is deliberately NOT FIM-baselined. It is
  # fusebox-DERIVED output — reassembled from `services.d/*` on every swap /
  # OpsCenterBackendPump tick and atomically reloaded, so it legitimately
  # changes many times a deploy (a `host_file_integrity_drift` on every swap,
  # pure shadow noise). FIM also gives it ~no real protection: fusebox is the
  # authoritative writer, so any out-of-band edit is auto-reverted on the next
  # assemble. We keep the AUTHORITATIVE, static, security-sensitive configs
  # baselined (ssh/sudoers/nftables/wg/passwd/shadow/fusebox-env); routing
  # inputs are covered by fusebox being their single writer, not by hashing a
  # regenerated artifact.
  @fim_paths [
    "/etc/passwd",
    "/etc/shadow",
    "/etc/ssh/sshd_config",
    "/etc/sudoers",
    "/etc/nftables.conf",
    "/etc/fusebox/env",
    "/etc/wireguard/wg0.conf",
    # B-5119: the guest resolver's config (Ansible role `unbound`). A hand
    # edit changes what every VM on the host resolves with.
    "/etc/unbound/unbound.conf",
    "/etc/systemd/system/unbound.service.d/restart.conf"
  ]

  @doc false
  def fim_paths, do: @fim_paths

  # B-851: the two Falco RULE files are watched here too.
  #
  # They are the definition of what this host considers suspicious, and until now
  # nothing compared them to anything. `falcoctl-artifact-follow` — masked by
  # Ansible but running anyway for five weeks (B-836) — had silently rewritten
  # the stock ruleset on three of four hosts before it was stopped. An updater
  # changing the detection rules unattended is precisely the event a config-drift
  # scan exists to catch, and this scanner was already running past the files it
  # was happening to.
  #
  # Both are deployed by the `falco` Ansible role, so their declared reference is
  # the repo's own content rather than a snapshot of whatever was live at the last
  # run — drift here means something changed the rules OUTSIDE Ansible.
  #
  # The second element is the file name under @declared_state_dir, as the `falco`
  # Ansible role writes it. Until 2026-12-20 the first three were absolute paths:
  # the reference was never found, so their drift was never reported (B-5040).
  # wg0.conf is not listed: it is root-only (0600), so the agent cannot read it.
  @config_drift_paths [
    {"/etc/nftables.conf", "nftables.conf"},
    {"/etc/ssh/sshd_config", "sshd_config"},
    {"/etc/falco/falco_rules.yaml", "falco_rules.yaml"},
    {"/etc/falco/rules.d/firecracker-host.yaml", "falco-firecracker-host.yaml"}
  ]

  @ssh_brute_thresholds [
    {300, 5, :warning},
    {1800, 20, :critical},
    {3600, 50, :critical}
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    schedule_tick()

    {:ok,
     %{whitelist: load_whitelist(), last_baseline_version: nil, process_suspects: MapSet.new()}}
  end

  @impl true
  def handle_info(:tick, state) do
    start_ms = System.monotonic_time(:millisecond)

    {process_events, suspects} =
      state.whitelist
      |> process_scan()
      |> confirm_unexpected(Map.get(state, :process_suspects, MapSet.new()))

    events =
      process_events ++
        network_scan() ++
        file_integrity_scan(state.last_baseline_version) ++
        ssh_auth_scan() ++
        config_drift_scan()

    Fusebox.Security.ArtifactScanner.scan()

    for event <- events do
      EventBuffer.ingest(event)
    end

    elapsed = System.monotonic_time(:millisecond) - start_ms

    :telemetry.execute(
      [:fusebox, :security, :scan_complete],
      %{duration_ms: elapsed, event_count: length(events)},
      %{node: node()}
    )

    new_version = read_baseline_version()
    schedule_tick()

    {:noreply,
     state |> Map.put(:last_baseline_version, new_version) |> Map.put(:process_suspects, suspects)}
  end

  # ── Process Scan ────────────────────────────────────────────────────

  def process_scan(whitelist) do
    flag_unexpected(KernelTruth.scan(), whitelist, known_vm_names())
  rescue
    e ->
      Logger.warning("PeriodicScanner: process_scan failed: #{Exception.message(e)}")
      []
  end

  # B-148: `KernelTruth.scan/0` returns ONLY `firecracker --id <name>` processes,
  # so every entry here is a firecracker VM. Their `--id` is `<slug>-<hash>` (the
  # hash varies per deploy — manifest §1.3/B-120), which a static binary
  # whitelist can never match → a `host_unexpected_process` on every running VM,
  # every deploy (pure shadow noise that desensitises the security tier — B-148).
  # A firecracker VM that fusebox is tracking (`Fusebox.VM.list/0`) is legitimate
  # by definition; only a firecracker process fusebox does NOT know about is a
  # genuine rogue VM worth flagging. This is spoof-proof — KernelTruth already
  # confirmed it's a firecracker process, and we cross-check ownership against
  # fusebox's own VM registry rather than loosening the match to a name pattern.
  @doc false
  def flag_unexpected(processes, whitelist, known_vms) do
    whitelist_set =
      whitelist
      |> Enum.map(&String.trim/1)
      |> MapSet.new()

    processes
    |> Enum.reject(fn proc ->
      basename = Path.basename(proc.name)

      MapSet.member?(whitelist_set, proc.name) or
        MapSet.member?(whitelist_set, basename) or
        MapSet.member?(known_vms, proc.name)
    end)
    |> Enum.map(fn proc ->
      %Event{
        source: :process_scan,
        severity: :warning,
        rule: "unexpected_process_on_host",
        message: "Unexpected process: #{proc.name} (pid=#{proc.pid})",
        host: hostname(),
        timestamp: DateTime.utc_now(),
        metadata: %{"process_name" => proc.name, "pid" => proc.pid}
      }
    end)
  end

  @doc """
  Report an unexpected process only when the previous scan saw it too (pure).

  Returns `{events_to_report, suspects_for_next_scan}`, where the suspects are
  the `{name, pid}` of every event in this scan. An unknown firecracker process
  is reported on its SECOND consecutive sighting (one tick, 60 s, later).

  The single-sighting cases are our own VMs in a window where fusebox does not
  yet list them: right after a fusebox restart, before running VMs are
  re-adopted. 2026-10-20/21 raised four security-tier alerts for
  worker-app / my-app VMs during deploys, each clear a minute later. A rogue
  VM is still a firecracker process fusebox does not track one scan later, so it
  is still reported, 60 s later.
  """
  @spec confirm_unexpected([Event.t()], MapSet.t()) :: {[Event.t()], MapSet.t()}
  def confirm_unexpected(events, previous_suspects) do
    current = MapSet.new(events, &suspect_key/1)
    {Enum.filter(events, &MapSet.member?(previous_suspects, suspect_key(&1))), current}
  end

  defp suspect_key(%Event{metadata: m}), do: {m["process_name"], m["pid"]}

  # The set of VM names fusebox is currently managing, read from the instance
  # registry. Every `Fusebox.VM.Instance` registers its name there when it
  # starts (`via/1`), so this never calls into the instance. The previous
  # `Fusebox.VM.list/0` made a 5 s `:get_state` call per VM and dropped any VM
  # that did not answer, which is every VM busy booting. Those VMs were then
  # flagged as rogue on every deploy.
  #
  # Fail-safe: any error returns the empty set, degrading to the pre-B-148
  # behaviour (flag the VM) rather than blinding the scan — never the reverse.
  defp known_vm_names do
    Fusebox.VMInstanceRegistry
    |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  rescue
    _ -> MapSet.new()
  end

  # ── Network Scan ────────────────────────────────────────────────────

  # Every TCP port a host of the standard stack legitimately listens on. The
  # check is per port, whatever the bind address. Add a port here in the same
  # change that adds the listener; the admin SSH port comes from
  # `:host_ssh_port`, site-specific extras from `:expected_listener_ports_extra`.
  @expected_listener_ports MapSet.new(
                             [
                               # systemd-resolved loopback stubs (the host's own lookups) and
                               # unbound on the fc-bridge gateway for guests (B-5119)
                               53,
                               # haproxy edge
                               80,
                               443,
                               # epmd for fusebox distribution
                               4369,
                               # patroni raft
                               5010,
                               # victorialogs store syslog intake on the WG address
                               5140,
                               # postgres (loopback + WG)
                               5432,
                               # pgbouncer (loopback + fc-bridge)
                               6432,
                               # haproxy: postgres leader frontend on the fc-bridge (6433),
                               # local pg frontend (6543)
                               6433,
                               6543,
                               # haproxy meilisearch frontend + the meilisearch backend
                               7700,
                               7701,
                               # patroni REST API on the WG address
                               8008,
                               # haproxy stats/prometheus on loopback
                               8404,
                               8405,
                               # falco embedded webserver on loopback
                               8765,
                               # office-{cn,es}-pull-tunnel ssh forwards (host4 only)
                               8873,
                               8874,
                               # fusebox HTTP API on the fc-bridge
                               9090,
                               # victorialogs insert-only frontend + authenticated store (B-3079)
                               9428,
                               9429
                             ] ++
                               Enum.to_list(9200..9210) ++
                               Enum.to_list(9300..9310)
                           )

  @doc false
  def expected_listener_ports do
    extra =
      :fusebox
      |> Application.get_env(:expected_listener_ports_extra, [])
      |> List.wrap()
      |> Enum.filter(&is_integer/1)

    @expected_listener_ports
    |> MapSet.put(Fusebox.Config.host_ssh_port())
    |> MapSet.union(MapSet.new(extra))
  end

  # Listeners, plus the outbound check (Fusebox.Security.Outbound): only
  # connections the host opened, matched against a configured destination
  # allowlist on parsed addresses. Log-only unless FUSEBOX_OUTBOUND_CHECK=alert.
  def network_scan do
    entries = parse_proc_net("/proc/net/tcp") ++ parse_proc_net("/proc/net/tcp6")
    unexpected_listener_events(entries) ++ Fusebox.Security.Outbound.scan(entries)
  rescue
    e ->
      Logger.warning("PeriodicScanner: network_scan failed: #{Exception.message(e)}")
      []
  end

  @doc false
  def unexpected_listener_events(entries) do
    expected = expected_listener_ports()

    entries
    |> Enum.filter(fn %{state: st} -> st == "0A" end)
    |> Enum.reject(fn %{local_port: port} -> MapSet.member?(expected, port) end)
    |> Enum.uniq_by(fn %{local_port: port} -> port end)
    |> Enum.map(fn entry ->
      %Event{
        source: :network_scan,
        severity: :warning,
        rule: "host_new_listener",
        message:
          "Unexpected listener on port #{entry.local_port} (#{format_ip(entry.local_addr)})",
        host: hostname(),
        timestamp: DateTime.utc_now(),
        metadata: %{
          "local_port" => entry.local_port,
          "local_addr" => format_ip(entry.local_addr),
          "protocol" => "tcp"
        }
      }
    end)
  end

  # ── File Integrity Scan ─────────────────────────────────────────────

  def file_integrity_scan(last_version) do
    current_version = read_baseline_version()

    if current_version != last_version and last_version != nil do
      clear_fim_baseline()
    end

    events =
      @fim_paths
      |> Enum.flat_map(&scan_fim_path/1)

    events
  rescue
    e ->
      Logger.warning("PeriodicScanner: file_integrity_scan failed: #{Exception.message(e)}")
      []
  catch
    :exit, reason ->
      Logger.warning("PeriodicScanner: file_integrity_scan failed (exit): #{inspect(reason)}")
      []
  end

  defp scan_fim_path(path) do
    case File.read(path) do
      {:ok, contents} ->
        scan_fim_existing(path, contents)

      {:error, _} ->
        scan_fim_removed(path)
    end
  end

  defp scan_fim_existing(path, contents) do
    case File.stat(path) do
      {:ok, stat} ->
        sha256 =
          :crypto.hash(:sha256, contents)
          |> Base.encode16(case: :lower)

        record =
          {:fim_baseline, path, sha256, stat.mode, stat.uid, stat.gid, stat.size, stat.mtime}

        case DB.read(:fim_baseline, path) do
          [{:fim_baseline, ^path, ^sha256, mode, uid, gid, size, mtime}]
          when {mode, uid, gid, size, mtime} ==
                 {stat.mode, stat.uid, stat.gid, stat.size, stat.mtime} ->
            []

          [{:fim_baseline, ^path, old_sha, _mode, _uid, _gid, _size, _mtime}] ->
            DB.write(:fim_baseline, record)

            if old_sha == sha256 do
              []
            else
              [
                fim_event(path, "File changed: #{path}", %{
                  "old_sha256" => old_sha,
                  "new_sha256" => sha256
                })
              ]
            end

          [] ->
            DB.write(:fim_baseline, record)
            []
        end

      {:error, _} ->
        []
    end
  end

  defp scan_fim_removed(path) do
    case DB.read(:fim_baseline, path) do
      [{:fim_baseline, ^path, _sha, _mode, _uid, _gid, _size, _mtime}] ->
        DB.delete(:fim_baseline, path)
        [fim_event(path, "File removed: #{path}", %{"action" => "removed"})]

      [] ->
        []
    end
  end

  defp fim_event(path, message, metadata) do
    %Event{
      source: :fim,
      severity: :warning,
      rule: "host_file_integrity_drift",
      message: message,
      host: hostname(),
      timestamp: DateTime.utc_now(),
      metadata: Map.merge(%{"path" => path}, metadata)
    }
  end

  defp clear_fim_baseline do
    keys = DB.all_keys(:fim_baseline)

    for key <- keys do
      DB.delete(:fim_baseline, key)
    end
  end

  # ── SSH Auth Scan ───────────────────────────────────────────────────

  def ssh_auth_scan do
    case File.stat(@auth_log_path) do
      {:ok, %{size: size}} ->
        {offset, ip_counters} = get_ssh_state()

        if offset >= size do
          []
        else
          bytes_to_read = size - offset

          case File.open(@auth_log_path, [:read, :raw], fn file ->
                 :file.position(file, offset)
                 IO.binread(file, bytes_to_read)
               end) do
            {:ok, data} ->
              new_lines = String.split(data, "\n", trim: true)

              failed_ips =
                new_lines
                |> Enum.filter(&String.contains?(&1, "Failed password"))
                |> Enum.map(&extract_ssh_ip/1)
                |> Enum.reject(&is_nil/1)

              updated_counters = update_ip_counters(ip_counters, failed_ips)

              events = check_brute_force(updated_counters)

              DB.write(
                :ssh_auth_state,
                {:ssh_auth_state, hostname(), size, updated_counters, System.system_time(:second)}
              )

              events

            _ ->
              []
          end
        end

      {:error, _} ->
        []
    end
  rescue
    e ->
      Logger.warning("PeriodicScanner: ssh_auth_scan failed: #{Exception.message(e)}")
      []
  catch
    # Mnesia aborts surface as exits, not raises — a missing table
    # (fresh install, schema reset) must degrade to "no scan this
    # tick", never crash the scanner (CI-vs-dev proven: DBTest deletes
    # the schema on exit; see ssh_auth_scan tests).
    :exit, reason ->
      Logger.warning("PeriodicScanner: ssh_auth_scan aborted: #{inspect(reason)}")
      []
  end

  defp get_ssh_state do
    host = hostname()

    case safe_ssh_state_read(host) do
      [{:ssh_auth_state, ^host, offset, ip_counters, _window_start}] ->
        {offset, ip_counters}

      [] ->
        {0, %{}}
    end
  end

  defp safe_ssh_state_read(host) do
    DB.read(:ssh_auth_state, host)
  catch
    :exit, reason ->
      Logger.warning(
        "PeriodicScanner: ssh_auth_state read failed (#{inspect(reason)}) — assuming fresh state"
      )

      []
  end

  defp extract_ssh_ip(line) do
    case Regex.run(~r/from (\d+\.\d+\.\d+\.\d+)/, line) do
      [_, ip] -> ip
      _ -> nil
    end
  end

  defp update_ip_counters(counters, new_ips) do
    now = System.system_time(:second)

    counters
    |> then(fn c ->
      Enum.reduce(new_ips, c, fn ip, acc ->
        Map.update(acc, ip, [{now, 1}], fn entries -> [{now, 1} | entries] end)
      end)
    end)
    |> then(fn c ->
      for {ip, entries} <- c, into: %{} do
        pruned = Enum.filter(entries, fn {ts, _} -> now - ts < 3600 end)
        {ip, pruned}
      end
    end)
  end

  defp check_brute_force(counters) do
    now = System.system_time(:second)

    counters
    |> Enum.flat_map(fn {ip, entries} ->
      @ssh_brute_thresholds
      |> Enum.filter(fn {window_secs, threshold, _severity} ->
        count = Enum.count(entries, fn {ts, _} -> now - ts < window_secs end)
        count >= threshold
      end)
      |> Enum.map(fn {window_secs, threshold, severity} ->
        count = Enum.count(entries, fn {ts, _} -> now - ts < window_secs end)

        %Event{
          source: :ssh_auth,
          severity: severity,
          rule: "ssh_brute_force",
          message: "SSH brute-force from #{ip}: #{count} failures in #{div(window_secs, 60)}min",
          host: hostname(),
          timestamp: DateTime.utc_now(),
          metadata: %{
            "source_ip" => ip,
            "failure_count" => count,
            "window_seconds" => window_secs,
            "threshold" => threshold
          }
        }
      end)
    end)
    |> Enum.uniq_by(fn e -> {e.metadata["source_ip"], e.metadata["window_seconds"]} end)
  end

  # ── Config Drift Scan ───────────────────────────────────────────────

  @doc false
  def config_drift_paths, do: @config_drift_paths

  def config_drift_scan(paths \\ @config_drift_paths, declared_dir \\ @declared_state_dir) do
    paths
    |> Enum.flat_map(fn {live_path, declared_name} ->
      declared_path = Path.join(declared_dir, declared_name)

      case {File.read(live_path), File.read(declared_path)} do
        {{:ok, live}, {:ok, declared}} ->
          if live == declared do
            []
          else
            [
              %Event{
                source: :config_drift,
                severity: :warning,
                rule: "host_config_drift",
                message: "Config drift: #{live_path} differs from declared state",
                host: hostname(),
                timestamp: DateTime.utc_now(),
                metadata: %{"path" => live_path, "declared_path" => declared_path}
              }
            ]
          end

        {{:error, :enoent}, {:ok, _}} ->
          [
            %Event{
              source: :config_drift,
              severity: :warning,
              rule: "host_config_drift",
              message: "Config missing: #{live_path}",
              host: hostname(),
              timestamp: DateTime.utc_now(),
              metadata: %{"path" => live_path, "action" => "missing"}
            }
          ]

        {{:error, reason}, {:ok, _}} ->
          # Present but unreadable: that is no evidence of drift.
          Logger.debug("PeriodicScanner: cannot read #{live_path}: #{inspect(reason)}")
          []

        _ ->
          []
      end
    end)
  rescue
    e ->
      Logger.warning("PeriodicScanner: config_drift_scan failed: #{Exception.message(e)}")
      []
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp load_whitelist do
    case File.read(@whitelist_path) do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, list} when is_list(list) -> list
          _ -> []
        end

      {:error, _} ->
        []
    end
  end

  defp parse_proc_net(path) do
    case File.read(path) do
      {:ok, content} -> parse_proc_net_content(content)
      {:error, _} -> []
    end
  end

  @doc false
  def parse_proc_net_content(content) do
    content
    |> String.split("\n", trim: true)
    |> Enum.drop(1)
    |> Enum.map(&parse_proc_net_line/1)
    |> Enum.reject(&is_nil/1)
  end

  # Each row starts with the slot number ("0:"). Until 2026-11-25 the match
  # below had no slot field, so it read "0:" as the local address, failed to
  # parse a port from it, and dropped every row: the listener check never
  # reported anything.
  defp parse_proc_net_line(line) do
    case String.split(line, ~r/\s+/, trim: true) do
      [_slot, local, remote, state | _rest] ->
        case String.split(local, ":") do
          [addr, port_hex] ->
            case Integer.parse(port_hex, 16) do
              {port, ""} ->
                [remote_addr, remote_port_hex] = String.split(remote, ":")
                {r_port, ""} = Integer.parse(remote_port_hex, 16)

                %{
                  local_addr: addr,
                  local_port: port,
                  remote_addr: remote_addr,
                  remote_port: r_port,
                  state: state
                }

              _ ->
                nil
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp format_ip(hex) do
    hex
    |> String.graphemes()
    |> Enum.chunk_every(2)
    |> Enum.chunk_every(4)
    |> Enum.map(fn group ->
      group
      |> Enum.flat_map(& &1)
      |> Enum.chunk_every(2)
      |> Enum.map(fn [a, b] -> String.to_integer(a <> b, 16) end)
      |> Enum.reverse()
      |> Enum.join(".")
    end)
    |> Enum.reverse()
    |> Enum.join(".")
  end

  defp read_baseline_version do
    case File.read(@baseline_version_path) do
      {:ok, version} -> String.trim(version)
      {:error, _} -> nil
    end
  end

  defp schedule_tick do
    Process.send_after(self(), :tick, @tick_interval_ms)
  end

  defp hostname do
    :inet.gethostname()
    |> elem(1)
    |> to_string()
  end
end
