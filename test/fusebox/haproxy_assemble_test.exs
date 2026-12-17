defmodule Fusebox.HAProxyAssembleTest do
  use ExUnit.Case, async: true

  alias Fusebox.HAProxy

  @base """
  global
      log stdout format raw local0

  frontend fe_main
      bind *:80
  """

  # Two snippets declaring the SAME `backend be_ops_center` — the exact cruft
  # that froze the assembler on 2026-06-03 (a legacy `ops_center.cfg` with a
  # single stale server, alongside the current per-server snippet carrying
  # both replicas). `haproxy -c` rejects duplicate backends, so without
  # de-dup the whole assemble aborts and every reload becomes a silent no-op.
  @legacy_snippet """
  # ROUTE: ops-center.example.com -> be_ops_center
  backend be_ops_center
      balance roundrobin
      server srv0_10_0_0_1 10.0.0.1:4000 check
  """

  @per_server_snippet """
  # ROUTE: ops-center.example.com -> be_ops_center
  backend be_ops_center
      balance roundrobin
      cookie srv_id insert indirect nocache httponly
      server srv0_10_0_0_1 10.0.0.1:4000 check cookie srv0_10_0_0_1
      server srv1_10_0_0_2 10.0.0.2:4000 check cookie srv1_10_0_0_2
  """

  describe "assemble_config/2 — B-068 backend de-duplication" do
    test "two snippets for the same backend produce exactly one backend block" do
      config = HAProxy.assemble_config(@base, [@legacy_snippet, @per_server_snippet])

      assert backend_count(config, "be_ops_center") == 1
    end

    test "keeps the richer block — both servers' lines survive, stale single-server dropped" do
      config = HAProxy.assemble_config(@base, [@legacy_snippet, @per_server_snippet])

      assert config =~ "server srv0_10_0_0_1 10.0.0.1:4000"
      assert config =~ "server srv1_10_0_0_2 10.0.0.2:4000"
      # The richer (2-server) block wins regardless of snippet ordering.
      assert server_line_count(config) == 2
    end

    test "de-dup is independent of snippet ordering" do
      forward = HAProxy.assemble_config(@base, [@legacy_snippet, @per_server_snippet])
      reverse = HAProxy.assemble_config(@base, [@per_server_snippet, @legacy_snippet])

      assert backend_count(forward, "be_ops_center") == 1
      assert backend_count(reverse, "be_ops_center") == 1
      assert server_line_count(forward) == server_line_count(reverse)
    end

    test "distinct backends are all preserved" do
      wiki = """
      # ROUTE: wiki.example.com -> be_wiki
      backend be_wiki
          balance roundrobin
          server srv0_10_0_0_3 10.0.0.3:4000 check
      """

      config = HAProxy.assemble_config(@base, [@per_server_snippet, wiki])

      assert backend_count(config, "be_ops_center") == 1
      assert backend_count(config, "be_wiki") == 1
    end

    test "frontend use_backend rule is emitted once per backend despite duplicate snippets" do
      config = HAProxy.assemble_config(@base, [@legacy_snippet, @per_server_snippet])

      use_backend_count =
        config
        |> String.split("\n")
        |> Enum.count(&String.contains?(&1, "use_backend be_ops_center"))

      assert use_backend_count == 1
    end
  end

  describe "assemble_config/2 — wildcard subdomain routing" do
    # shop claims its apex + every subdomain so the app's URLMapper
    # can resolve primary (www) vs community (<tag>) hosts behind one backend.
    @lf_wildcard_snippet """
    # ROUTE: shop.example.com -> be_shop
    # ROUTE: *.shop.example.com -> be_shop
    backend be_shop
        balance roundrobin
        server srv0_10_0_0_9 10.0.0.9:4000 check
    """

    test "apex is an exact match, *.zone is a suffix match, same acl name" do
      config = HAProxy.assemble_config(@base, [@lf_wildcard_snippet])

      assert config =~ "acl host_be_shop hdr(host) -i shop.example.com"
      assert config =~ "acl host_be_shop hdr(host) -m end .shop.example.com"
      assert config =~ "use_backend be_shop if host_be_shop"
    end

    test "the literal '*.' never reaches the emitted ACL" do
      config = HAProxy.assemble_config(@base, [@lf_wildcard_snippet])
      refute config =~ "-i *.shop.example.com"
    end
  end

  defp backend_count(config, backend) do
    config
    |> String.split("\n")
    |> Enum.count(&Regex.match?(~r/^\s*backend\s+#{Regex.escape(backend)}\s*$/, &1))
  end

  defp server_line_count(config) do
    config
    |> String.split("\n")
    |> Enum.count(&Regex.match?(~r/^\s*server\s+/, &1))
  end
end
