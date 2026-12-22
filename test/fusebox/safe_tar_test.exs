defmodule Fusebox.SafeTarTest do
  # B-5165: release tarballs are unpacked by Fusebox.SafeTar, which resolves
  # a symlink's target from the link's own directory (erl_tar resolves it
  # from the extract root and so refused every ".." link).
  use ExUnit.Case, async: true

  alias Fusebox.SafeTar

  setup do
    root = Fusebox.TmpDir.make!("safe-tar-test-")
    on_exit(fn -> File.rm_rf!(root) end)
    dest = Path.join(root, "out")
    File.mkdir_p!(dest)
    {:ok, root: root, dest: dest}
  end

  # ── A minimal ustar writer, so a test can build archives system tar
  # would refuse to write (absolute or ".." names, escaping links). ──

  defp entry(name, type, opts \\ []) do
    data = Keyword.get(opts, :data, "")
    link = Keyword.get(opts, :link, "")
    mode = Keyword.get(opts, :mode, if(type == "5", do: 0o755, else: 0o644))

    header =
      pad(name, 100) <>
        octal(mode, 8) <>
        octal(0, 8) <>
        octal(0, 8) <>
        octal(byte_size(data), 12) <>
        octal(0, 12) <>
        String.duplicate(" ", 8) <>
        type <>
        pad(link, 100) <>
        "ustar\0" <>
        "00" <>
        pad("", 32) <> pad("", 32) <> octal(0, 8) <> octal(0, 8) <> pad("", 155) <> pad("", 12)

    sum = header |> :binary.bin_to_list() |> Enum.sum()
    chk = String.pad_leading(Integer.to_string(sum, 8), 6, "0") <> <<0, ?\s>>
    <<pre::binary-size(148), _::binary-size(8), post::binary>> = header
    header = pre <> chk <> post

    header <> data <> :binary.copy(<<0>>, rem(512 - rem(byte_size(data), 512), 512))
  end

  defp pad(s, n), do: s <> :binary.copy(<<0>>, n - byte_size(s))
  defp octal(v, n), do: String.pad_leading(Integer.to_string(v, 8), n - 1, "0") <> <<0>>

  defp tarball(root, entries, opts \\ []) do
    body = IO.iodata_to_binary(entries) <> :binary.copy(<<0>>, 1024)
    body = if Keyword.get(opts, :gzip, true), do: :zlib.gzip(body), else: body
    path = Path.join(root, "release-#{System.unique_integer([:positive])}.tar.gz")
    File.write!(path, body)
    path
  end

  defp link_target(path), do: File.read_link!(path)

  describe "symlinks" do
    test "a link with .. that stays inside the tree extracts", %{root: root, dest: dest} do
      t =
        tarball(root, [
          entry("a/", "5"),
          entry("c", "0", data: "c-data"),
          entry("a/b", "2", link: "../c")
        ])

      assert :ok = SafeTar.extract(t, dest)
      assert link_target(Path.join(dest, "a/b")) == "../c"
      assert File.read!(Path.join(dest, "a/b")) == "c-data"
    end

    test "Laravel's public/media -> ../storage/app/public/media extracts", %{
      root: root,
      dest: dest
    } do
      t =
        tarball(root, [
          entry("app/", "5"),
          entry("app/public/", "5"),
          entry("app/storage/app/public/media/", "5"),
          entry("app/storage/app/public/media/x.jpg", "0", data: "jpg"),
          entry("app/public/media", "2", link: "../storage/app/public/media"),
          entry("app/public/index.php", "0", data: "<?php")
        ])

      assert :ok = SafeTar.extract(t, dest)
      assert link_target(Path.join(dest, "app/public/media")) == "../storage/app/public/media"
      assert File.read!(Path.join(dest, "app/public/media/x.jpg")) == "jpg"
    end

    test "a link that climbs out of the tree is refused", %{root: root, dest: dest} do
      t = tarball(root, [entry("a/", "5"), entry("a/x", "2", link: "../../x")])

      assert {:error, {"a/x -> ../../x", :unsafe_symlink}} = SafeTar.extract(t, dest)
      refute File.exists?(Path.join(dest, "a/x"))
    end

    test "an absolute link is refused", %{root: root, dest: dest} do
      t = tarball(root, [entry("a", "2", link: "/etc/passwd")])

      assert {:error, {"a -> /etc/passwd", :unsafe_symlink}} = SafeTar.extract(t, dest)
      refute File.exists?(Path.join(dest, "a"))
    end

    test "a link through another link of the archive is refused", %{root: root, dest: dest} do
      # The kernel resolves y first (the root), so y/.. is outside the tree,
      # although the text alone reads as the root.
      t = tarball(root, [entry("y", "2", link: "."), entry("x", "2", link: "y/..")])

      assert {:error, {"x -> y/..", :unsafe_symlink}} = SafeTar.extract(t, dest)
    end

    test "links are created after every file, so nothing is written through one",
         %{root: root, dest: dest} do
      t =
        tarball(root, [
          entry("d/", "5"),
          entry("l", "2", link: "d"),
          entry("l/f", "0", data: "f")
        ])

      assert {:error, {"l", :eexist}} = SafeTar.extract(t, dest)
      refute File.exists?(Path.join(dest, "d/f"))
    end
  end

  describe "member paths and types" do
    test "regular files, directories, contents and modes are unchanged", %{root: root, dest: dest} do
      t =
        tarball(root, [
          entry("bin/", "5"),
          entry("bin/start", "0", data: "#!/bin/sh\n", mode: 0o755),
          entry("etc/conf", "0", data: String.duplicate("x", 1300), mode: 0o640),
          entry("empty", "0")
        ])

      assert :ok = SafeTar.extract(t, dest)
      assert File.read!(Path.join(dest, "bin/start")) == "#!/bin/sh\n"
      assert File.read!(Path.join(dest, "etc/conf")) == String.duplicate("x", 1300)
      assert File.read!(Path.join(dest, "empty")) == ""
      assert Bitwise.band(File.stat!(Path.join(dest, "bin/start")).mode, 0o777) == 0o755
      assert Bitwise.band(File.stat!(Path.join(dest, "etc/conf")).mode, 0o777) == 0o640
    end

    test "setuid, setgid and sticky bits are dropped", %{root: root, dest: dest} do
      t = tarball(root, [entry("s", "0", data: "s", mode: 0o4755)])

      assert :ok = SafeTar.extract(t, dest)
      assert Bitwise.band(File.stat!(Path.join(dest, "s")).mode, 0o7777) == 0o755
    end

    test "an absolute member path is refused", %{root: root, dest: dest} do
      t = tarball(root, [entry("/tmp/evil", "0", data: "x")])
      assert {:error, {"/tmp/evil", :unsafe_path}} = SafeTar.extract(t, dest)
    end

    test "a member path with .. is refused", %{root: root, dest: dest} do
      t = tarball(root, [entry("a/../../evil", "0", data: "x")])
      assert {:error, {"a/../../evil", :unsafe_path}} = SafeTar.extract(t, dest)
      refute File.exists?(Path.join(root, "evil"))
    end

    test "a FIFO or a device is refused", %{root: root, dest: dest} do
      assert {:error, {"p", :unsupported_member}} =
               SafeTar.extract(tarball(root, [entry("p", "6")]), dest)

      assert {:error, {"c", :unsupported_member}} =
               SafeTar.extract(tarball(root, [entry("c", "3")]), dest)
    end

    test "a hardlink within the tree extracts; one out of it is refused", %{
      root: root,
      dest: dest
    } do
      t = tarball(root, [entry("f", "0", data: "f"), entry("h", "1", link: "f")])
      assert :ok = SafeTar.extract(t, dest)
      assert File.read!(Path.join(dest, "h")) == "f"

      dest2 = Path.join(root, "out2")
      t2 = tarball(root, [entry("h", "1", link: "../outside")])
      assert {:error, {"h -> ../outside", :unsafe_hardlink}} = SafeTar.extract(t2, dest2)
    end

    test "an uncompressed archive is read too", %{root: root, dest: dest} do
      t = tarball(root, [entry("f", "0", data: "plain")], gzip: false)
      assert :ok = SafeTar.extract(t, dest)
      assert File.read!(Path.join(dest, "f")) == "plain"
    end

    test "a corrupt header is refused", %{root: root, dest: dest} do
      <<pre::binary-size(10), _, rest::binary>> = entry("f", "0", data: "x")
      t = tarball(root, [pre <> "Z" <> rest])
      assert {:error, {_, :bad_header}} = SafeTar.extract(t, dest)
    end
  end

  describe "archives from system tar" do
    @describetag :system_tar

    test "GNU long names and a .. link round-trip", %{root: root, dest: dest} do
      src = Path.join(root, "src")
      long = Path.join([src | List.duplicate("very-long-directory-name", 6)])
      File.mkdir_p!(long)
      File.write!(Path.join(long, "file.txt"), "deep")
      File.mkdir_p!(Path.join(src, "storage/app/public/media"))
      File.mkdir_p!(Path.join(src, "public"))
      File.ln_s!("../storage/app/public/media", Path.join(src, "public/media"))

      t = Path.join(root, "sys.tar.gz")
      {_, 0} = System.cmd("tar", ["-czf", t, "-C", root, "src"])

      assert :ok = SafeTar.extract(t, dest)
      rel = Path.relative_to(Path.join(long, "file.txt"), root)
      assert File.read!(Path.join(dest, rel)) == "deep"
      assert link_target(Path.join(dest, "src/public/media")) == "../storage/app/public/media"
    end
  end
end
