defmodule Fusebox.ControlPlaneTest do
  # async: false — we mutate Application env to inject a fake adapter
  # and we share the global Fusebox.LockManager.
  use ExUnit.Case, async: false

  alias Fusebox.ControlPlane

  setup_all do
    # The Application supervisor doesn't run in pure ExUnit; LockManager
    # uses a globally-named GenServer. Ensure it's up.
    case Process.whereis(Fusebox.LockManager) do
      nil -> {:ok, _} = Fusebox.LockManager.start_link([])
      _pid -> :ok
    end

    :ok
  end

  setup do
    # Stopped by ExUnit itself: an on_exit that checks alive? and then stops can
    # lose the race against the exit of the linked test process.
    agent = start_supervised!({Agent, fn -> %{calls: [], stubs: %{}} end})

    %{agent: agent}
  end

  defmodule FakeAdapter do
    @moduledoc false
    @behaviour Fusebox.ControlPlane.Adapter

    # Each callback consults a process-dictionary slot for the fake state.
    # Tests set it via set_state/1 before exercising the ControlPlane.

    def set_agent(agent), do: Process.put(:fake_agent, agent)

    @impl true
    def find_vm_for_project(slug) do
      record(:find_vm_for_project, [slug])
      stub(:find_vm_for_project, :not_found)
    end

    @impl true
    def stop_vm(name) do
      record(:stop_vm, [name])
      stub(:stop_vm, :ok)
    end

    @impl true
    def start_vm(name, slug, artifact_path, opts) do
      record(:start_vm, [name, slug, artifact_path, opts])
      stub(:start_vm, {:ok, %{name: name, image: artifact_path}})
    end

    @impl true
    def inject_image(slug, hash, path, opts) do
      record(:inject_image, [slug, hash, path, opts])
      stub(:inject_image, {:ok, %{}})
    end

    @impl true
    def write_env(slug, opts) do
      record(:write_env, [slug, opts])

      result = stub(:write_env, :ok)

      # Mirror DefaultAdapter: actually put the bytes on disk when the caller
      # supplies both content and a path. Without this the adapter cannot
      # exercise anything that reasons about the env FILE — notably the B-871
      # rollback, whose whole job is to undo this write.
      with :ok <- result,
           content when is_binary(content) <- Keyword.get(opts, :env_content),
           path when is_binary(path) <- Keyword.get(opts, :env_file) do
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, content)
      end

      result
    end

    @impl true
    def restart_vm(name, opts) do
      record(:restart_vm, [name, opts])
      stub(:restart_vm, :ok)
    end

    @impl true
    def start_app(name, slug, opts) do
      record(:start_app, [name, slug, opts])
      stub(:start_app, :ok)
    end

    @impl true
    def health_check(name, opts) do
      record(:health_check, [name, opts])
      stub(:health_check, :ok)
    end

    @impl true
    def register_haproxy(slug, name, opts) do
      record(:register_haproxy, [slug, name, opts])
      stub(:register_haproxy, :ok)
    end

    @impl true
    def vm_running?(name) do
      record(:vm_running?, [name])
      stub(:vm_running?, false)
    end

    defp record(fun, args) do
      Agent.update(Process.get(:fake_agent), fn state ->
        %{state | calls: state.calls ++ [{fun, args}]}
      end)
    end

    defp stub(fun, default) do
      Agent.get(Process.get(:fake_agent), fn state ->
        Map.get(state.stubs, fun, default)
      end)
    end
  end

  defp set_stub(agent, fun, value) do
    Agent.update(agent, fn state ->
      %{state | stubs: Map.put(state.stubs, fun, value)}
    end)
  end

  defp calls(agent) do
    Agent.get(agent, & &1.calls)
  end

  defp call_funs(agent), do: Enum.map(calls(agent), fn {fun, _} -> fun end)

  defp with_artifact(slug, hash, fun) do
    base = System.tmp_dir!() |> Path.join("fb-cp-#{System.unique_integer([:positive])}")
    project_dir = Path.join(base, slug)
    File.mkdir_p!(project_dir)
    path = Path.join(project_dir, "#{hash}.ext4")
    File.write!(path, "")

    try do
      fun.(base)
    after
      File.rm_rf!(base)
    end
  end

  defp opts_for(agent, base) do
    [
      adapter: FakeAdapter,
      artifact_dir: base,
      replica_servers: ["host1"],
      source_ref: "source-sha",
      # Tight retry budget so health-check failure tests fail fast.
      health_budget_ms: 50,
      health_retry_sleep_ms: 10
    ]
    |> tap(fn _ -> FakeAdapter.set_agent(agent) end)
  end

  describe "apply_version pre-flight" do
    test "returns :artifact_not_on_disk when artifact file is missing", %{agent: agent} do
      base = System.tmp_dir!() |> Path.join("fb-cp-missing-#{System.unique_integer([:positive])}")
      File.mkdir_p!(base)
      FakeAdapter.set_agent(agent)

      assert {:error, :artifact_not_on_disk} =
               ControlPlane.apply_version("ops_center", "abcdef0123456789", "cfg-1",
                 adapter: FakeAdapter,
                 artifact_dir: base
               )

      assert call_funs(agent) == []
    end

    test "advances when the artifact file exists", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        opts = opts_for(agent, base)
        assert :ok = ControlPlane.apply_version(slug, hash, "cfg-1", opts)

        funs = call_funs(agent)
        assert :write_env in funs
        assert :inject_image in funs
        assert :start_vm in funs
        assert :health_check in funs
        assert :register_haproxy in funs
      end)
    end

    test "B-200: a reuse-dependent links its source tarball on this path and advances (no hand-created symlink)",
         %{agent: agent} do
      src_slug = "my_app"
      dep_slug = "my_app_ingest"
      hash = "abcdef0123456789"

      base =
        System.tmp_dir!() |> Path.join("fb-cp-reuse-av-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(base, src_slug))
      # Source has the real tarball; the dependent slug has NO symlink yet — the
      # exact state the reconciler hits on a fresh my_app build. Pre-B-200-fix
      # this returned :artifact_not_on_disk (apply_version never linked).
      File.write!(Path.join([base, src_slug, "#{hash}.tar.gz"]), "src-tarball")
      dep = Path.join([base, dep_slug, "#{hash}.tar.gz"])
      refute File.exists?(dep)

      try do
        opts = opts_for(agent, base) ++ [artifact_source_slug: src_slug]
        assert :ok = ControlPlane.apply_version(dep_slug, hash, "cfg-1", opts)

        # apply_version itself created the reuse symlink — not an operator.
        assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dep)
        assert File.read_link!(dep) == "../#{src_slug}/#{hash}.tar.gz"
        assert :inject_image in call_funs(agent)
      after
        File.rm_rf!(base)
      end
    end
  end

  describe "apply_version idempotent fast path" do
    test "returns :ok without acting when VM is already serving the artifact", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        opts = opts_for(agent, base)

        artifact_path = Path.join([base, slug, "#{hash}.ext4"])

        # The VM already exists, with the right image, and config matches.
        existing = %{
          name: ControlPlane.vm_name(slug, hash),
          image: artifact_path,
          opts: [config_hash: "cfg-1"]
        }

        set_stub(agent, :find_vm_for_project, {:ok, existing})

        assert :ok = ControlPlane.apply_version(slug, hash, "cfg-1", opts)

        funs = call_funs(agent)
        # Fast path: should NOT have done any of the heavy work.
        refute :inject_image in funs
        refute :start_vm in funs
        refute :register_haproxy in funs
      end)
    end

    test "fast path skipped when config_hash differs", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        opts = opts_for(agent, base)
        artifact_path = Path.join([base, slug, "#{hash}.ext4"])

        existing = %{
          name: ControlPlane.vm_name(slug, hash),
          image: artifact_path,
          opts: [config_hash: "cfg-OLD"]
        }

        set_stub(agent, :find_vm_for_project, {:ok, existing})

        assert :ok = ControlPlane.apply_version(slug, hash, "cfg-NEW", opts)

        funs = call_funs(agent)
        assert :inject_image in funs
        assert :start_vm in funs
      end)
    end
  end

  describe "apply_version failure paths" do
    test "haproxy reload failure rolls back the started VM", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        opts = opts_for(agent, base)

        set_stub(
          agent,
          :register_haproxy,
          {:error, :haproxy_reload_failed}
        )

        assert {:error, :haproxy_reload_failed} =
                 ControlPlane.apply_version(slug, hash, "cfg-1", opts)

        # Best-effort rollback: stop_vm should have been called for the new VM.
        assert Enum.any?(calls(agent), fn
                 {:stop_vm, [name]} ->
                   String.contains?(name, String.slice(hash, 0, 12))

                 _ ->
                   false
               end)
      end)
    end

    test "health check failure stops with that error and does not register haproxy",
         %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        opts = opts_for(agent, base)
        set_stub(agent, :health_check, {:error, :unhealthy})

        assert {:error, :unhealthy} = ControlPlane.apply_version(slug, hash, "cfg-1", opts)

        funs = call_funs(agent)
        refute :register_haproxy in funs
      end)
    end
  end

  describe "apply_config" do
    test "regenerates env, restarts VM, health-checks", %{agent: agent} do
      slug = "ops_center"
      FakeAdapter.set_agent(agent)

      set_stub(agent, :find_vm_for_project, {:ok, %{name: "vm-1", image: nil}})

      assert :ok =
               ControlPlane.apply_config(slug, "cfg-2",
                 adapter: FakeAdapter,
                 source_ref: "ref"
               )

      funs = call_funs(agent)
      assert :write_env in funs
      assert :restart_vm in funs
      assert :health_check in funs
    end

    # B-871: OpsCenter derives `observed_config_hash` from this file and treats
    # observed == desired as convergence. A new hash left on disk beside a VM
    # still running the old env is convergence evidence for something that never
    # happened — that is how my_app/ingest sat on stale registry-A pull config on
    # 2026-08-01 while ops_center reported it converged.
    test "rolls the env file back when the restart fails", %{agent: agent} do
      FakeAdapter.set_agent(agent)
      set_stub(agent, :find_vm_for_project, {:ok, %{name: "vm-1", image: nil}})
      set_stub(agent, :restart_vm, {:error, :boom})

      dir = System.tmp_dir!() |> Path.join("fb-env-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "ops_center-ingest.env")
      File.write!(path, "OLD=1\n")

      assert {:error, :boom} =
               ControlPlane.apply_config("ops_center", "cfg-2",
                 adapter: FakeAdapter,
                 env_file: path,
                 env_content: "NEW=2\n"
               )

      assert File.read!(path) == "OLD=1\n",
             "the env file must still describe the RUNNING config, or ops_center false-converges"
    end

    test "rolls back when the health check fails after a successful restart", %{agent: agent} do
      # The nastier shape: the VM did restart, but came up unhealthy. The config
      # is still not live, so the file must not advertise it.
      FakeAdapter.set_agent(agent)
      set_stub(agent, :find_vm_for_project, {:ok, %{name: "vm-1", image: nil}})
      set_stub(agent, :health_check, {:error, :unhealthy})

      dir = System.tmp_dir!() |> Path.join("fb-env-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "ops_center-ingest.env")
      File.write!(path, "OLD=1\n")

      assert {:error, _} =
               ControlPlane.apply_config("ops_center", "cfg-2",
                 adapter: FakeAdapter,
                 env_file: path,
                 env_content: "NEW=2\n",
                 health_budget_ms: 0
               )

      assert File.read!(path) == "OLD=1\n"
    end

    test "health_gate: :none skips the HTTP gate for an http-less placement", %{agent: agent} do
      # B-899: my_app's ingest/build/parse/compute (and build_agent) serve no
      # HTTP on health_port — they self-report over the heartbeat. The HTTP gate
      # can therefore NEVER pass, so apply_config failed on every attempt, rolled
      # the env back, and the reconciler re-dispatched forever. Four of six
      # my_app placements sat in that livelock on 2026-08-04.
      FakeAdapter.set_agent(agent)
      set_stub(agent, :find_vm_for_project, {:ok, %{name: "vm-1", image: nil}})
      set_stub(agent, :health_check, {:error, :health_check_budget_exhausted})

      dir = System.tmp_dir!() |> Path.join("fb-env-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "my_app-ingest.env")
      File.write!(path, "OLD=1\n")

      assert :ok =
               ControlPlane.apply_config("my_app", "cfg-2",
                 adapter: FakeAdapter,
                 env_file: path,
                 env_content: "NEW=2\n",
                 health_gate: :none
               )

      assert File.read!(path) == "NEW=2\n",
             "the new config is live, so the file must advertise it"

      refute :health_check in call_funs(agent),
             "an http-less placement must not be probed over HTTP at all"
    end

    test "health_gate defaults to :http, so the gate still runs unasked", %{agent: agent} do
      # The opt is opt-IN. An http project that stops serving /health must still
      # fail and roll back exactly as before.
      FakeAdapter.set_agent(agent)
      set_stub(agent, :find_vm_for_project, {:ok, %{name: "vm-1", image: nil}})
      set_stub(agent, :health_check, {:error, :unhealthy})

      dir = System.tmp_dir!() |> Path.join("fb-env-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "my_app.env")
      File.write!(path, "OLD=1\n")

      assert {:error, _} =
               ControlPlane.apply_config("my_app", "cfg-2",
                 adapter: FakeAdapter,
                 env_file: path,
                 env_content: "NEW=2\n",
                 health_budget_ms: 0
               )

      assert File.read!(path) == "OLD=1\n"
      assert :health_check in call_funs(agent)
    end

    test "keeps the NEW env when everything succeeds", %{agent: agent} do
      FakeAdapter.set_agent(agent)
      set_stub(agent, :find_vm_for_project, {:ok, %{name: "vm-1", image: nil}})

      dir = System.tmp_dir!() |> Path.join("fb-env-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "ops_center-ingest.env")
      File.write!(path, "OLD=1\n")

      assert :ok =
               ControlPlane.apply_config("ops_center", "cfg-2",
                 adapter: FakeAdapter,
                 env_file: path,
                 env_content: "NEW=2\n"
               )

      assert File.read!(path) == "NEW=2\n"
    end

    test "removes the file it created when there was none before and the apply fails", %{
      agent: agent
    } do
      # First-ever config for a placement: rolling back to "the previous file"
      # means removing ours, not restoring bytes that never existed.
      FakeAdapter.set_agent(agent)
      set_stub(agent, :find_vm_for_project, {:ok, %{name: "vm-1", image: nil}})
      set_stub(agent, :restart_vm, {:error, :boom})

      dir = System.tmp_dir!() |> Path.join("fb-env-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "ops_center-ingest.env")

      assert {:error, :boom} =
               ControlPlane.apply_config("ops_center", "cfg-2",
                 adapter: FakeAdapter,
                 env_file: path,
                 env_content: "NEW=2\n"
               )

      refute File.exists?(path)
    end

    test "no env_content means no write and nothing to roll back", %{agent: agent} do
      # The legacy path where OpsCenter wrote the env itself. write_env is a
      # no-op, so a failed restart must leave the file untouched rather than
      # deleting a file this call never created.
      FakeAdapter.set_agent(agent)
      set_stub(agent, :find_vm_for_project, {:ok, %{name: "vm-1", image: nil}})
      set_stub(agent, :restart_vm, {:error, :boom})

      dir = System.tmp_dir!() |> Path.join("fb-env-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "ops_center-ingest.env")
      File.write!(path, "LEGACY=1\n")

      assert {:error, :boom} =
               ControlPlane.apply_config("ops_center", "cfg-2",
                 adapter: FakeAdapter,
                 env_file: path
               )

      assert File.read!(path) == "LEGACY=1\n"
    end

    test "returns :vm_not_found when there is no running VM for the project", %{agent: agent} do
      FakeAdapter.set_agent(agent)
      set_stub(agent, :find_vm_for_project, :not_found)

      assert {:error, :vm_not_found} =
               ControlPlane.apply_config("ops_center", "cfg-2", adapter: FakeAdapter)
    end

    # B-699: on a host running two placements of one project, slug-only lookup
    # picked whichever VM it found first — an apply_config for `parse` wrote
    # parse's env into the pinned `build` VM and restarted it, killing the sole
    # indexer for ~12.5 h on `eaddrnotavail`.
    test "targets the NAMED placement VM, not whatever the slug finds", %{agent: agent} do
      FakeAdapter.set_agent(agent)
      # The slug-only lookup would hand back the sibling `parse` VM.
      set_stub(
        agent,
        :find_vm_for_project,
        {:ok, %{name: "my-app-parse-cafd9ac1a994", image: nil}}
      )

      set_stub(agent, :vm_running?, true)

      assert :ok =
               ControlPlane.apply_config("my_app", "cfg-2",
                 adapter: FakeAdapter,
                 artifact_hash:
                   "b6dcb0d5e61f0000000000000000000000000000000000000000000000000000",
                 placement_name: "build"
               )

      restarted = for {:restart_vm, [name, _]} <- calls(agent), do: name
      assert restarted == ["my-app-build-b6dcb0d5e61f"]
      refute "my-app-parse-cafd9ac1a994" in restarted
    end

    test "fails closed when the named placement VM is not running", %{agent: agent} do
      # Falling back to a sibling is exactly the bug — never do it.
      FakeAdapter.set_agent(agent)

      set_stub(
        agent,
        :find_vm_for_project,
        {:ok, %{name: "my-app-parse-cafd9ac1a994", image: nil}}
      )

      set_stub(agent, :vm_running?, false)

      assert {:error, {:vm_not_found, "my-app-build-b6dcb0d5e61f"}} =
               ControlPlane.apply_config("my_app", "cfg-2",
                 adapter: FakeAdapter,
                 artifact_hash:
                   "b6dcb0d5e61f0000000000000000000000000000000000000000000000000000",
                 placement_name: "build"
               )

      refute :restart_vm in call_funs(agent)
    end

    test "a caller that names no artifact keeps the legacy slug-only behaviour", %{agent: agent} do
      FakeAdapter.set_agent(agent)
      set_stub(agent, :find_vm_for_project, {:ok, %{name: "ops-center-abc123", image: nil}})

      assert :ok = ControlPlane.apply_config("ops_center", "cfg-2", adapter: FakeAdapter)

      restarted = for {:restart_vm, [name, _]} <- calls(agent), do: name
      assert restarted == ["ops-center-abc123"]
    end
  end

  describe "expected_vm_name/2 (B-699)" do
    test "renders the placement-qualified name when the caller names the target" do
      opts = [artifact_hash: "b6dcb0d5e61f0000", placement_name: "build"]
      assert ControlPlane.expected_vm_name("my_app", opts) == "my-app-build-b6dcb0d5e61f"
    end

    test "\"default\" placement keeps the unqualified legacy name" do
      opts = [artifact_hash: "b6dcb0d5e61f0000", placement_name: "default"]
      assert ControlPlane.expected_vm_name("my_app", opts) == "my-app-b6dcb0d5e61f"
    end

    test "nil without an artifact_hash, so legacy callers fall through" do
      assert ControlPlane.expected_vm_name("my_app", placement_name: "build") == nil
      assert ControlPlane.expected_vm_name("my_app", []) == nil
    end
  end

  describe "vm_name/2" do
    test "uses dashed slug + 12-char hash prefix" do
      assert ControlPlane.vm_name("ops_center", "abcdef0123456789ffff") ==
               "ops-center-abcdef012345"

      assert ControlPlane.vm_name("reports", "1234567890abcdef") ==
               "reports-1234567890ab"
    end
  end

  describe "vm_name/3 — per-placement (B-409)" do
    test "embeds a non-default placement; byte-identical for nil/default" do
      assert ControlPlane.vm_name("my_app", "abcdef0123456789ffff", "ingest") ==
               "my-app-ingest-abcdef012345"

      # nil / "default" → the legacy <slug>-<hash> shape (back-compat).
      assert ControlPlane.vm_name("my_app", "abcdef0123456789ffff", nil) ==
               ControlPlane.vm_name("my_app", "abcdef0123456789ffff")

      assert ControlPlane.vm_name("my_app", "abcdef0123456789ffff", "default") ==
               "my-app-abcdef012345"
    end
  end

  describe "push_boot_token/4 (B-069)" do
    test "derives the VM name from (slug, hash) and delegates the token to the pusher" do
      test_pid = self()

      pusher = fn vm, token ->
        send(test_pid, {:pushed, vm, token})
        :ok
      end

      assert :ok =
               ControlPlane.push_boot_token(
                 "cafe_manager",
                 "abcdef0123456789ffff",
                 "tok-123",
                 pusher: pusher
               )

      assert_received {:pushed, "cafe-manager-abcdef012345", "tok-123"}
    end

    test "surfaces the pusher's error" do
      pusher = fn _vm, _token -> {:error, :boot_token_push_failed} end

      assert {:error, :boot_token_push_failed} =
               ControlPlane.push_boot_token("wiki", "0123456789abcdef", "t", pusher: pusher)
    end
  end

  describe "B-229 #2 merge_swap_servers/3 (swap converge preserves the peer)" do
    test "keeps the peer at its current address and repoints only the local slot" do
      current = [
        %{name: "s4", addr: "172.20.4.41", port: 4000, state: :up},
        %{name: "s5", addr: "172.20.5.41", port: 4000, state: :up}
      ]

      # New host4 VM IP (same /24 as s4) — s4 is replaced, s5 (peer) untouched.
      urls = ControlPlane.merge_swap_servers(current, "172.20.4.99", 4000)

      assert "http://172.20.5.41:4000" in urls, "peer slot kept at its current addr"
      assert "http://172.20.4.99:4000" in urls, "local slot repointed to the new VM"
      refute "http://172.20.4.41:4000" in urls, "old local addr dropped"
      assert length(urls) == 2, "membership preserved (no collapse → no reload)"
    end

    test "single-server backend yields just the new VM" do
      current = [%{name: "s5", addr: "172.20.5.41", port: 4000, state: :up}]

      assert ControlPlane.merge_swap_servers(current, "172.20.5.99", 4000) ==
               ["http://172.20.5.99:4000"]
    end

    # 2026-07-09: HAProxyRuntime.list_servers maps HAProxy's `-` (no port) to 0
    # for a peer slot mid-reconfiguration during a swap. Building `http://addr:0`
    # from it rendered `server s5 addr:0` → HAProxy FATAL config → every reload
    # on the host wedged → my_app swap stall + fleet-wide stale-backend 503.
    # A transient/unresolvable peer must be DROPPED, never turned into a URL.
    test "drops a peer slot reporting a 0 port (Runtime-API `-`) instead of emitting addr:0" do
      current = [
        %{name: "s4", addr: "172.20.4.41", port: 0, state: :maint},
        %{name: "s5", addr: "172.20.5.41", port: 4000, state: :up}
      ]

      # New host4 VM — s4 (same /24) is the local slot being replaced; the
      # peer s5 is healthy and kept; the transient 0-port entry never appears.
      urls = ControlPlane.merge_swap_servers(current, "172.20.4.99", 4000)

      assert urls == ["http://172.20.5.41:4000", "http://172.20.4.99:4000"]
      refute Enum.any?(urls, &String.ends_with?(&1, ":0"))
    end

    test "drops a peer with a missing/`-` address instead of emitting a portless URL" do
      current = [
        %{name: "s4", addr: "172.20.4.41", port: 4000, state: :up},
        %{name: "s5", addr: "-", port: 4000, state: :new}
      ]

      # New host5 VM — s4 (peer, valid) kept; the `-`-addr s5 slot dropped.
      urls = ControlPlane.merge_swap_servers(current, "172.20.5.99", 4000)

      assert urls == ["http://172.20.4.41:4000", "http://172.20.5.99:4000"]
    end

    test "all peers unresolvable → converge degrades to just the new VM (still valid)" do
      current = [
        %{name: "s5", addr: "172.20.5.41", port: 0, state: :maint}
      ]

      assert ControlPlane.merge_swap_servers(current, "172.20.4.99", 4000) ==
               ["http://172.20.4.99:4000"]
    end
  end
end
