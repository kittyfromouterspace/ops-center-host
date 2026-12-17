defmodule Fusebox.ZfsTest do
  use ExUnit.Case, async: false

  alias Fusebox.Zfs

  describe "golden_device?/1" do
    test "true for a golden zvol device path" do
      assert Zfs.golden_device?("/dev/zvol/rpool/firecracker/golden/build_agent_abc123")
    end

    test "false for an instance clone device, a plain file, or non-binaries" do
      refute Zfs.golden_device?("/dev/zvol/rpool/firecracker/instances/build-agent-abc")
      refute Zfs.golden_device?("/var/lib/firecracker/images/build_agent_abc123.ext4")
      refute Zfs.golden_device?("/dev/zvol/rpool/build/cache")
      refute Zfs.golden_device?(nil)
      refute Zfs.golden_device?(:not_a_path)
    end
  end

  describe "path helpers" do
    setup do
      # firecracker_dataset/0 shells `zfs list`; on a non-ZFS dev/CI host it
      # returns nil, so the derived paths embed "". The shape is still asserted.
      :ok
    end

    test "device_path prefixes /dev/zvol" do
      assert Zfs.device_path("rpool/firecracker/golden/wiki_x") ==
               "/dev/zvol/rpool/firecracker/golden/wiki_x"
    end

    test "golden/instance dataset embed slug_hash and vm name under the fc dataset" do
      # firecracker_dataset() is nil off-fleet → leading "/golden/..." segment.
      assert Zfs.golden_dataset("build_agent", "deadbeef") =~ "/golden/build_agent_deadbeef"
      assert Zfs.instance_dataset("build-agent-deadbeef") =~ "/instances/build-agent-deadbeef"
    end
  end

  describe "clone_enabled?/1 flag gating" do
    setup do
      prev = Application.get_env(:fusebox, :zfs_clone_rootfs_slugs)
      on_exit(fn -> Application.put_env(:fusebox, :zfs_clone_rootfs_slugs, prev || []) end)
      :ok
    end

    test "disabled when the slug is not allow-listed (regardless of store)" do
      Application.put_env(:fusebox, :zfs_clone_rootfs_slugs, [])
      refute Zfs.clone_enabled?("build_agent")
    end

    test "an allow-listed slug only enables when the store is ZFS" do
      Application.put_env(:fusebox, :zfs_clone_rootfs_slugs, ["build_agent"])
      # On a non-ZFS host (CI/dev) firecracker_dataset/0 is nil → still disabled,
      # so the fallback path is exercised. On a ZFS host this would be true.
      assert Zfs.clone_enabled?("build_agent") == (Zfs.firecracker_dataset() != nil)
      refute Zfs.clone_enabled?("wiki")
    end
  end

  describe "parse_instances_disk/2 (B-190 per-VM disk)" do
    @parent "rpool/firecracker/instances"

    test "keeps direct child zvols, converts bytes→MB" do
      out =
        Enum.join(
          [
            # parent filesystem row: volsize "-" → dropped
            "rpool/firecracker/instances\t98304\t-",
            "rpool/firecracker/instances/build-agent-abc\t432013312\t8589934592",
            "rpool/firecracker/instances/wiki-v1-deadbeef\t1048576\t2147483648"
          ],
          "\n"
        )

      assert Zfs.parse_instances_disk(out, @parent) == %{
               "build-agent-abc" => %{disk_used_mb: 412, disk_total_mb: 8192},
               "wiki-v1-deadbeef" => %{disk_used_mb: 1, disk_total_mb: 2048}
             }
    end

    test "drops deeper datasets, non-numeric volsize, and foreign prefixes" do
      out =
        Enum.join(
          [
            "rpool/firecracker/instances/vm-a\t1048576\t1073741824",
            # deeper than a direct child → dropped
            "rpool/firecracker/instances/vm-a/child\t1048576\t1073741824",
            # zero volsize → dropped
            "rpool/firecracker/instances/vm-z\t1048576\t0",
            # not under the parent → dropped
            "rpool/firecracker/golden/x\t1048576\t1073741824"
          ],
          "\n"
        )

      assert Zfs.parse_instances_disk(out, @parent) == %{
               "vm-a" => %{disk_used_mb: 1, disk_total_mb: 1024}
             }
    end

    test "empty output → empty map" do
      assert Zfs.parse_instances_disk("", @parent) == %{}
    end
  end

  # B-204: orphaned-golden GC (pure selection + parsing)
  describe "parse_in_use_goldens/1" do
    test "collects golden datasets from instance origin values (@ready only)" do
      out = """
      rpool/firecracker/golden/my_app_aaa@ready
      rpool/firecracker/golden/wiki_bbb@ready
      -
      rpool/meili@meili-123
      """

      assert Zfs.parse_in_use_goldens(out) ==
               MapSet.new([
                 "rpool/firecracker/golden/my_app_aaa",
                 "rpool/firecracker/golden/wiki_bbb"
               ])
    end

    test "non-clone instances (origin '-') and empty output → empty set" do
      assert Zfs.parse_in_use_goldens("-\n-\n") == MapSet.new()
      assert Zfs.parse_in_use_goldens("") == MapSet.new()
    end
  end

  describe "parse_goldens/2" do
    @gp "rpool/firecracker/golden"

    test "parses direct golden children; slug keeps embedded underscores" do
      out =
        "#{@gp}/my_app_ingest_#{String.duplicate("a", 64)}\t1000\t8730000000\n" <>
          "#{@gp}/ops_center_#{String.duplicate("b", 12)}\t2000\t1640000000\n" <>
          "#{@gp}\t0\t-\n"

      assert [
               %{slug: "my_app_ingest", creation: 1000, used: 8_730_000_000},
               %{slug: "ops_center", creation: 2000, used: 1_640_000_000}
             ] = Zfs.parse_goldens(out, @gp)
    end

    test "drops the parent row, nested datasets, and malformed lines" do
      out =
        "#{@gp}/wiki_#{String.duplicate("c", 16)}\t5\t100\n" <>
          "#{@gp}/wiki_#{String.duplicate("c", 16)}/sub\t5\t100\n" <>
          "garbage line\n"

      assert [%{slug: "wiki"}] = Zfs.parse_goldens(out, @gp)
    end
  end

  describe "parse_instances/2" do
    @ip "rpool/firecracker/instances"

    test "parses direct instance children with vm_name + creation" do
      out =
        "#{@ip}/my-app-#{String.duplicate("a", 12)}\t1000\n" <>
          "#{@ip}/ops-center-#{String.duplicate("b", 12)}\t2000\n" <>
          "#{@ip}\t0\n"

      assert [
               %{vm_name: "my-app-" <> _, creation: 1000},
               %{vm_name: "ops-center-" <> _, creation: 2000}
             ] = Zfs.parse_instances(out, @ip)
    end

    test "drops the parent row, nested datasets, and malformed lines" do
      out =
        "#{@ip}/wiki-#{String.duplicate("c", 12)}\t5\n" <>
          "#{@ip}/wiki-#{String.duplicate("c", 12)}/sub\t5\n" <>
          "garbage line\n"

      assert [%{vm_name: "wiki-" <> _}] = Zfs.parse_instances(out, @ip)
    end

    test "empty output → empty list" do
      assert [] = Zfs.parse_instances("", @ip)
    end
  end

  describe "select_goldens_to_destroy/3" do
    defp golden(name, slug, creation), do: %{name: name, slug: slug, creation: creation, used: 1}

    test "destroys orphans, keeps in-use and the keep_recent newest per slug" do
      goldens = [
        golden("g/mm_1", "mm", 100),
        golden("g/mm_2", "mm", 200),
        golden("g/mm_3", "mm", 300),
        golden("g/mm_4", "mm", 400),
        golden("g/wiki_1", "wiki", 50)
      ]

      # mm_4 is the live clone; keep 1 recent orphan (mm_3); wiki_1 is in use.
      in_use = MapSet.new(["g/mm_4", "g/wiki_1"])

      destroyed = Zfs.select_goldens_to_destroy(goldens, in_use, 1) |> Enum.map(& &1.name)

      assert Enum.sort(destroyed) == ["g/mm_1", "g/mm_2"]
    end

    test "keep_recent 0 destroys every orphan; nothing in use stays untouched" do
      goldens = [golden("g/a_1", "a", 1), golden("g/a_2", "a", 2)]

      assert Zfs.select_goldens_to_destroy(goldens, MapSet.new(["g/a_2"]), 0)
             |> Enum.map(& &1.name) ==
               ["g/a_1"]
    end

    test "all goldens in use → nothing destroyed" do
      goldens = [golden("g/a_1", "a", 1)]
      assert Zfs.select_goldens_to_destroy(goldens, MapSet.new(["g/a_1"]), 0) == []
    end
  end

  # B-194: meili replication snapshot naming + parsing (pure)
  describe "meili_snap_name/2" do
    test "namespaces the hwm under @meili- on the dataset" do
      assert Zfs.meili_snap_name("rpool/meili", "123456") == "rpool/meili@meili-123456"
    end
  end

  describe "parse_meili_snapshots/2" do
    @ds "rpool/meili"

    test "keeps only this dataset's @meili-<hwm> snapshots, preserving order" do
      out =
        Enum.join(
          [
            "rpool/meili@meili-100",
            # @ready rootfs-style snapshot → dropped
            "rpool/meili@ready",
            "rpool/meili@meili-205",
            # other dataset → dropped
            "rpool/other@meili-999",
            "rpool/meili@meili-310"
          ],
          "\n"
        )

      assert Zfs.parse_meili_snapshots(out, @ds) == ["100", "205", "310"]
    end

    test "empty output → empty list" do
      assert Zfs.parse_meili_snapshots("", @ds) == []
    end

    test "hwm may itself contain a hyphen (only the @meili- prefix is stripped)" do
      assert Zfs.parse_meili_snapshots("rpool/meili@meili-2026-06-14T09", @ds) == [
               "2026-06-14T09"
             ]
    end
  end

  describe "meili_snapshot_usage/1 (B-279 acceptance #4 — leak visibility)" do
    test "nil dataset off-fleet (no meili_dataset configured) → nil" do
      # No :fusebox :meili_dataset env in test → meili_dataset/0 is nil, and an
      # explicit nil arg falls through to it, so the primitive returns nil rather
      # than shelling out to zfs.
      assert Zfs.meili_snapshot_usage(nil) == nil
    end
  end

  describe "build_send_pipeline/4 (B-194 SSH-pipe transport)" do
    @opts [
      from_hwm: nil,
      ssh_target: "root@10.0.5.1",
      ssh_key: "/etc/fusebox/replication_key"
    ]

    test "the SSH port comes from :host_ssh_port (default 22)" do
      prev = Application.get_env(:fusebox, :host_ssh_port)
      Application.put_env(:fusebox, :host_ssh_port, 2222)

      try do
        assert Zfs.build_send_pipeline("rpool/meili", "hot/meili", "310", @opts) =~ " -p 2222 "
      after
        if prev,
          do: Application.put_env(:fusebox, :host_ssh_port, prev),
          else: Application.delete_env(:fusebox, :host_ssh_port)
      end
    end

    test "full send (no from_hwm) → plain `zfs send`, piped to peer recv, pipefail set" do
      cmd = Zfs.build_send_pipeline("rpool/meili", "hot/meili", "310", @opts)

      assert cmd =~ "set -o pipefail;"
      assert cmd =~ "sudo zfs send rpool/meili@meili-310 |"
      refute cmd =~ "send -i"
      # root target + forced-command wrapper → no sudo; receiver dataset differs, verbatim
      assert cmd =~ "root@10.0.5.1 zfs recv -F hot/meili"
      refute cmd =~ "sudo zfs recv"
      assert cmd =~ "ssh -i /etc/fusebox/replication_key -p 22 -o BatchMode=yes"
    end

    test "incremental send (from_hwm) → `zfs send -i <from> <to>`" do
      cmd =
        Zfs.build_send_pipeline(
          "rpool/meili",
          "hot/meili",
          "310",
          Keyword.put(@opts, :from_hwm, "205")
        )

      assert cmd =~ "sudo zfs send -i rpool/meili@meili-205 rpool/meili@meili-310 |"
      assert cmd =~ "zfs recv -F hot/meili"
    end

    test "custom port is honored" do
      cmd =
        Zfs.build_send_pipeline("rpool/meili", "hot/meili", "310", Keyword.put(@opts, :port, 22))

      assert cmd =~ "-p 22 "
    end
  end

  describe "parse_origin_hwm/2 (B-194 adopted-HWM)" do
    test "extracts the hwm from a clone origin on this base" do
      assert Zfs.parse_origin_hwm("hot/meili@meili-310", "hot/meili") == "310"
    end

    test "nil for a non-clone origin ('-') or a foreign base" do
      assert Zfs.parse_origin_hwm("-", "hot/meili") == nil
      assert Zfs.parse_origin_hwm("rpool/other@meili-9", "hot/meili") == nil
      assert Zfs.parse_origin_hwm("hot/meili@ready", "hot/meili") == nil
    end
  end

  describe "build_clone_args/3 (B-194 clone-adopt)" do
    test "clones the snapshot to the live dataset at a fixed mountpoint" do
      assert Zfs.build_clone_args(
               "hot/meili@meili-310",
               "hot/meili/live",
               "/var/lib/meilisearch-live"
             ) ==
               [
                 "clone",
                 "-o",
                 "mountpoint=/var/lib/meilisearch-live",
                 "-o",
                 "atime=off",
                 "-o",
                 "recordsize=16K",
                 "hot/meili@meili-310",
                 "hot/meili/live"
               ]
    end

    # B-899: these MUST be set at clone time. The adopt destroys and recreates
    # this dataset on every activation and a fresh clone inherits from its
    # PARENT, not from the origin snapshot — so anything applied afterwards is
    # discarded within ~30 min. Measured 2026-08-04: Ansible set both on the
    # serving dataset at 13:0x and by 13:12 it had been re-cloned back to the
    # pool root's atime=on/recordsize=128K.
    test "carries the serving properties, so a re-clone cannot lose them" do
      args = Zfs.build_clone_args("rpool/meili_recvbase@meili-1", "rpool/meili", "/var/lib/meili")

      assert "atime=off" in args, "atime=on writes a timestamp on every index read"
      assert "recordsize=16K" in args, "B-196: 128K forces read-modify-write on LMDB pages"
    end

    test "every property is preceded by its own -o" do
      args = Zfs.build_clone_args("p/base@s", "p/live", "/mnt/live")

      props =
        args
        |> Enum.with_index()
        |> Enum.filter(fn {a, _} -> String.contains?(a, "=") end)
        |> Enum.map(fn {a, i} -> {a, Enum.at(args, i - 1)} end)

      assert Enum.all?(props, fn {_prop, prev} -> prev == "-o" end),
             "a property without its own -o flag would be read as the snapshot argument"
    end

    test "snapshot and destination stay the last two arguments, in that order" do
      # zfs clone takes them positionally after the flags; adding properties
      # must not disturb that.
      args = Zfs.build_clone_args("p/base@s", "p/live", "/mnt/live")

      assert Enum.take(args, -2) == ["p/base@s", "p/live"]
      assert hd(args) == "clone"
    end
  end

  describe "snapshots_to_prune/2 (B-183 pre-migrate retention)" do
    test "keeps the newest `keep`, returns the older ones to destroy (oldest→newest in)" do
      snaps =
        ~w(rpool/postgres@premigrate-1 rpool/postgres@premigrate-2 rpool/postgres@premigrate-3)

      assert Zfs.snapshots_to_prune(snaps, 2) == ["rpool/postgres@premigrate-1"]
    end

    test "nothing to prune when at or under the keep count" do
      assert Zfs.snapshots_to_prune(~w(a@1 a@2), 2) == []
      assert Zfs.snapshots_to_prune(~w(a@1), 5) == []
      assert Zfs.snapshots_to_prune([], 3) == []
    end

    test "prunes everything but the single newest when keep=1" do
      assert Zfs.snapshots_to_prune(~w(a@1 a@2 a@3 a@4), 1) == ~w(a@1 a@2 a@3)
    end
  end

  describe "ensure_headroom/2 (B-448 bake gate)" do
    @gib 1024 * 1024 * 1024

    defp pressure(avail), do: fn -> {:ok, %{pool: "rpool", available_bytes: avail}} end

    test "plenty of headroom → :ok without any GC" do
      gc = fn _opts -> send(self(), :gc_ran) end

      assert :ok =
               Zfs.ensure_headroom(8 * @gib,
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure(100 * @gib),
                 gc_fun: gc
               )

      refute_received :gc_ran
    end

    test "short → escalates GC keep_recent 1 then 0, succeeds once space frees" do
      # Pressure improves after each GC round: 25 → 30 → 40 GiB available.
      {:ok, agent} = Agent.start_link(fn -> [25, 30, 40] end)

      pressure_fun = fn ->
        avail = Agent.get_and_update(agent, fn [h | t] -> {h, if(t == [], do: [h], else: t)} end)
        {:ok, %{pool: "rpool", available_bytes: avail * @gib}}
      end

      test_pid = self()
      gc_fun = fn opts -> send(test_pid, {:gc, Keyword.fetch!(opts, :keep_recent)}) end

      assert :ok =
               Zfs.ensure_headroom(15 * @gib,
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure_fun,
                 gc_fun: gc_fun
               )

      assert_received {:gc, 1}
      assert_received {:gc, 0}
    end

    test "still short after full escalation → refuses the bake with the pressure detail" do
      test_pid = self()
      gc_fun = fn opts -> send(test_pid, {:gc, Keyword.fetch!(opts, :keep_recent)}) end

      assert {:error, {:insufficient_pool_headroom, detail}} =
               Zfs.ensure_headroom(15 * @gib,
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure(25 * @gib),
                 gc_fun: gc_fun
               )

      assert detail.available_bytes == 25 * @gib
      assert detail.needed_bytes == 15 * @gib
      assert detail.floor_bytes == 20 * @gib
      assert_received {:gc, 1}
      assert_received {:gc, 0}
    end

    test "exactly at the floor is enough" do
      gc = fn _opts -> send(self(), :gc_ran) end

      assert :ok =
               Zfs.ensure_headroom(10 * @gib,
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure(30 * @gib),
                 gc_fun: gc
               )

      refute_received :gc_ran
    end

    test "fail-open when the pool cannot be queried (non-ZFS host)" do
      assert :ok =
               Zfs.ensure_headroom(15 * @gib,
                 floor_bytes: 20 * @gib,
                 pressure_fun: fn -> :error end,
                 gc_fun: fn _ -> flunk("GC must not run when the pool is unqueryable") end
               )
    end
  end

  describe "B-2525: the meili gates measure the meili dataset's own pool" do
    # host5: Firecracker on `hot` (837G free), Meilisearch's recv base on
    # `rpool`. Measuring the Firecracker pool let the nightly recv starve
    # rpool, and with it Patroni's raft journal (2026-11-06/07/08).
    test "pool_of/1 takes the pool from the dataset, not from Firecracker" do
      assert Zfs.pool_of("rpool/meili_recvbase") == "rpool"
      assert Zfs.pool_of("hot/firecracker") == "hot"
      assert Zfs.pool_of("rpool") == "rpool"
    end

    test "with a recv base the gate measures that base's pool" do
      refute Zfs.recv_pressure_fun("rpool/meili_recvbase") == (&Zfs.pool_pressure/0)
    end

    test "without a base it keeps the old Firecracker-pool measurement" do
      assert Zfs.recv_pressure_fun(nil) == (&Zfs.pool_pressure/0)
    end
  end

  describe "ensure_recv_headroom/2 (B-767 receive gate)" do
    # A tier list that reports which tiers ran, in order.
    defp probe_tiers(test_pid) do
      [
        {:recv_rollback_slack, fn -> send(test_pid, {:tier, :recv_rollback_slack}) end},
        {:goldens_keep_1, fn -> send(test_pid, {:tier, :goldens_keep_1}) end},
        {:goldens_keep_0, fn -> send(test_pid, {:tier, :goldens_keep_0}) end}
      ]
    end

    test "receiver has room for the increment → :ok, nothing reclaimed" do
      assert :ok =
               Zfs.ensure_recv_headroom(40 * @gib,
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure(100 * @gib),
                 tiers: probe_tiers(self())
               )

      refute_received {:tier, _}
    end

    test "the 2026-07-28 shape: 40 GiB increment onto ~25 GiB available is refused" do
      # host4's actual numbers. Before B-767 this streamed anyway and ENOSPC'd
      # the pool that also holds PostgreSQL's WAL.
      assert {:error, {:insufficient_recv_headroom, detail}} =
               Zfs.ensure_recv_headroom(40 * @gib,
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure(25 * @gib),
                 tiers: probe_tiers(self())
               )

      assert detail.available_bytes == 25 * @gib
      assert detail.needed_bytes == 40 * @gib
      assert detail.floor_bytes == 20 * @gib
    end

    test "escalates recv slack FIRST, then goldens, stopping as soon as it fits" do
      # 25 GiB, then 70 GiB after the first tier frees the superseded recv base.
      {:ok, agent} = Agent.start_link(fn -> [25, 70] end)

      pressure_fun = fn ->
        avail = Agent.get_and_update(agent, fn [h | t] -> {h, if(t == [], do: [h], else: t)} end)
        {:ok, %{pool: "rpool", available_bytes: avail * @gib}}
      end

      assert :ok =
               Zfs.ensure_recv_headroom(40 * @gib,
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure_fun,
                 tiers: probe_tiers(self())
               )

      # Shedding the superseded recv base alone was enough — the warm-rollback
      # goldens are NOT touched. Cheapest reclaim first.
      assert_received {:tier, :recv_rollback_slack}
      refute_received {:tier, :goldens_keep_1}
      refute_received {:tier, :goldens_keep_0}
    end

    test "runs the whole ladder in order when each tier is insufficient" do
      assert {:error, {:insufficient_recv_headroom, _}} =
               Zfs.ensure_recv_headroom(40 * @gib,
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure(25 * @gib),
                 tiers: probe_tiers(self())
               )

      assert_received {:tier, :recv_rollback_slack}
      assert_received {:tier, :goldens_keep_1}
      assert_received {:tier, :goldens_keep_0}
    end

    test "fail-open when the pool cannot be queried" do
      assert :ok =
               Zfs.ensure_recv_headroom(40 * @gib,
                 floor_bytes: 20 * @gib,
                 pressure_fun: fn -> :error end,
                 tiers: [
                   {:nope, fn -> flunk("must not reclaim when the pool is unqueryable") end}
                 ]
               )
    end

    test "B-1646: pool has room but the recv base's quota does not → reclaim once, then refuse by name" do
      # host4 2026-09-29: pool 210 GiB free, recv base capped at 320G with
      # 23 GiB left under its quota.
      test_pid = self()

      assert {:error, {:recv_quota_exhausted, detail}} =
               Zfs.ensure_recv_headroom(40 * @gib,
                 base_dataset: "rpool/meili_recvbase",
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure(210 * @gib),
                 tiers: [],
                 dataset_room_fun: fn _ ->
                   {:ok, %{available_bytes: 23 * @gib, quota_bytes: 320 * @gib}}
                 end,
                 dataset_reclaim_fun: fn -> send(test_pid, :reclaimed) end
               )

      assert_received :reclaimed
      assert detail.dataset == "rpool/meili_recvbase"
      assert detail.quota_bytes == 320 * @gib
      assert detail.needed_bytes == 40 * @gib
    end

    test "B-1646: reclaiming recv slack under the quota is enough → :ok" do
      {:ok, agent} = Agent.start_link(fn -> [23, 50] end)

      room = fn _ ->
        avail = Agent.get_and_update(agent, fn [h | t] -> {h, if(t == [], do: [h], else: t)} end)
        {:ok, %{available_bytes: avail * @gib, quota_bytes: 320 * @gib}}
      end

      assert :ok =
               Zfs.ensure_recv_headroom(40 * @gib,
                 base_dataset: "rpool/meili_recvbase",
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure(210 * @gib),
                 tiers: [],
                 dataset_room_fun: room,
                 dataset_reclaim_fun: fn -> :ok end
               )
    end

    test "B-1646: an unmeasurable recv base fails open" do
      assert :ok =
               Zfs.ensure_recv_headroom(40 * @gib,
                 base_dataset: "rpool/meili_recvbase",
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure(210 * @gib),
                 tiers: [],
                 dataset_room_fun: fn _ -> :error end,
                 dataset_reclaim_fun: fn -> flunk("must not reclaim blind") end
               )
    end

    test "parse_dataset_room reads available net of quota; quota 0 means none" do
      assert {:ok, %{available_bytes: 25_000, quota_bytes: 343_597_383_680}} =
               Zfs.parse_dataset_room("available\t25000\nquota\t343597383680\n")

      assert {:ok, %{available_bytes: 25_000, quota_bytes: nil}} =
               Zfs.parse_dataset_room("available\t25000\nquota\t0\n")

      assert :error = Zfs.parse_dataset_room("garbage")
    end

    test "without an explicit base dataset the recv tier is skipped (never GCs the served clone)" do
      # The receiver's recv base is NOT `meili_dataset()`; defaulting would point
      # the snapshot GC at the wrong dataset.
      assert {:error, {:insufficient_recv_headroom, _}} =
               Zfs.ensure_recv_headroom(40 * @gib,
                 floor_bytes: 20 * @gib,
                 pressure_fun: pressure(1 * @gib)
               )
    end
  end
end
