defmodule Fusebox.ImagePackageSafetyTest do
  @moduledoc """
  The package manifest (`/opt/app/.fusebox-packages`) ships inside the tenant's
  own release tarball, and image assembly runs as root. Every entry is therefore
  untrusted input: package names must never reach a shell, and DOWNLOAD
  destinations must stay inside the image mount.
  """
  use ExUnit.Case, async: true

  alias Fusebox.Image

  @sha String.duplicate("ab", 32)

  defp manifest(content) do
    file = Path.join(System.tmp_dir!(), "pkgs-#{System.unique_integer([:positive])}")
    File.write!(file, content)
    on_exit(fn -> File.rm_rf!(file) end)
    file
  end

  describe "package_set/1 validation" do
    test "accepts ordinary Alpine package names" do
      file = manifest("poppler-utils\ng++\npy3-pip\nlibstdc++\nphp84-pdo_mysql\nso:libz.so.1\n")
      assert {:ok, apk, []} = Image.package_set(file)

      assert Enum.sort(apk) ==
               Enum.sort([
                 "poppler-utils",
                 "g++",
                 "py3-pip",
                 "libstdc++",
                 "php84-pdo_mysql",
                 "so:libz.so.1"
               ])
    end

    test "rejects an entry carrying shell metacharacters" do
      file = manifest("curl\nx; touch /pwned\n")

      assert {:error, {:invalid_package_entries, bad}} = Image.package_set(file)
      assert "x; touch /pwned" in bad
    end

    for bad <- ["$(id)", "a b", "-X", "pkg`id`", "pkg|sh", "pkg>out", "../x", "Pkg"] do
      test "rejects package entry #{inspect(bad)}" do
        file = manifest(unquote(bad) <> "\n")
        assert {:error, {:invalid_package_entries, _}} = Image.package_set(file)
      end
    end

    test "rejects a DOWNLOAD whose destination escapes the image" do
      file = manifest("DOWNLOAD https://example.com/x #{@sha} ../../etc/cron.d/x 0755\n")
      assert {:error, {:invalid_package_entries, _}} = Image.package_set(file)
    end

    test "rejects a relative DOWNLOAD destination" do
      file = manifest("DOWNLOAD https://example.com/x #{@sha} usr/local/bin/x 0755\n")
      assert {:error, {:invalid_package_entries, _}} = Image.package_set(file)
    end

    test "rejects a DOWNLOAD with a setuid or world-writable mode" do
      for mode <- ["4755", "0777", "0666", "755x"] do
        file = manifest("DOWNLOAD https://example.com/x #{@sha} /usr/local/bin/x #{mode}\n")
        assert {:error, {:invalid_package_entries, _}} = Image.package_set(file), mode
      end
    end

    test "rejects a DOWNLOAD over plain http or with a malformed sha" do
      file = manifest("DOWNLOAD http://example.com/x #{@sha} /usr/local/bin/x 0755\n")
      assert {:error, {:invalid_package_entries, _}} = Image.package_set(file)

      file = manifest("DOWNLOAD https://example.com/x nothex /usr/local/bin/x 0755\n")
      assert {:error, {:invalid_package_entries, _}} = Image.package_set(file)
    end

    test "accepts a well-formed DOWNLOAD" do
      file = manifest("DOWNLOAD https://example.com/x #{@sha} /usr/local/bin/x 0755\n")

      assert {:ok, [], [{"https://example.com/x", @sha, "/usr/local/bin/x", "0755"}]} =
               Image.package_set(file)
    end
  end

  describe "install_apk_packages/3 never builds a shell command" do
    test "apk is invoked with argv only" do
      test = self()

      cmd = fn exe, args, _opts ->
        send(test, {:cmd, exe, args})
        {"", 0}
      end

      assert :ok =
               Image.install_apk_packages("/mnt", ["curl", "g++"],
                 cmd_fun: cmd,
                 sleep_fun: fn _ -> :ok end
               )

      calls = collect()
      assert calls != []

      for {"sudo", args} <- calls do
        refute "/bin/sh" in args
        refute "-c" in args
        # Helper mode (default): the typed `apk` verb of the privileged helper.
        assert ["-n", _helper, "apk", "/mnt" | _] = args
      end

      assert Enum.any?(calls, fn {"sudo", args} ->
               Enum.drop(args, 2) == ["apk", "/mnt", "add", "curl", "g++"]
             end)
    end

    test "refuses invalid names even when called directly" do
      cmd = fn _exe, _args, _opts -> flunk("must not run any command") end

      assert {:error, {:invalid_package_names, ["x;id"]}} =
               Image.install_apk_packages("/mnt", ["curl", "x;id"],
                 cmd_fun: cmd,
                 sleep_fun: fn _ -> :ok end
               )
    end
  end

  describe "install_download_body/6 containment" do
    setup do
      mnt = Path.join(System.tmp_dir!(), "mnt-#{System.unique_integer([:positive])}")
      File.mkdir_p!(mnt)
      on_exit(fn -> File.rm_rf!(mnt) end)
      %{mnt: mnt}
    end

    test "a traversing destination writes nothing outside the mount", %{mnt: mnt} do
      body = "payload"
      sha = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
      outside = Path.join(Path.dirname(mnt), "escaped-#{System.unique_integer([:positive])}")

      dest = "/../" <> Path.basename(outside)

      assert {:error, {:download_failed, _, {:unsafe_dest_path, ^dest}}} =
               Image.install_download_body(mnt, body, "https://example.com/x", sha, dest, "0755")

      refute File.exists?(outside)
    end
  end

  defp collect(acc \\ []) do
    receive do
      {:cmd, exe, args} -> collect([{exe, args} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
