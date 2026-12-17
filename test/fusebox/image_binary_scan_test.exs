defmodule Fusebox.ImageBinaryScanTest do
  @moduledoc """
  The binary preflight resolves names against the mounted base image's PATH
  directories directly, without running a shell in a chroot (which needed a
  root-equivalent `chroot … /bin/sh -c *` sudo grant). Symlinks are not
  followed: Alpine applets are absolute symlinks to /bin/busybox, which would
  resolve against the HOST.
  """
  use ExUnit.Case, async: true

  alias Fusebox.Image

  setup do
    root = Path.join(System.tmp_dir!(), "binscan-#{System.unique_integer([:positive])}")
    for d <- ~w(bin usr/bin usr/local/bin sbin), do: File.mkdir_p!(Path.join(root, d))
    File.write!(Path.join(root, "bin/busybox"), "")
    File.ln_s!("/bin/busybox", Path.join(root, "bin/findmnt-applet"))
    File.write!(Path.join(root, "usr/local/bin/duckdb"), "")
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "a regular file on PATH resolves", %{root: root} do
    assert Image.binary_in_tree?(root, "duckdb")
  end

  test "an applet symlink resolves without following it", %{root: root} do
    assert Image.binary_in_tree?(root, "findmnt-applet")
  end

  test "a name absent from every PATH dir does not resolve", %{root: root} do
    refute Image.binary_in_tree?(root, "pdftotext")
  end

  test "shell builtins resolve", %{root: root} do
    assert Image.binary_in_tree?(root, "echo")
    assert Image.binary_in_tree?(root, "command")
  end

  test "an absolute path is looked up inside the tree", %{root: root} do
    assert Image.binary_in_tree?(root, "/usr/local/bin/duckdb")
    refute Image.binary_in_tree?(root, "/usr/bin/nope")
  end

  test "a name with .. never escapes the tree", %{root: root} do
    refute Image.binary_in_tree?(root, "../../etc/passwd")
  end
end
