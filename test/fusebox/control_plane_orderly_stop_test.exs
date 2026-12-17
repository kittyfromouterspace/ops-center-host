defmodule Fusebox.ControlPlaneOrderlyStopTest do
  @moduledoc """
  B-1004 — the guest gets to run `terminate/2` before its VM is destroyed.

  A VM is killed abruptly on every swap, so the guest BEAM never runs its
  shutdown sequence: supervisors do not terminate their children and
  `terminate/2` never runs. That is the contract an Erlang/Elixir application
  and its libraries are written against, and skipping it breaks all of them at
  once. The measured cost was PgBouncer client slots — a killed VM's sockets are
  never FIN'd, so the pooler held them ESTABLISHED forever; host4 reached
  1000/1000 `max_client_conn` over 57 days and 503'd myapp.com.

  The property that matters most here is that the new step can never make things
  worse: whatever the guest does, the VM is still destroyed.
  """
  use ExUnit.Case, async: false

  alias Fusebox.ControlPlane

  defmodule StopRecordingAdapter do
    @moduledoc false
    @behaviour Fusebox.ControlPlane.Adapter

    def find_vm_for_project(_slug), do: :not_found
    def start_vm(_n, _s, _p, _o), do: :ok
    def inject_image(_s, _h, _p, _o), do: :ok
    def write_env(_s, _o), do: :ok
    def restart_vm(_n, _o), do: :ok
    def start_app(_n, _s, _o), do: :ok
    def health_check(_n, _o), do: :ok
    def register_haproxy(_s, _n, _o), do: :ok

    def stop_app(name, _slug, _opts) do
      send(self(), {:stop_app_called, name})
      Agent.update(__MODULE__, &[{:stop_app, name} | &1])
      Application.get_env(:fusebox, :test_stop_app_result, :ok)
    end

    def stop_vm(name) do
      Agent.update(__MODULE__, &[{:stop_vm, name} | &1])
      :ok
    end
  end

  defmodule NoStopAppAdapter do
    @moduledoc false
    @behaviour Fusebox.ControlPlane.Adapter

    def find_vm_for_project(_slug), do: :not_found
    def start_vm(_n, _s, _p, _o), do: :ok
    def inject_image(_s, _h, _p, _o), do: :ok
    def write_env(_s, _o), do: :ok
    def restart_vm(_n, _o), do: :ok
    def start_app(_n, _s, _o), do: :ok
    def health_check(_n, _o), do: :ok
    def register_haproxy(_s, _n, _o), do: :ok

    def stop_vm(name) do
      Agent.update(
        Fusebox.ControlPlaneOrderlyStopTest.StopRecordingAdapter,
        &[{:stop_vm, name} | &1]
      )

      :ok
    end
  end

  setup do
    start_supervised!(%{
      id: StopRecordingAdapter,
      start: {Agent, :start_link, [fn -> [] end, [name: StopRecordingAdapter]]}
    })

    on_exit(fn ->
      Application.delete_env(:fusebox, :test_stop_app_result)
      Application.delete_env(:fusebox, :app_stop_budget_ms)
    end)

    :ok
  end

  defp calls, do: StopRecordingAdapter |> Agent.get(& &1) |> Enum.reverse()

  test "the guest is stopped ORDERLY before the VM is destroyed" do
    ControlPlane.stop_vm_for_version("my_app", String.duplicate("a", 64),
      adapter: StopRecordingAdapter
    )

    assert [{:stop_app, vm}, {:stop_vm, vm}] = calls(),
           "stop_app must run first, and stop_vm must still run"
  end

  test "a FAILING orderly stop still destroys the VM" do
    # The whole safety argument: recovering slots is best-effort, never a new
    # precondition for the reap.
    Application.put_env(:fusebox, :test_stop_app_result, {:error, :unreachable})

    ControlPlane.stop_vm_for_version("my_app", String.duplicate("b", 64),
      adapter: StopRecordingAdapter
    )

    assert Enum.any?(calls(), &match?({:stop_vm, _}, &1))
  end

  test "budget 0 disables the orderly stop entirely (pre-B-1004 behaviour)" do
    Application.put_env(:fusebox, :app_stop_budget_ms, 0)

    ControlPlane.stop_vm_for_version("my_app", String.duplicate("c", 64),
      adapter: StopRecordingAdapter
    )

    refute Enum.any?(calls(), &match?({:stop_app, _}, &1))
    assert Enum.any?(calls(), &match?({:stop_vm, _}, &1))
  end

  test "an adapter that does not implement stop_app is simply skipped" do
    # `stop_app` is an OPTIONAL callback so existing adapters need no change.
    ControlPlane.stop_vm_for_version("my_app", String.duplicate("d", 64),
      adapter: NoStopAppAdapter
    )

    assert Enum.any?(calls(), &match?({:stop_vm, _}, &1))
    refute Enum.any?(calls(), &match?({:stop_app, _}, &1))
  end

  test "the default budget leaves a healthy BEAM room to run terminate/2" do
    # Long enough for a supervision tree to unwind and Ecto to close its pool;
    # short enough that it cannot meaningfully lengthen a swap.
    assert Fusebox.Config.app_stop_budget_ms() >= 10_000
    assert Fusebox.Config.app_stop_budget_ms() <= 60_000
  end
end
