defmodule Fusebox.Image do
  @moduledoc """
  Image management for Firecracker VM rootfs images.

  Handles image injection (baking a release tarball + env file into a base image)
  and prebaking (preparing base images with packages for faster deploys).

  Uses FS module for path-validated file operations and Mount module for
  image mounting.
  """

  require Logger

  @doc """
  Inject a release tarball into a base image to create a deploy image.

  Copies the base image, mounts it, extracts the tarball, copies the
  env file, and unmounts. The result is a ready-to-boot VM image.

  ## Options (keyword list)

    * `:base_image` - Path to base rootfs image (required)
    * `:tarball` - Path to release tarball (required)
    * `:output_image` - Path for the output image (required)
    * `:fallback_base_image` - Fallback if base_image doesn't exist
    * `:env_file` - Path to env file to bake into the image
    * `:packages_file` - Path to packages manifest (optional, installs packages via chroot)
    * `:size_mb` - Target image size in MB (optional, keeps original size)

  """
  @spec inject(keyword()) :: {:ok, %{output_image: String.t()}} | {:error, term()}
  def inject(opts) do
    start_time = System.monotonic_time(:microsecond)

    base_image = Keyword.fetch!(opts, :base_image)
    tarball = Keyword.fetch!(opts, :tarball)
    output_image = Keyword.fetch!(opts, :output_image)
    fallback = Keyword.get(opts, :fallback_base_image)
    env_file = Keyword.get(opts, :env_file)
    packages_file = Keyword.get(opts, :packages_file)
    size_mb = Keyword.get(opts, :size_mb)
    # B-4732: framework profile for artifact-layout verification.
    stack = Keyword.get(opts, :stack, :phoenix)
    flask_entry = Keyword.get(opts, :flask_entry)

    Fusebox.LockManager.with_lock({:image, output_image}, 300_000, fn ->
      # B-142 (2026-06-09 control-plane blackout): assemble into a private
      # staging path and atomically rename it into place ONLY on full success.
      # Previously inject wrote straight to output_image and, on any error or a
      # mid-assembly daemon restart, left a base-copy with NO release extracted
      # at the final path. assemble_from_tarball's `File.exists?(output)`
      # idempotency check then adopted that corpse forever, booting a
      # release-less VM that crash-looped — and, for ops_center, blacked out the
      # whole control plane. A rename on one filesystem is atomic, so the final
      # path is only ever a complete image or absent (manifest R10 — no
      # half-success). Stale staging files from a prior crash are swept first.
      staging = "#{output_image}.staging.#{:erlang.unique_integer([:positive])}"
      _ = File.rm_rf(staging)

      # B-649: the comment above claims stale staging files "are swept first".
      # They were not: the line above removes only the path just invented, which
      # by construction never exists. Sweep the real siblings.
      _ = sweep_stale_staging(output_image)

      assembled =
        with :ok <- validate_inputs(base_image, tarball, fallback),
             {:ok, source_image} <- resolve_base_image(base_image, fallback),
             # B-712: fail fast on a corrupt base with a NAMED error, before the
             # multi-GB copy + resize. A base that exists but has no ext4
             # superblock (a prior transient/partial bake) would otherwise reach
             # the resize step's `e2fsck` and surface only the opaque
             # `{:resize_failed, :e2fsck, 8}` — hiding that the base is the fault.
             :ok <- ensure_usable_base(source_image),
             :ok <- copy_base_image(source_image, staging),
             :ok <- maybe_resize_image(staging, size_mb),
             {:ok, mount_point} <- mount_image(staging) do
          # B-059: guarantee unmount even if inject fails. Any step after
          # mount_image that errors would otherwise leak a loop device and
          # mount point — accumulated leaks corrupt the prebaked ext4
          # (my_app had 27 stale mounts and 1262 errors on 2026-06-02).
          #
          # B-649: B-059 covered `{:error, _}` RETURNS, and the steps below also
          # RAISE — `inject_contents` calls `File.rm_rf!` and `write_init_script`,
          # and the 2026-07-19 cascade started with exactly that:
          # `File.Error :enoent — /tmp/fusebox-mount-<pid>/sbin/init` on a
          # truncated staging copy. A raise escaped this block entirely, so the
          # mount and its loop device were never torn down; the reconciler
          # retried every ~25-30 s and orphaned one triple per tick. host6
          # reached 863 leaked loops pinning ~137 GB of deleted staging files,
          # and because a loop device holds the inode open, the space could not
          # be reclaimed — the leak fed the fullness that caused it.
          #
          # try/rescue/catch converts a raise into an error return so the
          # unmount below always runs. `after` would be wrong here: we need the
          # failure VALUE to flow into `inner`, not just a side effect.
          inner =
            try do
              with :ok <-
                     inject_contents(mount_point, tarball, env_file, size_mb, stack, flask_entry),
                   :ok <-
                     ensure_packages(
                       mount_point,
                       discover_packages_file(mount_point, packages_file)
                     ),
                   :ok <- restore_root_ownership(mount_point) do
                :ok
              end
            rescue
              e ->
                Logger.error("Image injection RAISED — tearing down mount + staging (B-649)",
                  output: output_image,
                  mount_point: mount_point,
                  error: Exception.message(e)
                )

                {:error, {:inject_raised, Exception.message(e)}}
            catch
              kind, reason ->
                Logger.error("Image injection THREW — tearing down mount + staging (B-649)",
                  output: output_image,
                  mount_point: mount_point,
                  kind: kind,
                  reason: inspect(reason)
                )

                {:error, {:inject_threw, kind, reason}}
            end

          # Always attempt unmount, even if inject_contents or later steps
          # failed. Errors during unmount are logged but not raised — the
          # caller already has the primary error to return.
          _ = Fusebox.Mount.umount(mount_point)
          _ = cleanup_mount_point(mount_point)

          case inner do
            :ok ->
              # B-712: verify the freshly-assembled image is a genuinely valid
              # ext4 BEFORE the atomic publish-rename. Refusing here means a
              # garbage staging (a transient bake that "succeeded" but wrote no
              # filesystem) is never promoted to the final path where the
              # `File.exists?` idempotency check would adopt it forever.
              if valid_ext4?(staging) do
                {:ok, source_image}
              else
                Logger.error(
                  "Assembled image failed post-bake ext4 validation — refusing to publish (B-712)",
                  output: output_image
                )

                {:error, :assembled_image_invalid}
              end

            {:error, _} = err ->
              err
          end
        end

      case assembled do
        {:ok, source_image} ->
          case File.rename(staging, output_image) do
            :ok ->
              duration = System.monotonic_time(:microsecond) - start_time
              size_bytes = file_size(output_image)

              :telemetry.execute(
                [:fusebox, :image, :inject],
                %{duration: duration, size_bytes: size_bytes},
                %{
                  base: source_image,
                  output: output_image
                }
              )

              Logger.info("Image injected",
                base: source_image,
                output: output_image,
                size_mb: div(size_bytes, 1_048_576),
                duration_s: Float.round(duration / 1_000_000, 2)
              )

              {:ok, %{output_image: output_image}}

            {:error, reason} ->
              _ = File.rm_rf(staging)

              Logger.error("Image publish (rename) failed",
                output: output_image,
                reason: inspect(reason)
              )

              {:error, {:publish_failed, reason}}
          end

        {:error, reason} ->
          _ = File.rm_rf(staging)
          Logger.error("Image injection failed", reason: inspect(reason))
          {:error, reason}
      end
    end)
  end

  @doc """
  Pre-bake an image with packages for faster deploys.

  ## Options (keyword list)

    * `:base_image` - Path to base rootfs image (required)
    * `:output_image` - Path for the output image (required)
    * `:packages_file` - Path to packages manifest (required)
    * `:size_mb` - Target image size in MB (optional)

  """
  @spec prebake(keyword()) :: {:ok, %{output_image: String.t()}} | {:error, term()}
  def prebake(opts) do
    start_time = System.monotonic_time(:microsecond)

    base_image = Keyword.fetch!(opts, :base_image)
    output_image = Keyword.fetch!(opts, :output_image)
    packages_file = Keyword.fetch!(opts, :packages_file)
    size_mb = Keyword.get(opts, :size_mb)

    Fusebox.LockManager.with_lock({:image, output_image}, 300_000, fn ->
      # B-143 sibling: atomic staging + rename so a failed prebake never leaves
      # a partial base image at output_image (same corpse class inject/1 hit —
      # a copy_base_image/resize/install_packages error or a mid-prebake daemon
      # restart would otherwise leave a half-built base the next run adopts).
      staging = "#{output_image}.staging.#{:erlang.unique_integer([:positive])}"
      _ = File.rm_rf(staging)

      assembled =
        with :ok <- Fusebox.FS.validate_path(base_image),
             :ok <- Fusebox.FS.validate_path(output_image),
             # B-712: reject a corrupt base (superblock-less file) up front.
             :ok <- ensure_usable_base(base_image),
             :ok <- copy_base_image(base_image, staging),
             :ok <- maybe_resize_image(staging, size_mb),
             {:ok, mount_point} <- mount_image(staging) do
          inner = install_packages(mount_point, packages_file)

          # B-059: always unmount, even if install_packages failed
          _ = Fusebox.Mount.umount(mount_point)
          _ = cleanup_mount_point(mount_point)

          case inner do
            :ok ->
              # B-712: never publish a prebaked base that isn't a valid ext4 —
              # the exact failure that poisoned build_agent's base on 2026-07-24
              # (an 8 GB sparse hole promoted as "Success"). Returning an error
              # here also makes `fusebox-ctl image-prebake` exit non-zero, so the
              # prebake-images shell gate keeps the last-good base.
              if valid_ext4?(staging) do
                :ok
              else
                Logger.error(
                  "Prebaked image failed post-bake ext4 validation — refusing to publish (B-712)",
                  output: output_image
                )

                {:error, :assembled_image_invalid}
              end

            {:error, _} = err ->
              err
          end
        end

      case assembled do
        :ok ->
          case File.rename(staging, output_image) do
            :ok ->
              duration = System.monotonic_time(:microsecond) - start_time

              :telemetry.execute([:fusebox, :image, :prebake], %{duration: duration}, %{
                base: base_image,
                output: output_image
              })

              Logger.info("Image prebaked",
                base: base_image,
                output: output_image,
                duration_s: Float.round(duration / 1_000_000, 2)
              )

              {:ok, %{output_image: output_image}}

            {:error, reason} ->
              _ = File.rm_rf(staging)

              Logger.error("Image prebake publish (rename) failed",
                output: output_image,
                reason: inspect(reason)
              )

              {:error, {:publish_failed, reason}}
          end

        {:error, reason} ->
          _ = File.rm_rf(staging)
          Logger.error("Image prebake failed", reason: inspect(reason))
          {:error, reason}
      end
    end)
  end

  @doc """
  B-121: report which of `binaries` cannot be resolved on PATH inside the
  project's target base image — the prebaked base (`<slug>-prebaked.ext4`), else
  the shared `runtime-base.ext4`.

  Mounts the base and looks each name up in the image's PATH directories
  (lstat, no chroot or shell; POSIX builtins count as present), so the
  *actual image* is the source of truth (busybox applets + util-linux + whatever
  the project's `.packages` installs) rather than a fragile package→binary map.
  Used by the build_agent preflight to fail a build that shells out to a binary
  the image lacks (the 2026-06-08 `findmnt` crash-loop class) at build time.

  Returns `{:ok, missing}` (a possibly-empty subset of `binaries`) or
  `{:error, reason}` if the base can't be resolved/mounted (caller decides
  whether to skip — never block a build on the checker's own failure).
  """
  @spec missing_binaries_for_slug(String.t(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, term()}
  def missing_binaries_for_slug(_slug, []), do: {:ok, []}

  def missing_binaries_for_slug(slug, binaries) when is_binary(slug) and is_list(binaries) do
    image_dir = Fusebox.Config.image_dir()
    prebaked = Path.join(image_dir, "#{slug}-prebaked.ext4")

    base =
      if File.exists?(prebaked), do: prebaked, else: Path.join(image_dir, "runtime-base.ext4")

    if File.exists?(base) do
      # Serialize against the daily prebake (which mounts the same base rw).
      Fusebox.LockManager.with_lock({:image, base}, 120_000, fn ->
        scan_missing_binaries(base, binaries)
      end)
    else
      {:error, {:base_image_not_found, base}}
    end
  end

  defp scan_missing_binaries(base, binaries) do
    # B-121: use the `fusebox-mount-*` prefix + default ("loop") mount options so
    # the existing NOPASSWD sudoers rules apply (`mount -t ext4 -o loop *`,
    # `umount /tmp/fusebox-mount-*`). Read-only in practice — names are looked
    # up with lstat, nothing is written; the `{:image, base}` lock serialises
    # the daily prebake.
    mount_point = Fusebox.TmpDir.make!("fusebox-mount-binscan-")

    case Fusebox.Mount.mount(base, mount_point) do
      :ok ->
        missing = Enum.reject(binaries, &binary_resolvable?(mount_point, &1))
        _ = Fusebox.Mount.umount(mount_point)
        _ = File.rm_rf(mount_point)
        {:ok, missing}

      {:error, reason} ->
        _ = File.rm_rf(mount_point)
        {:error, {:mount_failed, reason}}
    end
  end

  # A binary name is only checked if it's a safe token (the build_agent scanner
  # already restricts to this charset). An unsafe/dynamic name is treated as
  # resolvable so it can never hard-fail a build (no false positives).
  @safe_binary_name ~r/^[A-Za-z0-9_.\/-]+$/

  # The PATH the image's shell would search, and the POSIX builtins
  # `command -v` reports even without a file on disk.
  @image_path ~w(/usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin)
  @shell_builtins ~w(cd echo printf test [ read export set unset exit true false command type
                     eval exec trap wait kill pwd umask ulimit shift getopts alias)

  defp binary_resolvable?(mount_point, binary) do
    if Regex.match?(@safe_binary_name, binary) do
      binary_in_tree?(mount_point, binary)
    else
      true
    end
  end

  @doc false
  # Does `binary` resolve on the image's PATH inside the tree at `root`? Checks
  # the directory entry with lstat — no chroot, no shell, and symlinks are not
  # followed (busybox applets are absolute symlinks that would resolve against
  # the host).
  def binary_in_tree?(root, binary) do
    cond do
      ".." in Path.split(binary) ->
        false

      binary in @shell_builtins ->
        true

      String.starts_with?(binary, "/") ->
        entry_exists?(Path.join(root, String.trim_leading(binary, "/")))

      String.contains?(binary, "/") ->
        false

      true ->
        Enum.any?(
          @image_path,
          &entry_exists?(Path.join([root, String.trim_leading(&1, "/"), binary]))
        )
    end
  end

  defp entry_exists?(path), do: match?({:ok, _}, File.lstat(path))

  # Private helpers

  defp validate_inputs(base_image, tarball, fallback) do
    with :ok <- Fusebox.FS.validate_path(base_image),
         :ok <- Fusebox.FS.validate_path(tarball) do
      cond do
        File.exists?(base_image) -> :ok
        fallback && File.exists?(fallback) -> :ok
        true -> {:error, :base_image_not_found}
      end
    end
  end

  defp resolve_base_image(base_image, fallback) do
    cond do
      File.exists?(base_image) -> {:ok, base_image}
      fallback && File.exists?(fallback) -> {:ok, fallback}
      true -> {:error, :base_image_not_found}
    end
  end

  defp copy_base_image(source, dest) do
    dest |> Path.dirname() |> File.mkdir_p!()

    case File.cp(source, dest) do
      :ok -> :ok
      {:error, reason} -> {:error, {:copy_failed, reason}}
    end
  end

  # Grow the just-copied ext4 image (and its filesystem) to `size_mb` so a
  # project can outgrow the base image's size. Runs on the UNMOUNTED image,
  # before mount_image. Grow-only: a `size_mb` at or below the current size
  # is a no-op (shrinking a populated ext4 is unsafe). Wiring this closes the
  # B-055 gap where `disk_size_mb` was carried end-to-end but never resized
  # the rootfs (my_app hit 100% on the fixed 512MB base, 2026-06-03).
  defp maybe_resize_image(_output, nil), do: :ok

  defp maybe_resize_image(output, size_mb) when is_integer(size_mb) and size_mb > 0 do
    target = size_mb * 1_048_576
    current = file_size(output)

    if current >= target do
      :ok
    else
      with :ok <- run_resize(["truncate", "-s", "#{target}", output], :truncate, [0]),
           # e2fsck before resize2fs: 0 = clean, 1 = errors corrected; both OK.
           :ok <- run_resize(["e2fsck", "-f", "-y", output], :e2fsck, [0, 1]),
           :ok <- run_resize(["resize2fs", output], :resize2fs, [0]) do
        # resize2fs leaves the grown region + free blocks zero-filled but fully
        # allocated on disk: a 2GB image with ~500MB used still costs 2GB on
        # disk AND 2GB to distribute cross-server. Punch holes in those zero
        # ranges so on-disk + transfer size tracks actual usage — the VM still
        # sees the full filesystem (holes read as zeros). Best-effort: failure
        # only forfeits the space saving; the image is already valid.
        sparsify(output)
        Logger.info("Image resized", output: output, size_mb: size_mb)
        :ok
      end
    end
  end

  defp maybe_resize_image(_output, _size_mb), do: :ok

  defp sparsify(output) do
    case run_resize(["fallocate", "--dig-holes", output], :dig_holes, [0]) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Image sparsify (dig-holes) skipped",
          output: output,
          reason: inspect(reason)
        )

        :ok
    end
  end

  # B-712: an image path existing is not proof it holds a filesystem. A prior
  # transient/partial bake can leave a file at the path that is a sparse hole
  # with NO ext4 superblock (build_agent's prebaked base on 2026-07-24: 8 GB
  # apparent, ~1 KB allocated, "Bad magic number in super-block"). `dumpe2fs -h`
  # reads only the superblock — a cheap, mount-free "is this actually ext4?"
  # probe. Callers use it to fail fast on a corrupt base (a named
  # `:base_image_corrupt`, not the resize step's opaque `{:resize_failed,
  # :e2fsck, 8}`) and to refuse publishing a garbage assembled/prebaked image.
  # B-651: valid base -> proceed. Corrupt base -> try to self-heal from a peer
  # before giving up, then re-check. Still corrupt -> the same named
  # `:base_image_corrupt` B-712 introduced, so the failure mode is unchanged for
  # anything that matches on it; we have only added a recovery attempt in front.
  defp ensure_usable_base(path) do
    cond do
      valid_ext4?(path) -> :ok
      repair_base(path) == :ok and valid_ext4?(path) -> :ok
      true -> {:error, :base_image_corrupt}
    end
  end

  @doc """
  Is the ext4 image at `path` readable (superblock probe)? Public so a peer can
  be asked over RPC whether ITS copy of a base is sound — see `repair_base/1`.
  """
  @spec valid_image?(Path.t()) :: boolean()
  def valid_image?(path), do: File.exists?(path) and valid_ext4?(path)

  # B-651: a corrupt base is recoverable without a human. Refusing to assemble
  # (B-712) stops us booting garbage, but it is a hard stop: on 2026-07-26 the
  # build_agent base was sparse-empty on every host and build_agent stayed down
  # ~37 min until someone re-baked by hand.
  #
  # Deliberately NOT the `runtime-base.ext4` fallback this module already has for
  # an ABSENT base. Falling back on CORRUPTION would silently boot a VM from the
  # wrong base — for build_agent that is a builder with no toolchain, which is
  # worse than failing, and it would mask the corruption entirely.
  #
  # Instead: pull a known-good copy from a peer. Prebake distribution is now
  # owner-scoped (ops_center B-651), so a peer's copy came from the host that
  # baked it — it is the same artifact, not a divergent one. Verify the pulled
  # image before adopting it, and keep the original error if no peer can help,
  # so a fleet-wide corruption still fails loudly instead of looping.
  defp repair_base(path) do
    peers = safe_peers()

    if peers == [] do
      Logger.warning("Base image corrupt and no fusebox peers to repair from", path: path)
      :error
    else
      Fusebox.LockManager.with_lock({:image_repair, path}, 900_000, fn ->
        # Re-check under the lock: a concurrent assemble may have just repaired it.
        if valid_image?(path), do: :ok, else: pull_valid_copy(path, peers)
      end)
    end
  end

  defp pull_valid_copy(_path, []), do: :error

  defp pull_valid_copy(path, [peer | rest]) do
    if remote_valid?(peer, path) do
      Logger.warning("Base image corrupt — pulling a verified copy from peer",
        path: path,
        peer: peer
      )

      case Fusebox.FileTransfer.pull_from_peer(peer, path, path) do
        {:ok, _} ->
          if valid_image?(path) do
            Logger.info("Base image repaired from peer", path: path, peer: peer)
            :ok
          else
            Logger.error("Pulled base still does not verify — trying next peer",
              path: path,
              peer: peer
            )

            pull_valid_copy(path, rest)
          end

        {:error, reason} ->
          Logger.error("Base image pull failed",
            path: path,
            peer: peer,
            error: inspect(reason)
          )

          pull_valid_copy(path, rest)
      end
    else
      pull_valid_copy(path, rest)
    end
  end

  defp remote_valid?(peer, path) do
    case :rpc.call(peer, __MODULE__, :valid_image?, [path], 30_000) do
      true -> true
      _ -> false
    end
  end

  defp safe_peers do
    Fusebox.ClusterConnector.connected_peers()
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp valid_ext4?(path) do
    case System.find_executable("dumpe2fs") do
      nil ->
        # e2fsprogs absent — cannot verify. Don't block a deploy on a missing
        # tool (prod hosts always have it, alongside the e2fsck the resize step
        # already relies on); mirror instance.ex's "skip fsck if absent" posture.
        Logger.warning("dumpe2fs not found — skipping ext4 validity check", path: path)
        true

      exe ->
        match?({_out, 0}, System.cmd(exe, ["-h", path], stderr_to_stdout: true))
    end
  rescue
    e ->
      Logger.warning("ext4 validity check errored — treating image as invalid",
        path: path,
        error: Exception.message(e)
      )

      false
  end

  defp run_resize([cmd | args], tag, ok_codes) do
    case System.cmd(cmd, args, stderr_to_stdout: true) do
      {_out, code} ->
        if code in ok_codes do
          :ok
        else
          {:error, {:resize_failed, tag, code}}
        end
    end
  rescue
    e -> {:error, {:resize_failed, tag, Exception.message(e)}}
  end

  defp mount_image(image_path) do
    # Random 0700 dir (prefix kept for the sudoers umount/chroot rules).
    mount_point = Fusebox.TmpDir.make!("fusebox-mount-")

    case Fusebox.Mount.mount(image_path, mount_point) do
      :ok ->
        # Make the mount point writable by fusebox user so all subsequent
        # file operations (tar extract, env copy, env.sh hook) work without sudo
        {_, 0} = Fusebox.Priv.cmd("chown-tree", ["agent", mount_point])
        {:ok, mount_point}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp inject_contents(mount_point, tarball, env_file, size_mb, stack, flask_entry) do
    app_dir = Path.join(mount_point, "opt/app")
    File.mkdir_p!(app_dir)

    # Extract tarball with strip-components behavior
    # :erl_tar doesn't support strip-components, so we extract to a temp dir
    # and move contents
    tmp_extract = Fusebox.TmpDir.make!("fusebox-extract-")

    case :erl_tar.extract(String.to_charlist(tarball), [
           :compressed,
           {:cwd, String.to_charlist(tmp_extract)}
         ]) do
      :ok ->
        # B-083: refuse a release that won't fit BEFORE the copy fails with
        # an opaque `File.CopyError reason: :enospc` mid-bake. Checks the
        # extracted release against free space on the (already-resized,
        # already-mounted) image, so the Alpine base rootfs is accounted for.
        with :ok <- check_release_fits(mount_point, tmp_extract, size_mb) do
          # Move extracted contents to app dir (handle strip-components=1)
          move_stripped_contents(tmp_extract, app_dir)

          # B-142: a strip-move that produced no release must fail the assembly
          # loudly, not yield a release-less image that assemble_from_tarball's
          # File.exists? idempotency check would later adopt (the 2026-06-09
          # control-plane blackout corpse: /opt/app held only the base's `bin`).
          case verify_artifact_layout(app_dir, stack, flask_entry) do
            :ok ->
              File.rm_rf!(tmp_extract)

              # Copy env file if provided
              if env_file && File.exists?(env_file) do
                env_dest = Path.join(mount_point, "etc/app.env")
                File.mkdir_p!(Path.dirname(env_dest))
                File.cp!(env_file, env_dest)

                # BEAM-only env.sh hooks (B-4732): other stacks source
                # /etc/app.env from their guest shim/prestart instead.
                if stack in [:phoenix, :otp] do
                  # Hook env sourcing into release's env.sh
                  hook_env_sourcing(mount_point)

                  # B-815: and let the VM name itself from the address it holds.
                  hook_self_naming(mount_point)
                end
              end

              # Write init script that auto-starts the app (migrate + daemon)
              write_init_script(mount_point)

              :ok

            {:error, _} = err ->
              File.rm_rf!(tmp_extract)
              err
          end
        else
          {:error, _} = err ->
            File.rm_rf!(tmp_extract)
            err
        end

      {:error, reason} ->
        File.rm_rf!(tmp_extract)
        {:error, {:tar_extract_failed, reason}}
    end
  end

  # B-142: confirm the BEAM release actually landed in /opt/app after the
  # strip-components move. The 2026-06-09 control-plane blackout booted an
  # ops_center VM whose assembled image held only the base's `/opt/app/bin`
  # and no release at all (an interrupted assembly that was then adopted by
  # the File.exists? idempotency check). `releases/` containing at least one
  # versioned subdirectory is the canonical "release materialized" marker —
  # the `COOKIE` / `start_erl.data` files alone do not count.
  @doc false
  @spec verify_release_materialized(String.t()) ::
          :ok | {:error, {:release_not_materialized, String.t()}}
  def verify_release_materialized(app_dir) do
    releases = Path.join(app_dir, "releases")

    has_version_dir? =
      File.dir?(releases) and
        releases
        |> File.ls!()
        |> Enum.any?(fn entry -> File.dir?(Path.join(releases, entry)) end)

    if has_version_dir? do
      :ok
    else
      {:error, {:release_not_materialized, app_dir}}
    end
  end

  # B-4732: profile-aware artifact layout verification. Elixir stacks
  # keep the B-142 releases/ check verbatim; other stacks check the one
  # file their guest contract cannot boot without. `:custom` is the
  # operator's contract — nothing to verify here.
  @doc false
  @spec verify_artifact_layout(String.t(), atom(), String.t() | nil) ::
          :ok | {:error, term()}
  def verify_artifact_layout(app_dir, stack, flask_entry \\ nil)

  def verify_artifact_layout(app_dir, stack, _flask_entry)
      when stack in [:phoenix, :otp] do
    verify_release_materialized(app_dir)
  end

  def verify_artifact_layout(app_dir, :laravel, _flask_entry) do
    require_files(app_dir, :laravel, ["public/index.php", "artisan"])
  end

  def verify_artifact_layout(app_dir, :php_plain, _flask_entry) do
    require_files(app_dir, :php_plain, ["index.php"])
  end

  def verify_artifact_layout(app_dir, :nextjs, _flask_entry) do
    require_files(app_dir, :nextjs, ["server.js"])
  end

  def verify_artifact_layout(app_dir, :flask, flask_entry) do
    entry =
      flask_entry ||
        Enum.find(["wsgi.py", "app.py"], fn f -> File.regular?(Path.join(app_dir, f)) end)

    case entry do
      nil -> {:error, {:artifact_layout_missing, :flask, "wsgi.py|app.py"}}
      entry -> require_files(app_dir, :flask, [entry])
    end
  end

  def verify_artifact_layout(app_dir, :static, _flask_entry) do
    require_files(app_dir, :static, ["index.html"])
  end

  def verify_artifact_layout(_app_dir, :custom, _flask_entry), do: :ok

  def verify_artifact_layout(_app_dir, stack, _flask_entry) do
    {:error, {:unknown_stack, stack}}
  end

  defp require_files(app_dir, stack, rel_paths) do
    Enum.find_value(rel_paths, :ok, fn rel ->
      if File.regular?(Path.join(app_dir, rel)) do
        nil
      else
        {:error, {:artifact_layout_missing, stack, rel}}
      end
    end)
  end

  # B-083 runtime headroom: free space the image must retain AFTER the
  # release is copied in (app logs, /tmp, BEAM working space). The base
  # rootfs is already subtracted because we measure free space on the
  # mounted image, not `size_mb` in the abstract.
  @runtime_headroom_mb 256
  @mb 1_048_576

  # Returns :ok if the extracted release plus runtime headroom fits in the
  # mounted image's free space; otherwise a named error telling the operator
  # to raise Project.disk_size_mb. If we can't measure either size (du/df
  # failure), we degrade to :ok — the copy will still fail loudly if truly
  # too big; a measurement glitch must not block every deploy.
  defp check_release_fits(mount_point, tmp_extract, size_mb) do
    with extracted when is_integer(extracted) <- dir_size_bytes(tmp_extract),
         avail when is_integer(avail) <- avail_bytes(mount_point) do
      fit_decision(extracted, avail, size_mb)
    else
      _ ->
        Logger.warning(
          "Image inject: could not measure release/image size; skipping headroom check",
          tmp_extract: tmp_extract,
          mount_point: mount_point
        )

        :ok
    end
  end

  @doc false
  # Pure size-vs-image decision (B-083). Split out so it is unit-testable
  # without a real ext4 image. `size_mb` is the configured image size (for a
  # concrete recommendation) or nil.
  @spec fit_decision(non_neg_integer(), non_neg_integer(), pos_integer() | nil) ::
          :ok | {:error, {:release_too_large, String.t()}}
  def fit_decision(extracted_bytes, avail_bytes, size_mb) do
    headroom = @runtime_headroom_mb * @mb
    needed = extracted_bytes + headroom

    if needed <= avail_bytes do
      :ok
    else
      shortfall_mb = ceil_div(needed - avail_bytes, @mb)

      recommendation =
        case size_mb do
          n when is_integer(n) and n > 0 ->
            "raise Project.disk_size_mb to ≥ #{n + shortfall_mb} MB"

          _ ->
            "raise Project.disk_size_mb (need ~#{shortfall_mb} MB more)"
        end

      msg =
        "release #{ceil_div(extracted_bytes, @mb)} MB + #{@runtime_headroom_mb} MB headroom " <>
          "exceeds the image's #{ceil_div(avail_bytes, @mb)} MB free space — #{recommendation}"

      {:error, {:release_too_large, msg}}
    end
  end

  defp ceil_div(a, b), do: div(a + b - 1, b)

  # Actual disk usage of the extracted tree in bytes (`du -sb`). nil on error.
  defp dir_size_bytes(dir) do
    case System.cmd("du", ["-sb", dir], stderr_to_stdout: true) do
      {out, 0} -> out |> String.split() |> List.first() |> parse_int()
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # Free bytes on the filesystem mounted at `mount_point` (`df -B1`). nil on error.
  defp avail_bytes(mount_point) do
    case System.cmd("df", ["-B1", "--output=avail", mount_point], stderr_to_stdout: true) do
      {out, 0} ->
        out
        |> String.split("\n", trim: true)
        |> List.last()
        |> parse_int()

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp parse_int(nil), do: nil

  defp parse_int(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, _} -> n
      :error -> nil
    end
  end

  # Move extracted contents to the destination directory, stripping one
  # directory component if the archive has a single top-level directory.
  # Uses cp_r + rm_rf instead of rename because the source (host tmpfs)
  # and destination (loop-mounted ext4 image) are on different filesystems,
  # and rename(2) returns EXDEV across filesystem boundaries.
  defp move_stripped_contents(src_dir, dest_dir) do
    case File.ls(src_dir) do
      {:ok, [single_dir]} ->
        # Single top-level directory = strip one component
        nested = Path.join(src_dir, single_dir)

        if File.dir?(nested) do
          {:ok, entries} = File.ls(nested)

          for entry <- entries do
            source = Path.join(nested, entry)
            target = Path.join(dest_dir, entry)
            File.rm_rf(target)
            File.cp_r!(source, target)
          end
        else
          File.cp!(nested, Path.join(dest_dir, single_dir))
        end

      {:ok, entries} ->
        # Multiple entries at top level, copy all directly
        for entry <- entries do
          source = Path.join(src_dir, entry)
          target = Path.join(dest_dir, entry)
          File.rm_rf(target)
          File.cp_r!(source, target)
        end

      {:error, reason} ->
        Logger.warning("Failed to list extracted contents", reason: inspect(reason))
    end
  end

  defp write_init_script(mount_point) do
    init_path = Path.join(mount_point, "sbin/init")
    File.write!(init_path, render_init_script())
    # Make executable
    File.chmod!(init_path, 0o755)
  end

  # The init body is a ~S literal (no interpolation — it must keep shell $/\
  # verbatim), so the MTU and ops-center-domain values are substituted here
  # from the fleet anchors (Fusebox.Net, B-655) instead of being hardcoded.
  @doc false
  # Public for tests: the rendered /sbin/init every assembled image boots.
  def render_init_script do
    init_script_content()
    |> String.replace("@@PRIMARY_MTU@@", to_string(Fusebox.Net.primary_mtu()))
    |> String.replace("@@CLUSTER_MTU@@", to_string(Fusebox.Net.cluster_mtu()))
    |> String.replace("@@OPS_CENTER_DOMAIN@@", Fusebox.Net.ops_center_domain())
  end

  defp init_script_content do
    ~S"""
    #!/bin/sh
    # Firecracker VM init — written by Fusebox image-inject
    #
    # Sets up the VM environment (network, env, sshd) and signals
    # readiness, then waits forever as PID 1. The application
    # release is started by Fusebox via SSH after readiness — init
    # MUST NOT spawn the daemon itself, or the SSH-driven start_app
    # races against init's daemon and produces two BEAM instances
    # competing for the same `-name` registration in epmd (the
    # 2026-05-09 ops_center crash loop).

    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

    mount -t proc proc /proc 2>/dev/null
    mount -t sysfs sysfs /sys 2>/dev/null
    mount -t devtmpfs devtmpfs /dev 2>/dev/null
    mkdir -p /dev/pts
    mount -t devpts devpts /dev/pts 2>/dev/null
    mount -t tmpfs tmpfs /tmp 2>/dev/null
    mount -t tmpfs tmpfs /run 2>/dev/null

    # Mount the sidecar drive (second virtio drive /dev/vdb) if attached. The
    # mount point is project-specific: build_agent uses /mnt/cache and gets the
    # build-cache layout below (manifest §2.2); other projects (e.g.
    # my_app_ingest's parse scratch) set SIDECAR_MOUNT in their env to a plain
    # mountpoint and get ONLY the bare mount — keeping multi-GB scratch off the
    # rootfs zvol (the 2026-06-15 rootfs-full → zvol-I/O → DB read-only incident).
    # SIDECAR_MOUNT is read straight from the env file here because /etc/app.env
    # is sourced in full only further down (after the network setup). It is read
    # by SOURCING (in a subshell), never grep|cut|tr: B-1456 switched the file
    # to a literal single-quote codec, which only round-trips when sourced —
    # the old grep reader kept the quotes (`'/home/app'`) and mounted vdb at a
    # bogus literally-quoted path (worker_app sidecar loss, 2026-09-11).
    # Sourcing is byte-exact for the new codec and backwards-compatible with
    # legacy double-quoted/bare values.
    SIDECAR_MOUNT=/mnt/cache
    if [ -f /etc/app.env ]; then
      __sm=$(. /etc/app.env 2>/dev/null; printf '%s' "$SIDECAR_MOUNT")
      [ -n "$__sm" ] && SIDECAR_MOUNT="$__sm"
    fi
    if [ -b /dev/vdb ]; then
      mkdir -p "$SIDECAR_MOUNT"
      mount /dev/vdb "$SIDECAR_MOUNT" 2>/dev/null
      if [ $? -eq 0 ] && [ "$SIDECAR_MOUNT" = "/mnt/cache" ]; then
        # B-202: bind-mount the WHOLE of /build to the 44 GB sidecar — not just
        # the _build/.hex/.mix caches. Previously only those caches were bound
        # and /build/releases symlinked, so the git CLONE + DEPS + release
        # tarballs still landed on the small rootfs zvol and filled it (rootfs
        # 85% mid-build, 2026-06-15; build-VM recreate even lost the manual
        # relief). /build is pure build workspace on the fleet VM (the agent
        # runs from /opt/app), so binding all of it is safe and lets disk_size_mb
        # drop back to ~8-10 GB.
        #
        # B-128: it MUST be a bind mount, not a symlink. A symlink makes
        # /build/_build resolve onto a *different* filesystem, so the relative
        # dep-include symlinks `mix` writes (e.g. _build/<app>/lib/yamerl/include
        #   -> ../../../../<slug>/deps/yamerl/include) resolve *physically*
        # through the symlink to a nonexistent path -> dangling -> "can't find
        # include file" for every rebar dep (2026-06-09 outage). Binding the
        # whole /build keeps every path under it real + on one fs, so `..`
        # resolves logically. The pre-existing _build/.hex/.mix caches already
        # live under /mnt/cache from earlier boots, so they reappear at the same
        # /build/<dir> paths — no migration, cache preserved. Reboot/swap-safe:
        # this init runs on every boot; `mountpoint` guard makes it idempotent.
        mountpoint -q /build 2>/dev/null || mount --bind /mnt/cache /build 2>/dev/null
        # asdf has no relative symlinks into the source tree and lives OUTSIDE
        # /build (/root/.asdf), so a plain symlink to the sidecar is fine. The
        # sidecar stays directly reachable at /mnt/cache after the bind above.
        mkdir -p /mnt/cache/asdf
        ln -sfn /mnt/cache/asdf /root/.asdf 2>/dev/null
      fi
    fi

    # Parse kernel cmdline parameters
    APP_NAME="fc-vm"
    # Always passed on the kernel cmdline (`gateway=`) by the host.
    GATEWAY=""
    CLUSTER_IP=""
    for param in $(cat /proc/cmdline); do
      case "$param" in
        APP_NAME=*) APP_NAME="${param#APP_NAME=}" ;;
        gateway=*) GATEWAY="${param#gateway=}" ;;
        CLUSTER_IP=*) CLUSTER_IP="${param#CLUSTER_IP=}" ;;
        [A-Z_]*=*) export "$param" ;;
      esac
    done
    hostname "$APP_NAME"

    # Clamp eth0 to the WireGuard path MTU (B-655): eth0 rides wg0 cross-host;
    # leaving it at 1500 black-holes large DF TCP (Erlang distribution) at the
    # tunnel boundary. @@PRIMARY_MTU@@ is substituted from the fleet anchor.
    ip link set eth0 mtu @@PRIMARY_MTU@@ 2>/dev/null

    # Configure cluster network interface (eth1) if CLUSTER_IP is set
    if [ -n "$CLUSTER_IP" ]; then
      ip addr add "${CLUSTER_IP}/24" dev eth1 2>/dev/null
      ip link set eth1 mtu @@CLUSTER_MTU@@
      ip link set eth1 up
    fi

    ip route add default via $GATEWAY 2>/dev/null
    echo "nameserver $GATEWAY" > /etc/resolv.conf
    # B-2497 (the fusebox half of B-1434): `>` truncates but KEEPS the mode of
    # an existing file, and runtime-base.ext4 ships /etc/resolv.conf 0700. The
    # app runs as the non-root `app` user (B-367), so it cannot read it: the
    # BEAM loads no nameservers and every lookup fails :nxdomain for the VM's
    # whole life, while root in the same guest resolves fine. Images that
    # install packages got the host's 0644 copy and were fine by accident;
    # reports (bare base) could not resolve anything from
    # 2026-10-31 to 2026-11-04. B-1434 put this chmod in the legacy Ansible
    # init.j2 only. Set the mode explicitly, every boot.
    chmod 644 /etc/resolv.conf

    # B-078: resolve the OpsCenter control-plane hostname to THIS host's
    # HAProxy on the fc-bridge gateway, bypassing public DNS + the internet
    # hairpin while retaining the stable public hostname and TLS/SNI.
    echo "$GATEWAY @@OPS_CENTER_DOMAIN@@" >> /etc/hosts

    # Load env file if present (baked into image by image-inject)
    if [ -f /etc/app.env ]; then
      set -a
      . /etc/app.env
      set +a
    fi

    # Source build-time layer environment variables
    for f in /etc/profile.d/*.sh; do
      [ -f "$f" ] && . "$f"
    done

    # Start SSH daemon
    mkdir -p /run/sshd
    if [ ! -f /etc/ssh/ssh_host_ed25519_key ]; then
      ssh-keygen -A >/dev/null 2>&1
    fi
    /usr/sbin/sshd -e 2>/dev/null

    # Hot code upgrade: reapply pending beam upgrade before Fusebox
    # starts the app via SSH.
    UPGRADE_MARKER="/var/lib/ops_center_runtime/pending_beams.tar.gz"
    if [ -f "$UPGRADE_MARKER" ]; then
      echo "Reapplying hot upgrade from $UPGRADE_MARKER"
      tar -xzf "$UPGRADE_MARKER" -C /opt/app/ 2>/dev/null && rm -f "$UPGRADE_MARKER"
    fi

    # Tail daemon logs to serial console once they exist so Fusebox
    # LogForwarder can capture app-level output. The release dir
    # appears only after Fusebox SSHes in to start the daemon, so
    # the loop polls until run_erl creates it.
    if [ -d /opt/app/bin ]; then
      mkdir -p /tmp/app
      ( while [ ! -f /tmp/app/log/erlang.log.1 ]; do sleep 1; done; \
        tail -F /tmp/app/log/erlang.log.1 2>/dev/null ) &
    fi

    # Signal VM readiness to Fusebox (network + sshd are up).
    # Synchronous — fired AFTER all setup finishes so Fusebox's
    # start_app SSH is guaranteed to land on a fully prepared VM.
    HOSTD_URL="http://${GATEWAY}:9090/api/v1/vms/${APP_NAME}/ready"
    curl -s -X POST "$HOSTD_URL" -o /dev/null 2>/dev/null

    # Keep init alive (PID 1 must not exit). Fusebox owns daemon
    # start via Fusebox.VM.restart_app over SSH.
    while true; do sleep 3600; done
    """
    |> String.trim_leading()
  end

  defp hook_env_sourcing(mount_point) do
    env_sh = release_env_sh(mount_point)

    if env_sh && File.exists?(env_sh) do
      {:ok, content} = File.read(env_sh)

      if !String.contains?(content, "/etc/app.env") do
        hook =
          "\n# Source application environment\nif [ -f /etc/app.env ]; then\n  set -a\n  . /etc/app.env\n  set +a\nfi\n"

        File.write!(env_sh, content <> hook)
      end
    end
  end

  # B-815: append a self-naming block to the release's env.sh.
  #
  # Until now the control plane computed a VM's address and wrote RELEASE_NODE
  # into its env. When that computation disagreed with the address the VM was
  # actually given, the VM booted NON-DISTRIBUTED — named after an address it
  # did not hold, `rpc` failing :noconnection, epmd empty — while every health
  # signal stayed green because outbound work needs no distribution (B-813).
  #
  # Invert it: the control plane says WHICH network to cluster on
  # (`CLUSTER_ADDR_PREFIX`), the VM says which ADDRESS it has. A VM then cannot
  # be named after an address it does not hold, because it reads the one it
  # holds.
  #
  # Three things this must not get wrong, each learned the hard way:
  #
  #   * `ELIXIR_ERL_OPTIONS` is edited SURGICALLY — only the
  #     `inet_dist_use_interface` tuple is replaced. It also carries `-heart`,
  #     and a duplicated `-heart` makes `init:get_argument(heart)` return
  #     `{ok,[[],[]]}`, crashing heart's `check_start_heart/0` and breaking its
  #     kill-then-restart, which accumulated stale daemons into an OOM on
  #     2026-06-05. Never rebuild that variable wholesale.
  #   * The address must be matched by PREFIX, not "first non-loopback": an
  #     ops_center VM holds BOTH its fc-bridge address and a `10.10.<id>.x`
  #     VXLAN overlay address, and must be named on the overlay.
  #   * Detection failure falls THROUGH to the supplied values, so the worst
  #     case is exactly today's behaviour and never a nameless VM.
  #
  # `RELEASE_NODE` is corrected for every command (so `rpc`/`remote` target the
  # real node); `CLUSTER_IP` and the dist bind are only touched for
  # start/daemon, matching the gate the project's own env.sh already uses.
  @self_name_marker "FUSEBOX_SELF_NAME"

  defp hook_self_naming(mount_point) do
    case release_env_sh(mount_point) do
      nil ->
        :ok

      env_sh ->
        {:ok, content} = File.read(env_sh)

        if String.contains?(content, @self_name_marker) do
          :ok
        else
          File.write!(env_sh, content <> self_naming_snippet())
        end
    end
  end

  @doc false
  def self_naming_snippet do
    """

    # --- #{@self_name_marker} (B-815): name this node after the address it HOLDS ---
    if [ -n "${RELEASE_NODE_PREFIX:-}" ] && [ -n "${CLUSTER_ADDR_PREFIX:-}" ]; then
      _fb_addr=$(ip -4 -o addr show 2>/dev/null \
        | awk -v p="$CLUSTER_ADDR_PREFIX" '{split($4,a,"/"); if (index(a[1],p)==1) {print a[1]; exit}}')

      if [ -n "$_fb_addr" ]; then
        RELEASE_NODE="${RELEASE_NODE_PREFIX}@${_fb_addr}"
        export RELEASE_NODE

        case $RELEASE_COMMAND in
          start*|daemon*)
            if [ "${CLUSTER_IP:-}" != "$_fb_addr" ]; then
              CLUSTER_IP="$_fb_addr"
              export CLUSTER_IP
              _fb_tuple=$(echo "$_fb_addr" | tr '.' ',')
              case "${ELIXIR_ERL_OPTIONS:-}" in
                *inet_dist_use_interface*)
                  ELIXIR_ERL_OPTIONS=$(echo "$ELIXIR_ERL_OPTIONS" \
                    | sed "s/inet_dist_use_interface {[0-9,]*}/inet_dist_use_interface {${_fb_tuple}}/")
                  ;;
                *)
                  ELIXIR_ERL_OPTIONS="${ELIXIR_ERL_OPTIONS:-} -kernel inet_dist_use_interface {${_fb_tuple}}"
                  ;;
              esac
              export ELIXIR_ERL_OPTIONS
              unset _fb_tuple
            fi
            ;;
        esac
      fi
      unset _fb_addr
    fi
    # --- end #{@self_name_marker} ---
    """
  end

  # The release's env.sh, whatever the version dir is called. Only a regular
  # file qualifies: the release comes from the tenant, and a symlinked env.sh
  # must never be written through by the hooks below.
  @doc false
  def release_env_sh(mount_point) do
    releases_dir = Path.join(mount_point, "opt/app/releases")

    with {:ok, entries} <- File.ls(releases_dir),
         version_dir when is_binary(version_dir) <-
           entries
           |> Enum.filter(fn e ->
             File.dir?(Path.join(releases_dir, e)) and e not in ["COOKIE"]
           end)
           |> List.first(),
         env_sh = Path.join([releases_dir, version_dir, "env.sh"]),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(env_sh) do
      env_sh
    else
      _ -> nil
    end
  end

  # B-136: prefer the `.packages` manifest bundled INTO the release tarball
  # (extracted to /opt/app/.fusebox-packages), so the declared package set travels
  # content-addressed with the artifact to EVERY server — closing the gap where a
  # peer server assembled a packageless image from a base that lacked the
  # project's apk packages (my_app pdftotext :enoent on host2). Falls back to
  # an opts-supplied path (the legacy build-host bake) when no bundle is present.
  @doc false
  def discover_packages_file(mount_point, opts_packages_file) do
    bundled = Path.join([mount_point, "opt/app", ".fusebox-packages"])

    cond do
      File.exists?(bundled) -> bundled
      is_binary(opts_packages_file) -> opts_packages_file
      true -> nil
    end
  end

  # B-136: guarantee the declared packages are present in the assembled image.
  #
  #   1. Parse the manifest. Check what's already present LOCALLY (`apk info -e`
  #      + DOWNLOAD-binary stat) — no network. A correct prebaked base satisfies
  #      everything → no-op, no apk update/add.
  #   2. Self-correct: only when something is missing do we touch the network —
  #      run the proven `install_packages` path (apk update + add + downloads).
  #   3. Post-condition (SHADOW, manifest §1.6 visibility-before-action): re-check
  #      and emit telemetry + a warning if the image is STILL short, but return
  #      `:ok`. A later flip makes this fail the assembly so a packageless image is
  #      never marked `present_on` a server (B-110 self-heal). Shadow first so it
  #      can't false-block a deploy until the divergence pattern is proven clean.
  defp ensure_packages(_mount_point, nil), do: :ok

  defp ensure_packages(mount_point, packages_file) do
    case package_set(packages_file) do
      {:ok, apk_packages, downloads} ->
        if packages_satisfied?(mount_point, apk_packages, downloads) do
          :ok
        else
          _ = install_packages(mount_point, packages_file)
          verify_packages(mount_point, apk_packages, downloads)
        end

      # The manifest ships inside the tenant tarball: an entry that fails
      # validation is refused outright, never skipped, so a crafted manifest
      # cannot be half-applied.
      {:error, {:invalid_package_entries, bad}} = err ->
        Logger.error("ensure_packages: manifest rejected, invalid entries: #{inspect(bad)}")
        err

      {:error, reason} ->
        Logger.warning("ensure_packages: manifest unreadable (#{inspect(reason)}) — skipping")
        :ok
    end
  end

  @doc false
  def package_set(packages_file) do
    case File.read(packages_file) do
      {:ok, content} ->
        lines =
          content
          |> String.split("\n", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

        case parse_package_entries(lines) do
          {:ok, apk_packages, downloads} -> {:ok, apk_packages, downloads}
          {:error, _} = err -> err
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp packages_satisfied?(mount_point, apk_packages, downloads) do
    Enum.all?(apk_packages, &apk_installed?(mount_point, &1)) and
      Enum.all?(downloads, &download_present?(mount_point, &1))
  end

  defp apk_installed?(mount_point, pkg) do
    case Fusebox.Priv.cmd("apk", [mount_point, "info", "-e", pkg]) do
      {_, 0} -> true
      _ -> false
    end
  rescue
    # Can't run the check (no chroot/apk in a test image) → don't false-alarm.
    _ -> true
  end

  # A DOWNLOAD is present only when the file exists AND the stamp written beside
  # it at install time names the sha256 the manifest pins now. Existence alone
  # made a version bump a silent no-op: the prebaked base already holds the old
  # binary at `dest_path`, so every assembly reported "satisfied" and the new
  # pin never reached an image (B-2210, DuckDB 1.5.3 -> 2.0). A file with no
  # stamp (a base baked before stamps existed) counts as absent and self-corrects
  # once; the nightly prebake then writes the stamp into the base.
  @doc false
  def download_present?(mount_point, {_url, sha256, dest_path, _mode}) do
    File.exists?(Path.join(mount_point, String.trim_leading(dest_path, "/"))) and
      read_download_stamp(mount_point, dest_path) == String.downcase(sha256)
  end

  @download_stamp_dir "etc/fusebox-downloads"

  @doc false
  def download_stamp_path(mount_point, dest_path) do
    name = dest_path |> String.trim_leading("/") |> String.replace("/", "__")
    Path.join([mount_point, @download_stamp_dir, name <> ".sha256"])
  end

  defp read_download_stamp(mount_point, dest_path) do
    case File.read(download_stamp_path(mount_point, dest_path)) do
      {:ok, content} -> String.trim(content)
      {:error, _} -> nil
    end
  end

  defp write_download_stamp(mount_point, dest_path, sha256) do
    path = download_stamp_path(mount_point, dest_path)

    with :ok <- File.mkdir_p(Path.dirname(path)) do
      File.write(path, String.downcase(sha256) <> "\n")
    end
  end

  # B-136 (AUTHORITATIVE since 2026-06-10): after the self-correct, FAIL the
  # assembly if any declared package is still missing — so a packageless image is
  # never produced or marked `present_on` a server (the reconciler retries / B-110
  # self-heal re-dispatches; the gap is visible on /drift, not silent). Shipped
  # shadow-first; flipped after ops_center + myapp deploys exercised the path
  # clean (myapp `pdftotext` present on host2, no false positives). Still
  # self-corrects first (above), so a recoverable gap heals; only a genuinely
  # unrecoverable missing set blocks.
  defp verify_packages(mount_point, apk_packages, downloads) do
    missing_apk = Enum.reject(apk_packages, &apk_installed?(mount_point, &1))

    missing_dl =
      downloads
      |> Enum.reject(&download_present?(mount_point, &1))
      |> Enum.map(fn {_u, _s, dest, _m} -> dest end)

    packages_verdict(missing_apk ++ missing_dl)
  end

  @doc false
  # Pure verdict (telemetry + log as a side effect): empty missing set → :ok;
  # otherwise fail the assembly with the named missing packages. Public for tests.
  def packages_verdict([]), do: :ok

  def packages_verdict(missing) when is_list(missing) do
    :telemetry.execute(
      [:fusebox, :image, :packages_missing],
      %{count: length(missing)},
      %{packages: missing}
    )

    Logger.error(
      "verify_packages (B-136): assembled image missing declared package(s) after " <>
        "self-correct: #{Enum.join(missing, ", ")} — failing assembly so it is not " <>
        "marked present_on this server"
    )

    {:error, {:packages_missing, missing}}
  end

  defp install_packages(mount_point, packages_file) do
    case File.read(packages_file) do
      {:ok, content} ->
        # Write packages list into the image for reference
        dest = Path.join(mount_point, "etc/fusebox-packages")
        File.write!(dest, content)

        # Copy host resolv.conf so chroot has DNS (required for apk fetch)
        host_resolv = "/etc/resolv.conf"
        chroot_resolv = Path.join(mount_point, "etc/resolv.conf")

        if File.exists?(host_resolv) do
          File.cp!(host_resolv, chroot_resolv)
        end

        lines =
          content
          |> String.split("\n", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.reject(&String.starts_with?(&1, "#"))

        with {:ok, apk_packages, downloads} <- parse_package_entries(lines),
             :ok <- install_apk_packages(mount_point, apk_packages),
             :ok <- link_php(mount_point),
             :ok <- install_downloads(mount_point, downloads) do
          :ok
        end

      {:error, reason} ->
        {:error, {:packages_read_failed, reason}}
    end
  end

  @doc """
  B-5157/B-5158: Alpine's `phpNN` packages install only `usr/bin/phpNN` and
  `usr/sbin/php-fpmNN` (php83 also ships `php`). The build agent installs the
  project's pinned PHP, and guests run `php artisan ...` and `php-fpm`, so
  link `usr/bin/php -> phpNN` and `usr/sbin/php-fpm -> php-fpmNN` for the
  installed version (the highest when several are) where nothing of that
  name exists. Relative links, resolved inside the guest; lstat only, and a
  symlinked `usr/bin` or `usr/sbin` is left alone so nothing outside the
  image is touched.
  """
  @spec link_php(String.t()) :: :ok | {:error, term()}
  def link_php(mount_point) do
    bin = Path.join(mount_point, "usr/bin")

    case installed_php(bin) do
      nil ->
        :ok

      nn ->
        with :ok <- link_if_absent(bin, "php", "php#{nn}") do
          link_if_absent(Path.join(mount_point, "usr/sbin"), "php-fpm", "php-fpm#{nn}")
        end
    end
  end

  # The highest NN with a regular usr/bin/phpNN, or nil.
  defp installed_php(bin) do
    with {:ok, %File.Stat{type: :directory}} <- File.lstat(bin),
         {:ok, names} <- File.ls(bin) do
      names
      |> Enum.flat_map(fn name ->
        case Regex.run(~r/\Aphp(\d\d)\z/, name) do
          [_, nn] -> [nn]
          _ -> []
        end
      end)
      |> Enum.filter(
        &match?({:ok, %File.Stat{type: :regular}}, File.lstat(Path.join(bin, "php#{&1}")))
      )
      |> Enum.max(fn -> nil end)
    else
      _ -> nil
    end
  end

  defp link_if_absent(dir, name, target) do
    with {:ok, %File.Stat{type: :directory}} <- File.lstat(dir),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(Path.join(dir, target)),
         {:error, :enoent} <- File.lstat(Path.join(dir, name)) do
      case File.ln_s(target, Path.join(dir, name)) do
        :ok ->
          Logger.info("Linked #{name} to #{target} (B-5158)")
          :ok

        {:error, reason} ->
          {:error, {:php_link_failed, name, reason}}
      end
    else
      _ -> :ok
    end
  end

  # Parses package file lines into {:ok, apk_packages, downloads}, or
  # {:error, {:invalid_package_entries, bad_lines}} when ANY line fails
  # validation. The file comes from the tenant's release tarball, so it is
  # untrusted: names are allowlisted and DOWNLOAD fields are checked before
  # anything reaches apk or the filesystem.
  #
  # APK lines: a package name (e.g. "imagemagick", "g++", "so:libz.so.1")
  # Download lines: DOWNLOAD <url> <sha256> <dest_path> [mode]
  #   url must be https, sha256 64 hex chars, dest_path absolute without "..",
  #   mode (default "0755") without setuid/setgid/sticky or world-write bits.
  @doc false
  def parse_package_entries(lines) do
    {apk, dl, bad} =
      Enum.reduce(lines, {[], [], []}, fn line, {apk_acc, dl_acc, bad_acc} ->
        if String.starts_with?(line, "DOWNLOAD ") do
          parts =
            line
            |> String.trim_leading("DOWNLOAD ")
            |> String.split(~r/\s+/, trim: true)

          case parts do
            [url, sha256, dest_path | mode_rest] when length(mode_rest) <= 1 ->
              mode = List.first(mode_rest) || "0755"
              entry = {url, sha256, dest_path, mode}

              if valid_download?(entry),
                do: {apk_acc, [entry | dl_acc], bad_acc},
                else: {apk_acc, dl_acc, [line | bad_acc]}

            _ ->
              {apk_acc, dl_acc, [line | bad_acc]}
          end
        else
          if valid_package_name?(line),
            do: {[line | apk_acc], dl_acc, bad_acc},
            else: {apk_acc, dl_acc, [line | bad_acc]}
        end
      end)

    case bad do
      [] -> {:ok, apk, dl}
      _ -> {:error, {:invalid_package_entries, Enum.reverse(bad)}}
    end
  end

  # Alpine package names: lowercase alnum start, then alnum and + . _ - ; the
  # `so:` / `cmd:` / `pc:` provider prefixes are allowed. Nothing a shell or apk
  # option parser could interpret.
  @package_name_re ~r/\A(?:(?:so|cmd|pc):)?[a-z0-9][a-z0-9+._-]*\z/

  @doc false
  def valid_package_name?(name) when is_binary(name),
    do: byte_size(name) <= 128 and Regex.match?(@package_name_re, name)

  def valid_package_name?(_), do: false

  @sha256_re ~r/\A[0-9a-fA-F]{64}\z/
  @dest_path_re ~r/\A(?:\/[A-Za-z0-9._+-]+)+\z/
  @mode_re ~r/\A0?[0-7]{3}\z/

  defp valid_download?({url, sha256, dest_path, mode}) do
    https_url?(url) and Regex.match?(@sha256_re, sha256) and safe_dest_path?(dest_path) and
      safe_mode?(mode)
  end

  defp https_url?(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" -> true
      _ -> false
    end
  end

  @doc false
  def safe_dest_path?(dest_path) when is_binary(dest_path) do
    Regex.match?(@dest_path_re, dest_path) and
      not Enum.any?(Path.split(dest_path), &(&1 in [".", ".."]))
  end

  def safe_dest_path?(_), do: false

  defp safe_mode?(mode) do
    Regex.match?(@mode_re, mode) and
      Bitwise.band(String.to_integer(mode, 8), 0o7002) == 0
  end

  # B-3421: dl-cdn.alpinelinux.org occasionally answers a transient
  # "temporary error (try again later)" during the nightly bake. One such
  # fetch used to fail `apk update`, fail the whole prebake, and leave the
  # build_agent base a day stale (plus a control_plane_unit_failed alert).
  # One initial attempt + three retries at 5s / 20s / 60s; the last failure
  # still returns the real error so a persistent outage is loud.
  @apk_retry_delays [5_000, 20_000, 60_000]

  defp install_apk_packages(_mount_point, []), do: :ok

  defp install_apk_packages(mount_point, packages),
    do: install_apk_packages(mount_point, packages, [])

  # `:cmd_fun` (System.cmd/3) and `:sleep_fun` (Process.sleep/1) are test seams.
  @doc false
  @spec install_apk_packages(String.t(), [String.t()], keyword()) :: :ok | {:error, term()}
  def install_apk_packages(mount_point, packages, opts) when is_list(packages) do
    case Enum.reject(packages, &valid_package_name?/1) do
      [] -> do_install_apk_packages(mount_point, packages, opts)
      bad -> {:error, {:invalid_package_names, bad}}
    end
  end

  defp do_install_apk_packages(mount_point, packages, opts) do
    cmd_fun = Keyword.get(opts, :cmd_fun, &System.cmd/3)
    sleep_fun = Keyword.get(opts, :sleep_fun, &Process.sleep/1)

    # Update apk index first so we can filter unavailable packages
    case apk_chroot_retry(
           cmd_fun,
           mount_point,
           ["apk", "update", "--no-cache"],
           "update",
           sleep_fun,
           opts
         ) do
      {_output, 0} ->
        # Filter to packages that actually exist in the apk index.
        # apk add fails if ANY package is missing, so we pre-check.
        {available, unknown} =
          Enum.split_with(packages, fn pkg ->
            case cmd_fun.("sudo", apk_sudo_argv(mount_point, ["apk", "info", pkg]),
                   stderr_to_stdout: true
                 ) do
              {_, 0} -> true
              _ -> false
            end
          end)

        if unknown != [] do
          Logger.warning(
            "Packages not found in Alpine index, skipping: #{Enum.join(unknown, ", ")}"
          )
        end

        case available do
          [] ->
            :ok

          _ ->
            pkg_list = Enum.join(available, " ")

            case apk_chroot_retry(
                   cmd_fun,
                   mount_point,
                   ["apk", "add", "--no-cache" | available],
                   "install",
                   sleep_fun,
                   opts
                 ) do
              {_output, 0} ->
                Logger.info("Packages installed via chroot",
                  count: length(available),
                  packages: pkg_list
                )

                :ok

              {output, code} ->
                {:error, {:apk_install_failed, code, output}}
            end
        end

      {output, code} ->
        {:error, {:apk_update_failed, code, output}}
    end
  end

  @doc false
  @spec apk_chroot_retry(
          (String.t(), [String.t()], keyword() -> {String.t(), non_neg_integer()}),
          String.t(),
          [String.t()],
          String.t(),
          (non_neg_integer() -> any()),
          keyword()
        ) :: {String.t(), non_neg_integer()}
  # `apk_argv` is executed directly inside the chroot (no shell).
  def apk_chroot_retry(cmd_fun, mount_point, apk_argv, label, sleep_fun, opts \\ [])
      when is_list(apk_argv) do
    delays = Keyword.get(opts, :retry_delays, @apk_retry_delays)

    run_apk_attempt(
      cmd_fun,
      mount_point,
      apk_argv,
      label,
      delays,
      sleep_fun,
      1,
      length(delays) + 1
    )
  end

  defp run_apk_attempt(cmd_fun, mount_point, apk_argv, _label, [], _sleep_fun, _attempt, _total) do
    # The last attempt: no more backoff, return the real exit code/output.
    cmd_fun.("sudo", apk_sudo_argv(mount_point, apk_argv), stderr_to_stdout: true)
  end

  defp run_apk_attempt(
         cmd_fun,
         mount_point,
         apk_argv,
         label,
         [delay | rest],
         sleep_fun,
         attempt,
         total
       ) do
    argv = apk_sudo_argv(mount_point, apk_argv)
    {output, code} = cmd_fun.("sudo", argv, stderr_to_stdout: true)

    if code == 0 do
      {output, code}
    else
      Logger.warning(
        "apk #{label} failed (attempt #{attempt}/#{total}, exit #{code}) — retrying in #{div(delay, 1000)}s",
        output: output |> to_string() |> String.slice(0, 500)
      )

      sleep_fun.(delay)
      run_apk_attempt(cmd_fun, mount_point, apk_argv, label, rest, sleep_fun, attempt + 1, total)
    end
  end

  defp install_downloads(_mount_point, []), do: :ok

  defp install_downloads(mount_point, downloads) do
    Enum.reduce_while(downloads, :ok, fn {url, expected_sha256, dest_path, mode}, _acc ->
      case download_and_install(mount_point, url, expected_sha256, dest_path, mode) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp download_and_install(mount_point, url, expected_sha256, dest_path, mode) do
    with {:ok, body} <- fetch_url(url) do
      install_download_body(mount_point, body, url, expected_sha256, dest_path, mode)
    else
      {:error, reason} -> {:error, {:download_failed, url, reason}}
    end
  end

  @doc false
  # Everything after the fetch: verify, unpack, write, chmod, stamp. Split from
  # the network call so the stamp — the thing that makes a bumped pin reinstall —
  # is tested on the real install path, not only on the reader.
  def install_download_body(mount_point, body, url, expected_sha256, dest_path, mode) do
    with {:ok, chroot_dest} <- contained_dest(mount_point, dest_path),
         :ok <- verify_sha256(body, expected_sha256),
         {:ok, binary} <- unpack_download(body, url, dest_path),
         :ok <- File.mkdir_p(Path.dirname(chroot_dest)),
         :ok <- File.write(chroot_dest, binary),
         :ok <- File.chmod(chroot_dest, String.to_integer(mode, 8)),
         :ok <- write_download_stamp(mount_point, dest_path, expected_sha256) do
      Logger.info("Downloaded and installed binary package",
        url: url,
        dest: dest_path,
        bytes: byte_size(binary)
      )

      :ok
    else
      {:error, reason} ->
        {:error, {:download_failed, url, reason}}
    end
  end

  # Resolve dest_path under the image mount, refusing anything that would land
  # outside it (".." segments, relative paths, or a symlinked parent directory
  # inside the image pointing elsewhere).
  defp contained_dest(mount_point, dest_path) do
    root = Path.expand(mount_point)
    candidate = Path.expand(Path.join(root, String.trim_leading(dest_path, "/")))

    cond do
      not safe_dest_path?(dest_path) ->
        {:error, {:unsafe_dest_path, dest_path}}

      not String.starts_with?(candidate, root <> "/") ->
        {:error, {:unsafe_dest_path, dest_path}}

      symlinked_parent?(root, Path.dirname(candidate)) ->
        {:error, {:unsafe_dest_path, dest_path}}

      true ->
        {:ok, candidate}
    end
  end

  defp symlinked_parent?(root, dir) do
    dir
    |> Path.relative_to(root)
    |> Path.split()
    |> Enum.reduce_while({root, false}, fn seg, {acc, _} ->
      next = Path.join(acc, seg)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :symlink}} -> {:halt, {next, true}}
        _ -> {:cont, {next, false}}
      end
    end)
    |> elem(1)
  end

  defp fetch_url(url) do
    # `decode_body: false`: the sha256 pins the bytes as published, and Req
    # would otherwise gunzip or untar a body whose final URL ends in `.gz` or
    # `.tar.gz` before the check sees it. Today GitHub's redirect target has no
    # extension, which is luck, not a guarantee.
    case Req.get(url, max_redirects: 5, receive_timeout: 60_000, decode_body: false) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: status}} -> {:error, {:http_status, status}}
      {:error, err} -> {:error, err}
    end
  end

  defp verify_sha256(body, expected) do
    actual = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

    if actual == String.downcase(expected) do
      :ok
    else
      {:error, {:sha256_mismatch, expected, actual}}
    end
  end

  @doc false
  # The bytes to install at `dest_path`, from the verified download body.
  #
  #   * `.tar.gz` / `.tgz` — the single archive member whose basename is
  #     `dest_path`'s basename (DuckDB 2.0 ships its CLI as a tarball holding
  #     `duckdb`). No match, or more than one, is an error naming the members:
  #     installing the wrong file is worse than failing the assembly.
  #   * `.gz` — gunzipped.
  #   * anything else — as downloaded.
  #
  # Before B-2210 a `.tar.gz` took the `.gz` branch and the whole tar archive was
  # written to `dest_path` as if it were the binary.
  def unpack_download(body, url, dest_path) do
    path = url |> URI.parse() |> Map.get(:path, "") |> to_string()

    cond do
      String.ends_with?(path, ".tar.gz") or String.ends_with?(path, ".tgz") ->
        tar_member(body, Path.basename(dest_path))

      String.ends_with?(path, ".gz") ->
        try do
          {:ok, :zlib.gunzip(body)}
        rescue
          e -> {:error, {:gunzip_failed, Exception.message(e)}}
        end

      true ->
        {:ok, body}
    end
  end

  defp tar_member(body, name) do
    case :erl_tar.extract({:binary, body}, [:compressed, :memory]) do
      {:ok, entries} ->
        members = Enum.map(entries, fn {member, _} -> to_string(member) end)

        case Enum.filter(entries, fn {member, _} -> Path.basename(to_string(member)) == name end) do
          [{_member, bytes}] -> {:ok, bytes}
          [] -> {:error, {:tar_member_missing, name, members}}
          _ -> {:error, {:tar_member_ambiguous, name, members}}
        end

      {:error, reason} ->
        {:error, {:tar_extract_failed, reason}}
    end
  end

  @doc false
  # The sudo argv for an apk call inside the assembly chroot: a typed `apk`
  # verb of the privileged helper (which validates every package name), or
  # the direct `chroot <mnt> apk …` argv in the fallback mode.
  def apk_sudo_argv(mount_point, ["apk" | rest]) do
    verb_args =
      case rest do
        ["add", "--no-cache" | pkgs] -> ["add" | pkgs]
        ["update", "--no-cache"] -> ["update"]
        other -> other
      end

    [argv] = Fusebox.Priv.sudo_argvs("apk", [mount_point | verb_args])
    argv
  end

  defp restore_root_ownership(mount_point) do
    {_, 0} = Fusebox.Priv.cmd("chown-tree", ["root", mount_point])
    :ok
  end

  defp cleanup_mount_point(mount_point) do
    File.rm_rf(mount_point)
    :ok
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      _ -> 0
    end
  end

  # B-649: staging files orphaned by a crash, an OOM kill, or a fusebox restart
  # mid-assembly. The try/rescue above stops the common case at the source, but
  # nothing inside this process runs when the BEAM is killed outright — and on
  # 2026-08-10 host5 still held 11 orphans dating back to 2026-06-25, invisible
  # to every other sweep because `<slug>_<hash>.ext4.staging.<n>` does not end in
  # `.ext4` and so does not match B-455's derived-image GC.
  #
  # Scoped to siblings of THIS output image and guarded by age: a concurrent
  # assembly of the same hash is impossible (LockManager serialises on
  # `{:image, output_image}`), but a generous floor means an in-flight staging
  # from another process could never be swept even if that changed.
  @staging_min_age_s 6 * 60 * 60

  defp sweep_stale_staging(output_image) do
    dir = Path.dirname(output_image)
    prefix = Path.basename(output_image) <> ".staging."
    now = System.os_time(:second)

    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&String.starts_with?(&1, prefix))
        |> Enum.each(fn name ->
          path = Path.join(dir, name)

          case File.stat(path, time: :posix) do
            {:ok, %{mtime: mtime}} when is_integer(mtime) ->
              if now - mtime > @staging_min_age_s do
                Logger.warning("Sweeping orphaned staging file (B-649)",
                  path: path,
                  age_h: Float.round((now - mtime) / 3600, 1)
                )

                _ = File.rm_rf(path)
              end

            _ ->
              :ok
          end
        end)

      _ ->
        :ok
    end

    :ok
  rescue
    _ -> :ok
  end
end
