defmodule Fusebox.TmpDirTest do
  use ExUnit.Case, async: true

  alias Fusebox.TmpDir

  test "creates a fresh 0700 directory under the tmp dir with the given prefix" do
    dir = TmpDir.make!("fusebox-mount-")
    on_exit(fn -> File.rm_rf!(dir) end)

    assert Path.dirname(dir) == System.tmp_dir!()
    assert Path.basename(dir) =~ ~r/\Afusebox-mount-[A-Za-z0-9_-]{16,}\z/
    assert {:ok, %{type: :directory, mode: mode}} = File.lstat(dir)
    assert Bitwise.band(mode, 0o777) == 0o700
  end

  test "names are unpredictable (two calls never collide)" do
    a = TmpDir.make!("fusebox-extract-")
    b = TmpDir.make!("fusebox-extract-")
    on_exit(fn -> File.rm_rf!(a) && File.rm_rf!(b) end)
    refute a == b
  end

  test "rejects a prefix with path separators" do
    assert_raise ArgumentError, fn -> TmpDir.make!("../x-") end
  end
end
