defmodule Fusebox.Mount do
  @moduledoc """
  Native mount/umount operations for image injection.

  Uses sudo for mount/umount since Fusebox runs as a non-root user.
  The fusebox sudoers policy whitelists these specific operations.

  TODO: Replace with Erlang Port calling a minimal C helper for mount(2)/umount(2).
  """

  require Logger

  @doc """
  Mount a filesystem image at a mount point.

  ## Options

    * `:type` - Filesystem type (default: "ext4")
    * `:options` - Mount options (default: "loop")

  """
  @spec mount(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def mount(image_path, mount_point, opts \\ []) do
    # The privileged helper owns the mount options (always ext4, loop for an
    # image file, nosuid/nodev by mount point kind); only read-only is chosen
    # here.
    ro = opts |> Keyword.get(:options, "loop") |> String.split(",") |> Enum.member?("ro")

    File.mkdir_p!(mount_point)

    case Fusebox.Priv.cmd("mount", [image_path, mount_point] ++ if(ro, do: ["ro"], else: [])) do
      {_output, 0} ->
        Logger.debug("Mounted image", image: image_path, mount_point: mount_point)
        :ok

      {output, exit_code} ->
        Logger.error("Mount failed",
          image: image_path,
          mount_point: mount_point,
          exit_code: exit_code,
          output: output
        )

        {:error, {:mount_failed, exit_code, output}}
    end
  end

  @doc "Unmount a filesystem."
  @spec umount(String.t()) :: :ok | {:error, term()}
  def umount(mount_point) do
    case Fusebox.Priv.cmd("umount", [mount_point]) do
      {_output, 0} ->
        Logger.debug("Unmounted", mount_point: mount_point)
        :ok

      {output, exit_code} ->
        # Try lazy unmount as fallback
        case Fusebox.Priv.cmd("umount-lazy", [mount_point]) do
          {_, 0} ->
            Logger.warning("Used lazy unmount", mount_point: mount_point)
            :ok

          {output2, _} ->
            Logger.error("Unmount failed",
              mount_point: mount_point,
              exit_code: exit_code,
              output: "#{output} / lazy: #{output2}"
            )

            {:error, {:umount_failed, exit_code, output}}
        end
    end
  end
end
