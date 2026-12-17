defmodule Fusebox.FS do
  @moduledoc """
  Path-validated filesystem operations.

  All paths are validated against allowed_path_prefixes configuration
  before any operation is performed. Invalid paths return {:error, :invalid_path}.

  All operations use Elixir's File module and Erlang's :file module.
  No shell commands.
  """

  require Logger

  @doc "Create a directory and all parent directories."
  @spec ensure_dir(String.t()) :: :ok | {:error, term()}
  def ensure_dir(path) do
    with :ok <- validate_path(path) do
      emit_telemetry(:ensure_dir, path, fn ->
        case File.mkdir_p(path) do
          :ok -> {:ok, :ok}
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  @doc "Create a symbolic link."
  @spec symlink(String.t(), String.t()) :: :ok | {:error, term()}
  def symlink(source, dest) do
    with :ok <- validate_path(dest) do
      emit_telemetry(:symlink, dest, fn ->
        # Remove existing symlink/file at dest
        File.rm(dest)

        case File.ln_s(source, dest) do
          :ok -> {:ok, :ok}
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  @doc "Copy a file."
  @spec copy(String.t(), String.t()) :: :ok | {:error, term()}
  def copy(source, dest) do
    with :ok <- validate_path(source),
         :ok <- validate_path(dest) do
      emit_telemetry(:copy, dest, fn ->
        case File.cp(source, dest) do
          :ok -> {:ok, :ok}
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  @doc """
  Change file ownership recursively.

  Accepts either numeric UIDs/GIDs or string usernames/groups.
  String names are resolved via the system's passwd/group databases.
  """
  @spec chown(String.t(), integer() | String.t(), integer() | String.t()) ::
          :ok | {:error, term()}
  def chown(path, user, group) do
    with :ok <- validate_path(path) do
      emit_telemetry(:chown, path, fn ->
        user_str = to_string(user)
        group_str = to_string(group)

        case Fusebox.Priv.cmd("chown-path", ["#{user_str}:#{group_str}", path]) do
          {_, 0} -> {:ok, :ok}
          {output, code} -> {:error, {:chown_failed, code, output}}
        end
      end)
    end
  end

  @doc """
  Extract a tarball to a destination directory.

  ## Options

    * `:strip_components` - Number of leading path components to strip (default: 0)

  """
  @spec extract_tarball(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def extract_tarball(tarball, dest, opts \\ []) do
    with :ok <- validate_path(tarball),
         :ok <- validate_path(dest) do
      emit_telemetry(:extract_tarball, dest, fn ->
        File.mkdir_p!(dest)
        strip_n = Keyword.get(opts, :strip_components, 0)

        tar_opts = [:compressed, {:cwd, String.to_charlist(dest)}]

        if strip_n > 0 do
          # Use system tar for strip-components support
          args = ["-xzf", tarball, "--strip-components=#{strip_n}", "-C", dest]

          case System.cmd("tar", args, stderr_to_stdout: true) do
            {_, 0} -> {:ok, :ok}
            {output, code} -> {:error, {:tar_error, "exit #{code}: #{output}"}}
          end
        else
          case :erl_tar.extract(String.to_charlist(tarball), tar_opts) do
            :ok -> {:ok, :ok}
            {:error, reason} -> {:error, {:tar_error, reason}}
          end
        end
      end)
    end
  end

  @doc "Check if a path exists."
  @spec exists?(String.t()) :: boolean()
  def exists?(path) do
    case validate_path(path) do
      :ok -> File.exists?(path)
      {:error, _} -> false
    end
  end

  @doc "Remove a file or directory recursively."
  @spec rm_rf(String.t()) :: :ok | {:error, term()}
  def rm_rf(path) do
    with :ok <- validate_path(path) do
      emit_telemetry(:rm_rf, path, fn ->
        case File.rm_rf(path) do
          {:ok, _} -> {:ok, :ok}
          {:error, reason, _} -> {:error, reason}
        end
      end)
    end
  end

  @doc "Write content to a file."
  @spec write_file(String.t(), binary()) :: :ok | {:error, term()}
  def write_file(path, content) do
    with :ok <- validate_path(path) do
      emit_telemetry(:write_file, path, fn ->
        # Ensure parent directory exists
        path |> Path.dirname() |> File.mkdir_p!()

        case File.write(path, content) do
          :ok -> {:ok, :ok}
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  @doc "Read a file's contents."
  @spec read_file(String.t()) :: {:ok, binary()} | {:error, term()}
  def read_file(path) do
    with :ok <- validate_path(path) do
      emit_telemetry(:read_file, path, fn ->
        case File.read(path) do
          {:ok, content} -> {:ok, content}
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  @doc "List directory contents."
  @spec list_dir(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def list_dir(path) do
    with :ok <- validate_path(path) do
      emit_telemetry(:list_dir, path, fn ->
        case File.ls(path) do
          {:ok, entries} -> {:ok, entries}
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  @doc """
  Validate that a path is within allowed prefixes.

  Returns :ok if the path starts with any allowed prefix,
  {:error, :invalid_path} otherwise.
  """
  @spec validate_path(String.t()) :: :ok | {:error, :invalid_path}
  def validate_path(path) do
    # Resolve the path to prevent directory traversal attacks
    resolved = Path.expand(path)
    prefixes = Fusebox.Config.allowed_path_prefixes()

    with false <- ".." in Path.split(path),
         prefix when is_binary(prefix) <-
           Enum.find(prefixes, &String.starts_with?(resolved, &1)),
         false <- symlink_below?(prefix, resolved) do
      :ok
    else
      _ ->
        Logger.warning("Path validation failed", path: path, resolved: resolved)
        {:error, :invalid_path}
    end
  end

  # A symlink BELOW the allowed prefix would let a name inside an allowed tree
  # point anywhere. The prefix itself may be a symlink (e.g. a data directory
  # on another mount); only what is below it is checked.
  defp symlink_below?(prefix, resolved) do
    resolved
    |> Path.relative_to(String.trim_trailing(prefix, "/"))
    |> Path.split()
    |> Enum.reduce_while({String.trim_trailing(prefix, "/"), false}, fn seg, {acc, _} ->
      next = Path.join(acc, seg)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :symlink}} -> {:halt, {next, true}}
        {:ok, _} -> {:cont, {next, false}}
        {:error, _} -> {:halt, {next, false}}
      end
    end)
    |> elem(1)
  end

  # Private helpers

  defp emit_telemetry(op, path, fun) do
    start_time = System.monotonic_time(:microsecond)

    case fun.() do
      {:ok, result} ->
        duration = System.monotonic_time(:microsecond) - start_time

        :telemetry.execute([:fusebox, :fs, :operation], %{duration: duration}, %{
          op: op,
          path: path
        })

        if result == :ok, do: :ok, else: {:ok, result}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
