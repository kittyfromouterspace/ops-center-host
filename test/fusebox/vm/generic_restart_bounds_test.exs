defmodule Fusebox.VM.GenericRestartBoundsTest do
  @moduledoc """
  B-5299: the generic (shim) restart script must return once the app is up.
  On 2026-12-24 two of three apply_config attempts on a generic-stack project
  hung right after the env push until the 300 s RPC gave up. A daemon that
  keeps the SSH exec's stdout/stderr open holds the exec open, and migrate and
  prestart had no time bound at all.
  """
  use ExUnit.Case, async: true

  alias Fusebox.ControlPlane.DefaultAdapter
  alias Fusebox.VM

  setup do
    root = Path.join(System.tmp_dir!(), "b5299_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    for dir <- ~w(opt/bin rt stubs), do: File.mkdir_p!(Path.join(root, dir))
    File.write!(Path.join(root, "app.env"), "")
    File.write!(Path.join(root, "swaps"), "")

    stub(root, "pkill", "exit 1")
    stub(root, "sleep", "exit 0")
    # Records each bound, then runs the command unbounded.
    stub(root, "timeout", "echo \"$1 $2 $3\" >> \"#{root}/timeouts.log\"; shift; exec \"$@\"")
    stub(root, "pgrep", "exit 1")

    {:ok, root: root}
  end

  defp stub(root, name, body) do
    path = Path.join([root, "stubs", name])
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
  end

  # A daemon that forks a child which inherits stdout/stderr and lives on,
  # the way a shim that does not detach its own stdio behaves.
  defp release(root, name) do
    path = Path.join([root, "opt/bin", name])

    File.write!(path, """
    #!/bin/sh
    case "$1" in
      daemon) /bin/sleep 6 & echo $! > "#{root}/app.pid" ;;
    esac
    exit 0
    """)

    File.chmod!(path, 0o755)
  end

  defp run(root, script) do
    script =
      script
      |> String.replace("/opt/app", Path.join(root, "opt"))
      |> String.replace("/tmp/app", Path.join(root, "rt"))
      |> String.replace("/run/app.pid", Path.join(root, "app.pid"))

    System.cmd("sh", ["-c", script],
      env: [
        {"PATH", Path.join(root, "stubs") <> ":" <> System.get_env("PATH")},
        {"APP_ENV_FILE", Path.join(root, "app.env")},
        {"SWAPS_FILE", Path.join(root, "swaps")}
      ],
      stderr_to_stdout: true
    )
  end

  test "a daemon whose child keeps stdio open does not hold the exec open", %{root: root} do
    release(root, "app")

    {micros, {_out, code}} = :timer.tc(fn -> run(root, VM.generic_restart_cmd("app", false)) end)

    assert code == 0
    assert micros < 4_000_000, "the exec waited #{div(micros, 1000)} ms for the daemon's stdio"
  end

  test "migrate and prestart run under a time bound", %{root: root} do
    release(root, "app")
    File.write!(Path.join([root, "opt/bin/migrate"]), "exit 0\n")
    File.write!(Path.join([root, "opt/bin/prestart"]), "#!/bin/sh\nexit 0\n")
    File.chmod!(Path.join([root, "opt/bin/prestart"]), 0o755)

    {_out, 0} = run(root, VM.generic_restart_cmd("app", true))

    log = File.read!(Path.join(root, "timeouts.log"))
    assert log =~ ~r/^\d+ .*migrate/m
    assert log =~ ~r/^\d+ .*prestart/m
  end

  test "restart_vm forwards run_migrations and a timeout to restart_app" do
    opts =
      DefaultAdapter.restart_opts(release_name: "app", run_migrations: false, timeout: 270_000)

    assert opts[:run_migrations] == false
    assert opts[:timeout] == 270_000
  end
end
