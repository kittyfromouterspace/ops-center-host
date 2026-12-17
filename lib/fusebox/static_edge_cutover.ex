defmodule Fusebox.StaticEdgeCutover do
  @moduledoc """
  B-605: one-shot, operator-invoked PRE-SEED for the static-edge canary cutover.

  Makes the FIRST reload of the static config (B-602's server-template slot pools
  + `domains.map`) come up ALREADY SERVING, so the flip drops zero requests.
  Without this, that reload brings every tenant slot up `disabled` and the
  domain map empty → a multi-tenant 503 window until fusebox `sync_slots` +
  ops_center `sync_domain_maps` run — the exact outage class this workstream
  exists to kill.

  Two pre-reload steps, run ON THE CANARY HOST after `:fusebox_static_edge` is on
  and BEFORE the Ansible `haproxy_static_edge=true` apply (see the runbook
  `infrastructure/runbooks/static-edge-cutover.md`):

    * `retire_snippets/0` — delete the old per-tenant `services.d/<slug>.cfg`
      files so they don't duplicate the Ansible `00-tenant-backends.cfg`
      (`assemble_and_reload` concatenates ALL of `services.d/*`, so two
      `backend be_<slug>` blocks would make `haproxy -c` reject the config).

    * `seed_state_file/0` — rewrite the HAProxy global server-state file so each
      tenant backend has `srvN → live web IP` (UP) lines. The lines are CLONED
      from a currently-UP server line, so every check/weight field is a real,
      valid value; only the backend name, slot id/name, address and port are
      rewritten. On the reload, `load-server-state-from-file global` matches
      `be_<slug>/srvN` by name and restores them UP → the backend serves from the
      first request. Non-tenant backends (certbot, meili, xmpp, db) keep their
      real lines untouched.

  Both are idempotent + crash-safe. This module is DORMANT — nothing in the
  supervision tree calls it; it is invoked by hand (`fusebox-ctl eval`) only
  during the B-605 cutover.
  """

  require Logger

  alias Fusebox.{BackendRepointer, HAProxyRuntime, TenantBackendAuthor}

  @services_dir "/etc/haproxy/services.d"
  @tenant_port 4000

  # Field indices in a `show servers state` v1 data line (see
  # HAProxyRuntime.parse_server_line/1 for the full field map).
  @f_be_name 1
  @f_srv_id 2
  @f_srv_name 3
  @f_srv_addr 4
  @f_op_state 5
  @f_srv_port 18
  @op_state_up "2"

  @doc """
  Delete the legacy per-tenant `services.d/<slug>.cfg` snippet for every static
  tenant, so the Ansible `00-tenant-backends.cfg` server-template is the sole
  declaration of each `be_<slug>`. Idempotent (missing file = ok). Returns the
  list of slugs whose snippet was removed.
  """
  @spec retire_snippets([String.t()]) :: [String.t()]
  def retire_snippets(slugs \\ TenantBackendAuthor.authored_backends()) do
    for slug <- slugs, removed_snippet?(slug), do: slug
  end

  defp removed_snippet?(slug) do
    path = Path.join(@services_dir, "#{slug}.cfg")

    case File.rm(path) do
      :ok ->
        Logger.info("StaticEdgeCutover: retired legacy snippet #{path}")
        true

      {:error, :enoent} ->
        false

      {:error, reason} ->
        Logger.warning("StaticEdgeCutover: could not retire #{path}: #{inspect(reason)}")
        false
    end
  end

  @doc """
  Rewrite the global server-state file so each static tenant's `be_<slug>` has
  `srvN → live web IP` (UP) slot lines, cloned from a currently-UP line. Returns
  `:ok` (state file written) or `{:error, reason}`.

  Reads live cluster truth (`BackendRepointer.cluster_web_ips/0`) for the desired
  IPs and the live `show servers state` for both the field template and the
  non-tenant lines to preserve.
  """
  @spec seed_state_file(String.t(), [String.t()]) :: :ok | {:error, term()}
  def seed_state_file(
        state_file \\ Application.get_env(
          :fusebox,
          :haproxy_server_state_file,
          "/var/lib/haproxy/server-state"
        ),
        slugs \\ TenantBackendAuthor.authored_backends()
      ) do
    with {:ok, dump} <- HAProxyRuntime.exec("show servers state") do
      cluster = BackendRepointer.cluster_web_ips()
      content = build_state_file(dump, slugs, cluster)
      write_atomic(state_file, content)
    end
  end

  @doc false
  # Pure. Given the raw global `show servers state` dump, the tenant slugs, and
  # `%{slug => [ip]}` live web IPs, produce the seeded state-file content: version
  # + header + every NON-tenant data line unchanged + freshly-built `srvN` lines
  # for each tenant. Returns the dump unchanged if it has no UP template line or
  # no header (nothing safe to clone → leave the file for fusebox to populate over
  # the socket post-reload). Public for tests.
  @spec build_state_file(String.t(), [String.t()], %{optional(String.t()) => [String.t()]}) ::
          String.t()
  def build_state_file(dump, slugs, cluster) do
    lines = dump |> String.split("\n") |> Enum.reject(&(&1 == ""))
    tenant_backends = MapSet.new(slugs, &"be_#{&1}")

    {header, data} = split_header(lines)
    template = Enum.find(data, &up_line?/1)

    if header == [] or template == nil do
      dump
    else
      kept = Enum.reject(data, &tenant_line?(&1, tenant_backends))

      fields = String.split(template)

      built =
        for slug <- slugs,
            {ip, n} <- Enum.with_index(Map.get(cluster, slug, []), 1),
            do: slot_line(fields, "be_#{slug}", n, ip)

      Enum.join(header ++ kept ++ built, "\n") <> "\n"
    end
  end

  # The version line ("1") + the "# field names" comment are the header; the rest
  # are data lines. A well-formed dump starts with the version then the comment.
  defp split_header(lines) do
    {header, rest} = Enum.split_while(lines, &(&1 == "1" or String.starts_with?(&1, "#")))
    {header, rest}
  end

  defp up_line?(line), do: field_at(line, @f_op_state) == @op_state_up

  defp tenant_line?(line, tenant_backends),
    do: MapSet.member?(tenant_backends, field_at(line, @f_be_name))

  defp field_at(line, i), do: line |> String.split() |> Enum.at(i)

  # Clone a valid UP field list into a `srvN` slot line for `backend`, repointed
  # at `ip:@tenant_port`. Only identity/address/state fields change; every
  # check/weight field is inherited from the UP template so the server restores UP.
  @doc false
  @spec slot_line([String.t()], String.t(), pos_integer(), String.t()) :: String.t()
  def slot_line(template_fields, backend, n, ip) do
    template_fields
    |> List.replace_at(@f_be_name, backend)
    |> List.replace_at(@f_srv_id, Integer.to_string(n))
    |> List.replace_at(@f_srv_name, "srv#{n}")
    |> List.replace_at(@f_srv_addr, ip)
    |> List.replace_at(@f_op_state, @op_state_up)
    |> List.replace_at(@f_srv_port, Integer.to_string(@tenant_port))
    |> Enum.join(" ")
  end

  @doc """
  Seed the domain routing map FILE with the current `{domain, "be_<slug>"}` pairs
  so the static frontend's `use_backend … map(domains.map)` routes from the first
  reloaded request. ops_center supplies the pairs (RPC) and then keeps the map
  current over the socket (B-604). The Ansible map task is `force: false`, so it
  never clobbers this seed. Idempotent. `[]` pairs → header-only (same as Ansible).
  """
  @spec seed_domain_map([{String.t(), String.t()}], String.t()) :: :ok | {:error, term()}
  def seed_domain_map(
        pairs,
        map_file \\ Application.get_env(
          :fusebox,
          :haproxy_domains_map,
          "/etc/haproxy/domains.map"
        )
      ) do
    write_atomic(map_file, map_file_content(pairs))
  end

  @doc false
  # Pure: HAProxy map-file body (`<key> <value>` per line) for the domain pairs,
  # with a header comment. Public for tests.
  @spec map_file_content([{String.t(), String.t()}]) :: String.t()
  def map_file_content(pairs) do
    body = for {domain, backend} <- pairs, do: "#{domain} #{backend}"

    Enum.join(["# domain -> backend (B-604: runtime-maintained by ops_center)" | body], "\n") <>
      "\n"
  end

  # tmp → rename so a reader (haproxy loading the file) never sees a partial write.
  defp write_atomic(path, content) do
    tmp = path <> ".tmp"

    with :ok <- File.write(tmp, content),
         :ok <- File.rename(tmp, path) do
      Logger.info("StaticEdgeCutover: seeded server-state file #{path}")
      :ok
    else
      {:error, reason} = err ->
        Logger.warning("StaticEdgeCutover: could not write #{path}: #{inspect(reason)}")
        _ = File.rm(tmp)
        err
    end
  end
end
