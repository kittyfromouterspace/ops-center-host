defmodule Fusebox.LockManagerStaleTtlTest do
  @moduledoc """
  B-5299: a lock carries its own stale TTL. The 120 s default force-released
  `{:control_plane, slug}` while apply_config was still restarting the VM.
  """
  use ExUnit.Case, async: false

  alias Fusebox.ControlPlane
  alias Fusebox.LockManager

  defmodule TtlAdapter do
    @moduledoc false
    @behaviour Fusebox.ControlPlane.Adapter

    def find_vm_for_project(slug), do: {:ok, %{name: "#{slug}-vm"}}
    def stop_vm(_name), do: :ok
    def start_vm(name, _slug, path, _opts), do: {:ok, %{name: name, image: path}}
    def inject_image(_slug, _hash, _path, _opts), do: {:ok, %{}}
    def write_env(_slug, _opts), do: :ok

    def restart_vm(name, opts) do
      send(
        Keyword.fetch!(opts, :test_pid),
        {:lock_info, LockManager.lock_info({:control_plane, String.trim_trailing(name, "-vm")})}
      )

      send(Keyword.fetch!(opts, :test_pid), {:restart_timeout, Keyword.get(opts, :timeout)})
      :ok
    end

    def start_app(_name, _slug, _opts), do: :ok
    def health_check(_name, _opts), do: :ok
    def register_haproxy(_slug, _name, _opts), do: :ok
  end

  setup_all do
    case Process.whereis(LockManager) do
      nil -> {:ok, _} = LockManager.start_link([])
      _ -> :ok
    end

    :ok
  end

  defp holder(name, opts) do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, _ref} = LockManager.acquire(name, 1_000, opts)
        send(parent, :held)
        receive do: (:stop -> :ok)
      end)

    assert_receive :held
    pid
  end

  test "a lock past its own stale_after_ms is force-released; a longer one is kept" do
    short = {:ttl_test, :short, System.unique_integer()}
    long = {:ttl_test, :long, System.unique_integer()}
    a = holder(short, stale_after_ms: 10)
    b = holder(long, stale_after_ms: 60_000)

    Process.sleep(50)
    send(LockManager, :check_stale_locks)

    assert LockManager.lock_info(short) == :free
    assert %{stale_after_ms: 60_000} = LockManager.lock_info(long)

    send(a, :stop)
    send(b, :stop)
  end

  test "a lock taken without the option keeps the 120 s default" do
    name = {:ttl_test, :default, System.unique_integer()}
    pid = holder(name, [])

    assert %{stale_after_ms: 120_000} = LockManager.lock_info(name)
    send(pid, :stop)
  end

  test "apply_config holds the control-plane lock with a TTL above its 300 s budget" do
    slug = "ttl-app-#{System.unique_integer([:positive])}"

    assert :ok = ControlPlane.apply_config(slug, "cfg", adapter: TtlAdapter, test_pid: self())
    assert_receive {:lock_info, %{stale_after_ms: ttl}}
    assert ttl > 300_000
  end

  test "apply_config bounds the restart below the control plane's 300 s RPC" do
    slug = "ttl-app-#{System.unique_integer([:positive])}"

    assert :ok = ControlPlane.apply_config(slug, "cfg", adapter: TtlAdapter, test_pid: self())
    assert_receive {:restart_timeout, timeout}
    assert is_integer(timeout) and timeout < 300_000
  end
end
