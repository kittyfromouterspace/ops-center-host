defmodule Fusebox.VM.BootRevivalTest do
  @moduledoc """
  B-1705: after a host reboot fusebox must not revive a VM from recovery.json —
  that revival has no env_file, no sidecar and no start_app, so it booted an
  empty guest the control plane then read as converged (worker_app/host7,
  2026-10-04). The VM's owner recreates it faithfully instead.
  """
  use ExUnit.Case, async: false

  setup do
    dir = Path.join(System.tmp_dir!(), "boot_revival_#{System.unique_integer([:positive])}")
    vm_dir = Path.join(dir, "worker-app-a71c46ce1e2e")
    File.mkdir_p!(vm_dir)
    path = Path.join(vm_dir, "recovery.json")

    File.write!(
      path,
      Jason.encode!(%{
        "name" => "worker-app-a71c46ce1e2e",
        "ip" => "10.1.7.21",
        "image" => "/nonexistent/image.ext4",
        "saved_at" => DateTime.to_iso8601(DateTime.utc_now())
      })
    )

    on_exit(fn ->
      Application.delete_env(:fusebox, :lossy_boot_revival)
      File.rm_rf!(dir)
    end)

    %{path: path}
  end

  test "by default the marker is released and nothing is started", %{path: path} do
    assert {:error, :left_to_owner} = Fusebox.VM.revive_or_release(path)
    refute File.exists?(path)
  end

  test "the legacy flag still attempts the old fresh-start", %{path: path} do
    Application.put_env(:fusebox, :lossy_boot_revival, true)
    # The image does not exist, so the old path fails — but it TRIED (it did
    # not take the B-1705 release branch).
    refute Fusebox.VM.revive_or_release(path) == {:error, :left_to_owner}
  end
end
