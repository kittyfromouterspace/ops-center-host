defmodule Fusebox.VM.MigrateFailureTest do
  @moduledoc """
  B-5146: a failed `bin/migrate` stops the start, before the daemon, on both
  restart scripts. New code must not run against a schema it was not written
  for. These tests run the real scripts under `sh`, with /opt/app, /tmp/app
  and /run/app.pid moved into a temp dir and the process tools stubbed.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM

  @migrate_failed 86

  setup do
    root = Path.join(System.tmp_dir!(), "b5146_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    for dir <- ~w(opt/bin rt stubs), do: File.mkdir_p!(Path.join(root, dir))
    File.write!(Path.join(root, "app.env"), "")
    File.write!(Path.join(root, "swaps"), "")

    # Process tools: nothing to kill or wait for. `pgrep beam.smp` reports a
    # stable BEAM once the daemon ran (the BEAM script's success check).
    stub(root, "pkill", "exit 1")
    stub(root, "sleep", "exit 0")
    stub(root, "timeout", "shift; exec \"$@\"")

    stub(root, "pgrep", """
    case "$*" in
      *beam.smp*) [ -f "#{root}/daemon.ran" ] && { echo 4242; exit 0; }; exit 1 ;;
      *) exit 1 ;;
    esac
    """)

    {:ok, root: root}
  end

  defp stub(root, name, body) do
    path = Path.join([root, "stubs", name])
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
  end

  # The release script: `daemon` records that it ran and leaves a live pid
  # (the script's own shell) in the pidfile for the generic stability check.
  defp release(root, name) do
    path = Path.join([root, "opt/bin", name])

    File.write!(path, """
    #!/bin/sh
    case "$1" in
      daemon) touch "#{root}/daemon.ran"; echo $PPID > "#{root}/app.pid" ;;
    esac
    exit 0
    """)

    File.chmod!(path, 0o755)
  end

  defp migrate(root, exit_code) do
    File.write!(Path.join([root, "opt/bin/migrate"]), """
    echo "migration 0042 failed: must be owner of extension vector"
    touch "#{root}/migrate.ran"
    exit #{exit_code}
    """)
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

  defp daemon_ran?(root), do: File.exists?(Path.join(root, "daemon.ran"))

  for {stack, build} <- [beam: :elixir_restart_cmd, generic: :generic_restart_cmd] do
    describe "#{stack} restart script" do
      test "a failed migrate exits #{@migrate_failed} and never starts the daemon", %{root: root} do
        release(root, "app")
        migrate(root, 1)

        {out, code} = run(root, apply(VM, unquote(build), ["app", true]))

        assert code == @migrate_failed
        assert out =~ "migrate failed"
        assert out =~ "must be owner of extension vector"
        refute daemon_ran?(root)
      end

      test "a passing migrate starts the daemon", %{root: root} do
        release(root, "app")
        migrate(root, 0)

        {_out, code} = run(root, apply(VM, unquote(build), ["app", true]))

        assert code == 0
        assert File.exists?(Path.join(root, "migrate.ran"))
        assert daemon_ran?(root)
      end

      test "no bin/migrate: the daemon starts", %{root: root} do
        release(root, "app")

        {_out, code} = run(root, apply(VM, unquote(build), ["app", true]))

        assert code == 0
        assert daemon_ran?(root)
      end

      test "migrations skipped: a failing bin/migrate never runs, the daemon starts", %{
        root: root
      } do
        release(root, "app")
        migrate(root, 1)

        {_out, code} = run(root, apply(VM, unquote(build), ["app", false]))

        assert code == 0
        refute File.exists?(Path.join(root, "migrate.ran"))
        assert daemon_ran?(root)
      end
    end
  end

  test "beam: a failed migrate's BEAM and heart are still swept before the exit", %{root: root} do
    release(root, "app")
    migrate(root, 1)
    stub(root, "pkill", "echo \"$*\" >> #{root}/pkill.log; exit 1")

    {_out, @migrate_failed} = run(root, VM.elixir_restart_cmd("app", true))

    {:ok, log} = File.read(Path.join(root, "pkill.log"))
    # The stop sweep runs before migrate; the settle sweep after it must too.
    assert length(String.split(log, "beam.smp")) - 1 >= 2
  end

  describe "restart_result/1" do
    test "exit #{@migrate_failed} is a failed migration, with the transcript tail" do
      assert {:error, {:migrate_failed, "fusebox: migrate failed — tail:\nboom"}} =
               VM.restart_result(
                 {:ok,
                  %{exit_code: @migrate_failed, stderr: "fusebox: migrate failed — tail:\nboom"}}
               )
    end

    test "other failures stay restart_failed" do
      assert {:error, {:restart_failed, "exit 1: no pid"}} =
               VM.restart_result({:ok, %{exit_code: 1, stderr: "no pid"}})
    end

    test "success and transport errors are unchanged" do
      assert :ok = VM.restart_result({:ok, %{exit_code: 0, stderr: ""}})
      assert {:error, :timeout} = VM.restart_result({:error, :timeout})
    end
  end
end
