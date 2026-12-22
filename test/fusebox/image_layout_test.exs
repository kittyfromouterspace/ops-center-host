defmodule Fusebox.ImageLayoutTest do
  @moduledoc """
  B-4732: profile-aware artifact layout verification + generic
  (non-BEAM) restart command shape.
  """
  use ExUnit.Case, async: true

  alias Fusebox.{Image, VM}

  defp tmp_tree(files) do
    root = Path.join(System.tmp_dir!(), "img_layout_#{System.unique_integer([:positive])}")

    Enum.each(files, fn rel ->
      path = Path.join(root, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "x")
    end)

    on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  test "elixir stacks keep the releases/<version> check" do
    assert :ok == Image.verify_artifact_layout(tmp_tree(["releases/0.1.0/env.sh"]), :phoenix)

    assert {:error, {:release_not_materialized, _}} =
             Image.verify_artifact_layout(tmp_tree(["index.html"]), :phoenix)
  end

  test "laravel requires front controller + artisan" do
    assert :ok =
             Image.verify_artifact_layout(
               tmp_tree(["public/index.php", "artisan"]),
               :laravel
             )

    assert {:error, {:artifact_layout_missing, :laravel, "artisan"}} =
             Image.verify_artifact_layout(tmp_tree(["public/index.php"]), :laravel)
  end

  test "nextjs requires server.js; static requires index.html; php_plain index.php" do
    assert :ok = Image.verify_artifact_layout(tmp_tree(["server.js"]), :nextjs)

    assert {:error, {:artifact_layout_missing, :nextjs, "server.js"}} =
             Image.verify_artifact_layout(tmp_tree(["package.json"]), :nextjs)

    assert :ok = Image.verify_artifact_layout(tmp_tree(["index.html"]), :static)
    assert :ok = Image.verify_artifact_layout(tmp_tree(["index.php"]), :php_plain)
  end

  test "flask resolves configured entry, then wsgi.py, then app.py" do
    root = tmp_tree(["web/main.py", "app.py"])
    assert :ok = Image.verify_artifact_layout(root, :flask, "web/main.py")

    assert {:error, {:artifact_layout_missing, :flask, _}} =
             Image.verify_artifact_layout(root, :flask, "nope.py")

    assert {:error, {:artifact_layout_missing, :flask, _}} =
             Image.verify_artifact_layout(tmp_tree(["README.md"]), :flask)
  end

  test "custom skips verification; unknown stacks are named errors" do
    assert :ok = Image.verify_artifact_layout(tmp_tree([]), :custom)

    assert {:error, {:unknown_stack, :cobol}} =
             Image.verify_artifact_layout(tmp_tree([]), :cobol)
  end

  test "generic restart command uses the shim contract, never beam.smp" do
    cmd = VM.generic_restart_cmd("myapp", true)

    assert cmd =~ "/opt/app/bin/myapp stop"
    assert cmd =~ "/opt/app/bin/myapp daemon"
    assert cmd =~ "/opt/app/bin/migrate"
    assert cmd =~ "/opt/app/bin/prestart"
    assert cmd =~ "/run/app.pid"
    refute cmd =~ "beam.smp"
    refute cmd =~ "heart"

    cmd_skip = VM.generic_restart_cmd("myapp", false)
    refute cmd_skip =~ "/opt/app/bin/migrate >"
  end

  test "generic restart: a failed migration stops the start before the daemon" do
    cmd = VM.generic_restart_cmd("myapp", true)
    [_, after_migrate] = String.split(cmd, "if ! run_as sh /opt/app/bin/migrate", parts: 2)
    [failure_branch | _] = String.split(after_migrate, "fi; ", parts: 2)

    assert failure_branch =~ "migrate failed"
    assert failure_branch =~ "exit 86"

    {migrate_at, _} = :binary.match(cmd, "/opt/app/bin/migrate")
    {daemon_at, _} = :binary.match(cmd, "/opt/app/bin/myapp daemon")
    assert migrate_at < daemon_at
  end
end
