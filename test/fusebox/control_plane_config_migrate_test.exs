defmodule Fusebox.ControlPlaneConfigMigrateTest do
  @moduledoc """
  B-51: a config-only apply keeps the running version, whose schema is already
  migrated, so it restarts without bin/migrate unless the database settings in
  the env changed. The control plane sends the key prefixes
  (`migrate_if_env_changed`); the host compares the env before and after.
  """
  use ExUnit.Case, async: false

  alias Fusebox.ControlPlane

  @slug "shop"
  @hash String.duplicate("c", 64)
  @prefixes ["DATABASE_", "DB_", "MYSQL_"]

  describe "migrate_for_config?/3" do
    test "no policy from the control plane: today's behaviour" do
      assert ControlPlane.migrate_for_config?("A=1\n", "A=2\n", [])
      refute ControlPlane.migrate_for_config?("A=1\n", "A=2\n", run_migrations: false)
      assert ControlPlane.migrate_for_config?("A=1\n", "A=2\n", run_migrations: true)
    end

    test "database keys unchanged: no migrate" do
      prev = "DATABASE_URL=mysql://a/db\nFEATURE=off\n"
      new = "DATABASE_URL=mysql://a/db\nFEATURE=on\n"

      refute ControlPlane.migrate_for_config?(prev, new, migrate_if_env_changed: @prefixes)
    end

    test "a database key changed, appeared or vanished: migrate" do
      opts = [migrate_if_env_changed: @prefixes]

      assert ControlPlane.migrate_for_config?(
               "DATABASE_URL=mysql://a/db\n",
               "DATABASE_URL=mysql://b/db\n",
               opts
             )

      assert ControlPlane.migrate_for_config?("A=1\n", "DB_HOST=x\nA=1\n", opts)
      assert ControlPlane.migrate_for_config?("MYSQL_DATABASE=x\n", "", opts)
    end

    test "export prefixes, quotes and comments are read as the same key" do
      opts = [migrate_if_env_changed: @prefixes]
      prev = "# comment\nexport DATABASE_URL=\"mysql://a/db\"\n"
      new = "DATABASE_URL=\"mysql://a/db\"\nOTHER=1\n"
      refute ControlPlane.migrate_for_config?(prev, new, opts)
    end

    test "no readable previous env: migrate" do
      assert ControlPlane.migrate_for_config?(nil, "DATABASE_URL=x\n",
               migrate_if_env_changed: @prefixes
             )
    end
  end

  defmodule RecordingAdapter do
    @moduledoc false
    @behaviour Fusebox.ControlPlane.Adapter

    def find_vm_for_project(_slug), do: :not_found
    def vm_running?(_name), do: true
    def stop_vm(_name), do: :ok
    def start_vm(name, _slug, path, _opts), do: {:ok, %{name: name, image: path}}
    def inject_image(_slug, _hash, _path, _opts), do: {:ok, %{}}

    def write_env(_slug, opts) do
      File.write!(Keyword.fetch!(opts, :env_file), Keyword.fetch!(opts, :env_content))
      :ok
    end

    def restart_vm(name, opts) do
      send(:b51_test, {:restart_vm, name, Keyword.get(opts, :run_migrations)})
      :ok
    end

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
    Process.register(self(), :b51_test)
    dir = Path.join(System.tmp_dir!(), "fb-b51-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    env_file = Path.join(dir, "#{@slug}.env")
    File.write!(env_file, "DATABASE_URL=mysql://a/db\nFEATURE=off\n")
    %{env_file: env_file}
  end

  defp apply_with(env_file, content) do
    ControlPlane.apply_config(@slug, "cfg",
      adapter: RecordingAdapter,
      artifact_hash: @hash,
      env_file: env_file,
      env_content: content,
      health_gate: :none,
      migrate_if_env_changed: @prefixes
    )
  end

  test "apply_config restarts without migrate when only other keys changed", %{env_file: f} do
    assert :ok = apply_with(f, "DATABASE_URL=mysql://a/db\nFEATURE=on\n")
    assert_received {:restart_vm, _, false}
  end

  # Forwarding :run_migrations from restart_vm to VM.restart_app is
  # DefaultAdapter.restart_opts/1 (B-5299, tested there).

  test "apply_config migrates when the database moved", %{env_file: f} do
    assert :ok = apply_with(f, "DATABASE_URL=mysql://b/db\nFEATURE=off\n")
    assert_received {:restart_vm, _, true}
  end
end
