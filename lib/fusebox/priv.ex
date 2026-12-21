defmodule Fusebox.Priv do
  @moduledoc """
  The agent side of the typed privileged helper (`priv/bin/fusebox-priv`).

  Every privileged operation the helper covers goes through here. In
  `:helper` mode (the default) a verb becomes exactly one
  `sudo -n /usr/local/sbin/fusebox-priv <verb> <args…>` call, and the helper —
  root-owned, outside anything the agent account can write — validates the
  arguments and runs one fixed argv. The sudoers policy then needs a single
  grant for the helper instead of wildcard grants on mount, chown, cp,
  chroot, dd, zfs, systemd-run, ip and bridge.

  `:direct` mode (`FUSEBOX_PRIV_HELPER=off`) reproduces the previous direct
  `sudo <tool> …` argv so a host whose sudoers policy has not been migrated
  keeps working for one release. The validation in this module is not the
  boundary in either mode; the helper is.

  See `docs/security.md` ("Privileged helper").
  """

  @default_helper "/usr/local/sbin/fusebox-priv"

  @verbs ~w(mount umount umount-lazy chown-tree chown-path apk dd-zvol
            zfs-create-zvol zfs-clone zfs-snapshot zfs-destroy zfs-send-estimate
            vm-start tap-add tap-del link-up link-master link-mtu bridge-isolate
            fdb-replace mkdir-in install-file chown-in dns-list dns-add dns-clear)

  @type mode :: :helper | :direct

  @doc "The configured mode: `:helper` unless explicitly turned off."
  @spec mode() :: mode()
  def mode do
    case Application.get_env(:fusebox, :priv_helper, :helper) do
      :direct -> :direct
      false -> :direct
      _ -> :helper
    end
  end

  @doc "The argv lists (each to run after `sudo`) for `verb` with `args`."
  @spec sudo_argvs(String.t(), [String.t()], keyword()) :: [[String.t()]]
  def sudo_argvs(verb, args, opts \\ []) when is_binary(verb) and is_list(args) do
    unless verb in @verbs, do: raise(ArgumentError, "unknown privileged verb: #{inspect(verb)}")

    case Keyword.get_lazy(opts, :mode, &mode/0) do
      :helper ->
        helper =
          Keyword.get_lazy(opts, :helper, fn ->
            Application.get_env(:fusebox, :priv_helper_path, @default_helper)
          end)

        [["-n", helper, verb | args]]

      :direct ->
        direct(verb, args)
    end
  end

  @doc """
  Run `verb`, returning the `{output, exit_code}` of the last call made (the
  first failing one in `:direct` mode, where a verb may expand to several).
  """
  @spec cmd(String.t(), [String.t()], keyword()) :: {String.t(), non_neg_integer()}
  def cmd(verb, args, opts \\ []) do
    cmd_fun = Keyword.get(opts, :cmd, &System.cmd/3)

    verb
    |> sudo_argvs(args, opts)
    |> Enum.reduce_while({"", 0}, fn argv, _acc ->
      case cmd_fun.("sudo", argv, stderr_to_stdout: true) do
        {_, 0} = ok -> {:cont, ok}
        failed -> {:halt, failed}
      end
    end)
  end

  @doc "Run `verb`; `:ok` or `{:error, {:priv_failed, verb, code, output}}`."
  @spec run(String.t(), [String.t()], keyword()) :: :ok | {:error, term()}
  def run(verb, args, opts \\ []) do
    case cmd(verb, args, opts) do
      {_, 0} -> :ok
      {out, code} -> {:error, {:priv_failed, verb, code, String.trim(out)}}
    end
  end

  # ── direct-sudo fallback: the argv the previous sudoers rules match ──────

  defp direct("mount", [src, mnt | rest]) do
    ro = rest == ["ro"]

    opts =
      case scratch_kind(mnt) do
        "env" ->
          if String.starts_with?(src, "/dev/"),
            do: "nosymfollow,nosuid,nodev",
            else: "loop,nosymfollow,nosuid,nodev"

        "verify" ->
          "loop,ro"

        _ ->
          if ro, do: "loop,ro", else: "loop"
      end

    [["mount", "-t", "ext4", "-o", opts, src, mnt]]
  end

  defp direct("umount", [mnt]), do: [["umount", mnt]]
  defp direct("umount-lazy", [mnt]), do: [["umount", "-l", mnt]]
  defp direct("chown-tree", ["agent", mnt]), do: [["chown", "-R", "fusebox:fusebox", mnt]]
  defp direct("chown-tree", ["root", mnt]), do: [["chown", "-R", "root:root", mnt]]
  defp direct("chown-path", [owner, path]), do: [["chown", "-R", owner, path]]

  defp direct("apk", [mnt, "update"]), do: [["chroot", mnt, "apk", "update", "--no-cache"]]

  defp direct("apk", [mnt, "add" | pkgs]),
    do: [["chroot", mnt, "apk", "add", "--no-cache" | pkgs]]

  defp direct("apk", [mnt, "info" | rest]), do: [["chroot", mnt, "apk", "info" | rest]]

  defp direct("dd-zvol", [src, dev]),
    do: [["dd", "if=#{src}", "of=#{dev}", "bs=1M", "conv=sparse"]]

  defp direct("zfs-create-zvol", [size, ds]),
    do: [["zfs", "create", "-V", size, "-o", "volblocksize=16K", ds]]

  defp direct("zfs-clone", [snap, ds]), do: [["zfs", "clone", snap, ds]]
  defp direct("zfs-snapshot", [snap]), do: [["zfs", "snapshot", snap]]
  defp direct("zfs-destroy", [ds]), do: [["zfs", "destroy", "-r", ds]]
  defp direct("zfs-send-estimate", [to]), do: [["zfs", "send", "-nP", to]]

  defp direct("zfs-send-estimate", [to, from]),
    do: [["zfs", "send", "-nP", "-i", from, to]]

  defp direct("vm-start", [name | rest]) do
    {props, ["--" | vmm]} = Enum.split_while(rest, &(&1 != "--"))

    [
      [
        "systemd-run",
        "--unit=fusebox-vm-#{name}",
        "--slice=firecracker.slice",
        "--description=Firecracker VM: #{name}"
      ] ++ props ++ vmm
    ]
  end

  defp direct("tap-add", [tap]), do: [["ip", "tuntap", "add", "dev", tap, "mode", "tap"]]

  defp direct("tap-add", [tap, owner]),
    do: [["ip", "tuntap", "add", "dev", tap, "mode", "tap", "user", owner]]

  defp direct("tap-del", [tap]), do: [["ip", "link", "del", tap]]
  defp direct("link-up", [tap]), do: [["ip", "link", "set", tap, "up"]]
  defp direct("link-master", [tap, br]), do: [["ip", "link", "set", tap, "master", br]]
  defp direct("link-mtu", [tap, mtu]), do: [["ip", "link", "set", tap, "mtu", mtu]]

  defp direct("bridge-isolate", [tap]),
    do: [["bridge", "link", "set", "dev", tap, "learning", "off", "flood", "off"]]

  defp direct("fdb-replace", [mac, tap]),
    do: [["bridge", "fdb", "replace", mac, "dev", tap, "master", "static"]]

  # B-5119: no direct-sudo rules exist for unbound-control; internal DNS
  # needs the helper (Fusebox.InternalDns stays off in :direct mode).
  defp direct("dns-" <> _ = verb, _args),
    do: raise(ArgumentError, "#{verb} is available only through the privileged helper")

  defp direct("mkdir-in", [mnt, rel | _]), do: [["mkdir", "-p", Path.join(mnt, rel)]]

  defp direct("install-file", [src, mnt, rel, mode | owner]) do
    target = Path.join(mnt, rel)

    [["cp", "--remove-destination", src, target], ["chmod", mode, target]] ++
      Enum.map(owner, &["chown", "-h", &1, target])
  end

  defp direct("chown-in", [mnt, rel, owner]), do: [["chown", "-h", owner, Path.join(mnt, rel)]]

  defp direct(verb, args),
    do: raise(ArgumentError, "bad arguments for #{verb}: #{inspect(args)}")

  defp scratch_kind(mnt) do
    case Regex.run(~r/\Afusebox-(mount|env|verify)-/, Path.basename(mnt)) do
      [_, kind] -> kind
      _ -> nil
    end
  end
end
