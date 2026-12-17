defmodule Fusebox.ControlPlanePhasedSwapTest do
  # async: false — globally-named LockManager + Application env adapter.
  use ExUnit.Case, async: false

  alias Fusebox.ControlPlane

  setup_all do
    case Process.whereis(Fusebox.LockManager) do
      nil -> {:ok, _} = Fusebox.LockManager.start_link([])
      _pid -> :ok
    end

    :ok
  end

  setup do
    {:ok, agent} = Agent.start_link(fn -> %{calls: [], stubs: %{}} end)
    on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)
    %{agent: agent}
  end

  defmodule FakeAdapter do
    @moduledoc false
    @behaviour Fusebox.ControlPlane.Adapter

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
      stub(:write_env, :ok)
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
      Agent.update(Process.get(:fake_agent), fn s -> %{s | calls: s.calls ++ [{fun, args}]} end)
    end

    defp stub(fun, default) do
      Agent.get(Process.get(:fake_agent), fn s -> Map.get(s.stubs, fun, default) end)
    end
  end

  defp set_stub(agent, fun, value) do
    Agent.update(agent, fn s -> %{s | stubs: Map.put(s.stubs, fun, value)} end)
  end

  defp call_funs(agent) do
    Agent.get(agent, & &1.calls) |> Enum.map(fn {fun, _} -> fun end)
  end

  defp with_artifact(slug, hash, fun) do
    base = System.tmp_dir!() |> Path.join("fb-phased-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, slug))
    File.write!(Path.join([base, slug, "#{hash}.ext4"]), "")

    try do
      fun.(base)
    after
      File.rm_rf!(base)
    end
  end

  describe "start_vm_for_version/4" do
    test "runs write_env → inject_image → start_vm → start_app and does NOT touch HAProxy or stop_vm",
         %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        FakeAdapter.set_agent(agent)

        assert :ok =
                 ControlPlane.start_vm_for_version(slug, hash, "cfg-1",
                   adapter: FakeAdapter,
                   artifact_dir: base
                 )

        funs = call_funs(agent)
        assert :write_env in funs
        assert :inject_image in funs
        assert :start_vm in funs
        assert :start_app in funs
        refute :register_haproxy in funs
        refute :stop_vm in funs
        refute :health_check in funs
      end)
    end

    test "returns :artifact_not_on_disk when artifact file is missing", %{agent: agent} do
      base =
        System.tmp_dir!() |> Path.join("fb-phased-miss-#{System.unique_integer([:positive])}")

      File.mkdir_p!(base)
      FakeAdapter.set_agent(agent)

      assert {:error, :artifact_not_on_disk} =
               ControlPlane.start_vm_for_version("ops_center", "abcdef0123456789", "cfg",
                 adapter: FakeAdapter,
                 artifact_dir: base
               )

      # B-115: the idempotency running-check runs first (a running VM is
      # success regardless of artifact-on-disk); it returns false here, so
      # the start proceeds and fails on the missing artifact. No
      # destructive work ran.
      assert call_funs(agent) == [:vm_running?]
    end

    test "propagates start_app failure as the swap_phase error", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        FakeAdapter.set_agent(agent)
        set_stub(agent, :start_app, {:error, :ssh_timeout})

        assert {:error, :ssh_timeout} =
                 ControlPlane.start_vm_for_version(slug, hash, "cfg-1",
                   adapter: FakeAdapter,
                   artifact_dir: base
                 )
      end)
    end

    # B-115: a re-dispatch for a VM that is already running must NOT
    # re-run the start sequence (which rm-rf's + re-copies the rootfs).
    # This was the 2026-06-07 retry-copy thrash: the OpsCenter 90s RPC
    # timeout fired while a multi-GB cold copy on HDD md2 was still
    # running, the reconciler re-dispatched, and the just-booted VM was
    # torn down and re-copied. The documented §3.4.1 idempotency now
    # holds: vm_running? == true → :ok, no work.
    test "is an idempotent no-op when the VM is already running (no re-copy)", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        FakeAdapter.set_agent(agent)
        set_stub(agent, :vm_running?, true)

        assert :ok =
                 ControlPlane.start_vm_for_version(slug, hash, "cfg-1",
                   adapter: FakeAdapter,
                   artifact_dir: base
                 )

        funs = call_funs(agent)
        # The expensive / destructive steps must NOT run.
        refute :inject_image in funs
        refute :start_vm in funs
        refute :start_app in funs
        refute :stop_vm in funs
        # It did consult kernel reality.
        assert :vm_running? in funs
      end)
    end

    # The complement: when the VM is NOT running, the start proceeds
    # normally (guards against the short-circuit over-firing).
    test "proceeds with the full start when the VM is not running", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        FakeAdapter.set_agent(agent)
        set_stub(agent, :vm_running?, false)

        assert :ok =
                 ControlPlane.start_vm_for_version(slug, hash, "cfg-1",
                   adapter: FakeAdapter,
                   artifact_dir: base
                 )

        funs = call_funs(agent)
        assert :inject_image in funs
        assert :start_vm in funs
        assert :start_app in funs
      end)
    end
  end

  describe "health_check_vm/3" do
    test "calls adapter.health_check with the named VM exactly once", %{agent: agent} do
      FakeAdapter.set_agent(agent)
      hash = "0123456789abcdef"

      assert :ok =
               ControlPlane.health_check_vm("ops_center", hash, adapter: FakeAdapter)

      assert [{:health_check, [vm_name, opts]}] = Agent.get(agent, & &1.calls)

      assert vm_name ==
               "ops-center-012345678"
               |> then(fn _ -> ControlPlane.vm_name("ops_center", hash) end)

      # B-065: the adapter is given a 30s back-off budget so a new VM
      # whose Phoenix port hasn't bound yet (2-5s after beam start) isn't
      # reported down on a single-shot econnrefused (the 2026-06-02
      # wiki/cafemanager/ops_center outage). Reconciler still re-fires the
      # phase across ticks; the budget just absorbs the boot race.
      assert Keyword.get(opts, :health_budget_ms) == 30_000
    end

    test "propagates health failure", %{agent: agent} do
      FakeAdapter.set_agent(agent)
      set_stub(agent, :health_check, {:error, {:health_unhealthy, 503}})

      assert {:error, {:health_unhealthy, 503}} =
               ControlPlane.health_check_vm("ops_center", "abcdef0123456789",
                 adapter: FakeAdapter
               )
    end
  end

  describe "stop_vm_for_version/3" do
    test "stops the VM at the named hash", %{agent: agent} do
      FakeAdapter.set_agent(agent)
      hash = "0123456789abcdef"
      expected = ControlPlane.vm_name("ops_center", hash)

      assert :ok = ControlPlane.stop_vm_for_version("ops_center", hash, adapter: FakeAdapter)

      # B-1057: the stop is followed by a kernel-truth check. `:ok` from this
      # primitive is a claim the reconciler reaps an old VM on, so it has to mean
      # "verified gone", not "the call returned".
      assert [{:stop_vm, [^expected]}, {:vm_running?, [^expected]}] =
               Agent.get(agent, & &1.calls)
    end

    test "treats :not_found from adapter as :ok when the kernel agrees it is gone",
         %{agent: agent} do
      FakeAdapter.set_agent(agent)
      set_stub(agent, :stop_vm, {:error, :not_found})

      assert :ok =
               ControlPlane.stop_vm_for_version("ops_center", "abcdef0123456789",
                 adapter: FakeAdapter
               )
    end

    # B-1057: the case that leaked two VMs on host4 for 12 h and 40 h. The
    # adapter's registry has no record of the VM, so the stop reports
    # `:not_found` — but the kernel still has the firecracker process. Reporting
    # `:ok` here advances `swap_reap_old` and closes the swap over a VM that is
    # still running and still holding its memory.
    test "refuses :ok when the VM is still running after a :not_found stop", %{agent: agent} do
      FakeAdapter.set_agent(agent)
      set_stub(agent, :stop_vm, {:error, :not_found})
      set_stub(agent, :vm_running?, true)

      expected = ControlPlane.vm_name("ops_center", "abcdef0123456789")

      assert {:error, {:still_running, ^expected}} =
               ControlPlane.stop_vm_for_version("ops_center", "abcdef0123456789",
                 adapter: FakeAdapter
               )
    end

    test "refuses :ok when the VM survives a stop that claimed success", %{agent: agent} do
      FakeAdapter.set_agent(agent)
      set_stub(agent, :vm_running?, true)

      expected = ControlPlane.vm_name("ops_center", "abcdef0123456789")

      assert {:error, {:still_running, ^expected}} =
               ControlPlane.stop_vm_for_version("ops_center", "abcdef0123456789",
                 adapter: FakeAdapter
               )
    end

    test "propagates other errors", %{agent: agent} do
      FakeAdapter.set_agent(agent)
      set_stub(agent, :stop_vm, {:error, :systemd_busy})

      assert {:error, :systemd_busy} =
               ControlPlane.stop_vm_for_version("ops_center", "abcdef0123456789",
                 adapter: FakeAdapter
               )
    end
  end
end
