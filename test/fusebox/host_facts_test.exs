defmodule Fusebox.HostFactsTest do
  use ExUnit.Case, async: true

  alias Fusebox.HostFacts
  alias Fusebox.HostFactsPump

  describe "parse_zpool_list/1" do
    test "parses every pool's size/alloc/free/cap/health" do
      # zpool list -Hp -o name,size,alloc,free,capacity,health (tab-separated)
      out =
        "rpool\t1013309767680\t838860800000\t174448967680\t82\tONLINE\n" <>
          "hot\t1022202216448\t407017226240\t615184990208\t39\tONLINE\n"

      assert HostFacts.parse_zpool_list(out) == [
               %{
                 name: "rpool",
                 size_bytes: 1_013_309_767_680,
                 alloc_bytes: 838_860_800_000,
                 free_bytes: 174_448_967_680,
                 cap_pct: 82,
                 health: "ONLINE"
               },
               %{
                 name: "hot",
                 size_bytes: 1_022_202_216_448,
                 alloc_bytes: 407_017_226_240,
                 free_bytes: 615_184_990_208,
                 cap_pct: 39,
                 health: "ONLINE"
               }
             ]
    end

    test "drops malformed / short lines, keeps good ones" do
      out = "rpool\t100\t40\t60\t40\tONLINE\ngarbage line\nbad\tx\ty\tz\t1\tONLINE\n"
      assert [%{name: "rpool", cap_pct: 40}] = HostFacts.parse_zpool_list(out)
    end

    test "empty output → []" do
      assert HostFacts.parse_zpool_list("") == []
    end
  end

  describe "parse_zfs_datasets/1" do
    test "parses byte fields; unset quota/refreservation → nil" do
      # name used available quota refreservation usedbysnapshots
      out =
        "rpool/meili\t133143986176\t17179869184\tnone\tnone\t231928233984\n" <>
          "rpool\t841813590016\t0\t0\t0\t0\n"

      assert HostFacts.parse_zfs_datasets(out) == [
               %{
                 name: "rpool/meili",
                 used_bytes: 133_143_986_176,
                 available_bytes: 17_179_869_184,
                 quota_bytes: nil,
                 refreservation_bytes: nil,
                 usedbysnapshots_bytes: 231_928_233_984
               },
               %{
                 name: "rpool",
                 used_bytes: 841_813_590_016,
                 available_bytes: 0,
                 quota_bytes: 0,
                 refreservation_bytes: 0,
                 usedbysnapshots_bytes: 0
               }
             ]
    end

    test "treats `-` and other non-numeric as nil" do
      out = "p/d\t10\t20\t-\t-\t-\n"

      assert [
               %{quota_bytes: nil, refreservation_bytes: nil, usedbysnapshots_bytes: nil}
             ] = HostFacts.parse_zfs_datasets(out)
    end
  end

  describe "parse_df/1" do
    test "parses the data row, dropping the header" do
      # df -B1 --output=target,size,used,avail,pcent
      out = """
      Mounted on        1B-blocks         Used        Avail Use%
      /var/lib/meilisearch 149146984448 132875menacing 17179869184 89%
      """

      # (use a clean row — the above intentionally has a bad 'used' to prove drop)
      good =
        "Mounted on 1 2 3 0%\n/var/lib/meilisearch 149146984448 132875000000 16271984448 89%\n"

      assert HostFacts.parse_df(good) == [
               %{
                 mount: "/var/lib/meilisearch",
                 total_bytes: 149_146_984_448,
                 used_bytes: 132_875_000_000,
                 avail_bytes: 16_271_984_448,
                 pct: 89
               }
             ]

      # the malformed 'used' row is dropped, header is dropped → []
      assert HostFacts.parse_df(out) == []
    end

    test "strips the trailing % on the percent column (real df header dropped)" do
      # The real `df` header "Mounted on" is two words → 6 fields → dropped by the
      # 5-field match (the data row is the only 5-field line).
      out = "Mounted on 1B-blocks Used Avail Use%\n/ 100 55 45 55%\n"
      assert [%{mount: "/", pct: 55}] = HostFacts.parse_df(out)
    end
  end

  describe "parse_failed_units/1 (B-698)" do
    test "extracts unit names from a real failed listing" do
      # systemctl list-units --state=failed --plain --no-legend --no-pager
      out = """
      haproxy.service loaded failed failed HAProxy Load Balancer
      falco.service loaded failed failed Falco
      """

      assert HostFacts.parse_failed_units(out) == ["haproxy.service", "falco.service"]
    end

    test "tolerates the bullet systemd prefixes in some versions" do
      out = "● haproxy.service loaded failed failed HAProxy Load Balancer\n"
      assert HostFacts.parse_failed_units(out) == ["haproxy.service"]
    end

    test "a healthy host yields no units" do
      assert HostFacts.parse_failed_units("") == []
      assert HostFacts.parse_failed_units("0 loaded units listed.\n") == []
    end

    test "non-service units (timers, mounts) are ignored" do
      out =
        "prebake-images.timer loaded failed failed Prebake\nhaproxy.service loaded failed failed HAProxy\n"

      assert HostFacts.parse_failed_units(out) == ["haproxy.service"]
    end

    test "the LOAD column is not always `loaded` — do not drop those rows" do
      # Real host6 line. The first cut matched only [unit, "loaded" | _] and so
      # silently dropped every masked / not-found / bad-setting failed unit.
      out =
        "falcoctl-artifact-follow.service masked failed failed falcoctl-artifact-follow.service\n" <>
          "someunit.service not-found failed failed someunit.service\n" <>
          "other.service bad-setting failed failed other\n"

      # masked is deliberately disabled → excluded from the signal; the rest stay.
      assert HostFacts.parse_failed_units(out) == ["someunit.service", "other.service"]
    end

    test "a masked unit is not an outage" do
      out = "falcoctl-artifact-follow.service masked failed failed x\n"
      assert HostFacts.parse_failed_units(out) == []
    end
  end

  describe "parse_unit_show/1 (B-698)" do
    test "parses the systemctl show key=value block" do
      out = "LoadState=loaded\nActiveState=failed\nSubState=failed\n"

      assert HostFacts.parse_unit_show(out) == %{
               "LoadState" => "loaded",
               "ActiveState" => "failed",
               "SubState" => "failed"
             }
    end

    test "a unit absent from this host class reports not-found" do
      out = "LoadState=not-found\nActiveState=inactive\nSubState=dead\n"
      assert HostFacts.parse_unit_show(out)["LoadState"] == "not-found"
    end
  end

  describe "parse_vdev_shape/1 (B-852)" do
    # Real `zpool list -vH` output, captured from host5 on 2026-07-30. `-H`
    # strips indentation, so the parser must decide redundancy from the NAMES.
    test "a mirror is redundant, and the leaves are the device inventory" do
      out = """
      rpool\t472G\t246G\t226G\t-\t-\t63%\t52%\t1.00x\tONLINE\t-
      \tmirror-0\t472G\t246G\t226G\t-\t-\t63%\t52.1%\t-\tONLINE\t-
      \tnvme-SAMSUNG_MZVLB512HBJQ-00007_S4GFNX0R303832-part3\t475G\t-\t-\t-\t-\t-\t-\t-\tONLINE\t-
      \tnvme-SAMSUNG_MZVLB512HBJQ-00007_S4GFNX0R303772-part3\t475G\t-\t-\t-\t-\t-\t-\t-\tONLINE\t-
      """

      assert {"mirror", true, devices} = HostFacts.parse_vdev_shape(out)
      assert length(devices) == 2
      refute Enum.any?(devices, &String.starts_with?(&1, "mirror"))
    end

    test "a single-disk pool is NOT redundant — the case that makes a fault data loss" do
      # host5's `hot`, which holds every VM instance on that host.
      out = """
      hot\t952G\t265G\t687G\t-\t-\t56%\t27%\t1.00x\tONLINE\t-
      \tata-SAMSUNG_MZ7LN1T0HAJQ-00000_S3TXNX0NB00242\t954G\t265G\t687G\t-\t-\t56%\t27.8%\t-\tONLINE\t-
      """

      assert {"disk", false, ["ata-SAMSUNG_MZ7LN1T0HAJQ-00000_S3TXNX0NB00242"]} =
               HostFacts.parse_vdev_shape(out)
    end

    test "a stripe of several bare disks is also not redundant" do
      out = "p\t1T\t0\t1T\t-\t-\t0%\t0%\t1.00x\tONLINE\t-\n\tsda\t-\n\tsdb\t-\n"

      assert {"disk", false, ["sda", "sdb"]} = HostFacts.parse_vdev_shape(out)
    end

    test "raidz counts as redundant" do
      out = "p\t-\n\traidz2-0\t-\n\tsda\t-\n\tsdb\t-\n\tsdc\t-\n\tsdd\t-\n"

      assert {"raidz2", true, _} = HostFacts.parse_vdev_shape(out)
    end

    test "a single-disk CACHE vdev does not make the pool look unredundant" do
      # Counting an L2ARC as a data vdev would make the signal wrong in the
      # safe-looking direction: a mirrored pool reported as a stripe.
      out =
        "p\t-\n\tmirror-0\t-\n\tsda\t-\n\tsdb\t-\n\tcache\t-\n\tnvme0n1\t-\n"

      assert {"mirror", true, devices} = HostFacts.parse_vdev_shape(out)
      refute "nvme0n1" in devices
    end

    test "unreadable geometry is UNKNOWN, never 'no redundancy'" do
      assert {nil, nil, []} = HostFacts.parse_vdev_shape("")
      assert {nil, nil, []} = HostFacts.parse_vdev_shape("pool-only-line\t1T\n")
    end
  end

  describe "parse_running_units/1 (B-836)" do
    # Real output shape from `systemctl show --type=service --state=running
    # --property=Id --property=FragmentPath` on host4, 2026-07-30.
    test "parses blank-line-separated blocks into unit + fragment path" do
      out = """
      Id=chrony.service
      FragmentPath=/usr/lib/systemd/system/chrony.service

      Id=site-a-pull-tunnel.service
      FragmentPath=/etc/systemd/system/site-a-pull-tunnel.service
      """

      assert HostFacts.parse_running_units(out) == [
               %{
                 "unit" => "chrony.service",
                 "fragment_path" => "/usr/lib/systemd/system/chrony.service"
               },
               %{
                 "unit" => "site-a-pull-tunnel.service",
                 "fragment_path" => "/etc/systemd/system/site-a-pull-tunnel.service"
               }
             ]
    end

    test "a templated instance reports the TEMPLATE path" do
      # This is what lets ONE declaration cover user@0/user@1000/getty@ttyS0,
      # without this parser knowing anything about systemd's naming rules.
      out = "Id=user@0.service\nFragmentPath=/usr/lib/systemd/system/user@.service\n"

      assert [%{"unit" => "user@0.service", "fragment_path" => path}] =
               HostFacts.parse_running_units(out)

      assert Path.basename(path) == "user@.service"
    end

    test "property order is not assumed" do
      out = "FragmentPath=/etc/systemd/system/fusebox.service\nId=fusebox.service\n"

      assert [%{"unit" => "fusebox.service"}] = HostFacts.parse_running_units(out)
    end

    test "a unit with no fragment path still reports, with nil" do
      # A transient or generated unit systemd cannot attribute to a file. "We do
      # not know where this came from" is a real answer, and a more interesting
      # one than silence.
      out = "Id=weird.service\nFragmentPath=\n"

      assert HostFacts.parse_running_units(out) == [
               %{"unit" => "weird.service", "fragment_path" => nil}
             ]
    end

    test "blocks without an Id are dropped, and empty output is empty" do
      assert HostFacts.parse_running_units("") == []
      assert HostFacts.parse_running_units("FragmentPath=/etc/systemd/system/x.service\n") == []
    end

    test "output is sorted by unit, so a payload diff means a real change" do
      out = """
      Id=zeta.service
      FragmentPath=/etc/systemd/system/zeta.service

      Id=alpha.service
      FragmentPath=/etc/systemd/system/alpha.service
      """

      assert ["alpha.service", "zeta.service"] =
               HostFacts.parse_running_units(out) |> Enum.map(& &1["unit"])
    end
  end

  describe "HostFactsPump.swap_path/1" do
    test "swaps the path to /api/internal/host_facts, preserving host+port+scheme" do
      assert HostFactsPump.swap_path("http://10.1.4.52:4000/api/internal/heartbeat") ==
               "http://10.1.4.52:4000/api/internal/host_facts"

      assert HostFactsPump.swap_path("https://ops-center.example.com/api/internal/heartbeat") ==
               "https://ops-center.example.com/api/internal/host_facts"
    end

    test "nil on an unparseable / hostless URL" do
      assert HostFactsPump.swap_path("not a url") == nil
    end
  end

  describe "HostFactsPump.endpoints/1" do
    test "builds host-facts URLs from endpoint + fallback, deduped, blanks rejected" do
      cfg = [
        endpoint: "http://10.0.0.1:4000/api/internal/heartbeat",
        fallback_endpoint: "https://ops-center.example.com/api/internal/heartbeat"
      ]

      assert HostFactsPump.endpoints(cfg) == [
               "http://10.0.0.1:4000/api/internal/host_facts",
               "https://ops-center.example.com/api/internal/host_facts"
             ]
    end

    test "B-40: internal ops_center URLs come before the configured ones" do
      cfg = [
        endpoint: "https://ops-center.example.com/api/internal/heartbeat",
        internal_urls: ["http://172.20.1.5:4000/api/internal/host_facts"]
      ]

      assert HostFactsPump.endpoints(cfg) == [
               "http://172.20.1.5:4000/api/internal/host_facts",
               "https://ops-center.example.com/api/internal/host_facts"
             ]
    end

    test "empty when nothing configured" do
      assert HostFactsPump.endpoints([]) == []
      assert HostFactsPump.endpoints(endpoint: "", fallback_endpoint: nil) == []
    end
  end

  describe "parse_dumpe2fs/1 (B-872 sidecar ext4 health)" do
    test "a clean filesystem with no recorded errors is healthy" do
      out = """
      Filesystem volume name:   mm-scratch
      Filesystem state:         clean
      Errors behavior:          Continue
      Block count:              33554432
      """

      assert %{state: "clean", error_count: 0, healthy?: true} = HostFacts.parse_dumpe2fs(out)
    end

    test "FS Error count is ABSENT when zero — a missing field means 0, not unknown" do
      # ext4 only writes the field once it has recorded an error. Treating a
      # missing field as unknown would make every healthy volume unreportable.
      out = "Filesystem state:         clean\n"
      assert %{error_count: 0, healthy?: true} = HostFacts.parse_dumpe2fs(out)
    end

    test "clean with errors is UNHEALTHY even though it says clean" do
      # This is the shape that hid the my_app corruption: the volume unmounts
      # cleanly and still carries recorded errors. Matching on the word "clean"
      # alone would report it healthy.
      out = """
      Filesystem state:         clean with errors
      FS Error count:           5012
      First error time:         Sat Aug  2 00:41:03 2026
      """

      assert %{state: "clean with errors", error_count: 5012, healthy?: false} =
               HostFacts.parse_dumpe2fs(out)
    end

    test "a non-zero count is unhealthy regardless of state wording" do
      out = "Filesystem state:         clean\nFS Error count:           14\n"
      assert %{error_count: 14, healthy?: false} = HostFacts.parse_dumpe2fs(out)
    end

    test "not clean (dirty / needs fsck) is unhealthy" do
      out = "Filesystem state:         not clean\n"
      assert %{state: "not clean", healthy?: false} = HostFacts.parse_dumpe2fs(out)
    end

    test "last_mounted_on carries the path the guest ACTUALLY mounted it at (B-1544)" do
      # ext4 records this in the superblock, which is why it is readable from the
      # host for a filesystem mounted inside a guest.
      out = """
      Filesystem volume name:   mmp-scratch
      Last mounted on:          /mnt/scratch
      Filesystem state:         clean
      Block count:              16777216
      Free blocks:              15803733
      Block size:               4096
      """

      assert %{
               last_mounted_on: "/mnt/scratch",
               block_count: 16_777_216,
               free_blocks: 15_803_733,
               block_size: 4096
             } = HostFacts.parse_dumpe2fs(out)
    end

    test "the B-1542 shape: a mount path with literal quote characters in it" do
      # Every my_app sidecar looked exactly like this for a day while the
      # guests filled their rootfs. The value must survive parsing verbatim, or
      # the detector that reads it cannot tell anything is wrong.
      out = """
      Last mounted on:          /'/mnt/scratch'
      Filesystem state:         clean
      """

      assert %{last_mounted_on: "/'/mnt/scratch'"} = HostFacts.parse_dumpe2fs(out)
    end

    test "a never-mounted filesystem is nil, not the literal <not available>" do
      # A volume that has never been mounted is a DIFFERENT finding from one
      # mounted somewhere wrong, so ext4's own wording is normalised here rather
      # than left for every reader to special-case.
      out = """
      Last mounted on:          <not available>
      Filesystem state:         clean
      """

      assert %{last_mounted_on: nil} = HostFacts.parse_dumpe2fs(out)
    end

    test "absent block counts are nil rather than zero" do
      # Zero blocks free would read as "completely full"; unknown must stay unknown.
      out = "Filesystem state:         clean\n"

      assert %{block_count: nil, free_blocks: nil, block_size: nil} =
               HostFacts.parse_dumpe2fs(out)
    end

    test "output without a Filesystem state line is nil (not ext4 / unreadable)" do
      assert HostFacts.parse_dumpe2fs("dumpe2fs: Bad magic number in super-block") == nil
      assert HostFacts.parse_dumpe2fs("") == nil
    end
  end
end
