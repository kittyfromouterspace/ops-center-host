defmodule Fusebox.ControlPlane.DefaultAdapterTarballTest do
  @moduledoc """
  B-120: VM projects ship a release tarball as the content-addressed artifact;
  the bootable image is assembled on the target host (prebaked base + tarball).
  These cover the adapter's inject_image branch logic without invoking the real
  (sudo/mount) bake — the idempotent-skip and error arms are reachable purely.
  """
  use ExUnit.Case, async: false

  alias Fusebox.ControlPlane.DefaultAdapter

  setup do
    root =
      Path.join(System.tmp_dir!(), "fusebox-b120-#{System.unique_integer([:positive])}")

    image_dir = Path.join(root, "images")
    art_dir = Path.join(root, "artifacts")
    File.mkdir_p!(image_dir)
    File.mkdir_p!(Path.join(art_dir, "my_app"))

    prev = Application.get_env(:fusebox, :image_dir)
    Application.put_env(:fusebox, :image_dir, image_dir)

    on_exit(fn ->
      File.rm_rf(root)

      if prev,
        do: Application.put_env(:fusebox, :image_dir, prev),
        else: Application.delete_env(:fusebox, :image_dir)
    end)

    %{image_dir: image_dir, art_dir: art_dir}
  end

  describe "inject_image/4 — legacy .ext4 (direct boot, unchanged)" do
    test "existing ext4 artifact passes through unchanged", %{art_dir: art} do
      path = Path.join([art, "my_app", "deadbeef.ext4"])
      File.write!(path, "img")

      assert {:ok, %{artifact_path: ^path}} =
               DefaultAdapter.inject_image("my_app", "deadbeef", path, [])
    end

    test "missing artifact returns :artifact_not_on_disk", %{art_dir: art} do
      path = Path.join([art, "my_app", "missing.ext4"])

      assert {:error, :artifact_not_on_disk} =
               DefaultAdapter.inject_image("my_app", "missing", path, [])
    end
  end

  describe "inject_image/4 — tarball (assemble on host)" do
    test "idempotent: reuses an already-assembled image, points boot at it",
         %{image_dir: image_dir, art_dir: art} do
      hash = "abc123"
      tarball = Path.join([art, "my_app", "#{hash}.tar.gz"])
      File.write!(tarball, "tar")
      # A prior assembly already produced the bootable image for this hash.
      assembled = Path.join(image_dir, "my_app_#{hash}.ext4")
      File.write!(assembled, "prebaked+app")

      assert {:ok, %{artifact_path: ^assembled, assembled: false}} =
               DefaultAdapter.inject_image("my_app", hash, tarball, [])
    end

    test "assembles when no prior image exists; surfaces a base-missing error",
         %{art_dir: art} do
      # No prebaked base in image_dir → Image.inject validates inputs and fails
      # before any mount, so we exercise the assemble arm without sudo.
      hash = "feed01"
      tarball = Path.join([art, "my_app", "#{hash}.tar.gz"])
      File.write!(tarball, "tar")

      assert {:error, _} =
               DefaultAdapter.inject_image("my_app", hash, tarball, disk_size_mb: 8192)
    end
  end

  describe "ControlPlane.artifact_path_for/3 — tarball vs ext4 resolution" do
    test "prefers a .tar.gz when present, else .ext4", %{art_dir: art} do
      slug = "my_app"
      # only ext4 present
      ext4 = Path.join([art, slug, "h1.ext4"])
      File.write!(ext4, "img")
      assert Fusebox.ControlPlane.artifact_path_for(slug, "h1", artifact_dir: art) == ext4

      # tarball present → preferred
      tarball = Path.join([art, slug, "h2.tar.gz"])
      File.write!(tarball, "tar")
      assert Fusebox.ControlPlane.artifact_path_for(slug, "h2", artifact_dir: art) == tarball
    end

    test "explicit :extension overrides disk probing", %{art_dir: art} do
      slug = "my_app"

      assert Fusebox.ControlPlane.artifact_path_for(slug, "h3",
               artifact_dir: art,
               extension: "tar.gz"
             ) ==
               Path.join([art, slug, "h3.tar.gz"])
    end

    test "neither present → defaults to .ext4 path (for not_on_disk reporting)", %{art_dir: art} do
      slug = "my_app"

      assert Fusebox.ControlPlane.artifact_path_for(slug, "h4", artifact_dir: art) ==
               Path.join([art, slug, "h4.ext4"])
    end
  end
end
