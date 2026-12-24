defmodule Fusebox.VMStopAppProcessesTest do
  # B-46: background processes get their stop signal and grace before the app's
  # own stop, on every VM stop (swap reap, recycle, destroy).
  use ExUnit.Case, async: true

  test "procsup stop-all runs before the shim's stop" do
    test = self()

    exec = fn vm, cmd, _opts ->
      send(test, {:exec, vm, cmd})

      if cmd =~ "STOP=",
        do: {:ok, %{exit_code: 0, stdout: "20\n"}},
        else: {:ok, %{exit_code: 0, stdout: ""}}
    end

    assert :ok =
             Fusebox.VM.stop_app("example-app-v1",
               release_name: "example_app",
               timeout: 5_000,
               exec: exec
             )

    assert_received {:exec, "example-app-v1", read}
    assert read =~ "procs.d/*.conf"
    assert_received {:exec, "example-app-v1", stop_all}
    assert stop_all =~ "procsup stop-all"
    assert_received {:exec, "example-app-v1", shim}
    assert shim =~ "/opt/app/bin/example_app stop"
  end

  test "a failing process stop never blocks the app stop" do
    test = self()

    exec = fn vm, cmd, _opts ->
      send(test, {:exec, vm, cmd})
      if cmd =~ "STOP=", do: {:error, :timeout}, else: {:ok, %{exit_code: 0, stdout: ""}}
    end

    assert :ok =
             Fusebox.VM.stop_app("example-app-v1",
               release_name: "example_app",
               timeout: 5_000,
               exec: exec
             )

    assert_received {:exec, "example-app-v1", _read}
    assert_received {:exec, "example-app-v1", shim}
    assert shim =~ "example_app stop"
  end
end

defmodule Fusebox.ControlPlaneProcessesTest do
  use ExUnit.Case, async: true

  test "process_state refuses a VM of another project" do
    assert {:error, {:vm_not_of_project, "other-app-v1", "example_app"}} =
             Fusebox.ControlPlane.process_state("example_app", "other-app-v1")
  end

  test "apply_processes refuses an invalid spec before touching a VM" do
    assert {:error, {:bad_hash, _}} =
             Fusebox.ControlPlane.apply_processes("example_app", "example-app-v1", %{
               hash: "x",
               processes: []
             })
  end
end

defmodule Fusebox.ControlPlaneProjectVmTest do
  # B-46: core moves a replicas: one process only on {:error, :no_vm}; anything
  # uncertain must not look like "no VM".
  use ExUnit.Case, async: false

  test "no VM of the project in the registry: :no_vm" do
    assert {:error, :no_vm} =
             Fusebox.ControlPlane.project_vm(
               "no-such-project-#{System.unique_integer([:positive])}"
             )
  end
end
