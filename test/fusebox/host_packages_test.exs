defmodule Fusebox.HostPackagesTest do
  @moduledoc """
  B-1434 — host package inventory feeding Ubuntu advisory matching.

  The parsers are pure and tested directly because the whole point is what gets
  compared against Canonical's advisory feed: a name in the wrong namespace, or
  a half-read version, produces a confident wrong answer about whether a host
  is patched.
  """
  use ExUnit.Case, async: true

  alias Fusebox.HostPackages

  describe "parse_dpkg_query/1" do
    test "parses source package and source version" do
      out = """
      rust-threecpio|0.14.0-1ubuntu1
      adduser|3.153ubuntu1
      openssl|3.5.5-1ubuntu3.5
      """

      assert HostPackages.parse_dpkg_query(out) == [
               {"adduser", "3.153ubuntu1"},
               {"openssl", "3.5.5-1ubuntu3.5"},
               {"rust-threecpio", "0.14.0-1ubuntu1"}
             ]
    end

    test "collapses the many binaries built from one source" do
      # libssh builds libssh-4 and libssh-dev; dpkg reports the SOURCE row for
      # each, so the raw output repeats. One entry per source is what the
      # advisory join wants.
      out = """
      libssh|0.11.3-1ubuntu2
      libssh|0.11.3-1ubuntu2
      libssh|0.11.3-1ubuntu2
      """

      assert HostPackages.parse_dpkg_query(out) == [{"libssh", "0.11.3-1ubuntu2"}]
    end

    test "a source at two versions is kept as two entries, not silently merged" do
      out = "foo|1.0-1\nfoo|2.0-1\n"
      assert HostPackages.parse_dpkg_query(out) == [{"foo", "1.0-1"}, {"foo", "2.0-1"}]
    end

    test "malformed lines are dropped rather than guessed at" do
      out = """
      good|1.0-1
      no-separator-here
      |missing-name
      missing-version|

      """

      assert HostPackages.parse_dpkg_query(out) == [{"good", "1.0-1"}]
    end

    test "empty output is an empty list, not a crash" do
      assert HostPackages.parse_dpkg_query("") == []
    end
  end

  describe "parse_os_release/1" do
    test "reads codename and version from a real resolute host" do
      contents = """
      PRETTY_NAME="Ubuntu 26.04 LTS"
      NAME="Ubuntu"
      VERSION_ID="26.04"
      VERSION="26.04 LTS (Resolute Raccoon)"
      VERSION_CODENAME=resolute
      ID=ubuntu
      """

      assert %{codename: "resolute", version_id: "26.04", distro: "ubuntu"} =
               HostPackages.parse_os_release(contents)
    end

    test "B-2728: reads a Debian 13 host and reports its distro id" do
      contents = """
      PRETTY_NAME="Debian GNU/Linux 13 (trixie)"
      NAME="Debian GNU/Linux"
      VERSION_ID="13"
      VERSION="13 (trixie)"
      VERSION_CODENAME=trixie
      ID=debian
      """

      assert %{codename: "trixie", version_id: "13", distro: "debian"} =
               HostPackages.parse_os_release(contents)
    end

    test "a missing codename is nil, so the caller can refuse rather than guess" do
      # os_release/0 turns this into {:error, :no_version_codename}. Guessing a
      # release would select the wrong OVAL feed and report the host clean.
      assert %{codename: nil} = HostPackages.parse_os_release("NAME=\"Ubuntu\"\n")
    end
  end

  describe "parse_apt_policy/1 (B-1444)" do
    test "reads installed and candidate" do
      out = """
      falco:
        Installed: 0.43.1
        Candidate: 0.44.1
        Version table:
      """

      assert %{installed: "0.43.1", candidate: "0.44.1"} = HostPackages.parse_apt_policy(out)
    end

    test "\"(none)\" becomes nil, not the literal string" do
      # An uninstalled package must read as "we have nothing", never as a
      # version — comparing "(none)" against a real version would report the
      # host behind on a package it does not even have.
      out = "foo:\n  Installed: (none)\n  Candidate: 1.2.3\n"

      assert %{installed: nil, candidate: "1.2.3"} = HostPackages.parse_apt_policy(out)
    end

    test "an unknown package yields nils rather than raising" do
      assert %{installed: nil, candidate: nil} =
               HostPackages.parse_apt_policy("N: Unable to locate\n")
    end
  end

  describe "falco_rules_version/1 (B-1444)" do
    @tag :tmp_dir
    test "reads and trims the deployed version", %{tmp_dir: dir} do
      path = Path.join(dir, "falco_rules.version")
      File.write!(path, "5.2.0\n")

      assert {:ok, "5.2.0"} = HostPackages.falco_rules_version(path)
    end

    @tag :tmp_dir
    test "an empty file is an error, not an empty version", %{tmp_dir: dir} do
      # An empty string would compare as an unparseable version and silently
      # read as "not behind" — the caller must see this as unknown instead.
      path = Path.join(dir, "falco_rules.version")
      File.write!(path, "\n")

      assert {:error, :empty} = HostPackages.falco_rules_version(path)
    end

    test "a host provisioned before B-1441 has no file, which is :enoent not a crash" do
      assert {:error, :enoent} =
               HostPackages.falco_rules_version("/nonexistent/falco_rules.version")
    end
  end
end
