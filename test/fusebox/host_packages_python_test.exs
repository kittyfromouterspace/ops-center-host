defmodule Fusebox.HostPackagesPythonTest do
  @moduledoc """
  B-1478 — the pip layer under /usr/local that dpkg cannot see.

  Every `dist-info` name below is real, taken from host4's
  `/usr/local/lib/python3.14/dist-packages` on 2026-09-10. That directory holds
  the Patroni process — the thing that controls Postgres failover and serves a
  REST API on :8008 — and no scanner had ever asked what versions were in it.

  The parsing case that matters is a distribution whose NAME contains a hyphen.
  `py_consul-1.7.1` splits cleanly; `ruamel.yaml-clib-0.2.8` does not, and a
  naive `split("-", parts: 2)` yields the package `ruamel.yaml` at version
  `clib-0.2.8` — a name that exists on PyPI and a version that does not, which
  is the worst possible failure for a security lookup: it resolves, and it is
  wrong.
  """
  use ExUnit.Case, async: true

  alias Fusebox.HostPackages

  describe "parse_dist_info_name/1 — real names from host4" do
    test "the ordinary case" do
      assert HostPackages.parse_dist_info_name("urllib3-2.7.0.dist-info") == [
               {"urllib3", "2.7.0"}
             ]

      assert HostPackages.parse_dist_info_name("patroni-4.1.3.dist-info") == [
               {"patroni", "4.1.3"}
             ]

      assert HostPackages.parse_dist_info_name("psutil-7.2.2.dist-info") == [{"psutil", "7.2.2"}]
    end

    test "underscored names are reported AS INSTALLED, not PEP 503 normalised" do
      # `charset-normalizer` is what PyPI calls it; `charset_normalizer` is what
      # is on disk. Normalisation belongs next to the index being queried, not
      # here — an inventory that disagrees with its own filesystem is a worse
      # starting point than one that needs a transform at query time.
      assert HostPackages.parse_dist_info_name("charset_normalizer-3.4.7.dist-info") ==
               [{"charset_normalizer", "3.4.7"}]
    end

    test "a name containing a hyphen is not split at the first hyphen" do
      # The trap. `parts: 2` gives {"ruamel.yaml", "clib-0.2.8"} — a real PyPI
      # package at a version that does not exist.
      assert HostPackages.parse_dist_info_name("ruamel.yaml-clib-0.2.8.dist-info") ==
               [{"ruamel.yaml-clib", "0.2.8"}]

      assert HostPackages.parse_dist_info_name("py_consul-1.7.1.dist-info") ==
               [{"py_consul", "1.7.1"}]

      assert HostPackages.parse_dist_info_name("psycopg2_binary-2.9.12.dist-info") ==
               [{"psycopg2_binary", "2.9.12"}]
    end

    test "versions with their own hyphens survive" do
      assert HostPackages.parse_dist_info_name("python_dateutil-2.9.0.post0.dist-info") ==
               [{"python_dateutil", "2.9.0.post0"}]

      assert HostPackages.parse_dist_info_name("some_pkg-1.0.0-rc1.dist-info") ==
               [{"some_pkg", "1.0.0-rc1"}]
    end

    test "the older egg-info format is read too" do
      assert HostPackages.parse_dist_info_name("legacy_pkg-0.1.2.egg-info") ==
               [{"legacy_pkg", "0.1.2"}]
    end
  end

  describe "parse_dist_info_name/1 — refusing to guess" do
    test "a name with no version is dropped, not invented" do
      assert HostPackages.parse_dist_info_name("noversion.dist-info") == []
      assert HostPackages.parse_dist_info_name(".dist-info") == []
    end

    test "a stem whose segments never start with a digit is dropped" do
      # `a-b-c` has no version-looking segment; guessing "b-c" would be a
      # fabricated version compared against a real advisory feed.
      assert HostPackages.parse_dist_info_name("a-b-c.dist-info") == []
    end

    test "non-binary input does not raise" do
      assert HostPackages.parse_dist_info_name(nil) == []
      assert HostPackages.parse_dist_info_name(:atom) == []
    end
  end

  describe "python_inventory/1 — roots disambiguate an empty list" do
    setup do
      base = Path.join(System.tmp_dir!(), "fbpy-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(base) end)
      {:ok, base: base}
    end

    test "no matching directory means no roots AND no packages", %{base: base} do
      assert %{packages: [], roots: []} =
               HostPackages.python_inventory([Path.join(base, "absent*/dist-packages")])
    end

    test "a root with distributions reports both", %{base: base} do
      root = Path.join(base, "python3.14/dist-packages")
      File.mkdir_p!(Path.join(root, "urllib3-2.7.0.dist-info"))
      File.mkdir_p!(Path.join(root, "patroni-4.1.3.dist-info"))

      assert %{packages: packages, roots: [^root]} =
               HostPackages.python_inventory([Path.join(base, "python3*/dist-packages")])

      assert {"urllib3", "2.7.0"} in packages
      assert {"patroni", "4.1.3"} in packages
    end

    test "an EMPTY root is reported as a root — the false-clean case", %{base: base} do
      # This is the distinction the whole return shape exists for. Packages [] with
      # roots [] is "nothing installed"; packages [] with a root present means the
      # scan found the location and read nothing, which deserves a second look
      # rather than being filed as clean.
      root = Path.join(base, "python3.14/dist-packages")
      File.mkdir_p!(root)

      assert %{packages: [], roots: [^root]} =
               HostPackages.python_inventory([Path.join(base, "python3*/dist-packages")])
    end

    test "duplicates across roots collapse", %{base: base} do
      for v <- ["python3.13", "python3.14"] do
        root = Path.join([base, v, "dist-packages"])
        File.mkdir_p!(Path.join(root, "urllib3-2.7.0.dist-info"))
      end

      assert %{packages: packages, roots: roots} =
               HostPackages.python_inventory([Path.join(base, "python3*/dist-packages")])

      assert length(roots) == 2
      assert packages == [{"urllib3", "2.7.0"}]
    end
  end
end
