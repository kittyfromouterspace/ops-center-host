defmodule Fusebox.Security.PeriodicScannerTest do
  use ExUnit.Case, async: false

  alias Fusebox.Security.PeriodicScanner

  describe "process_scan/1" do
    test "returns events for processes not in whitelist" do
      whitelist = ["/usr/bin/bash", "/usr/bin/ls"]
      events = PeriodicScanner.process_scan(whitelist)

      for event <- events do
        assert event.source == :process_scan
        assert event.rule == "unexpected_process_on_host"
        assert event.severity == :warning
      end
    end

    test "returns empty list with empty whitelist (all processes unexpected)" do
      events = PeriodicScanner.process_scan([])
      assert is_list(events)
    end
  end

  describe "flag_unexpected/3 — B-148 VM-aware whitelist" do
    defp proc(name, pid \\ 1234), do: %{name: name, pid: pid}

    test "a firecracker VM tracked by fusebox is NOT flagged" do
      procs = [proc("ops-center-0d25d174b940"), proc("my-app-build-afc29eff9f45")]
      known = MapSet.new(["ops-center-0d25d174b940", "my-app-build-afc29eff9f45"])

      assert [] = PeriodicScanner.flag_unexpected(procs, [], known)
    end

    test "a firecracker VM fusebox does NOT track is still flagged (rogue)" do
      procs = [proc("ops-center-0d25d174b940"), proc("rogue-vm-deadbeef0000")]
      known = MapSet.new(["ops-center-0d25d174b940"])

      assert [event] = PeriodicScanner.flag_unexpected(procs, [], known)
      assert event.rule == "unexpected_process_on_host"
      assert event.metadata["process_name"] == "rogue-vm-deadbeef0000"
    end

    test "the static whitelist (name or basename) still suppresses" do
      procs = [proc("/usr/bin/socat"), proc("keepalived")]
      assert [] = PeriodicScanner.flag_unexpected(procs, ["socat", "keepalived"], MapSet.new())
    end
  end

  describe "confirm_unexpected/2 — report on the second sighting" do
    defp event(name, pid) do
      [e] = PeriodicScanner.flag_unexpected([%{name: name, pid: pid}], [], MapSet.new())
      e
    end

    test "a first sighting is held, not reported" do
      assert {[], suspects} =
               PeriodicScanner.confirm_unexpected(
                 [event("worker-app-18d44629f2ac", 1)],
                 MapSet.new()
               )

      assert MapSet.member?(suspects, {"worker-app-18d44629f2ac", 1})
    end

    test "the same process on the next scan is reported" do
      e = event("rogue-vm-deadbeef0000", 7)
      {[], suspects} = PeriodicScanner.confirm_unexpected([e], MapSet.new())
      assert {[^e], _} = PeriodicScanner.confirm_unexpected([e], suspects)
    end

    test "a process that is known by the next scan is never reported" do
      {[], suspects} =
        PeriodicScanner.confirm_unexpected([event("ops-center-0d25d174b940", 9)], MapSet.new())

      assert {[], next} = PeriodicScanner.confirm_unexpected([], suspects)
      assert MapSet.size(next) == 0
    end

    test "a new pid under the same name starts over" do
      {[], suspects} = PeriodicScanner.confirm_unexpected([event("x", 1)], MapSet.new())
      assert {[], _} = PeriodicScanner.confirm_unexpected([event("x", 2)], suspects)
    end
  end

  describe "network_scan/0" do
    test "returns a list of events" do
      events = PeriodicScanner.network_scan()
      assert is_list(events)

      for event <- events do
        assert event.source == :network_scan
        assert event.severity in [:warning, :info]
      end
    end
  end

  describe "parse_proc_net_content/1 + unexpected_listener_events/1" do
    # Real /proc/net/tcp rows (header + slot-numbered lines) from a fleet host.
    @proc_net_tcp """
      sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
       0: 0168A8C0:2382 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1 1 0 100 0 0 10 0
       1: 0168A8C0:24D5 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 2 1 0 100 0 0 10 0
       2: 00000000:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 3 1 0 100 0 0 10 0
       3: 0104C80A:1538 0204C80A:D431 01 00000000:00000000 00:00000000 00000000     0        0 4 1 0 100 0 0 10 0
    """

    test "parses every slot-numbered row (the parser used to drop them all)" do
      rows = PeriodicScanner.parse_proc_net_content(@proc_net_tcp)

      assert [
               %{local_port: 9090, state: "0A"},
               %{local_port: 9429, state: "0A"},
               %{local_port: 8080, state: "0A"},
               %{local_port: 5432, state: "01", remote_port: 54_321}
             ] = rows
    end

    test "flags only listening sockets on ports outside the expected set" do
      events =
        @proc_net_tcp
        |> PeriodicScanner.parse_proc_net_content()
        |> PeriodicScanner.unexpected_listener_events()

      assert [
               %{
                 rule: "host_new_listener",
                 metadata: %{"local_port" => 8080, "local_addr" => "0.0.0.0"}
               }
             ] =
               events
    end

    test "the configured host SSH port is expected; no deployment port is built in" do
      prev = Application.get_env(:fusebox, :host_ssh_port)
      Application.put_env(:fusebox, :host_ssh_port, 2222)

      try do
        assert MapSet.member?(PeriodicScanner.expected_listener_ports(), 2222)
      after
        if prev,
          do: Application.put_env(:fusebox, :host_ssh_port, prev),
          else: Application.delete_env(:fusebox, :host_ssh_port)
      end

      Application.delete_env(:fusebox, :host_ssh_port)
      assert MapSet.member?(PeriodicScanner.expected_listener_ports(), 22)
      refute MapSet.member?(PeriodicScanner.expected_listener_ports(), 2222)
    end

    test "every listener of the standard host stack is expected" do
      live =
        [53, 80, 443, 22, 4369, 5010, 5140, 5432, 6432, 6433, 6543, 7700, 7701, 8008] ++
          [8404, 8405, 8765, 8873, 8874, 9090, 9200, 9300, 9428, 9429]

      assert Enum.reject(live, &MapSet.member?(PeriodicScanner.expected_listener_ports(), &1)) ==
               []
    end
  end

  describe "file_integrity_scan/1" do
    test "returns a list of events" do
      events = PeriodicScanner.file_integrity_scan(nil)
      assert is_list(events)
    end
  end

  describe "ssh_auth_scan/0" do
    test "returns a list of events" do
      events = PeriodicScanner.ssh_auth_scan()
      assert is_list(events)
    end
  end

  describe "config_drift_scan/0" do
    test "returns a list of events" do
      events = PeriodicScanner.config_drift_scan()
      assert is_list(events)
    end

    # B-5040: these two were absolute paths, so the reference Ansible writes to
    # declared_state/<name> was never found and drift was never reported.
    test "every built-in reference is a plain file name under declared_state" do
      scanned = PeriodicScanner.config_drift_paths()
      assert Enum.all?(scanned, fn {_live, name} -> Path.basename(name) == name end)
      assert {"/etc/nftables.conf", "nftables.conf"} in scanned
      assert {"/etc/ssh/sshd_config", "sshd_config"} in scanned
    end

    @tag :tmp_dir
    test "reports a changed and a deleted file, not an identical or unreadable one", %{
      tmp_dir: dir
    } do
      declared = Path.join(dir, "declared")
      File.mkdir_p!(declared)

      for name <- ~w(same changed deleted unreadable),
          do: File.write!(Path.join(declared, name), "a")

      File.write!(Path.join(dir, "same"), "a")
      File.write!(Path.join(dir, "changed"), "b")
      # Reading a directory fails with :eisdir, for every user including root.
      File.mkdir_p!(Path.join(dir, "unreadable"))

      paths = for name <- ~w(same changed deleted unreadable), do: {Path.join(dir, name), name}
      events = PeriodicScanner.config_drift_scan(paths, declared)

      assert Enum.map(events, & &1.message) == [
               "Config drift: #{Path.join(dir, "changed")} differs from declared state",
               "Config missing: #{Path.join(dir, "deleted")}"
             ]
    end
  end
end
