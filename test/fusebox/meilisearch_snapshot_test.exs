defmodule Fusebox.MeilisearchSnapshotTest do
  use ExUnit.Case, async: true

  alias Fusebox.MeilisearchSnapshot, as: Snap

  setup do
    dir = Path.join(System.tmp_dir!(), "fbx-snap-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  describe "latest_file/1" do
    test "returns the newest .snapshot by mtime", %{dir: dir} do
      old = Path.join(dir, "20260101-000000.snapshot")
      new = Path.join(dir, "20260605-000000.snapshot")
      File.write!(old, "a")
      File.write!(new, "b")
      # Relative ordering is what matters (same touch/stat tz handling for both).
      File.touch!(old, {{2026, 1, 1}, {0, 0, 0}})
      File.touch!(new, {{2026, 6, 5}, {0, 0, 0}})

      assert {:ok, ^new} = Snap.latest_file(dir: dir)
    end

    test "ignores non-.snapshot files", %{dir: dir} do
      File.write!(Path.join(dir, "notes.txt"), "x")
      snap = Path.join(dir, "a.snapshot")
      File.write!(snap, "y")

      assert {:ok, ^snap} = Snap.latest_file(dir: dir)
    end

    test "no_snapshot when the dir holds none", %{dir: dir} do
      File.write!(Path.join(dir, "readme.md"), "x")
      assert {:error, :no_snapshot} = Snap.latest_file(dir: dir)
    end

    test "surfaces a missing snapshot dir as an error" do
      assert {:error, {:snapshot_dir, :enoent}} =
               Snap.latest_file(dir: "/nonexistent/fbx-snap-xyz")
    end
  end
end
