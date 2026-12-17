defmodule Fusebox.Validate do
  @moduledoc """
  Input validation at the RPC boundary.

  Everything that reaches Fusebox over distribution or HTTP ends up in file
  paths, rendered proxy configuration (HAProxy/Traefik) or command arguments
  on a root-equivalent daemon. Callers validate names with these functions
  before using them; each returns `{:ok, value}` or
  `{:error, {:invalid, kind, value}}`.

  The rules are deliberately narrow (lowercase, no whitespace, no path
  separators where none belong, no wildcards): widening one is a conscious
  decision, not an accident of a template.
  """

  @vm_name ~r/\A[a-z0-9][a-z0-9_.-]{0,127}\z/
  @slug ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/
  @label ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  @http_path ~r/\A\/[A-Za-z0-9._~\/?=&%:+-]{0,255}\z/
  @sha256 ~r/\A[0-9a-f]{64}\z/
  @hash12 ~r/\A[0-9a-f]{12}\z/
  @artifact_hash ~r/\A[0-9a-f]{6,64}\z/
  @hwm ~r/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,63}\z/
  @ssh_user ~r/\A[a-z_][a-z0-9_-]{0,31}\z/
  @abs_path ~r/\A(?:\/[A-Za-z0-9._+-]+)+\z/
  @zfs_dataset ~r/\A[A-Za-z0-9][A-Za-z0-9_.:\/@-]{0,254}\z/

  @type kind ::
          :vm_name
          | :slug
          | :domain
          | :route_domain
          | :http_path
          | :sha256
          | :hash12
          | :artifact_hash
          | :hwm
          | :ssh_target
          | :abs_path
          | :zfs_dataset
          | :port
  @type result(t) :: {:ok, t} | {:error, {:invalid, kind(), term()}}

  @spec vm_name(term()) :: result(String.t())
  def vm_name(v), do: match(:vm_name, @vm_name, v, &(not String.contains?(&1, "..")))

  @spec slug(term()) :: result(String.t())
  def slug(v), do: match(:slug, @slug, v)

  @spec domain(term()) :: result(String.t())
  def domain(v) when is_binary(v) do
    labels = String.split(v, ".")

    if byte_size(v) <= 253 and length(labels) >= 2 and
         Enum.all?(labels, &Regex.match?(@label, &1)),
       do: {:ok, v},
       else: invalid(:domain, v)
  end

  def domain(v), do: invalid(:domain, v)

  @doc "A routing domain: a hostname, or `*.` followed by one (suffix match)."
  @spec route_domain(term()) :: result(String.t())
  def route_domain("*." <> base = v) do
    case domain(base) do
      {:ok, _} -> {:ok, v}
      _ -> invalid(:route_domain, v)
    end
  end

  def route_domain(v) do
    case domain(v) do
      {:ok, _} -> {:ok, v}
      _ -> invalid(:route_domain, v)
    end
  end

  @spec artifact_hash(term()) :: result(String.t())
  def artifact_hash(v), do: match(:artifact_hash, @artifact_hash, v)

  @doc "A replication high-water mark (a snapshot-name suffix)."
  @spec hwm(term()) :: result(String.t())
  def hwm(v), do: match(:hwm, @hwm, v)

  @doc "`user@host`, host being an IPv4 literal or a hostname."
  @spec ssh_target(term()) :: result(String.t())
  def ssh_target(v) when is_binary(v) do
    with [user, host] <- String.split(v, "@"),
         true <- Regex.match?(@ssh_user, user),
         true <- ipv4?(host) or match?({:ok, _}, domain(host)) do
      {:ok, v}
    else
      _ -> invalid(:ssh_target, v)
    end
  end

  def ssh_target(v), do: invalid(:ssh_target, v)

  @doc "An absolute path of plain segments (no `.`/`..`, no shell metacharacters)."
  @spec abs_path(term()) :: result(String.t())
  def abs_path(v),
    do:
      match(
        :abs_path,
        @abs_path,
        v,
        &(not Enum.any?(Path.split(&1), fn s -> s in [".", ".."] end))
      )

  defp ipv4?(host) do
    match?({:ok, {_, _, _, _}}, :inet.parse_strict_address(String.to_charlist(host)))
  end

  @spec http_path(term()) :: result(String.t())
  def http_path(v), do: match(:http_path, @http_path, v)

  @spec sha256(term()) :: result(String.t())
  def sha256(v), do: match(:sha256, @sha256, v)

  @spec hash12(term()) :: result(String.t())
  def hash12(v), do: match(:hash12, @hash12, v)

  @spec zfs_dataset(term()) :: result(String.t())
  def zfs_dataset(v) do
    match(:zfs_dataset, @zfs_dataset, v, fn d ->
      not Enum.any?(String.split(d, ["/", "@"]), &(&1 in ["", ".", ".."]))
    end)
  end

  @spec port(term()) :: result(pos_integer())
  def port(v) when is_integer(v) and v in 1..65_535, do: {:ok, v}
  def port(v), do: invalid(:port, v)

  @doc "Validate several `{kind, value}` pairs; `:ok` or the first error."
  @spec all([{kind(), term()}]) :: :ok | {:error, {:invalid, kind(), term()}}
  def all(pairs) do
    Enum.reduce_while(pairs, :ok, fn {kind, value}, :ok ->
      case apply(__MODULE__, kind, [value]) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  @doc "Like `all/1` but raises `ArgumentError` (for code paths that already raise)."
  @spec all!([{kind(), term()}]) :: :ok
  def all!(pairs) do
    case all(pairs) do
      :ok ->
        :ok

      {:error, {:invalid, kind, value}} ->
        raise ArgumentError, "invalid #{kind}: #{inspect(value)}"
    end
  end

  defp match(kind, re, v, extra \\ fn _ -> true end)

  defp match(kind, re, v, extra) when is_binary(v) do
    if Regex.match?(re, v) and extra.(v), do: {:ok, v}, else: invalid(kind, v)
  end

  defp match(kind, _re, v, _extra), do: invalid(kind, v)

  defp invalid(kind, v), do: {:error, {:invalid, kind, v}}
end
