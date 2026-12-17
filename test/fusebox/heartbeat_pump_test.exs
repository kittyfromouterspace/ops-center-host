defmodule Fusebox.HeartbeatPumpTest do
  use ExUnit.Case, async: true

  alias Fusebox.HeartbeatPump

  describe "slug_from_vm_name/1" do
    test "strips legacy -v<timestamp> suffix" do
      assert HeartbeatPump.slug_from_vm_name("ops-center-v20260427085106") == "ops_center"
      assert HeartbeatPump.slug_from_vm_name("my-app-v20260427091055") == "my_app"
      assert HeartbeatPump.slug_from_vm_name("wiki-v0-1-1775851765") == "wiki"
    end

    test "strips -current suffix" do
      assert HeartbeatPump.slug_from_vm_name("ops-center-current") == "ops_center"
    end

    test "strips content-addressed -<short-hash> suffix" do
      # This is the reconciler-driven naming: <slug-with-dashes>-<first 12 of hash>
      assert HeartbeatPump.slug_from_vm_name("ops-center-45e1430363a5") == "ops_center"
      assert HeartbeatPump.slug_from_vm_name("my-app-0876010f9637") == "my_app"
      assert HeartbeatPump.slug_from_vm_name("wiki-abcdef123456") == "wiki"
    end

    test "preserves names with no version-like suffix" do
      assert HeartbeatPump.slug_from_vm_name("build-vm") == "build_vm"
    end

    test "does not over-strip slugs that contain hex-looking segments" do
      # Short suffixes (< 6 hex chars) are kept — too risky to strip.
      assert HeartbeatPump.slug_from_vm_name("foo-bar-abc") == "foo_bar_abc"
    end

    test "returns nil for blank or non-binary input" do
      assert HeartbeatPump.slug_from_vm_name("") == nil
      assert HeartbeatPump.slug_from_vm_name(nil) == nil
      assert HeartbeatPump.slug_from_vm_name(:atom) == nil
    end
  end

  describe "config_hash_from_env_file/1" do
    setup do
      tmp = System.tmp_dir!() |> Path.join("fusebox-heartbeat-test-#{:rand.uniform(1_000_000)}")
      File.mkdir_p!(tmp)
      prev = Application.get_env(:fusebox, :env_dir)
      Application.put_env(:fusebox, :env_dir, tmp)

      on_exit(fn ->
        File.rm_rf!(tmp)

        if prev,
          do: Application.put_env(:fusebox, :env_dir, prev),
          else: Application.delete_env(:fusebox, :env_dir)
      end)

      {:ok, env_dir: tmp}
    end

    test "returns CONFIG_HASH from the project's env file", %{env_dir: dir} do
      File.write!(Path.join(dir, "ops_center.env"), """
      ARTIFACT_HASH=abc
      CONFIG_HASH=469f2fe1a6474de70d911b84dd322119a40da9c837e10f5ecb4450ac3b0bdf52
      PORT=4000
      """)

      assert HeartbeatPump.config_hash_from_env_file("ops_center") ==
               "469f2fe1a6474de70d911b84dd322119a40da9c837e10f5ecb4450ac3b0bdf52"
    end

    test "strips surrounding double quotes (env_builder shell-quotes values with whitespace)", %{
      env_dir: dir
    } do
      File.write!(Path.join(dir, "wiki.env"), ~S(CONFIG_HASH="abcdef1234"))
      assert HeartbeatPump.config_hash_from_env_file("wiki") == "abcdef1234"
    end

    test "B-1484: a SINGLE-quoted CONFIG_HASH is the hash, not permanent config drift", %{
      env_dir: dir
    } do
      File.write!(Path.join(dir, "sq.env"), ~S(CONFIG_HASH='abcdef1234'))
      assert HeartbeatPump.config_hash_from_env_file("sq") == "abcdef1234"
    end

    test "B-1484: quote-only CONFIG_HASH reads as nil, not as an observation", %{env_dir: dir} do
      File.write!(Path.join(dir, "sqblank.env"), "CONFIG_HASH=''\n")
      assert HeartbeatPump.config_hash_from_env_file("sqblank") == nil
    end

    test "returns nil when the env file does not exist" do
      assert HeartbeatPump.config_hash_from_env_file("does_not_exist") == nil
    end

    test "returns nil when the env file has no CONFIG_HASH line", %{env_dir: dir} do
      File.write!(Path.join(dir, "no_hash.env"), "PORT=4000\n")
      assert HeartbeatPump.config_hash_from_env_file("no_hash") == nil
    end

    test "returns nil when CONFIG_HASH is empty", %{env_dir: dir} do
      File.write!(Path.join(dir, "blank.env"), "CONFIG_HASH=\n")
      assert HeartbeatPump.config_hash_from_env_file("blank") == nil
    end
  end

  describe "placement_name_from_env_file/1 (B-407)" do
    setup do
      tmp = System.tmp_dir!() |> Path.join("fusebox-placement-test-#{:rand.uniform(1_000_000)}")
      File.mkdir_p!(tmp)
      prev = Application.get_env(:fusebox, :env_dir)
      Application.put_env(:fusebox, :env_dir, tmp)

      on_exit(fn ->
        File.rm_rf!(tmp)

        if prev,
          do: Application.put_env(:fusebox, :env_dir, prev),
          else: Application.delete_env(:fusebox, :env_dir)
      end)

      {:ok, env_dir: tmp}
    end

    test "returns PLACEMENT_NAME from the env file", %{env_dir: dir} do
      File.write!(Path.join(dir, "my_app.env"), """
      ARTIFACT_HASH=abc
      PLACEMENT_NAME=ingest
      PORT=4000
      """)

      assert HeartbeatPump.placement_name_from_env_file("my_app") == "ingest"
    end

    test "strips surrounding double quotes", %{env_dir: dir} do
      File.write!(Path.join(dir, "q.env"), ~S(PLACEMENT_NAME="web"))
      assert HeartbeatPump.placement_name_from_env_file("q") == "web"
    end

    test "B-1484: a SINGLE-quoted PLACEMENT_NAME is the placement, not a new one", %{
      env_dir: dir
    } do
      # Verbatim shape of what ops_center's post-B-1456 codec writes. Reading
      # this as `'ingest'` forked my_app's four composed placements into
      # ghost ReplicaState rows and rolled every new VM back for 5.5h.
      File.write!(Path.join(dir, "my_app-ingest.env"), """
      CONFIG_HASH='17e3bc4a8fa76bd07cf6ef81d97c9af797baf759028dd89c07ffa2a5ef9209f5'
      PLACEMENT_NAME='ingest'
      PORT='4000'
      """)

      assert HeartbeatPump.placement_name_from_env_file("my_app-ingest") == "ingest"

      assert HeartbeatPump.config_hash_from_env_file("my_app-ingest") ==
               "17e3bc4a8fa76bd07cf6ef81d97c9af797baf759028dd89c07ffa2a5ef9209f5"
    end

    test ~s|defaults to "default" when the env file is absent| do
      assert HeartbeatPump.placement_name_from_env_file("nope") == "default"
    end

    test ~s|defaults to "default" when there is no PLACEMENT_NAME line|, %{env_dir: dir} do
      File.write!(Path.join(dir, "plain.env"), "CONFIG_HASH=abc\nPORT=4000\n")
      assert HeartbeatPump.placement_name_from_env_file("plain") == "default"
    end

    test ~s|defaults to "default" when PLACEMENT_NAME is empty|, %{env_dir: dir} do
      File.write!(Path.join(dir, "empty.env"), "PLACEMENT_NAME=\n")
      assert HeartbeatPump.placement_name_from_env_file("empty") == "default"
    end
  end

  describe "slug_and_placement_from_vm_name/1 (B-409)" do
    setup do
      tmp = System.tmp_dir!() |> Path.join("fusebox-sandp-test-#{:rand.uniform(1_000_000)}")
      File.mkdir_p!(tmp)
      prev = Application.get_env(:fusebox, :env_dir)
      Application.put_env(:fusebox, :env_dir, tmp)

      on_exit(fn ->
        File.rm_rf!(tmp)

        if prev,
          do: Application.put_env(:fusebox, :env_dir, prev),
          else: Application.delete_env(:fusebox, :env_dir)
      end)

      {:ok, env_dir: tmp}
    end

    test ~s|resolves a co-located VM to {slug, placement} via the per-placement env file|, %{
      env_dir: dir
    } do
      File.write!(Path.join(dir, "my_app-ingest.env"), "PLACEMENT_NAME=ingest\n")

      assert HeartbeatPump.slug_and_placement_from_vm_name("my-app-ingest-0876010f9637") ==
               {"my_app", "ingest"}
    end

    test ~s|resolves a plain VM to {slug, "default"} when the per-slug env file exists|, %{
      env_dir: dir
    } do
      File.write!(Path.join(dir, "my_app.env"), "PORT=4000\n")

      assert HeartbeatPump.slug_and_placement_from_vm_name("my-app-0876010f9637") ==
               {"my_app", "default"}
    end

    test ~s|falls back to {slug, "default"} when no per-placement env file exists (byte-identical)| do
      # No env files written → the legacy single-VM resolution.
      assert HeartbeatPump.slug_and_placement_from_vm_name("my-app-0876010f9637") ==
               {"my_app", "default"}
    end

    test "env_file_path/2 — per-slug for default, per-placement otherwise", %{env_dir: dir} do
      assert HeartbeatPump.env_file_path("my_app", "default") ==
               Path.join(dir, "my_app.env")

      assert HeartbeatPump.env_file_path("my_app", "ingest") ==
               Path.join(dir, "my_app-ingest.env")
    end
  end

  describe "ingestion_endpoints/2 (B-142)" do
    @hap "https://ops-center.example.com/api/internal/heartbeat"

    test "posts direct-to-ops_center-VM first, HAProxy vhost last" do
      vms = [
        %{name: "my-app-0876010f9637", ip: "10.1.1.41"},
        %{name: "ops-center-45e1430363a5", ip: "10.1.1.12"}
      ]

      assert HeartbeatPump.ingestion_endpoints([endpoint: @hap], vms) == [
               "http://10.1.1.12:4000/api/internal/heartbeat",
               @hap
             ]
    end

    test "includes every running ops_center VM (e.g. both old + new during a swap)" do
      vms = [
        %{name: "ops-center-45e1430363a5", ip: "10.1.1.12"},
        %{name: "ops-center-bd35241b2dcb", ip: "10.1.1.54"}
      ]

      assert HeartbeatPump.ingestion_endpoints([endpoint: @hap], vms) == [
               "http://10.1.1.12:4000/api/internal/heartbeat",
               "http://10.1.1.54:4000/api/internal/heartbeat",
               @hap
             ]
    end

    test "falls back to the HAProxy vhost when no ops_center VM is running locally" do
      vms = [%{name: "my-app-0876010f9637", ip: "10.1.1.41"}]
      assert HeartbeatPump.ingestion_endpoints([endpoint: @hap], vms) == [@hap]
    end

    test "skips ops_center VMs that have no IP yet" do
      vms = [%{name: "ops-center-45e1430363a5", ip: nil}]
      assert HeartbeatPump.ingestion_endpoints([endpoint: @hap], vms) == [@hap]
    end

    test "direct_ops_center_urls/1 (B-982) returns [] on a host with no ops_center VM" do
      # host6/host7 run no ops_center VM, so the generalised bypass has no
      # direct candidate there. [] is the CORRECT answer — the caller keeps its
      # own configured endpoint as the last candidate — not a failure.
      assert HeartbeatPump.direct_ops_center_urls("/api/internal/telemetry") == []
    end

    test "B-1314: the fallback endpoint is actually USED, not just documented" do
      # It was wired into config/runtime.exs and read by nothing — the moduledoc
      # promised a fallback that did not exist. On host6/7, where `local` is
      # always [], that made the vhost the single point of failure that the
      # 2026-08-30 InternalOnly 404 exploited.
      vms = [%{name: "my-app-0876010f9637", ip: "10.1.1.41"}]

      assert HeartbeatPump.ingestion_endpoints(
               [
                 endpoint: @hap,
                 fallback_endpoint: "http://10.0.4.1:4000/api/internal/heartbeat"
               ],
               vms
             ) == [@hap, "http://10.0.4.1:4000/api/internal/heartbeat"]
    end

    test "B-1314: a blank fallback endpoint is still dropped" do
      vms = [%{name: "my-app-0876010f9637", ip: "10.1.1.41"}]

      assert HeartbeatPump.ingestion_endpoints([endpoint: @hap, fallback_endpoint: ""], vms) ==
               [@hap]
    end

    test "B-1314: a host WITH a local ops_center VM never consults peers" do
      # The peer lookup is an RPC. Doing it on host4/5 — where the local
      # bypass already answers — would be a network call on every 10s tick for
      # nothing. The exact-list assertion is what pins that: any peer-derived
      # entry would show up here.
      vms = [%{name: "ops-center-45e1430363a5", ip: "10.1.1.12"}]

      assert HeartbeatPump.ingestion_endpoints([endpoint: @hap], vms) == [
               "http://10.1.1.12:4000/api/internal/heartbeat",
               @hap
             ]
    end

    test "B-1314: peer_ops_center_urls/1 is [] with no clustered fusebox peers" do
      # Best-effort by contract: no peers, a peer that is down, or one running
      # a release without the function must yield [] rather than raise — the
      # pump must never crash a host over a discovery miss.
      assert HeartbeatPump.peer_ops_center_urls("/api/internal/heartbeat") == []
    end

    test "B-1314: peer discovery tolerates a missing cache table" do
      # TelemetryForwarder can call this before HeartbeatPump.init/1 has created
      # the ETS table. Losing the cache costs an RPC, never correctness.
      if :ets.whereis(:fusebox_peer_ops_center_urls) != :undefined do
        :ets.delete(:fusebox_peer_ops_center_urls)
      end

      assert HeartbeatPump.peer_ops_center_urls("/api/internal/telemetry") == []
    end

    test "reuses the configured endpoint's path for the direct URL" do
      vms = [%{name: "ops-center-45e1430363a5", ip: "10.0.0.1"}]

      assert HeartbeatPump.ingestion_endpoints(
               [endpoint: "https://ops-center.example.com/custom/hb"],
               vms
             ) == [
               "http://10.0.0.1:4000/custom/hb",
               "https://ops-center.example.com/custom/hb"
             ]
    end
  end

  describe "hash_from_image_path/1" do
    @hash String.duplicate("a1b2c3d4", 8)

    test "extracts the hash from a distributed/legacy <sha256>.ext4 path" do
      assert HeartbeatPump.hash_from_image_path(
               "/var/lib/firecracker/artifacts/my_app/#{@hash}.ext4"
             ) == @hash
    end

    test "extracts the hash from a B-120 assembled <slug>_<sha256>.ext4 path" do
      # Regression: boot_image_path/2 names tarball-assembled images
      # `<slug>_<hash>.ext4`. Returning nil here pins observed_version and
      # swap-loops forever (2026-06-08 my_app tarball livelock).
      assert HeartbeatPump.hash_from_image_path(
               "/var/lib/firecracker/images/my_app_#{@hash}.ext4"
             ) == @hash
    end

    test "handles a multi-underscore slug prefix" do
      assert HeartbeatPump.hash_from_image_path("/img/reports_#{@hash}.ext4") ==
               @hash
    end

    test "returns nil for a non-hash legacy version suffix" do
      assert HeartbeatPump.hash_from_image_path("/img/my_app_0.1.1780921631.ext4") == nil
    end

    test "returns nil for nil / non-binary input" do
      assert HeartbeatPump.hash_from_image_path(nil) == nil
      assert HeartbeatPump.hash_from_image_path(:not_a_path) == nil
    end
  end
end
