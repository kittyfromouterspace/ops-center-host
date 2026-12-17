defmodule Fusebox.SecureFile do
  @moduledoc """
  Write files that hold secrets without ever exposing them at umask
  permissions.

  The content goes to a fresh temp file in the same directory, created
  exclusively and chmod-ed to the target mode before any byte is written,
  then renamed over the destination. The rename is atomic and replaces a
  symlink at the destination rather than following it.
  """

  @default_mode 0o600

  @spec write(Path.t(), iodata(), non_neg_integer()) :: :ok | {:error, term()}
  def write(path, content, mode \\ @default_mode) do
    tmp =
      Path.join(
        Path.dirname(path),
        ".#{Path.basename(path)}.tmp-#{System.unique_integer([:positive])}-" <>
          Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)
      )

    with {:ok, fd} <- :file.open(tmp, [:write, :exclusive, :binary, :raw]),
         :ok <- chmod_then_write(tmp, fd, content, mode),
         :ok <- :file.rename(tmp, path) do
      :ok
    else
      {:error, _} = err ->
        _ = File.rm(tmp)
        err
    end
  end

  @spec write!(Path.t(), iodata(), non_neg_integer()) :: :ok
  def write!(path, content, mode \\ @default_mode) do
    case write(path, content, mode) do
      :ok ->
        :ok

      {:error, reason} ->
        raise File.Error, reason: reason, action: "write secure file", path: path
    end
  end

  defp chmod_then_write(tmp, fd, content, mode) do
    result =
      with :ok <- File.chmod(tmp, mode) do
        :file.write(fd, content)
      end

    close = :file.close(fd)
    if result == :ok, do: close, else: result
  end
end
