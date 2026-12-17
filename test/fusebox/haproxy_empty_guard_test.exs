defmodule Fusebox.HAProxyEmptyGuardTest do
  use ExUnit.Case, async: true

  alias Fusebox.HAProxy

  # Part D (B-229/B-324): register_service must refuse to overwrite a backend
  # that already has servers with an empty one. The decision hinges on whether
  # the current snippet declares any `server` line — a momentary "no live
  # replicas" must not blank a serving backend (the 73s both-edge 503 outage
  # class, 2026-06-22). current_snippet_has_servers?/1 reads the file (FS, path-
  # validated to /etc/haproxy in prod) and applies extract_server_labels/1; the
  # parsing core is exercised directly here.

  @with_servers """
  # ROUTE: wiki.example.com -> be_wiki
  backend be_wiki
      balance roundrobin
      server s4 10.1.4.21:4000 check
      server s5 10.1.5.17:4000 check
  """

  @no_servers """
  # ROUTE:  -> be_wiki
  backend be_wiki
      balance roundrobin
      option httpchk GET /health
  """

  test "a snippet with server lines is detected as having servers (guard keeps it)" do
    assert HAProxy.extract_server_labels(@with_servers) == ["s4", "s5"]
  end

  test "a serverless backend snippet has no server labels (safe to (re)write)" do
    assert HAProxy.extract_server_labels(@no_servers) == []
  end
end
