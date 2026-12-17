defmodule Fusebox.ImageTest do
  use ExUnit.Case, async: true

  alias Fusebox.Image

  @mb 1_048_576

  describe "fit_decision/3 (B-083)" do
    test "fits when release + 256MB headroom is within free space" do
      # 200 MB release, 600 MB free → 200 + 256 = 456 <= 600
      assert :ok = Image.fit_decision(200 * @mb, 600 * @mb, 1024)
    end

    test "fits exactly at the headroom boundary" do
      assert :ok = Image.fit_decision(200 * @mb, (200 + 256) * @mb, 1024)
    end

    test "rejects a release that won't fit and names a concrete disk_size_mb" do
      # The 2026-06-03 wiki shape: 472 MB release, image grown to 512 MB but
      # the Alpine base leaves only ~338 MB free.
      assert {:error, {:release_too_large, msg}} =
               Image.fit_decision(472 * @mb, 338 * @mb, 512)

      assert msg =~ "release 472 MB"
      assert msg =~ "256 MB headroom"
      assert msg =~ "338 MB free"
      # need = 472 + 256 = 728; shortfall = 728 - 338 = 390 → 512 + 390
      assert msg =~ "raise Project.disk_size_mb to ≥ 902 MB"
    end

    test "falls back to a generic recommendation when size_mb is unknown" do
      assert {:error, {:release_too_large, msg}} =
               Image.fit_decision(472 * @mb, 338 * @mb, nil)

      assert msg =~ "raise Project.disk_size_mb (need ~390 MB more)"
      refute msg =~ "≥"
    end
  end

  describe "verify_release_materialized/1 (B-142)" do
    setup do
      app_dir = Path.join(System.tmp_dir!(), "fusebox-vrm-#{System.unique_integer([:positive])}")
      File.mkdir_p!(app_dir)
      on_exit(fn -> File.rm_rf!(app_dir) end)
      {:ok, app_dir: app_dir}
    end

    test "ok when releases/ holds a versioned dir", %{app_dir: app_dir} do
      File.mkdir_p!(Path.join([app_dir, "releases", "0.1.1781015735"]))
      File.mkdir_p!(Path.join(app_dir, "bin"))
      assert :ok = Image.verify_release_materialized(app_dir)
    end

    test "rejects the blackout corpse: only the base's bin/, no releases/", %{app_dir: app_dir} do
      # The 2026-06-09 shape — assembled image where the tarball never extracted.
      File.mkdir_p!(Path.join(app_dir, "bin"))

      assert {:error, {:release_not_materialized, ^app_dir}} =
               Image.verify_release_materialized(app_dir)
    end

    test "rejects a releases/ dir holding only metadata files", %{app_dir: app_dir} do
      releases = Path.join(app_dir, "releases")
      File.mkdir_p!(releases)
      File.write!(Path.join(releases, "COOKIE"), "secret")
      File.write!(Path.join(releases, "start_erl.data"), "16.4 0.1.0")

      assert {:error, {:release_not_materialized, ^app_dir}} =
               Image.verify_release_materialized(app_dir)
    end
  end

  describe "inject/1 atomicity (B-142)" do
    test "a failed assembly leaves no file at output_image" do
      tmp = Path.join(System.tmp_dir!(), "fusebox-inject-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)

      output = Path.join(tmp, "out.ext4")
      # No base and no fallback exist → validate_inputs/resolve_base_image fail
      # before any mount; the contract is that output_image is never created
      # (previously a partial base-copy could be left at the final path).
      assert {:error, _} =
               Image.inject(
                 base_image: Path.join(tmp, "missing-base.ext4"),
                 tarball: Path.join(tmp, "missing.tar.gz"),
                 output_image: output
               )

      refute File.exists?(output), "failed inject must not leave a corpse at output_image"
    end

    test "a failed prebake leaves no file at output_image" do
      tmp = Path.join(System.tmp_dir!(), "fusebox-prebake-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)

      output = Path.join(tmp, "out.ext4")

      assert {:error, _} =
               Image.prebake(
                 base_image: Path.join(tmp, "missing-base.ext4"),
                 output_image: output,
                 packages_file: Path.join(tmp, "missing.pkgs")
               )

      refute File.exists?(output), "failed prebake must not leave a partial base at output_image"
    end
  end

  # A base image can EXIST yet be a sparse hole with no ext4 superblock — the
  # 2026-07-24 build_agent outage, where a transient prebake left an 8 GB / ~1 KB
  # file that was promoted as the live base and then failed every VM assembly at
  # the resize step's e2fsck. These need real e2fsprogs (dumpe2fs) + truncate;
  # the tests are omitted where those tools are absent (prod hosts always have
  # them, alongside the e2fsck the resize step already uses).
  if System.find_executable("dumpe2fs") && System.find_executable("truncate") do
    describe "corrupt-base rejection (B-712)" do
      setup do
        tmp = Path.join(System.tmp_dir!(), "fb-b712-#{System.unique_integer([:positive])}")
        File.mkdir_p!(tmp)
        on_exit(fn -> File.rm_rf!(tmp) end)

        # A 64 MB sparse hole: a file that exists but holds no filesystem —
        # exactly the shape that poisoned the build_agent base.
        corrupt_base = Path.join(tmp, "corrupt-base.ext4")
        {_, 0} = System.cmd("truncate", ["-s", "64M", corrupt_base])

        {:ok, tmp: tmp, corrupt_base: corrupt_base}
      end

      test "inject fails fast with :base_image_corrupt and leaves no output", ctx do
        tarball = Path.join(ctx.tmp, "rel.tar.gz")
        File.write!(tarball, "dummy")
        output = Path.join(ctx.tmp, "out.ext4")

        assert {:error, :base_image_corrupt} =
                 Image.inject(
                   base_image: ctx.corrupt_base,
                   tarball: tarball,
                   output_image: output
                 )

        refute File.exists?(output), "a corrupt base must not yield a published image"
      end

      test "prebake fails fast with :base_image_corrupt and leaves no output", ctx do
        packages = Path.join(ctx.tmp, "pkgs")
        File.write!(packages, "bash\n")
        output = Path.join(ctx.tmp, "out.ext4")

        assert {:error, :base_image_corrupt} =
                 Image.prebake(
                   base_image: ctx.corrupt_base,
                   output_image: output,
                   packages_file: packages
                 )

        refute File.exists?(output), "a corrupt base must not yield a published base"
      end

      # B-651: self-heal pulls a verified copy from a peer before giving up.
      # With no peers connected (the test node), repair is impossible and the
      # verdict MUST be the unchanged B-712 `:base_image_corrupt` — self-heal is
      # a recovery attempt in front of the fence, never a hole in it. The two
      # tests above are that guarantee; this one pins the peer-probe surface.
      test "valid_image?/1 is the peer probe: false for a hole, true for real ext4", ctx do
        refute Image.valid_image?(ctx.corrupt_base),
               "a sparse hole with no superblock is not a usable base"

        refute Image.valid_image?(Path.join(ctx.tmp, "does-not-exist.ext4")),
               "an absent file is not a usable base (a peer must not offer it)"

        if System.find_executable("mkfs.ext4") do
          real = Path.join(ctx.tmp, "real.ext4")
          {_, 0} = System.cmd("truncate", ["-s", "16M", real])
          {_, 0} = System.cmd("mkfs.ext4", ["-q", "-F", real], stderr_to_stdout: true)

          assert Image.valid_image?(real),
                 "a genuine ext4 must probe valid, or self-heal can never find a source"
        end
      end
    end
  end

  describe "discover_packages_file/2 (B-136)" do
    setup do
      mnt = Path.join(System.tmp_dir!(), "fb-pkg-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(mnt, "opt/app"))
      on_exit(fn -> File.rm_rf!(mnt) end)
      {:ok, mnt: mnt}
    end

    test "prefers the bundled /opt/app/.fusebox-packages", %{mnt: mnt} do
      bundled = Path.join([mnt, "opt/app", ".fusebox-packages"])
      File.write!(bundled, "poppler-utils\n")
      assert Image.discover_packages_file(mnt, "/some/opts/path.packages") == bundled
    end

    test "falls back to the opts path when no bundle is present", %{mnt: mnt} do
      assert Image.discover_packages_file(mnt, "/some/opts/path.packages") ==
               "/some/opts/path.packages"
    end

    test "nil when neither is present", %{mnt: mnt} do
      assert Image.discover_packages_file(mnt, nil) == nil
    end
  end

  describe "package_set/1 (B-136)" do
    test "parses apk packages and DOWNLOAD entries, skipping comments/blanks" do
      file = Path.join(System.tmp_dir!(), "pkgs-#{System.unique_integer([:positive])}")

      File.write!(file, """
      # app runtime packages
      poppler-utils
      imagemagick

      DOWNLOAD https://example.com/duckdb #{String.duplicate("ab", 32)} /usr/local/bin/duckdb 0755
      """)

      on_exit(fn -> File.rm_rf!(file) end)

      assert {:ok, apk, downloads} = Image.package_set(file)
      assert Enum.sort(apk) == ["imagemagick", "poppler-utils"]

      assert downloads == [
               {"https://example.com/duckdb", String.duplicate("ab", 32), "/usr/local/bin/duckdb",
                "0755"}
             ]
    end

    test "error for a missing manifest" do
      assert {:error, _} = Image.package_set("/no/such/file.packages")
    end
  end

  describe "packages_verdict/1 (B-136 authoritative)" do
    test "ok when nothing is missing" do
      assert Image.packages_verdict([]) == :ok
    end

    test "fails the assembly with the named missing packages" do
      assert {:error, {:packages_missing, missing}} =
               Image.packages_verdict(["poppler-utils", "/usr/local/bin/duckdb"])

      assert missing == ["poppler-utils", "/usr/local/bin/duckdb"]
    end
  end

  describe "unpack_download/3 (B-2210)" do
    defp tgz(files) do
      path =
        Path.join(System.tmp_dir!(), "fusebox-tgz-#{System.unique_integer([:positive])}.tar.gz")

      entries = Enum.map(files, fn {name, bytes} -> {String.to_charlist(name), bytes} end)
      :ok = :erl_tar.create(String.to_charlist(path), entries, [:compressed])
      body = File.read!(path)
      File.rm!(path)
      body
    end

    test "a .tar.gz installs the member named like dest_path, not the archive" do
      body = tgz([{"duckdb", "ELF-duckdb-2.0"}, {"LICENSE", "mit"}])

      assert Image.unpack_download(
               body,
               "https://x/v2.0.0/duckdb-cli-linux-amd64-musl.tar.gz",
               "/usr/local/bin/duckdb"
             ) ==
               {:ok, "ELF-duckdb-2.0"}
    end

    test "a .tgz matches a member inside a directory by basename" do
      body = tgz([{"pkg/bin/tool", "tool-bytes"}])

      assert Image.unpack_download(body, "https://x/tool.tgz", "/usr/bin/tool") ==
               {:ok, "tool-bytes"}
    end

    test "the extension is read from the URL path, ignoring a query string" do
      body = tgz([{"duckdb", "bin"}])

      assert {:ok, "bin"} =
               Image.unpack_download(body, "https://x/a.tar.gz?sig=abc", "/usr/local/bin/duckdb")
    end

    test "a tarball without the member fails and names what it holds" do
      body = tgz([{"README", "x"}])

      assert Image.unpack_download(body, "https://x/a.tar.gz", "/usr/local/bin/duckdb") ==
               {:error, {:tar_member_missing, "duckdb", ["README"]}}
    end

    test "two members with the wanted basename is an error, not a guess" do
      body = tgz([{"a/duckdb", "1"}, {"b/duckdb", "2"}])

      assert {:error, {:tar_member_ambiguous, "duckdb", _}} =
               Image.unpack_download(body, "https://x/a.tar.gz", "/usr/local/bin/duckdb")
    end

    test "a plain .gz is gunzipped (the pre-2.0 DuckDB layout)" do
      assert Image.unpack_download(
               :zlib.gzip("ELF"),
               "https://x/duckdb_cli.gz",
               "/usr/local/bin/duckdb"
             ) == {:ok, "ELF"}
    end

    test "a corrupt .gz is an error, not a crash" do
      assert {:error, {:gunzip_failed, _}} =
               Image.unpack_download("not gzip", "https://x/a.gz", "/d")
    end

    test "any other file is installed as downloaded" do
      assert Image.unpack_download("raw", "https://x/tool", "/usr/bin/tool") == {:ok, "raw"}
    end
  end

  describe "download_present?/2 (B-2210)" do
    setup do
      mnt = Path.join(System.tmp_dir!(), "fusebox-dl-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(mnt, "usr/local/bin"))
      on_exit(fn -> File.rm_rf!(mnt) end)
      %{mnt: mnt}
    end

    @entry {"https://x/duckdb.tar.gz", "ABC123", "/usr/local/bin/duckdb", "0755"}

    defp stamp(mnt, sha) do
      path = Image.download_stamp_path(mnt, "/usr/local/bin/duckdb")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, sha <> "\n")
    end

    test "absent when the file is missing", %{mnt: mnt} do
      stamp(mnt, "abc123")
      refute Image.download_present?(mnt, @entry)
    end

    test "absent when the file exists without a stamp (a base baked before stamps)", %{mnt: mnt} do
      File.write!(Path.join(mnt, "usr/local/bin/duckdb"), "old")
      refute Image.download_present?(mnt, @entry)
    end

    test "absent when the stamp names a different sha (the pin was bumped)", %{mnt: mnt} do
      File.write!(Path.join(mnt, "usr/local/bin/duckdb"), "old")
      stamp(mnt, "fe6dcb7c")
      refute Image.download_present?(mnt, @entry)
    end

    test "present when the file exists and the stamp matches, case-insensitively", %{mnt: mnt} do
      File.write!(Path.join(mnt, "usr/local/bin/duckdb"), "new")
      stamp(mnt, "abc123")
      assert Image.download_present?(mnt, @entry)
    end

    test "an install stamps the pin, so the same entry then reads present", %{mnt: mnt} do
      body = tgz([{"duckdb", "ELF-2.0"}])
      sha = :crypto.hash(:sha256, body) |> Base.encode16(case: :upper)
      entry = {"https://x/duckdb.tar.gz", sha, "/usr/local/bin/duckdb", "0755"}

      File.write!(Path.join(mnt, "usr/local/bin/duckdb"), "ELF-1.5.3")
      refute Image.download_present?(mnt, entry)

      assert :ok =
               Image.install_download_body(
                 mnt,
                 body,
                 "https://x/duckdb.tar.gz",
                 sha,
                 "/usr/local/bin/duckdb",
                 "0755"
               )

      assert File.read!(Path.join(mnt, "usr/local/bin/duckdb")) == "ELF-2.0"
      assert {:ok, %{mode: mode}} = File.stat(Path.join(mnt, "usr/local/bin/duckdb"))
      assert Bitwise.band(mode, 0o777) == 0o755
      assert Image.download_present?(mnt, entry)
    end

    test "a sha mismatch installs nothing and stamps nothing", %{mnt: mnt} do
      body = tgz([{"duckdb", "ELF-2.0"}])

      assert {:error, {:download_failed, _, {:sha256_mismatch, _, _}}} =
               Image.install_download_body(
                 mnt,
                 body,
                 "https://x/d.tar.gz",
                 "00ff",
                 "/usr/local/bin/duckdb",
                 "0755"
               )

      refute File.exists?(Path.join(mnt, "usr/local/bin/duckdb"))
      refute File.exists?(Image.download_stamp_path(mnt, "/usr/local/bin/duckdb"))
    end

    test "stamps live under etc/, one per dest_path" do
      assert Image.download_stamp_path("/m", "/usr/local/bin/duckdb") ==
               "/m/etc/fusebox-downloads/usr__local__bin__duckdb.sha256"
    end
  end
end
