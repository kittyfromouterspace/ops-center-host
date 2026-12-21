defmodule Fusebox.InternalDns do
  @moduledoc """
  B-5119: keeps `<project>.internal` pointed at each project's running VMs in
  this host's guest resolver.

  The control plane's `unbound` role runs unbound on the bridge gateway (the
  nameserver every guest uses), answering `.internal` locally, with a
  control socket. Every tick this process:

  1. takes the running web (default-placement) VMs of this host and every
     peer (`Fusebox.BackendRepointer.cluster_web_ips_scan/0`, the same ground
     truth the edge uses) and derives `%{"<slug, _ → ->.internal" => [ip]}`;
  2. reads the records it owns from unbound (`dns-list`): TTL-30 A records
     under `.internal`. Fixed names set by Ansible use TTL 300 and are never
     touched;
  3. clears and re-adds every name whose addresses changed, adds new names,
     and clears names no longer wanted, but only when every peer answered:
     a peer that does not answer must not take its projects' names away.

  All changes go through the privileged helper (`dns-add`, `dns-clear`),
  which only accepts single-label `.internal` names and addresses inside the
  configured VM subnets. After an unbound restart the records are gone; the
  next tick restores them.

  Off when `:internal_dns_enabled` is false (`FUSEBOX_INTERNAL_DNS=off`), in
  direct-sudo mode (no helper), or while the control socket does not exist
  (role not applied). A failing tick logs and never crashes the agent.
  """

  use GenServer

  require Logger

  alias Fusebox.{BackendRepointer, Priv}

  @default_interval_ms :timer.seconds(15)
  @label ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  @owned_ttl "30"

  @type names :: %{optional(String.t()) => [String.t()]}
  @type op :: {:clear, String.t()} | {:add, String.t(), String.t()}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @default_interval_ms)
    schedule(interval)
    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_info(:tick, %{interval: interval} = state) do
    tick_safe()
    schedule(interval)
    {:noreply, state}
  end

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  defp tick_safe do
    if enabled?() do
      case sync() do
        {:ok, _} -> :ok
        {:error, reason} -> Logger.warning("InternalDns: sync failed #{inspect(reason)}")
      end
    end

    :ok
  rescue
    e -> Logger.warning("InternalDns: tick crashed #{inspect(e)}")
  catch
    kind, reason -> Logger.warning("InternalDns: tick threw #{kind} #{inspect(reason)}")
  end

  @doc "Whether this host keeps internal names (config, helper mode, control socket)."
  @spec enabled?() :: boolean()
  def enabled? do
    Application.get_env(:fusebox, :internal_dns_enabled, true) and Priv.mode() == :helper and
      File.exists?(Application.get_env(:fusebox, :internal_dns_socket, "/run/unbound.ctl"))
  end

  @doc """
  One pass: scan, read, apply. Options (for tests): `:scan` (returns
  `%{ips: %{slug => [ip]}, complete?: boolean}`) and `:priv` (`fn verb, args
  -> {output, exit_code}`). Returns `{:ok, changes_applied}`,
  `{:error, {:list_failed, code, output}}` or
  `{:error, {:partial, applied, failed_ops}}`.
  """
  @spec sync(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def sync(opts \\ []) do
    scan = Keyword.get(opts, :scan, &BackendRepointer.cluster_web_ips_scan/0)
    priv = Keyword.get(opts, :priv, &Priv.cmd/2)

    %{ips: ips, complete?: complete?} = scan.()

    case priv.("dns-list", []) do
      {output, 0} ->
        ops = plan(parse_list(output), desired(ips), complete?)
        apply_ops(ops, priv)

      {output, code} ->
        {:error, {:list_failed, code, String.slice(output, 0, 200)}}
    end
  end

  defp apply_ops(ops, priv) do
    failed =
      Enum.reject(ops, fn op ->
        {verb, args} = command(op)
        match?({_, 0}, priv.(verb, args))
      end)

    applied = length(ops) - length(failed)

    :telemetry.execute(
      [:fusebox, :internal_dns, :sync],
      %{applied: applied, failed: length(failed)},
      %{}
    )

    if ops != [], do: Logger.info("InternalDns: applied #{applied}/#{length(ops)} change(s)")

    if failed == [], do: {:ok, applied}, else: {:error, {:partial, applied, failed}}
  end

  defp command({:clear, name}), do: {"dns-clear", [name]}
  defp command({:add, name, ip}), do: {"dns-add", [name, ip]}

  @doc "The `.internal` name for a project slug, or nil if it cannot be one DNS label."
  @spec name_for(String.t()) :: String.t() | nil
  def name_for(slug) when is_binary(slug) do
    label = String.replace(slug, "_", "-")
    if Regex.match?(@label, label), do: label <> ".internal"
  end

  @doc "`%{slug => [ip]}` → `%{name => sorted ips}`, dropping projects without VMs."
  @spec desired(%{optional(String.t()) => [String.t()]}) :: names()
  def desired(ips_by_slug) do
    for {slug, ips} <- ips_by_slug, ips != [], name = name_for(slug), into: %{} do
      {name, ips |> Enum.uniq() |> Enum.sort()}
    end
  end

  @doc "The agent's own records in `unbound-control list_local_data` output."
  @spec parse_list(String.t()) :: names()
  def parse_list(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(line) do
        [fqdn, @owned_ttl, "IN", "A", ip] ->
          name = String.trim_trailing(fqdn, ".")
          if String.ends_with?(name, ".internal"), do: [{name, ip}], else: []

        _ ->
          []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {name, ips} -> {name, ips |> Enum.uniq() |> Enum.sort()} end)
  end

  @doc """
  The changes that turn `current` into `desired`, in name order. Names are
  only removed when `complete?` (every peer answered the scan).
  """
  @spec plan(names(), names(), boolean()) :: [op()]
  def plan(current, desired, complete?) do
    (Map.keys(current) ++ Map.keys(desired))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      case {Map.get(current, name), Map.get(desired, name)} do
        {same, same} -> []
        {nil, ips} -> adds(name, ips)
        {_old, nil} -> if complete?, do: [{:clear, name}], else: []
        {_old, ips} -> [{:clear, name} | adds(name, ips)]
      end
    end)
  end

  defp adds(name, ips), do: Enum.map(ips, &{:add, name, &1})
end
