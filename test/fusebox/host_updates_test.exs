defmodule Fusebox.HostUpdatesTest do
  @moduledoc """
  B-1571. Parsers and validators are tested as pure functions; `apply/2`'s
  control flow (snapshot-first, abort-before-apt, lock classification, prune)
  is tested through the `:cmd` override seam.
  """
  use ExUnit.Case, async: false

  alias Fusebox.HostUpdates

  setup do
    previous = Application.get_env(:fusebox, HostUpdates)
    Application.put_env(:fusebox, HostUpdates, [])
    on_exit(fn -> Application.put_env(:fusebox, HostUpdates, previous || []) end)
    :ok
  end

  # Script every subprocess for one test. Returns the pid of an agent holding
  # the call log; each handler is `{match_fun, result}` consulted in order.
  defp script_cmd(handlers) do
    {:ok, log} = Agent.start_link(fn -> [] end)

    cmd = fn program, args ->
      Agent.update(log, &[{program, args} | &1])

      Enum.find_value(handlers, {"", 1}, fn {match?, result} ->
        if match?.(program, args), do: result
      end)
    end

    Application.put_env(:fusebox, HostUpdates, cmd: cmd)
    log
  end

  defp calls(log), do: log |> Agent.get(&Enum.reverse/1)

  defp argv_of({program, args}), do: Enum.join([program | args], " ")

  defp zfs_ok(program, args) do
    program == "sudo" and Enum.take(args, 2) == ["zfs", "snapshot"]
  end

  defp findmnt_root(program, args) do
    program == "findmnt" and List.last(args) == "/"
  end

  describe "validate_packages/1 — the fence" do
    test "an empty list is refused: the proposal must NAME what may change" do
      assert {:error, :empty_package_list} = HostUpdates.validate_packages([])
    end

    test "more than 50 specs is a dist-upgrade wearing a list" do
      specs = for i <- 1..51, do: "pkg#{i}"
      assert {:error, {:too_many_packages, 51, 50}} = HostUpdates.validate_packages(specs)
    end

    test "plain names and name=version pins validate" do
      assert {:ok,
              [
                %{name: "libpolkit-gobject-1-0", version: nil},
                %{name: "policykit-1", version: "126-2ubuntu0.1"}
              ]} =
               HostUpdates.validate_packages([
                 "libpolkit-gobject-1-0",
                 "policykit-1=126-2ubuntu0.1"
               ])
    end

    test "shell metacharacters and option injection are refused" do
      for bad <- [
            "pkg; rm -rf /",
            "pkg && reboot",
            "--purge",
            "pkg name",
            "../etc",
            "pkg=1.0; reboot",
            "Pkg"
          ] do
        assert {:error, _} = HostUpdates.validate_packages([bad]), "accepted #{inspect(bad)}"
      end
    end
  end

  describe "parse_simulation/1" do
    test "extracts Inst lines with from/to versions" do
      output = """
      Reading package lists...
      Inst policykit-1 [126-2ubuntu0] (126-2ubuntu0.1 Ubuntu:26.04/resolute-updates [amd64])
      Inst libpolkit-gobject-1-0 [126-2ubuntu0] (126-2ubuntu0.1 Ubuntu:26.04/resolute-updates [amd64])
      Conf policykit-1 (126-2ubuntu0.1 Ubuntu:26.04/resolute-updates [amd64])
      """

      assert [
               %{name: "policykit-1", from: "126-2ubuntu0", to: "126-2ubuntu0.1"},
               %{name: "libpolkit-gobject-1-0", from: "126-2ubuntu0", to: "126-2ubuntu0.1"}
             ] = HostUpdates.parse_simulation(output)
    end

    test "a simulation with no changes parses to an empty list" do
      assert [] =
               HostUpdates.parse_simulation(
                 "Reading package lists...\n0 upgraded, 0 newly installed.\n"
               )
    end
  end

  describe "dpkg_locked?/1" do
    test "recognises the held-lock messages" do
      assert HostUpdates.dpkg_locked?("E: Could not get lock /var/lib/dpkg/lock-frontend")
      assert HostUpdates.dpkg_locked?("dpkg frontend is locked by another process")
      refute HostUpdates.dpkg_locked?("E: Unable to locate package foo")
    end
  end

  describe "snapshots_to_prune/2" do
    test "keeps the newest N, destroys the oldest" do
      snaps = for i <- 1..8, do: "rpool/ROOT/ubuntu@pre-apt-#{i}"
      assert HostUpdates.snapshots_to_prune(snaps, 5) == Enum.take(snaps, 3)
    end

    test "fewer snapshots than the keep bound prunes nothing" do
      assert [] = HostUpdates.snapshots_to_prune(["a@pre-apt-1"], 5)
    end
  end

  describe "snapshot naming" do
    test "snapshot_name/2 composes dataset and tag" do
      assert "rpool/ROOT/ubuntu@pre-apt-b1571-x" =
               HostUpdates.snapshot_name("rpool/ROOT/ubuntu", "b1571-x")
    end

    test "sanitize_tag/1 strips characters outside the ZFS charset" do
      assert "a-b-c" = HostUpdates.sanitize_tag("a b;c")
    end
  end

  describe "apply/2 — the ordered contract" do
    test "snapshots BEFORE apt runs, then verifies versions, then prunes" do
      log =
        script_cmd([
          {&findmnt_root/2, {"rpool/ROOT/ubuntu\n", 0}},
          {fn p, a -> p == "findmnt" and List.last(a) == "/boot" end, {"bpool/BOOT/ubuntu\n", 0}},
          {fn p, a -> p == "sudo" and Enum.take(a, 2) == ["zfs", "snapshot"] end, {"", 0}},
          {fn p, _a -> p == "dpkg-query" end, {"policykit-1 126-2ubuntu0\n", 0}},
          {fn p, a ->
             p == "sudo" and
               Enum.take(a, 3) == ["env", "DEBIAN_FRONTEND=noninteractive", "/usr/bin/apt-get"]
           end, {"done\n", 0}},
          {fn p, a -> p == "zfs" and hd(a) == "list" end, {"", 0}}
        ])

      assert {:ok, outcome} = HostUpdates.apply(["policykit-1"], snapshot_tag: "test1")

      assert outcome.snapshots == [
               "rpool/ROOT/ubuntu@pre-apt-test1",
               "bpool/BOOT/ubuntu@pre-apt-test1"
             ]

      assert outcome.before == [{"policykit-1", "126-2ubuntu0"}]
      assert outcome.after == [{"policykit-1", "126-2ubuntu0"}]

      order = log |> calls() |> Enum.map(&argv_of/1)
      snapshot_idx = Enum.find_index(order, &String.contains?(&1, "zfs snapshot"))
      apt_idx = Enum.find_index(order, &String.contains?(&1, "apt-get"))
      assert snapshot_idx < apt_idx, "apt ran before the snapshot: #{inspect(order)}"
    end

    test "a snapshot failure ABORTS before apt runs" do
      log =
        script_cmd([
          {&findmnt_root/2, {"rpool/ROOT/ubuntu\n", 0}},
          {fn p, a -> p == "findmnt" and List.last(a) == "/boot" end, {"bpool/BOOT/ubuntu\n", 0}},
          {&zfs_ok/2, {"cannot create snapshot: pool I/O error", 1}}
        ])

      assert {:error, {:snapshot_failed, "rpool/ROOT/ubuntu", 1, _}} =
               HostUpdates.apply(["policykit-1"], snapshot_tag: "test2")

      refute log
             |> calls()
             |> Enum.any?(fn {p, a} ->
               p == "sudo" and Enum.any?(a, &String.contains?(&1, "apt-get"))
             end)
    end

    test "a non-ZFS root refuses — no snapshot, no update" do
      script_cmd([
        {&findmnt_root/2, {"/dev/sda1\n", 0}}
      ])

      assert {:error, {:rootfs_not_zfs, "/", _}} = HostUpdates.apply(["policykit-1"])
    end

    test "a held dpkg lock is classified as :dpkg_locked, not a generic apt error" do
      script_cmd([
        {&findmnt_root/2, {"rpool/ROOT/ubuntu\n", 0}},
        {fn p, a -> p == "findmnt" and List.last(a) == "/boot" end, {"bpool/BOOT/ubuntu\n", 0}},
        {&zfs_ok/2, {"", 0}},
        {fn p, _a -> p == "dpkg-query" end, {"policykit-1 126-2ubuntu0\n", 0}},
        {fn p, a -> p == "sudo" and Enum.any?(a, &String.contains?(&1, "apt-get")) end,
         {"E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 1234", 100}}
      ])

      assert {:error, :dpkg_locked} = HostUpdates.apply(["policykit-1"], snapshot_tag: "test3")
    end

    test "pruning destroys the oldest pre-apt snapshots after a successful apply" do
      existing = for i <- 1..7, do: "rpool/ROOT/ubuntu@pre-apt-old#{i}"
      existing_boot = for i <- 1..7, do: "bpool/BOOT/ubuntu@pre-apt-old#{i}"

      log =
        script_cmd([
          {&findmnt_root/2, {"rpool/ROOT/ubuntu\n", 0}},
          {fn p, a -> p == "findmnt" and List.last(a) == "/boot" end, {"bpool/BOOT/ubuntu\n", 0}},
          {&zfs_ok/2, {"", 0}},
          {fn p, _a -> p == "dpkg-query" end, {"policykit-1 126-2ubuntu0\n", 0}},
          {fn p, a -> p == "sudo" and Enum.any?(a, &String.contains?(&1, "apt-get")) end,
           {"done\n", 0}},
          # The real zfs list includes the snapshot just taken.
          {fn p, a ->
             p == "zfs" and hd(a) == "list" and Enum.any?(a, &String.starts_with?(&1, "rpool/"))
           end, {Enum.join(existing ++ ["rpool/ROOT/ubuntu@pre-apt-test4"], "\n") <> "\n", 0}},
          {fn p, a ->
             p == "zfs" and hd(a) == "list" and Enum.any?(a, &String.starts_with?(&1, "bpool/"))
           end,
           {Enum.join(existing_boot ++ ["bpool/BOOT/ubuntu@pre-apt-test4"], "\n") <> "\n", 0}},
          {fn p, a -> p == "sudo" and Enum.take(a, 2) == ["zfs", "destroy"] end, {"", 0}}
        ])

      assert {:ok, _} = HostUpdates.apply(["policykit-1"], snapshot_tag: "test4")

      destroyed =
        log
        |> calls()
        |> Enum.flat_map(fn {p, a} ->
          if p == "sudo" and Enum.take(a, 2) == ["zfs", "destroy"], do: [List.last(a)], else: []
        end)

      # 7 existing + 1 just taken = 8 per dataset; keep 5 → 3 destroyed each.
      assert length(destroyed) == 6
      assert "rpool/ROOT/ubuntu@pre-apt-old1" in destroyed
      assert "bpool/BOOT/ubuntu@pre-apt-old1" in destroyed
      refute Enum.any?(destroyed, &String.contains?(&1, "test4"))
    end
  end

  # Real host6 shape: `${db:Status-Abbrev}|${Package}|${source:Package}`.
  @installed """
  ii |libexpat1|expat
  ii |openssl|openssl
  ii |libssl3t64|openssl
  ii |openssl-provider-legacy|openssl
  ii |libsystemd0:amd64|systemd
  ii |curl|curl
  rc |libold1|oldsrc
  ii |policykit-1|policykit-1
  """

  describe "resolve source -> installed binaries" do
    setup do
      {:ok, idx: HostUpdates.parse_installed_sources(@installed)}
    end

    defp names(specs),
      do: Enum.map(specs, &if(&1.version, do: "#{&1.name}=#{&1.version}", else: &1.name))

    defp expand(list, idx) do
      {:ok, specs} = HostUpdates.validate_packages(list)
      specs |> HostUpdates.expand_specs(idx) |> names()
    end

    test "a pure source name becomes its installed binaries, keeping the pin", %{idx: idx} do
      assert expand(["expat=2.7.4-1ubuntu0.2"], idx) == ["libexpat1=2.7.4-1ubuntu0.2"]
    end

    test "a name that is BOTH a binary and a source also pulls its sibling binaries", %{idx: idx} do
      assert expand(["openssl=3.5.3-1"], idx) ==
               ["openssl=3.5.3-1", "libssl3t64=3.5.3-1", "openssl-provider-legacy=3.5.3-1"]
    end

    test "binary names, multi-arch rows, unknown names, removed packages", %{idx: idx} do
      assert expand(["libexpat1"], idx) == ["libexpat1"]
      assert expand(["systemd"], idx) == ["libsystemd0"]
      assert expand(["not-installed"], idx) == ["not-installed"]
      # `rc` (removed, config left) is not installed: never named.
      assert expand(["oldsrc"], idx) == ["oldsrc"]
    end

    test "duplicates collapse", %{idx: idx} do
      assert expand(["expat", "libexpat1"], idx) == ["libexpat1"]
    end
  end

  describe "simulate/1" do
    test "runs apt-get -s WITHOUT sudo and parses the plan" do
      log =
        script_cmd([
          {fn p, a -> p == "apt-get" and "-s" in a end,
           {"Inst policykit-1 [126-2ubuntu0] (126-2ubuntu0.1 Ubuntu:26.04 [amd64])\n", 0}}
        ])

      assert {:ok, [%{name: "policykit-1", to: "126-2ubuntu0.1"}]} =
               HostUpdates.simulate(["policykit-1"])

      # dpkg-query resolves names first (unprivileged), then apt simulates —
      # nothing runs under sudo.
      programs = log |> calls() |> Enum.map(&elem(&1, 0))
      assert programs == ["dpkg-query", "apt-get"]
    end

    test "a pinned version missing from stale lists: refresh once, simulate again (host4, 2026-10-07)" do
      missing = "E: Version '2.14.2+dfsg-1ubuntu0.2' for 'libfreetype6' was not found\n"

      found =
        "Inst libfreetype6 [2.14.2+dfsg-1ubuntu0.1] (2.14.2+dfsg-1ubuntu0.2 Ubuntu:26.04 [amd64])\n"

      {:ok, refreshed} = Agent.start_link(fn -> false end)

      log =
        script_cmd([
          # The refresh flips the host's lists (side effect in the matcher).
          {fn p, a ->
             p == "sudo" and a == ["-n", "/usr/bin/apt-get", "update", "-qq"] and
               Agent.update(refreshed, fn _ -> true end) == :ok
           end, {"", 0}},
          {fn p, a -> p == "apt-get" and "-s" in a and not Agent.get(refreshed, & &1) end,
           {missing, 100}},
          {fn p, a -> p == "apt-get" and "-s" in a end, {found, 0}}
        ])

      assert {:ok, [%{name: "libfreetype6", to: "2.14.2+dfsg-1ubuntu0.2"}]} =
               HostUpdates.simulate(["libfreetype6=2.14.2+dfsg-1ubuntu0.2"])

      argvs = log |> calls() |> Enum.map(&argv_of/1)
      assert Enum.count(argvs, &String.starts_with?(&1, "apt-get -s")) == 2
      assert "sudo -n /usr/bin/apt-get update -qq" in argvs
    end

    test "still missing after the refresh is :version_not_available, not a generic apt failure" do
      missing = "E: Version '9.9' for 'libfoo1' was not found\n"

      script_cmd([
        {fn p, _ -> p == "sudo" end, {"", 0}},
        {fn p, a -> p == "apt-get" and "-s" in a end, {missing, 100}}
      ])

      assert {:error, {:version_not_available, "libfoo1", "9.9"}} =
               HostUpdates.simulate(["libfoo1=9.9"])
    end

    test "without the sudo grant the original failure is reported" do
      missing = "E: Version '9.9' for 'libfoo1' was not found\n"

      script_cmd([
        {fn p, _ -> p == "sudo" end, {"sudo: a password is required", 1}},
        {fn p, a -> p == "apt-get" and "-s" in a end, {missing, 100}}
      ])

      assert {:error, {:version_not_available, "libfoo1", "9.9"}} =
               HostUpdates.simulate(["libfoo1=9.9"])
    end

    test "a SOURCE package name is simulated as its installed binaries (host6 expat, 2026-09-26)" do
      log =
        script_cmd([
          {fn p, a ->
             p == "dpkg-query" and Enum.any?(a, &String.contains?(&1, "source:Package"))
           end, {@installed, 0}},
          {fn p, a -> p == "apt-get" and "-s" in a end,
           {"Inst libexpat1 [2.7.4-1ubuntu0.1] (2.7.4-1ubuntu0.2 Ubuntu:26.04 [amd64])\n", 0}}
        ])

      assert {:ok, [%{name: "libexpat1", to: "2.7.4-1ubuntu0.2"}]} =
               HostUpdates.simulate(["expat=2.7.4-1ubuntu0.2"])

      apt = log |> calls() |> Enum.find(fn {p, _} -> p == "apt-get" end) |> argv_of()
      assert apt =~ "libexpat1=2.7.4-1ubuntu0.2"
      refute apt =~ " expat"
    end

    test "the 50-spec bound holds AFTER expansion" do
      # 30 sources x 2 installed binaries = 60 specs for apt.
      rows = for i <- 1..30, b <- ["a", "b"], into: "", do: "ii |lib#{i}#{b}|src#{i}\n"

      log =
        script_cmd([
          {fn p, _ -> p == "dpkg-query" end, {rows, 0}},
          {fn p, _ -> p == "apt-get" end, {"", 0}}
        ])

      assert {:error, {:too_many_packages, 60, 50}} =
               HostUpdates.simulate(for(i <- 1..30, do: "src#{i}"))

      refute Enum.any?(calls(log), fn {p, _} -> p == "apt-get" end)
    end

    test "if dpkg-query fails, the specs pass through unchanged" do
      log =
        script_cmd([
          {fn p, _ -> p == "dpkg-query" end, {"boom", 2}},
          {fn p, a -> p == "apt-get" and "-s" in a end, {"", 0}}
        ])

      assert {:ok, []} = HostUpdates.simulate(["expat"])
      apt = log |> calls() |> Enum.find(fn {p, _} -> p == "apt-get" end) |> argv_of()
      assert apt =~ " expat"
    end

    test "validation failure never reaches apt" do
      log = script_cmd([])
      assert {:error, :empty_package_list} = HostUpdates.simulate([])
      assert [] = calls(log)
    end
  end
end
