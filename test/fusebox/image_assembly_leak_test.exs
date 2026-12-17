defmodule Fusebox.ImageAssemblyLeakTest do
  @moduledoc """
  B-649 — a failed image assembly must leak nothing.

  The 2026-07-19 cascade: a near-full pool truncated the staging copy, so the
  mounted ext4 had no `/sbin` and `write_init_script` RAISED
  (`File.Error :enoent — /tmp/fusebox-mount-<pid>/sbin/init`). B-059 had already
  guaranteed unmount on an `{:error, _}` RETURN — but a raise escaped the block
  entirely, so the mount and its loop device survived. The reconciler retried
  every ~25-30 s and orphaned one triple per tick: 863 leaked loops on host6
  pinning ~137 GB of deleted staging files, which could not be reclaimed because
  a loop device holds the inode open. The leak fed the fullness that caused it.

  These cover the periodic backstop directly. The in-process teardown is a
  try/rescue around live mount syscalls, so it is exercised in production rather
  than here.
  """
  use ExUnit.Case, async: true

  alias Fusebox.Cleanup

  @hour 3600

  setup do
    dir = Path.join(System.tmp_dir!(), "fusebox-b649-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp aged(path, age_seconds) do
    File.write!(path, "x")
    File.touch!(path, System.os_time(:second) - age_seconds)
    path
  end

  defp staging(dir, name, age_seconds), do: aged(Path.join(dir, name), age_seconds)

  test "sweeps an orphaned staging file past the age floor", %{dir: dir} do
    staging(dir, "my_app_#{String.duplicate("a", 64)}.ext4.staging.61186", 40 * 24 * @hour)

    assert [name] = Cleanup.cleanup_orphan_staging(dir)
    assert name =~ ".staging.61186"
    assert File.ls!(dir) == []
  end

  test "the real host5 orphans are all swept", %{dir: dir} do
    # Verbatim from host5 on 2026-08-10 — 11 files, oldest 2026-06-25.
    for {n, age_days} <- [{61_186, 46}, {3842, 26}, {7237, 12}, {7618, 18}, {2, 16}, {264, 16}] do
      staging(
        dir,
        "my_app_#{String.duplicate("b", 64)}.ext4.staging.#{n}",
        age_days * 24 * @hour
      )
    end

    assert length(Cleanup.cleanup_orphan_staging(dir)) == 6
    assert File.ls!(dir) == []
  end

  test "an IN-FLIGHT staging file is never swept", %{dir: dir} do
    # An assembly in progress right now. Sweeping it would destroy a live bake.
    staging(dir, "my_app_#{String.duplicate("c", 64)}.ext4.staging.999", 60)

    assert [] == Cleanup.cleanup_orphan_staging(dir)
    assert length(File.ls!(dir)) == 1
  end

  test "a staging file just inside the age floor survives", %{dir: dir} do
    staging(dir, "ops_center_#{String.duplicate("d", 64)}.ext4.staging.1", 5 * @hour)

    assert [] == Cleanup.cleanup_orphan_staging(dir)
    assert length(File.ls!(dir)) == 1
  end

  test "real images and bases are never candidates, however old", %{dir: dir} do
    # The published image, its prebaked base, the runtime base and the kernel.
    aged(Path.join(dir, "my_app_#{String.duplicate("e", 64)}.ext4"), 90 * 24 * @hour)
    aged(Path.join(dir, "my_app-prebaked.ext4"), 90 * 24 * @hour)
    aged(Path.join(dir, "runtime-base.ext4"), 90 * 24 * @hour)
    aged(Path.join(dir, "vmlinux"), 90 * 24 * @hour)

    assert [] == Cleanup.cleanup_orphan_staging(dir)
    assert length(File.ls!(dir)) == 4
  end

  test "a name that merely CONTAINS 'staging' is not a candidate", %{dir: dir} do
    # The suffix is `.staging.<digits>` at the end — not the word anywhere.
    aged(Path.join(dir, "staging_area.ext4"), 90 * 24 * @hour)
    aged(Path.join(dir, "my_app_staging.ext4"), 90 * 24 * @hour)

    assert [] == Cleanup.cleanup_orphan_staging(dir)
    assert length(File.ls!(dir)) == 2
  end

  test "a missing image dir yields [] rather than raising into the cleanup tick" do
    assert [] == Cleanup.cleanup_orphan_staging("/nonexistent/b649")
  end
end
