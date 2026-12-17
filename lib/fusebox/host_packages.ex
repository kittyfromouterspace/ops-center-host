defmodule Fusebox.HostPackages do
  @moduledoc """
  B-1434: installed-package inventory for the bare-metal host.

  The guest side has been covered since B-1071 (`apk info -v` inside each
  Firecracker VM). The HOST had nothing at advisory level — and the hosts are
  the more valuable target: they terminate TLS, hold the WireGuard mesh keys
  and run PostgreSQL.

  ## SOURCE packages, deliberately

  Canonical's USN/OVAL advisories name the SOURCE package and the source
  version that fixes it. `dpkg -l` lists BINARY packages, and one source builds
  many binaries — libssh produces libssh-4 and libssh-dev, both at the source's
  version. Reporting binary names would therefore match almost nothing in the
  advisory feed, silently, which is the worst possible failure for a security
  scanner.

  So this reports `${source:Package}|${source:Version}`. dpkg synthesises both
  for packages whose source name or version matches the binary, so every
  installed package is covered with no special-casing.

  ## Read-only

  `dpkg-query` only reads the local package database. Nothing here mutates the
  host, and it is safe to call on any cadence.
  """

  require Logger

  @query_format "${source:Package}|${source:Version}\\n"

  @typedoc """
  Distro id (`ID` from os-release: "debian" | "ubuntu"), release codename
  (e.g. "trixie", "resolute") plus every installed source package.
  ops_center routes the advisory feed on `distro` (B-2728).
  """
  @type inventory :: %{
          distro: String.t() | nil,
          codename: String.t() | nil,
          version_id: String.t() | nil,
          packages: [{String.t(), String.t()}],
          # B-1478: pip-installed distributions under /usr/local, which dpkg
          # cannot see. `python_roots` disambiguates an empty list — no roots
          # means genuinely nothing installed, roots-with-no-packages means the
          # scan found a location and read nothing from it.
          python_packages: [{String.t(), String.t()}],
          python_roots: [String.t()]
        }

  @doc """
  Installed source packages plus the OS release this host runs.

  Returns `{:ok, inventory}` or `{:error, reason}`. The codename is what
  selects the advisory feed (with `distro`, B-2728) — so a host
  whose codename cannot be read is an ERROR rather than an inventory with a nil
  codename. Guessing the release would silently check the wrong feed and report
  a clean host.
  """
  @spec inventory() :: {:ok, inventory()} | {:error, term()}
  def inventory do
    with {:ok, release} <- os_release(),
         {:ok, packages} <- installed_packages() do
      %{packages: python_packages, roots: python_roots} = python_inventory()

      {:ok,
       release
       |> Map.put(:packages, packages)
       |> Map.put(:python_packages, python_packages)
       |> Map.put(:python_roots, python_roots)}
    end
  end

  @doc """
  B-1478: pip-installed Python distributions under `/usr/local`.

  ## The layer dpkg cannot see

  `installed_packages/0` reports dpkg, and dpkg does not know about anything
  pip put in `/usr/local/lib/python3.X/dist-packages`. On the Postgres hosts
  that is roughly fifteen distributions — patroni, urllib3, requests, certifi,
  psycopg2-binary, pysyncobj, psutil — and they are not incidental: they ARE
  the Patroni process, which controls failover and exposes a REST API on :8008.

  Nothing had ever asked what versions they were.

  ## Read from disk, never from `pip`

  Deliberately parses `*.dist-info` / `*.egg-info` directory names rather than
  shelling out to `pip list`, for three reasons:

    * B-1480 removes `python3-pip` from these hosts once Patroni moves to the
      PGDG deb. An inventory that invokes pip would stop working at exactly the
      moment the packages it reports are still installed.
    * `pip list` on a host with no pip is an error; a missing directory is
      simply an empty list. The second degrades honestly.
    * No subprocess and no interpreter start-up on a monitoring path.

  ## `/usr/local` only

  `/usr/lib/python3/dist-packages` is dpkg's, and reporting it here would
  duplicate every python3-* package the host scan already covers — with
  DIFFERENT names (`python3-yaml` vs `PyYAML`), so the same package would appear
  twice under two identities and be judged against two different feeds.

  ## Why `roots` is returned alongside

  An empty package list is ambiguous: it means either "this host has no pip
  stack" (true of the build hosts) or "the glob no longer matches" — say the
  interpreter moved to a path this pattern misses. The first is clean, the
  second is a silent false clean, and they are indistinguishable from the list
  alone.

  `roots` is the set of dist-packages directories actually found, so the caller
  can tell them apart: no roots means genuinely nothing installed there; roots
  present with no packages is worth a look. That distinction is the one this
  whole scanning programme keeps getting wrong (B-1479, B-1482, B-1486).
  """
  @python_globs [
    "/usr/local/lib/python3*/dist-packages",
    "/usr/local/lib/python3*/site-packages"
  ]

  @spec python_inventory([String.t()]) :: %{
          packages: [{String.t(), String.t()}],
          roots: [String.t()]
        }
  def python_inventory(globs \\ @python_globs) do
    roots = globs |> Enum.flat_map(&Path.wildcard/1) |> Enum.filter(&File.dir?/1) |> Enum.sort()

    packages =
      roots
      |> Enum.flat_map(fn root ->
        root
        |> Path.join("*.{dist-info,egg-info}")
        |> Path.wildcard()
        |> Enum.map(&Path.basename/1)
      end)
      |> Enum.flat_map(&parse_dist_info_name/1)
      |> Enum.uniq()
      |> Enum.sort()

    %{packages: packages, roots: roots}
  end

  @doc """
  `"urllib3-2.7.0.dist-info"` -> `{"urllib3", "2.7.0"}`.

  Public and pure so this is testable without a Python install. The name is
  reported EXACTLY as it appears on disk — `charset_normalizer`, not
  `charset-normalizer`. PEP 503 normalisation is a property of the index being
  queried, not of what is installed, so it belongs next to the feed rather than
  here; reporting a normalised name would make the inventory disagree with the
  filesystem it came from.

  Malformed names are dropped rather than guessed at, matching
  `parse_dpkg_query/1`: a half-read version compared against an advisory
  produces a confident wrong answer.
  """
  @spec parse_dist_info_name(String.t()) :: [{String.t(), String.t()}]
  def parse_dist_info_name(basename) when is_binary(basename) do
    stem =
      basename
      |> String.replace_suffix(".dist-info", "")
      |> String.replace_suffix(".egg-info", "")

    case String.split(stem, "-", parts: 2) do
      [name, version] when name != "" and version != "" ->
        # A dist-info stem is `<name>-<version>`, but names may themselves
        # contain hyphens (`ruamel.yaml-clib`). The version is the LAST
        # hyphen-separated segment that starts with a digit; anything else is
        # part of the name.
        case String.split(stem, "-") do
          parts when length(parts) > 2 ->
            split_on_version(parts)

          _ ->
            [{name, version}]
        end

      _ ->
        []
    end
  end

  def parse_dist_info_name(_), do: []

  defp split_on_version(parts) do
    idx =
      parts
      |> Enum.with_index()
      |> Enum.find_value(fn {part, i} ->
        if i > 0 and String.match?(part, ~r/^\d/), do: i
      end)

    case idx do
      nil ->
        []

      i ->
        name = parts |> Enum.take(i) |> Enum.join("-")
        version = parts |> Enum.drop(i) |> Enum.join("-")
        if name != "" and version != "", do: [{name, version}], else: []
    end
  end

  @doc """
  B-1444: the Falco DETECTION RULESET version this host has deployed.

  Falco's value is detecting current threats, so the ruleset is a dependency
  with an upstream feed and needs the same staleness treatment as any package —
  but it is an OCI artifact, not an apt package, so `inventory/0` cannot see it.
  (The Falco ENGINE is an apt package and already appears there as `falco`.)

  Read from the file Ansible writes beside the ruleset rather than derived from
  the rules content, deliberately: the vendored `falco_rules.yaml` is kept
  BYTE-IDENTICAL to upstream so a refresh stays a clean diff, which means the
  version is not discoverable from the file itself — establishing that the fleet
  was on 5.1.0 previously required diffing three upstream releases (B-1441).

  `{:error, :enoent}` on a host provisioned before B-1441, which the caller must
  treat as "unknown", never as "current". GuestImageStale learned the same
  lesson the hard way: asking the filesystem the wrong question fails silently.
  """
  @falco_rules_version_file "/etc/falco/falco_rules.version"

  @spec falco_rules_version() :: {:ok, String.t()} | {:error, term()}
  def falco_rules_version(path \\ @falco_rules_version_file) do
    case File.read(path) do
      {:ok, contents} ->
        case String.trim(contents) do
          "" -> {:error, :empty}
          version -> {:ok, version}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  B-1444: what apt has installed and what it could install, for one package.

  Returns `{:ok, %{installed: v, candidate: v}}`, either of which may be nil
  ("(none)" from apt becomes nil rather than the literal string).

  Asks apt for the CANDIDATE rather than comparing against a number held
  anywhere else: apt already knows what is available, and a second copy of that
  answer would go stale exactly the way the pinned Falco ruleset did. Used to
  tell whether a deliberately PINNED security package has been left behind —
  a pin makes a bump visible, and without this nothing asks the question again.
  """
  @spec apt_policy(String.t()) ::
          {:ok, %{installed: String.t() | nil, candidate: String.t() | nil}} | {:error, term()}
  def apt_policy(package) when is_binary(package) do
    case System.cmd("apt-cache", ["policy", package], stderr_to_stdout: true) do
      {out, 0} -> {:ok, parse_apt_policy(out)}
      {out, code} -> {:error, {:apt_cache_failed, code, String.slice(out, 0, 200)}}
    end
  rescue
    e -> {:error, {:apt_cache_unavailable, Exception.message(e)}}
  end

  @doc """
  Parse `apt-cache policy` output. Pure and public so the parsing is testable
  without apt — the two fields are indented and locale-independent, but "(none)"
  for an uninstalled package is easy to mistake for a version string.
  """
  @spec parse_apt_policy(String.t()) :: %{
          installed: String.t() | nil,
          candidate: String.t() | nil
        }
  def parse_apt_policy(output) when is_binary(output) do
    %{
      installed: apt_field(output, "Installed"),
      candidate: apt_field(output, "Candidate")
    }
  end

  defp apt_field(output, label) do
    output
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      case String.split(String.trim(line), ~r/\s+/, parts: 2) do
        [head, value] -> if head == label <> ":", do: normalize_apt_value(value)
        _ -> nil
      end
    end)
  end

  defp normalize_apt_value("(none)"), do: nil
  defp normalize_apt_value(value), do: String.trim(value)

  @doc """
  `[{source_package, source_version}]` for everything installed, deduplicated.

  Many binaries share one source, so the raw dpkg output repeats source rows;
  they are collapsed here rather than in the caller.
  """
  @spec installed_packages() :: {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def installed_packages do
    case System.cmd("dpkg-query", ["-W", "-f=" <> @query_format], stderr_to_stdout: true) do
      {out, 0} -> {:ok, parse_dpkg_query(out)}
      {out, code} -> {:error, {:dpkg_query, code, String.slice(out, 0, 200)}}
    end
  rescue
    e -> {:error, {:dpkg_query, Exception.message(e)}}
  end

  @doc """
  Parse `dpkg-query -W -f='${source:Package}|${source:Version}\\n'` output.

  Public and pure so the parsing is testable without a Debian host. Malformed
  lines are dropped rather than guessed at — a half-read version string would
  be compared against an advisory and produce a confident wrong answer.
  """
  @spec parse_dpkg_query(String.t()) :: [{String.t(), String.t()}]
  def parse_dpkg_query(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(String.trim(line), "|", parts: 2) do
        [name, version] when name != "" and version != "" -> [{name, version}]
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Release codename and version from /etc/os-release.

  Public for testability; `parse_os_release/1` does the work.
  """
  @spec os_release() ::
          {:ok, %{codename: String.t(), version_id: String.t() | nil, distro: String.t() | nil}}
          | {:error, term()}
  def os_release do
    case File.read("/etc/os-release") do
      {:ok, contents} ->
        case parse_os_release(contents) do
          %{codename: nil} -> {:error, :no_version_codename}
          parsed -> {:ok, parsed}
        end

      {:error, reason} ->
        {:error, {:os_release, reason}}
    end
  end

  @doc "Parse /etc/os-release into codename + version_id + distro (`ID`). Pure."
  @spec parse_os_release(String.t()) :: %{
          distro: String.t() | nil,
          codename: String.t() | nil,
          version_id: String.t() | nil
        }
  def parse_os_release(contents) when is_binary(contents) do
    vars =
      contents
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        case String.split(String.trim(line), "=", parts: 2) do
          [k, v] -> [{k, String.trim(v, "\"")}]
          _ -> []
        end
      end)
      |> Map.new()

    %{
      codename: Map.get(vars, "VERSION_CODENAME"),
      version_id: Map.get(vars, "VERSION_ID"),
      distro: vars |> Map.get("ID") |> downcase()
    }
  end

  defp downcase(nil), do: nil
  defp downcase(id), do: String.downcase(id)
end
