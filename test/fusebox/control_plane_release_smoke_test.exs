defmodule Fusebox.ControlPlaneReleaseSmokeTest do
  use ExUnit.Case, async: true

  alias Fusebox.ControlPlane

  # A bare-metal release replaces the host agent on every host at once. One that
  # cannot start (a musl build on a host without the matching musl libraries:
  # "Error relocating beam.smp") would leave every host without an agent, so the
  # release has to prove it starts before it is swapped in.

  setup do
    dir = Path.join(System.tmp_dir!(), "fb_smoke_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "bin"))
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp release(dir, script) do
    bin = Path.join([dir, "bin", "fusebox"])
    File.write!(bin, "#!/bin/sh\n" <> script)
    File.chmod!(bin, 0o755)
  end

  test "a release that loads everything passes", %{dir: dir} do
    release(dir, ~s([ "$1" = eval ] && echo "#{ControlPlane.smoke_marker()}"\n))
    assert :ok = ControlPlane.smoke_test_release("fusebox", dir)
  end

  test "a release that cannot start is refused, with its output", %{dir: dir} do
    release(dir, "echo 'Error relocating beam.smp: symbol not found' >&2; exit 127\n")

    assert {:error, {:release_smoke_failed, 127, output}} =
             ControlPlane.smoke_test_release("fusebox", dir)

    assert output =~ "Error relocating"
  end

  test "exiting 0 without the marker is not enough", %{dir: dir} do
    release(dir, "echo started\n")

    assert {:error, {:release_smoke_failed, 0, _}} =
             ControlPlane.smoke_test_release("fusebox", dir)
  end

  test "a release without a start script is refused", %{dir: dir} do
    assert {:error, {:release_smoke_failed, :no_start_script, _}} =
             ControlPlane.smoke_test_release("fusebox", dir)
  end

  test "the check runs without distribution and loads every module" do
    code = ControlPlane.smoke_eval_code()
    assert code =~ ":code.all_available()"
    assert code =~ ":crypto.info_lib()"
    assert {"RELEASE_DISTRIBUTION", "none"} in ControlPlane.smoke_env()
  end
end
