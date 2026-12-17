defmodule Fusebox.CleanupHostFileGcTest do
  @moduledoc """
  B-455 — derived boot images and the release landing zone.

  These drive the REAL sweep functions against a temp directory rather than a
  reimplementation of their logic. That distinction is the point of the ticket:
  `cleanup_old_images/2` shipped, ran every 5 minutes, and removed nothing for two
  months, while the test suite exercised a private copy of a *different* grouping
  function and stayed green throughout.
  """
  use ExUnit.Case, async: true

  @day 24 * 60 * 60
  @hash1 String.duplicate("a", 64)
  @hash2 String.duplicate("b", 64)
  @hash3 String.duplicate("c", 64)
  @hash4 String.duplicate("d", 64)

  setup do
    dir = Path.join(System.tmp_dir!(), "fusebox-b455-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp write_aged(path, age_seconds) do
    File.write!(path, "x")
    File.touch!(path, System.os_time(:second) - age_seconds)
    path
  end

  defp image(dir, slug, hash, age_seconds) do
    write_aged(Path.join(dir, "#{slug}_#{hash}.ext4"), age_seconds)
  end

  describe "cleanup_old_images/3 — the regression B-455 was filed for" do
    test "sweeps content-addressed images beyond keep-N (the old regex never matched these)",
         %{dir: dir} do
      # The pre-B-455 grouping stripped `_v1.2.3.ext4` / `_<timestamp>.ext4`, both of
      # which require a DIGIT after the underscore. A sha256 starts with hex letters
      # here, so every file became its own group and Enum.drop(keep) dropped nothing.
      image(dir, "my_app", @hash1, 10 * @day)
      image(dir, "my_app", @hash2, 9 * @day)
      image(dir, "my_app", @hash3, 8 * @day)
      image(dir, "my_app", @hash4, 7 * @day)

      removed = Fusebox.Cleanup.cleanup_old_images(dir, 2, MapSet.new())

      assert length(removed) == 2
      # keep-N is by mtime, newest first: hash4 (7d) and hash3 (8d) survive.
      assert File.exists?(Path.join(dir, "my_app_#{@hash4}.ext4"))
      assert File.exists?(Path.join(dir, "my_app_#{@hash3}.ext4"))
      refute File.exists?(Path.join(dir, "my_app_#{@hash2}.ext4"))
      refute File.exists?(Path.join(dir, "my_app_#{@hash1}.ext4"))
    end

    test "keep-N is per slug, not global", %{dir: dir} do
      image(dir, "my_app", @hash1, 10 * @day)
      image(dir, "my_app", @hash2, 9 * @day)
      image(dir, "ops_center", @hash3, 10 * @day)
      image(dir, "ops_center", @hash4, 9 * @day)

      assert [] == Fusebox.Cleanup.cleanup_old_images(dir, 2, MapSet.new())
      assert length(File.ls!(dir)) == 4
    end

    test "never removes the image backing a RUNNING VM, however old", %{dir: dir} do
      # The load-bearing guard: on the non-ZFS hosts a VM boots directly from this
      # flat file, and a VM running for weeks sits far outside keep-N and the age
      # floor. Deleting it would pull the rootfs out from under a live VM.
      image(dir, "my_app", @hash1, 90 * @day)
      image(dir, "my_app", @hash2, 2 * @day)
      image(dir, "my_app", @hash3, 2 * @day)

      running = MapSet.new([String.slice(@hash1, 0, 12)])
      removed = Fusebox.Cleanup.cleanup_old_images(dir, 1, running)

      assert File.exists?(Path.join(dir, "my_app_#{@hash1}.ext4"))
      refute @hash1 in Enum.map(removed, &String.slice(&1, 10, 64))
    end

    test "never removes an image younger than the age floor (a swap in flight)",
         %{dir: dir} do
      image(dir, "my_app", @hash1, 60)
      image(dir, "my_app", @hash2, 120)
      image(dir, "my_app", @hash3, 180)

      assert [] == Fusebox.Cleanup.cleanup_old_images(dir, 0, MapSet.new())
      assert length(File.ls!(dir)) == 3
    end

    test "never touches bases: prebaked, runtime-base, -current, vmlinux", %{dir: dir} do
      write_aged(Path.join(dir, "my_app-prebaked.ext4"), 90 * @day)
      write_aged(Path.join(dir, "runtime-base.ext4"), 90 * @day)
      write_aged(Path.join(dir, "my_app-current.ext4"), 90 * @day)
      write_aged(Path.join(dir, "vmlinux"), 90 * @day)

      assert [] == Fusebox.Cleanup.cleanup_old_images(dir, 0, MapSet.new())
      assert length(File.ls!(dir)) == 4
    end

    test "a missing image dir yields [] rather than raising into the cleanup tick" do
      assert [] == Fusebox.Cleanup.cleanup_old_images("/nonexistent/b455", 5, MapSet.new())
    end
  end

  describe "cleanup_old_releases/2 — the landing zone that had no GC at all" do
    setup %{dir: dir} do
      slug_dir = Path.join(dir, "my_app")
      File.mkdir_p!(slug_dir)
      {:ok, slug_dir: slug_dir}
    end

    test "sweeps timestamped tarballs past keep-N and the age floor", %{
      dir: dir,
      slug_dir: slug_dir
    } do
      write_aged(Path.join(slug_dir, "my_app_20260625093920.tar.gz"), 40 * @day)
      write_aged(Path.join(slug_dir, "my_app_20260701093920.tar.gz"), 30 * @day)
      write_aged(Path.join(slug_dir, "my_app_20260801093920.tar.gz"), 20 * @day)
      write_aged(Path.join(slug_dir, "my_app_20260809093920.tar.gz"), 10 * @day)

      removed = Fusebox.Cleanup.cleanup_old_releases(dir, 2)

      assert length(removed) == 2
      assert File.exists?(Path.join(slug_dir, "my_app_20260809093920.tar.gz"))
      assert File.exists?(Path.join(slug_dir, "my_app_20260801093920.tar.gz"))
      refute File.exists?(Path.join(slug_dir, "my_app_20260625093920.tar.gz"))
    end

    test "the age floor holds even past keep-N", %{dir: dir, slug_dir: slug_dir} do
      # A project that deploys several times in one day must not lose today's
      # uploads just because there are more than keep-N of them.
      for i <- 1..5 do
        write_aged(Path.join(slug_dir, "my_app_2026081000000#{i}.tar.gz"), i * 3600)
      end

      assert [] == Fusebox.Cleanup.cleanup_old_releases(dir, 2)
      assert length(File.ls!(slug_dir)) == 5
    end

    test "keeps N per project even when every tarball is ancient", %{
      dir: dir,
      slug_dir: slug_dir
    } do
      write_aged(Path.join(slug_dir, "my_app_20260601000000.tar.gz"), 70 * @day)
      write_aged(Path.join(slug_dir, "my_app_20260602000000.tar.gz"), 69 * @day)

      assert [] == Fusebox.Cleanup.cleanup_old_releases(dir, 2)
      assert length(File.ls!(slug_dir)) == 2
    end

    test "leaves non-tarball files (the distributed packages file) alone", %{
      dir: dir,
      slug_dir: slug_dir
    } do
      write_aged(Path.join(slug_dir, "packages.txt"), 90 * @day)
      write_aged(Path.join(slug_dir, "my_app_20260601000000.tar.gz"), 70 * @day)

      # The tarball is correctly swept at keep-0; the point is that the older,
      # non-tarball packages file beside it is not a candidate at all.
      assert ["my_app_20260601000000.tar.gz"] == Fusebox.Cleanup.cleanup_old_releases(dir, 0)
      assert File.exists?(Path.join(slug_dir, "packages.txt"))
    end

    test "sweeps each project independently", %{dir: dir, slug_dir: slug_dir} do
      other = Path.join(dir, "ops_center")
      File.mkdir_p!(other)

      write_aged(Path.join(slug_dir, "my_app_20260601000000.tar.gz"), 70 * @day)
      write_aged(Path.join(other, "ops_center_20260601000000.tar.gz"), 70 * @day)

      removed = Fusebox.Cleanup.cleanup_old_releases(dir, 0)

      assert length(removed) == 2
    end

    test "a missing release dir yields [] rather than raising" do
      assert [] == Fusebox.Cleanup.cleanup_old_releases("/nonexistent/b455", 2)
    end
  end
end
