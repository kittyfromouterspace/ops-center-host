defmodule Fusebox.Env do
  @moduledoc """
  Environment file management for Firecracker VMs.

  Handles writing env files to the host filesystem and pushing
  env files to running VMs via SSH.
  """

  require Logger

  @doc """
  Write an env file for a project.

  Creates /etc/firecracker/{slug}.env with mode 0600. B-409: an explicit
  `:path` (e.g. the per-placement `/etc/firecracker/<slug>-<name>.env` the
  OpsCenter actuator hands Fusebox via `:env_file`) overrides the default so two
  co-located placements write distinct env files; absent → the legacy per-slug
  path (byte-identical).
  """
  @spec write(String.t(), String.t(), keyword()) :: {:ok, %{path: String.t()}} | {:error, term()}
  def write(slug, content, opts \\ []) when is_binary(slug) and is_binary(content) do
    env_dir = Fusebox.Config.env_dir()
    path = Keyword.get(opts, :path) || Path.join(env_dir, "#{slug}.env")

    with :ok <- Fusebox.FS.validate_path(path) do
      File.mkdir_p!(env_dir)

      # 0600 from the first byte; a symlink at `path` is replaced, not followed.
      case Fusebox.SecureFile.write(path, content) do
        :ok ->
          Logger.info("Env file written", slug: slug, path: path)
          {:ok, %{path: path}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Push an env file to a running VM via SSH.

  Reads the env file from the host and transfers it to the VM.

  ## Options

    * `:remote_path` - Path inside the VM to write the env file (default: "/etc/app.env")
    * `:post_push` - Shell command to run inside the VM after pushing the env file.
      Useful for (re)starting an application that reads the env file. (default: nil)

  """
  @spec push_to_vm(String.t(), String.t()) :: :ok | {:error, term()}
  @spec push_to_vm(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def push_to_vm(vm_name, env_file_path, opts \\ []) do
    remote_path = Keyword.get(opts, :remote_path, "/etc/app.env")

    with {:ok, content} <- File.read(env_file_path) do
      # B-1456 (SEC-04): transport the env-file bytes VERBATIM. The heredoc
      # delimiter is quoted ('FUSEBOX_ENV'), so the remote shell performs no
      # expansion — the old extra apostrophe-escaping here corrupted any
      # value containing an apostrophe, making first boot and env refresh
      # disagree on what a value means. One codec (ops_center EnvBuilder)
      # encodes; this path moves bytes.
      command = "cat > #{remote_path} << 'FUSEBOX_ENV'\n#{content}\nFUSEBOX_ENV"

      expected_release_node =
        Keyword.get(opts, :expected_release_node) || release_node_from_content(content)

      case Fusebox.SSH.exec(vm_name, command, timeout: 10_000) do
        {:ok, %{exit_code: 0}} ->
          with :ok <- verify_release_node(vm_name, remote_path, expected_release_node) do
            Logger.info("Env pushed to VM", vm: vm_name, path: env_file_path, remote: remote_path)
            run_post_push(vm_name, opts)
          end

        {:ok, %{exit_code: code, stderr: stderr}} ->
          {:error, {:env_push_failed, "exit #{code}: #{stderr}"}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Push a one-shot boot token into a running VM at `/run/ops/boot-token`.

  Used by the new secrets-at-boot bootstrap (ops_center_runtime). The token
  is a short opaque string the in-VM bootstrap presents to OpsCenter
  to fetch the encrypted env bundle. Written to a tmpfs path with
  mode 0600 so it disappears on reboot — re-fetch is a fresh issue,
  not reuse.

  This is independent of `push_to_vm/3`: the env file (legacy) and
  the boot token (new) are pushed side-by-side during the cutover.
  Once a project's ops_center_runtime bootstrap takes over secret loading,
  the env push becomes redundant and can be dropped per project.
  """
  @spec push_boot_token(String.t(), String.t()) :: :ok | {:error, term()}
  def push_boot_token(vm_name, token) when is_binary(vm_name) and is_binary(token) do
    # Tokens are url-safe base64; no shell-meta concerns, but quote
    # defensively. mkdir -p is safe on tmpfs (created already by init).
    command =
      "mkdir -p /run/ops && " <>
        "umask 077 && " <>
        "printf %s '#{token}' > /run/ops/boot-token && " <>
        "chmod 0600 /run/ops/boot-token"

    case Fusebox.SSH.exec(vm_name, command, timeout: 10_000) do
      {:ok, %{exit_code: 0}} ->
        Logger.info("Boot token pushed to VM",
          vm: vm_name,
          path: "/run/ops/boot-token",
          token_len: byte_size(token)
        )

        :ok

      {:ok, %{exit_code: code, stderr: stderr}} ->
        {:error, {:boot_token_push_failed, "exit #{code}: #{stderr}"}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Push the OpsCenter callback URL into a running VM at
  `/run/ops/endpoint`.

  The in-VM ops_center_runtime bootstrap reads this file (or the
  `OPS_CENTER_URL` env var if it was set externally) to discover
  where to POST the boot token. The presence of this file is the
  implicit "bootstrap is active" switch — if it's not there,
  `OpsCenter.Runtime.Secrets.bootstrap!/0` is a no-op and the VM falls
  back to the legacy env-file path.

  Pushed alongside `push_boot_token/2`. tmpfs, mode 0644 (the URL
  is not secret).
  """
  @spec push_endpoint(String.t(), String.t()) :: :ok | {:error, term()}
  def push_endpoint(vm_name, url) when is_binary(vm_name) and is_binary(url) do
    # URL is operator-supplied via OpsCenter config; defensively
    # reject anything that smells like a shell injection rather than
    # quoting heroically. Schemes + hosts + ports are all we expect.
    unless valid_url?(url) do
      {:error, {:invalid_endpoint_url, url}}
    else
      command =
        "mkdir -p /run/ops && " <>
          "printf %s '#{url}' > /run/ops/endpoint && " <>
          "chmod 0644 /run/ops/endpoint"

      case Fusebox.SSH.exec(vm_name, command, timeout: 10_000) do
        {:ok, %{exit_code: 0}} ->
          Logger.info("OpsCenter endpoint pushed to VM",
            vm: vm_name,
            path: "/run/ops/endpoint",
            url: url
          )

          :ok

        {:ok, %{exit_code: code, stderr: stderr}} ->
          {:error, {:endpoint_push_failed, "exit #{code}: #{stderr}"}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp valid_url?(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        # No quotes, no backticks, no $; nothing that breaks the
        # `printf %s '...'` envelope.
        not String.contains?(url, ["'", "`", "$", "\n"])

      _ ->
        false
    end
  end

  defp run_post_push(vm_name, opts) do
    case Keyword.get(opts, :post_push) do
      nil ->
        :ok

      command when is_binary(command) ->
        case Fusebox.SSH.exec(vm_name, command, timeout: 30_000) do
          {:ok, %{exit_code: 0, stdout: stdout}} ->
            Logger.info("Post-push command executed",
              vm: vm_name,
              result: String.trim(stdout)
            )

            :ok

          {:ok, %{exit_code: code, stderr: stderr}} ->
            Logger.warning("Post-push command failed",
              vm: vm_name,
              exit_code: code,
              stderr: stderr
            )

            {:error, {:post_push_failed, "exit #{code}: #{stderr}"}}

          {:error, reason} ->
            Logger.warning("Failed to execute post-push command",
              vm: vm_name,
              reason: inspect(reason)
            )

            {:error, reason}
        end
    end
  end

  defp release_node_from_content(content) do
    content
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      case String.split(line, "=", parts: 2) do
        ["RELEASE_NODE", value] -> normalize_env_value(value)
        _ -> nil
      end
    end)
  end

  defp verify_release_node(_vm_name, _remote_path, nil), do: :ok

  defp verify_release_node(vm_name, remote_path, expected) do
    command = "grep -E '^RELEASE_NODE=' #{remote_path} 2>/dev/null | tail -n1 | cut -d= -f2-"

    case Fusebox.SSH.exec(vm_name, command, timeout: 10_000) do
      {:ok, %{exit_code: 0, stdout: stdout}} ->
        actual = normalize_env_value(stdout)

        if actual == expected do
          :ok
        else
          Logger.warning("Env identity mismatch after push",
            vm: vm_name,
            expected_release_node: expected,
            actual_release_node: actual
          )

          {:error, {:env_identity_mismatch, %{expected: expected, actual: actual}}}
        end

      {:ok, %{exit_code: code, stderr: stderr}} ->
        {:error, {:env_identity_check_failed, "exit #{code}: #{stderr}"}}

      {:error, reason} ->
        {:error, {:env_identity_check_failed, reason}}
    end
  end

  defp normalize_env_value(value), do: decode_value(value)

  @doc """
  The value for `key` in an env file's `contents`, decoded, or `nil`.

  `nil` for a missing key AND for a key whose decoded value is empty — callers
  (`HeartbeatPump.config_hash_from_env_file/1`) read `nil` as "leave the
  previously observed value alone", so a blank line must never be reported as
  an observation of "".
  """
  @spec value_from(String.t(), String.t()) :: String.t() | nil
  def value_from(contents, key) when is_binary(contents) and is_binary(key) do
    contents
    |> String.split("\n", trim: true)
    |> Enum.find_value(fn line ->
      case String.split(line, "=", parts: 2) do
        [^key, value] ->
          case decode_value(value) do
            "" -> nil
            decoded -> decoded
          end

        _ ->
          nil
      end
    end)
  end

  @doc """
  Decode one env-file VALUE the way the guest's shell does when it runs
  `set -a; . /etc/firecracker/<slug>.env`.

  B-1484: this is the READ half of the env-file codec whose WRITE half is
  ops_center's `EnvBuilder.shell_quote/1`. That codec changed under us on
  2026-09-10 (B-1456) from "double-quote only values with metacharacters" to
  "single-quote every value, always, escaping `'` as `'\\''`". Fusebox's three
  readers each stripped `"` and nothing else, so from the moment the first
  post-B-1456 env file landed the pump reported `PLACEMENT_NAME` as `'ingest'`
  — quotes included. `ReplicaState` is keyed on that string, so every composed
  placement forked into a ghost row, the real row's `observed_version` froze,
  and `heartbeat_health_gate/4` rolled back each new VM for 5.5h.

  So: decode, don't strip. One scanner, shell semantics, both quote styles —
  a single-quoted run is byte-literal, a double-quoted run and bare text honour
  backslash escapes, and an unterminated quote yields what was read rather than
  raising. Whatever the writer picks, the reader agrees.
  """
  @spec decode_value(term()) :: String.t()
  def decode_value(value) do
    value
    |> to_string()
    |> String.trim()
    |> scan(:bare, "")
  end

  defp scan(<<>>, _mode, acc), do: acc

  defp scan(<<?\\, c, rest::binary>>, :bare, acc), do: scan(rest, :bare, acc <> <<c>>)
  defp scan(<<?\', rest::binary>>, :bare, acc), do: scan(rest, :single, acc)
  defp scan(<<?", rest::binary>>, :bare, acc), do: scan(rest, :double, acc)
  defp scan(<<c, rest::binary>>, :bare, acc), do: scan(rest, :bare, acc <> <<c>>)

  # Single quotes preserve every byte; only a closing quote ends the run.
  defp scan(<<?\', rest::binary>>, :single, acc), do: scan(rest, :bare, acc)
  defp scan(<<c, rest::binary>>, :single, acc), do: scan(rest, :single, acc <> <<c>>)

  defp scan(<<?\\, c, rest::binary>>, :double, acc), do: scan(rest, :double, acc <> <<c>>)
  defp scan(<<?", rest::binary>>, :double, acc), do: scan(rest, :bare, acc)
  defp scan(<<c, rest::binary>>, :double, acc), do: scan(rest, :double, acc <> <<c>>)
end
