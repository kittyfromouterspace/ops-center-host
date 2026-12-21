defmodule Fusebox.ControlPlaneEnvRestoreTest do
  @moduledoc """
  A start writes the new version's env before the VM boots. When OpsCenter
  rolls that swap back it only stops the new VM, so the env file used to keep
  naming the failed version: the control-plane watchdog then booted the failed
  version after a host reboot, and the heartbeat reported the old VM with the
  new CONFIG_HASH (false convergence). Stopping a rolled-back start now puts
  the previous env back, but only while the VM it names is still running.
  """
  use ExUnit.Case, async: false

  alias Fusebox.ControlPlane

  @slug "ops_center"
  @old String.duplicate("a", 64)
  @new String.duplicate("b", 64)

  defmodule EnvAdapter do
    @moduledoc false
    @behaviour Fusebox.ControlPlane.Adapter

    def find_vm_for_project(_slug), do: :not_found
    def stop_vm(_name), do: :ok
    def start_vm(name, _slug, path, _opts), do: {:ok, %{name: name, image: path}}
    def inject_image(_slug, _hash, _path, _opts), do: {:ok, %{}}

    def write_env(_slug, opts) do
      File.write!(Keyword.fetch!(opts, :env_file), Keyword.fetch!(opts, :env_content))
      :ok
    end

    def restart_vm(_name, _opts), do: :ok
    def start_app(_name, _slug, _opts), do: :ok
    def health_check(_name, _opts), do: :ok
    def register_haproxy(_slug, _name, _opts), do: :ok
  end

  setup_all do
    case Process.whereis(Fusebox.LockManager) do
      nil -> {:ok, _} = Fusebox.LockManager.start_link([])
      _ -> :ok
    end

    :ok
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "fb-env-restore-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, @slug))
    File.write!(Path.join([dir, @slug, "#{@new}.ext4"]), "")
    previous = Application.get_env(:fusebox, :env_dir)
    Application.put_env(:fusebox, :env_dir, dir)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:fusebox, :env_dir, previous),
        else: Application.delete_env(:fusebox, :env_dir)

      File.rm_rf!(dir)
    end)

    env_file = Path.join(dir, "#{@slug}.env")
    File.write!(env_file, env(@old))
    %{dir: dir, env_file: env_file}
  end

  defp env(hash), do: "SECRET=x\nARTIFACT_HASH=#{hash}\nCONFIG_HASH=cfg-#{String.first(hash)}\n"

  defp start_new(%{dir: dir, env_file: env_file}) do
    ControlPlane.start_vm_for_version(@slug, @new, "cfg-b",
      adapter: EnvAdapter,
      artifact_dir: dir,
      env_file: env_file,
      env_content: env(@new)
    )
  end

  defp stop(hash, running) do
    ControlPlane.stop_vm_for_version(@slug, hash,
      adapter: EnvAdapter,
      placement_name: "default",
      vm_running?: fn name -> name in running end
    )
  end

  defp backup(env_file, hash), do: env_file <> ".before-" <> String.slice(hash, 0, 12)

  test "a rolled-back start puts the previous env back", %{env_file: env_file} = ctx do
    assert :ok = start_new(ctx)
    assert File.read!(env_file) == env(@new)
    assert File.read!(backup(env_file, @new)) == env(@old)
    assert %File.Stat{mode: mode} = File.stat!(backup(env_file, @new))
    assert Bitwise.band(mode, 0o077) == 0

    assert :ok = stop(@new, ["ops-center-" <> String.slice(@old, 0, 12)])
    assert File.read!(env_file) == env(@old)
    refute File.exists?(backup(env_file, @new))
  end

  test "a normal reap of the old version keeps the new env", %{env_file: env_file} = ctx do
    assert :ok = start_new(ctx)
    File.write!(backup(env_file, @old), "stale")

    assert :ok = stop(@old, ["ops-center-" <> String.slice(@new, 0, 12)])
    assert File.read!(env_file) == env(@new)
    refute File.exists?(backup(env_file, @old))
    assert File.exists?(backup(env_file, @new))
  end

  test "never revives a version that is no longer running", %{env_file: env_file} = ctx do
    assert :ok = start_new(ctx)

    assert :ok = stop(@new, [])
    assert File.read!(env_file) == env(@new)
    refute File.exists?(backup(env_file, @new))
  end

  test "a repeated start does not overwrite the snapshot with its own env",
       %{env_file: env_file} = ctx do
    assert :ok = start_new(ctx)
    assert :ok = start_new(ctx)
    assert File.read!(backup(env_file, @new)) == env(@old)
  end
end
