defmodule Fusebox.OpsCenterUrls do
  @moduledoc """
  B-40: where a host posts to OpsCenter's `/api/internal/*`, internal first.

  The configured URL (`OPS_CENTER_URL`, `OPS_CENTER_HEARTBEAT_URL`) is the
  public edge. A host that posts there leaves over the internet and comes
  back to the edge with its public address as the source, so the edge can't
  serve `/api/internal` to internal sources only. The heartbeat pump already
  avoids that (B-142, B-1314): this host's ops_center VMs first, then the
  VMs its clustered fusebox peers see, reached over the mesh. This module
  gives every other caller the same order, with the configured URLs last.
  """

  require Logger

  @doc """
  Candidate URLs for `path`: the internal ones, then each configured base
  with `path`. Blanks and duplicates are dropped.
  """
  @spec candidates(String.t(), [String.t() | nil]) :: [String.t()]
  def candidates(path, bases) when is_binary(path) and is_list(bases) do
    configured =
      bases
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
      |> Enum.map(&(String.trim_trailing(&1, "/") <> path))

    (internal(path) ++ configured)
    |> Enum.reject(&(not is_binary(&1) or &1 == ""))
    |> Enum.uniq()
  end

  @doc """
  The internal URLs for `path`: `HeartbeatPump.any_ops_center_urls/1` (this
  host's ops_center VMs, else its peers'). `:fusebox, :internal_ops_center_urls`
  (a one-argument function) replaces the lookup. A lookup that fails gives `[]`.
  """
  @spec internal(String.t()) :: [String.t()]
  def internal(path) do
    lookup =
      Application.get_env(
        :fusebox,
        :internal_ops_center_urls,
        &Fusebox.HeartbeatPump.any_ops_center_urls/1
      )

    case lookup.(path) do
      urls when is_list(urls) -> urls
      _ -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  Calls `fun` with each URL in order until one returns `:ok`. Returns `:ok`,
  the last error when every URL fails, or `{:error, :missing_url}` for none.
  """
  @spec post_first([String.t()], (String.t() -> :ok | {:error, term()})) :: :ok | {:error, term()}
  def post_first([], _fun), do: {:error, :missing_url}

  def post_first(urls, fun) do
    Enum.reduce_while(urls, nil, fn url, _ ->
      case fun.(url) do
        :ok -> {:halt, :ok}
        error -> {:cont, error}
      end
    end)
  end
end
