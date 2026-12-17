defmodule Fusebox.Security.Outbound do
  @moduledoc """
  Host outbound-connection check for the periodic security scan.

  Looks only at connections the host itself opened: `ESTABLISHED` or
  `SYN_SENT` sockets whose local port is not one of the host's own
  listeners (a client connected to the edge proxy shares the listener's
  local port, so it is inbound). Loopback, link-local and the configured
  internal ranges (mesh, guest bridge) are skipped. Every remaining
  destination must match the configured allowlist (`cidr`, `cidr:port`,
  `[v6cidr]:port`). Addresses are decoded from the little-endian hex in
  `/proc/net/tcp{,6}` and compared as parsed addresses.

  Guest egress is NATed by the kernel and never appears as a host socket,
  so this covers host processes only.

  Modes (`FUSEBOX_OUTBOUND_CHECK`): `off`; `log` (default: log and emit
  telemetry, no security event — measure before alerting); `alert` (one
  `host_unexpected_outbound` warning per destination).
  """

  require Logger

  alias Fusebox.Security.Event

  import Bitwise

  @established "01"
  @syn_sent "02"
  @listen "0A"

  @always_internal ["127.0.0.0/8", "169.254.0.0/16", "::1/128", "fe80::/10"]

  @type hit :: %{
          remote: String.t(),
          remote_port: non_neg_integer(),
          local_port: non_neg_integer()
        }

  @doc "Configuration from the application environment."
  @spec config() :: %{mode: atom(), internal_cidrs: [String.t()], allowlist: [String.t()]}
  def config do
    conf = Application.get_env(:fusebox, :outbound_check, [])
    {bridge_prefix, _} = Fusebox.Config.bridge_network()

    %{
      mode: Keyword.get(conf, :mode, :log),
      internal_cidrs: Keyword.get(conf, :internal_cidrs, ["#{bridge_prefix}.0.0/16"]),
      allowlist: Keyword.get(conf, :allowlist, [])
    }
  end

  @doc "Scan parsed `/proc/net/tcp{,6}` entries and return the events for `mode`."
  @spec scan([map()], map()) :: [Event.t()]
  def scan(entries, cfg \\ config()) do
    case cfg.mode do
      :off ->
        []

      mode ->
        hits = unexpected(entries, cfg)

        for hit <- hits do
          Logger.info("PeriodicScanner: unexpected outbound connection",
            remote: hit.remote,
            remote_port: hit.remote_port,
            mode: mode
          )
        end

        :telemetry.execute(
          [:fusebox, :security, :outbound_scan],
          %{unexpected: length(hits)},
          %{mode: mode}
        )

        events(hits, mode)
    end
  end

  @doc "Outbound destinations that are neither internal nor allowlisted."
  @spec unexpected([map()], map()) :: [hit()]
  def unexpected(entries, cfg) do
    listeners =
      for %{state: @listen, local_port: p} <- entries, into: MapSet.new(), do: p

    internal = @always_internal ++ List.wrap(cfg.internal_cidrs)

    allow =
      cfg.allowlist
      |> List.wrap()
      |> Enum.flat_map(fn entry ->
        case parse_allow_entry(entry) do
          {:ok, rule} -> [rule]
          :error -> []
        end
      end)

    entries
    |> Enum.filter(&(&1.state in [@established, @syn_sent]))
    |> Enum.reject(&MapSet.member?(listeners, &1.local_port))
    |> Enum.map(fn e -> {decode_addr(e.remote_addr), e} end)
    |> Enum.reject(fn {addr, _} -> is_nil(addr) end)
    |> Enum.reject(fn {addr, _} -> Enum.any?(internal, &in_cidr?(addr, &1)) end)
    |> Enum.reject(fn {addr, e} ->
      Enum.any?(allow, fn {cidr, port} ->
        in_cidr?(addr, cidr) and (is_nil(port) or port == e.remote_port)
      end)
    end)
    |> Enum.map(fn {addr, e} ->
      %{
        remote: addr |> :inet.ntoa() |> to_string(),
        remote_port: e.remote_port,
        local_port: e.local_port
      }
    end)
    |> Enum.uniq_by(&{&1.remote, &1.remote_port})
  end

  @doc "Security events for `hits` under `mode`."
  @spec events([hit()], atom()) :: [Event.t()]
  def events(hits, :alert) do
    host =
      case :inet.gethostname() do
        {:ok, h} -> to_string(h)
        _ -> "unknown"
      end

    Enum.map(hits, fn hit ->
      %Event{
        source: :network_scan,
        severity: :warning,
        rule: "host_unexpected_outbound",
        message: "Unexpected outbound connection to #{hit.remote}:#{hit.remote_port}",
        host: host,
        timestamp: DateTime.utc_now(),
        metadata: %{
          "remote" => hit.remote,
          "remote_port" => hit.remote_port,
          "protocol" => "tcp"
        }
      }
    end)
  end

  def events(_hits, _mode), do: []

  @doc "Decode a `/proc/net/tcp{,6}` hex address. IPv4-mapped IPv6 becomes IPv4."
  @spec decode_addr(String.t()) :: :inet.ip_address() | nil
  def decode_addr(<<hex::binary-size(8)>>) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, <<a, b, c, d>>} -> {d, c, b, a}
      _ -> nil
    end
  end

  def decode_addr(<<hex::binary-size(32)>>) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, bin} ->
        words = for <<w::little-32 <- bin>>, do: w

        <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>> =
          for(w <- words, into: <<>>, do: <<w::32>>)

        case {a, b, c, d, e, f} do
          {0, 0, 0, 0, 0, 0xFFFF} -> {g >>> 8, g &&& 0xFF, h >>> 8, h &&& 0xFF}
          _ -> {a, b, c, d, e, f, g, h}
        end

      _ ->
        nil
    end
  end

  def decode_addr(_), do: nil

  @doc "Whether `addr` lies in `cidr` (`a.b.c.d[/n]` or `v6[/n]`)."
  @spec in_cidr?(:inet.ip_address(), String.t()) :: boolean()
  def in_cidr?(addr, cidr) do
    case parse_cidr(cidr) do
      {:ok, {net, bits}} when tuple_size(net) == tuple_size(addr) ->
        width = if tuple_size(addr) == 4, do: 32, else: 128
        shift = width - bits
        to_int(addr) >>> shift == to_int(net) >>> shift

      _ ->
        false
    end
  end

  @doc "Parse one allowlist entry into `{cidr, port | nil}`."
  @spec parse_allow_entry(String.t()) :: {:ok, {String.t(), non_neg_integer() | nil}} | :error
  def parse_allow_entry(entry) when is_binary(entry) do
    entry = String.trim(entry)

    {cidr, port} =
      case Regex.run(~r/\A\[(.+)\]:(\d{1,5})\z/, entry) do
        [_, c, p] ->
          {c, p}

        nil ->
          case Regex.run(~r/\A([0-9.\/]+):(\d{1,5})\z/, entry) do
            [_, c, p] -> {c, p}
            nil -> {entry, nil}
          end
      end

    port = if port, do: String.to_integer(port)

    cond do
      port && port > 65_535 -> :error
      match?({:ok, _}, parse_cidr(cidr)) -> {:ok, {cidr, port}}
      true -> :error
    end
  end

  def parse_allow_entry(_), do: :error

  defp parse_cidr(cidr) do
    {addr_s, bits_s} =
      case String.split(cidr, "/") do
        [a] -> {a, nil}
        [a, b] -> {a, b}
        _ -> {nil, nil}
      end

    with true <- is_binary(addr_s),
         {:ok, addr} <- :inet.parse_strict_address(String.to_charlist(addr_s)) do
      width = if tuple_size(addr) == 4, do: 32, else: 128

      bits =
        case bits_s do
          nil -> width
          b -> (match?({_, ""}, Integer.parse(b)) && String.to_integer(b)) || -1
        end

      if bits in 0..width, do: {:ok, {addr, bits}}, else: :error
    else
      _ -> :error
    end
  end

  defp to_int({a, b, c, d}), do: (a <<< 24) + (b <<< 16) + (c <<< 8) + d

  defp to_int({_, _, _, _, _, _, _, _} = t),
    do: t |> Tuple.to_list() |> Enum.reduce(0, fn w, acc -> (acc <<< 16) + w end)
end
