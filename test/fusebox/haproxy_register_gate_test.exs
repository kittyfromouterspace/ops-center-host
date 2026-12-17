defmodule Fusebox.HAProxyRegisterGateTest do
  @moduledoc """
  B-621: `register_service` must NOT write a file snippet / reload for a tenant the
  static edge owns over the socket. The deploy pipeline (deploy_orchestrator /
  default_adapter) calls register_service on every VM swap; for a static-edge
  authored tenant that would revert its `be_<slug>` from the server-template slot
  pool to a file backend AND empty every other tenant's slots. The gate
  (`static_edge_tenant?/1`) routes those to the socket slot-fill path instead.
  """
  use ExUnit.Case, async: false

  alias Fusebox.HAProxy

  setup do
    prev_static = Application.get_env(:fusebox, :fusebox_static_edge)
    prev_authored = Application.get_env(:fusebox, :fusebox_authored_backends)

    on_exit(fn ->
      restore(:fusebox_static_edge, prev_static)
      restore(:fusebox_authored_backends, prev_authored)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:fusebox, key)
  defp restore(key, val), do: Application.put_env(:fusebox, key, val)

  describe "static_edge_tenant?/1" do
    test "file model (static edge OFF): never gated, even for an authored tenant" do
      Application.put_env(:fusebox, :fusebox_static_edge, false)
      Application.put_env(:fusebox, :fusebox_authored_backends, ["my_app", "wiki"])

      refute HAProxy.static_edge_tenant?("my_app")
      refute HAProxy.static_edge_tenant?("wiki")
    end

    test "static edge ON: an authored tenant IS gated (socket slot-fill, no file)" do
      Application.put_env(:fusebox, :fusebox_static_edge, true)
      Application.put_env(:fusebox, :fusebox_authored_backends, ["my_app", "wiki"])

      assert HAProxy.static_edge_tenant?("my_app")
      assert HAProxy.static_edge_tenant?("wiki")
    end

    test "static edge ON: a NON-tenant backend (ops_center, build_agent) is NOT gated" do
      Application.put_env(:fusebox, :fusebox_static_edge, true)
      Application.put_env(:fusebox, :fusebox_authored_backends, ["my_app"])

      # ops_center / build_agent are file backends even under the static edge —
      # they must still take the register_service file path.
      refute HAProxy.static_edge_tenant?("ops_center")
      refute HAProxy.static_edge_tenant?("build_agent")
    end

    test "empty allowlist (static edge dark): nothing gated" do
      Application.put_env(:fusebox, :fusebox_static_edge, true)
      Application.put_env(:fusebox, :fusebox_authored_backends, [])

      refute HAProxy.static_edge_tenant?("my_app")
    end

    test "non-binary / nil name is never gated (no crash)" do
      Application.put_env(:fusebox, :fusebox_static_edge, true)
      Application.put_env(:fusebox, :fusebox_authored_backends, ["my_app"])

      refute HAProxy.static_edge_tenant?(nil)
      refute HAProxy.static_edge_tenant?(:my_app)
    end
  end
end
