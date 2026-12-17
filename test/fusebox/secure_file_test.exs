defmodule Fusebox.SecureFileTest do
  use ExUnit.Case, async: true

  alias Fusebox.SecureFile

  setup do
    dir = Path.join(System.tmp_dir!(), "secure-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "creates the file 0600 with the content", %{dir: dir} do
    path = Path.join(dir, "app.env")
    assert :ok = SecureFile.write(path, "SECRET=1\n")
    assert File.read!(path) == "SECRET=1\n"
    assert {:ok, %{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  test "replaces an existing world-readable file and tightens it", %{dir: dir} do
    path = Path.join(dir, "app.env")
    File.write!(path, "old")
    File.chmod!(path, 0o644)

    SecureFile.write!(path, "new")
    assert File.read!(path) == "new"
    assert {:ok, %{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  test "replaces a symlink at the path instead of writing through it", %{dir: dir} do
    victim = Path.join(dir, "victim")
    File.write!(victim, "untouched")
    path = Path.join(dir, "app.env")
    File.ln_s!(victim, path)

    SecureFile.write!(path, "secret")
    assert File.read!(victim) == "untouched"
    assert {:ok, %{type: :regular}} = File.lstat(path)
  end

  test "honours an explicit mode", %{dir: dir} do
    path = Path.join(dir, "key")
    SecureFile.write!(path, "k", 0o640)
    assert {:ok, %{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o640
  end

  test "leaves no temp file behind", %{dir: dir} do
    SecureFile.write!(Path.join(dir, "a"), "x")
    assert File.ls!(dir) == ["a"]
  end
end
