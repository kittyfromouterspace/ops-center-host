defmodule Fusebox.ControlPlaneStartStepTelemetryTest do
  @moduledoc """
  B-445 §A: `start_vm_for_version` must emit one `[:fusebox, :vm, :start_step]`
  span per sub-step, and must not change its own behaviour by doing so.

  `swap_start_new` is 85-90% of a swap's wall-clock (p50 143s / p90 380s,
  measured 2026-07-28) and emitted a single opaque whole-call span, so nobody
  could say whether the time was image assembly, VM boot, or `start_app`. Host
  traces put golden-zvol assembly at 4-17s and Firecracker readiness ~1s after
  boot, which leaves ~140s unaccounted for; these spans are what will name it.

  The behaviour guards matter as much as the emission: instrumentation that
  swallows an error, or that reorders a `with`, would be worse than none.
  """
  # async: false — globally-named LockManager + telemetry handler attach.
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

    test_pid = self()
    handler_id = "start-step-test-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [[:fusebox, :vm, :start_step], [:fusebox, :vm, :start]],
      fn event, measurements, metadata, _ ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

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
      case Process.get(:fake_agent) do
        nil -> :ok
        agent -> Agent.update(agent, fn s -> %{s | calls: s.calls ++ [{fun, args}]} end)
      end
    end

    # A `{:raise, msg}` stub raises from inside the adapter, so a test can
    # exercise `timed_step`'s rescue/reraise path.
    defp stub(key, default) do
      value =
        case Process.get(:fake_agent) do
          nil -> default
          agent -> Agent.get(agent, fn s -> Map.get(s.stubs, key, default) end)
        end

      case value do
        {:raise, message} -> raise RuntimeError, message
        other -> other
      end
    end
  end

  defp set_stub(agent, key, value) do
    Agent.update(agent, fn s -> %{s | stubs: Map.put(s.stubs, key, value)} end)
  end

  defp with_artifact(slug, hash, fun) do
    base = System.tmp_dir!() |> Path.join("fb-steps-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, slug))
    File.write!(Path.join([base, slug, "#{hash}.ext4"]), "")

    try do
      fun.(base)
    after
      File.rm_rf!(base)
    end
  end

  # Drain every start_step event the test process received, in emission order.
  defp collect_steps(acc \\ []) do
    receive do
      {:telemetry, [:fusebox, :vm, :start_step], measurements, metadata} ->
        collect_steps([{metadata.step, measurements.duration_ms, metadata} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp collect_total do
    receive do
      {:telemetry, [:fusebox, :vm, :start], measurements, metadata} -> {measurements, metadata}
    after
      0 -> nil
    end
  end

  describe "a successful start" do
    test "emits one span per sub-step, in execution order", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        FakeAdapter.set_agent(agent)

        assert :ok =
                 ControlPlane.start_vm_for_version(slug, hash, "cfg-1",
                   adapter: FakeAdapter,
                   artifact_dir: base
                 )

        assert [:ensure_artifact, :stop_others, :write_env, :inject_image, :start_vm, :start_app] ==
                 collect_steps() |> Enum.map(&elem(&1, 0))
      end)
    end

    test "every span carries the identity ops_center needs to persist it", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        FakeAdapter.set_agent(agent)

        assert :ok =
                 ControlPlane.start_vm_for_version(slug, hash, "cfg-1",
                   adapter: FakeAdapter,
                   artifact_dir: base
                 )

        for {_step, duration, metadata} <- collect_steps() do
          # `project_slug`, not `slug` — this is the key ops_center's
          # TelemetryHandler.fusebox_scope/1 has always read, and the
          # mismatch is why the old whole-call event scoped to :unknown.
          assert metadata.project_slug == slug
          assert metadata.hash == hash
          assert metadata.vm_name =~ "ops-center-"
          assert metadata.placement_name == "default"
          assert metadata.outcome == :ok
          assert is_nil(metadata.reason)
          assert is_integer(duration) and duration >= 0
        end
      end)
    end

    test "the whole-call event carries the same identity, for the :total span", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        FakeAdapter.set_agent(agent)

        assert :ok =
                 ControlPlane.start_vm_for_version(slug, hash, "cfg-1",
                   adapter: FakeAdapter,
                   artifact_dir: base
                 )

        _ = collect_steps()
        assert {measurements, metadata} = collect_total()
        assert metadata.project_slug == slug
        # `slug` retained for wire compatibility with any consumer still
        # reading the pre-B-445 key.
        assert metadata.slug == slug
        assert metadata.vm_name =~ "ops-center-"
        assert is_integer(measurements.duration_ms)
      end)
    end

    test "a named placement is carried through", %{agent: agent} do
      slug = "my_app"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        FakeAdapter.set_agent(agent)

        assert :ok =
                 ControlPlane.start_vm_for_version(slug, hash, "cfg-1",
                   adapter: FakeAdapter,
                   artifact_dir: base,
                   placement_name: "ingest"
                 )

        for {_step, _d, metadata} <- collect_steps() do
          assert metadata.placement_name == "ingest"
        end
      end)
    end
  end

  describe "a failing start" do
    test "records the failing step with its outcome and reason, and stops there", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        FakeAdapter.set_agent(agent)
        set_stub(agent, :inject_image, {:error, :enospc})

        assert {:error, :enospc} =
                 ControlPlane.start_vm_for_version(slug, hash, "cfg-1",
                   adapter: FakeAdapter,
                   artifact_dir: base
                 )

        steps = collect_steps()

        # The `with` short-circuits, so no span past the failure.
        assert [:ensure_artifact, :stop_others, :write_env, :inject_image] ==
                 Enum.map(steps, &elem(&1, 0))

        {_step, _duration, metadata} = List.last(steps)
        assert metadata.outcome == :error
        assert metadata.reason == ":enospc"
      end)
    end

    test "a missing artifact is recorded as a failed ensure_artifact span", %{agent: agent} do
      base = System.tmp_dir!() |> Path.join("fb-steps-miss-#{System.unique_integer([:positive])}")
      File.mkdir_p!(base)
      FakeAdapter.set_agent(agent)

      assert {:error, :artifact_not_on_disk} =
               ControlPlane.start_vm_for_version("ops_center", "abcdef0123456789", "cfg",
                 adapter: FakeAdapter,
                 artifact_dir: base
               )

      assert [{:ensure_artifact, _duration, metadata}] = collect_steps()
      assert metadata.outcome == :error
      assert metadata.reason == ":artifact_not_on_disk"

      File.rm_rf!(base)
    end
  end

  describe "instrumentation does not change behaviour" do
    test "the idempotent already-running short-circuit emits no step spans", %{agent: agent} do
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

        # B-115's no-op must stay a no-op — no work, so no spans.
        assert collect_steps() == []
      end)
    end

    test "a raising step still emits its span, then re-raises", %{agent: agent} do
      slug = "ops_center"
      hash = "abcdef0123456789"

      with_artifact(slug, hash, fn base ->
        FakeAdapter.set_agent(agent)
        set_stub(agent, :start_vm, {:raise, "boom"})

        # A crashed step is a real failure. Instrumentation must not convert
        # it into a silent one by rescuing and returning something benign.
        assert_raise RuntimeError, "boom", fn ->
          ControlPlane.start_vm_for_version(slug, hash, "cfg-1",
            adapter: FakeAdapter,
            artifact_dir: base
          )
        end

        steps = collect_steps()
        names = Enum.map(steps, &elem(&1, 0))

        # …and the timing is still recorded, so a crash-shaped failure is not
        # a hole in the series.
        assert :start_vm in names
        refute :start_app in names

        {_step, _duration, metadata} = List.last(steps)
        assert metadata.outcome == :error
        assert metadata.reason == "boom"
      end)
    end
  end

  describe "B-445 §C9 slug attribution" do
    test "a co-located placement's spans carry the CONTROL-PLANE slug, not the VM-derived one" do
      # my-app-ingest-<hash> derives slug "my_app_ingest", but ops_center
      # calls that project "my_app" with placement "ingest". If the derived
      # name leaks into the spans, the app_* rows and the start_app/total rows
      # land under different project_slugs and cannot be grouped.
      assert Fusebox.VM.phase_ctx_for_test("my-app-ingest-abc123", "my_app_ingest",
               project_slug: "my_app",
               placement_name: "ingest"
             ).project_slug == "my_app"
    end

    test "without an explicit project_slug it falls back to the derived one" do
      assert Fusebox.VM.phase_ctx_for_test("wiki-abc123", "wiki", []).project_slug == "wiki"
    end
  end
end
