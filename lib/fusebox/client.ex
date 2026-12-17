defmodule Fusebox.Client do
  @moduledoc """
  Client for calling Fusebox nodes from OpsCenter or Build Agent.

  Resolves server names to node names and wraps :rpc.call with error handling.
  """

  @type server :: atom() | String.t()

  @doc """
  Call a function on the Fusebox node for a given server.

  Resolves the server name to a node name, makes the RPC call,
  and wraps :badrpc errors into {:error, ...} tuples.
  """
  @spec call(server(), module(), atom(), list(), timeout()) :: term()
  def call(server, module, function, args, timeout \\ 30_000) do
    node = resolve_node(server)

    case :rpc.call(node, module, function, args, timeout) do
      {:badrpc, reason} -> {:error, {:rpc_failed, node, reason}}
      result -> result
    end
  end

  @doc """
  Connect to a Fusebox node, optionally with a different cookie for cross-cluster access.

  ## Options

    * `:cookie` - Set the target node's cookie before connecting (for cross-cluster)

  """
  @spec connect(server(), keyword()) :: :ok | {:error, term()}
  def connect(server, opts \\ []) do
    node = resolve_node(server)
    if cookie = opts[:cookie], do: Node.set_cookie(node, cookie)

    case Node.connect(node) do
      true -> :ok
      false -> {:error, {:connect_failed, node}}
      :ignored -> {:error, :distribution_not_started}
    end
  end

  @doc """
  Resolve a server identifier to a Fusebox node name.

  Accepts:
  - Atom node names (returned as-is)
  - `:local` (the current node)
  - Host names listed in `config :fusebox, :node_map` (`FUSEBOX_NODE_MAP`,
    comma-separated `name=fusebox@addr` pairs)
  - `<prefix><n>` host names when `config :fusebox, :host_node_pattern` is
    set (`prefix: "host", template: "fusebox@10.0.{n}.1"`)
  - Any other string, taken as a node name
  """
  @spec resolve_node(server()) :: atom()
  def resolve_node(:local), do: node()
  def resolve_node(node) when is_atom(node), do: node

  def resolve_node(name) when is_binary(name) do
    case Map.get(Application.get_env(:fusebox, :node_map, %{}), name) do
      nil -> derive_node(name, Application.get_env(:fusebox, :host_node_pattern))
      node -> node
    end
  end

  @doc "Parse `name=node,name=node` into a map (nil/empty → %{})."
  @spec parse_node_map(String.t() | nil) :: %{String.t() => atom()}
  def parse_node_map(nil), do: %{}

  def parse_node_map(raw) when is_binary(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.flat_map(fn pair ->
      case String.split(pair, "=", parts: 2) do
        [name, node] -> [{String.trim(name), String.to_atom(String.trim(node))}]
        _ -> []
      end
    end)
    |> Map.new()
  end

  defp derive_node(name, pattern) when is_list(pattern) do
    prefix = Keyword.get(pattern, :prefix)
    template = Keyword.get(pattern, :template)

    with true <- is_binary(prefix) and is_binary(template),
         ^prefix <> rest <- name,
         {n, ""} when n > 0 and n < 1000 <- Integer.parse(rest) do
      String.to_atom(String.replace(template, "{n}", Integer.to_string(n)))
    else
      _ -> String.to_atom(name)
    end
  end

  defp derive_node(name, _), do: String.to_atom(name)

  @doc "Check if a Fusebox node is reachable."
  @spec ping(server()) :: :pong | :pang
  def ping(server) do
    node = resolve_node(server)
    Node.ping(node)
  end

  @doc """
  Call any node in a cluster. Picks the first reachable node.

  Tries each node in order until one responds. Returns {:error, :all_unreachable}
  if no node can be reached.
  """
  @spec call_cluster([server()], module(), atom(), list(), timeout()) ::
          term()
  def call_cluster(cluster_nodes, module, function, args, timeout \\ 30_000) do
    Enum.find_value(cluster_nodes, {:error, :all_unreachable}, fn server ->
      node = resolve_node(server)

      case Node.ping(node) do
        :pong ->
          result = :rpc.call(node, module, function, args, timeout)

          case result do
            {:badrpc, _reason} -> nil
            result -> result
          end

        :pang ->
          nil
      end
    end)
  end
end
