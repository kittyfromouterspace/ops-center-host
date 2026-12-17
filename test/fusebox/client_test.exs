defmodule Fusebox.ClientTest do
  @moduledoc """
  Host-name → node resolution is configuration: an explicit map
  (`:node_map`) wins, then an optional ordinal template
  (`:host_node_pattern`); there is no built-in topology.
  """
  use ExUnit.Case, async: false

  alias Fusebox.Client

  setup do
    keys = [:node_map, :host_node_pattern]
    prev = Map.new(keys, &{&1, Application.get_env(:fusebox, &1)})

    on_exit(fn ->
      for {k, v} <- prev,
          do:
            if(v,
              do: Application.put_env(:fusebox, k, v),
              else: Application.delete_env(:fusebox, k)
            )
    end)
  end

  test "with nothing configured a string is taken as a node name" do
    Application.delete_env(:fusebox, :node_map)
    Application.delete_env(:fusebox, :host_node_pattern)
    assert Client.resolve_node("fusebox@10.0.9.1") == :"fusebox@10.0.9.1"
  end

  test "explicit map entries win" do
    Application.put_env(:fusebox, :node_map, %{"edge-a" => :"fusebox@10.0.1.1"})
    Application.put_env(:fusebox, :host_node_pattern, prefix: "edge-a", template: "fusebox@x.{n}")
    assert Client.resolve_node("edge-a") == :"fusebox@10.0.1.1"
  end

  test "an ordinal host name derives its node from the template" do
    Application.put_env(:fusebox, :host_node_pattern,
      prefix: "host",
      template: "fusebox@10.0.{n}.1"
    )

    assert Client.resolve_node("host4") == :"fusebox@10.0.4.1"
    assert Client.resolve_node("host") == :host
  end

  test "atoms and :local pass through" do
    assert Client.resolve_node(:"fusebox@10.0.4.1") == :"fusebox@10.0.4.1"
    assert Client.resolve_node(:local) == node()
  end

  test "parse_node_map/1 reads name=node pairs" do
    assert Client.parse_node_map("a=fusebox@10.0.1.1, b=fusebox@10.0.2.1") ==
             %{"a" => :"fusebox@10.0.1.1", "b" => :"fusebox@10.0.2.1"}

    assert Client.parse_node_map(nil) == %{}
  end
end
