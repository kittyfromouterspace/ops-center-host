defmodule Fusebox.ControlPlaneReleaseSmokeEnvTest do
  @moduledoc """
  The smoke test runs the staged release's start script from inside the running
  agent, whose environment carries the running release's `RELEASE_*` and ERTS
  variables. The start script only computes `RELEASE_VSN` when it is unset, so
  an inherited one made every release with a different version look for its
  boot files under the running version and fail ("releases/1.1.6/env.sh: No
  such file"). None of them may leak into the staged release.
  """
  # async: false: sets process-wide environment variables.
  use ExUnit.Case, async: false

  alias Fusebox.ControlPlane

  @inherited %{
    "RELEASE_VSN" => "0.0.1",
    "RELEASE_ROOT" => "/opt/running",
    "RELEASE_NAME" => "running",
    "RELEASE_SYS_CONFIG" => "/opt/running/sys",
    "ROOTDIR" => "/opt/running",
    "BINDIR" => "/opt/running/erts/bin",
    "EMU" => "beam",
    "PROGNAME" => "running"
  }

  setup do
    dir = Path.join(System.tmp_dir!(), "fb_smoke_env_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "bin"))
    before = Map.new(@inherited, fn {k, _} -> {k, System.get_env(k)} end)
    System.put_env(@inherited)

    on_exit(fn ->
      Enum.each(before, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  test "the staged release sees none of the running release's variables", %{dir: dir} do
    names = @inherited |> Map.keys() |> Enum.join(" ")

    script = """
    #!/bin/sh
    for v in #{names}; do
      eval "x=\\${$v+set}"
      [ -n "$x" ] && { echo "inherited $v"; exit 3; }
    done
    command -v sh >/dev/null || { echo "no PATH"; exit 4; }
    echo "#{ControlPlane.smoke_marker()}"
    """

    bin = Path.join([dir, "bin", "fusebox"])
    File.write!(bin, script)
    File.chmod!(bin, 0o755)

    assert :ok = ControlPlane.smoke_test_release("fusebox", dir)
  end
end
