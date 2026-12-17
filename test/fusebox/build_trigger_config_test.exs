defmodule Fusebox.BuildTriggerConfigTest do
  use ExUnit.Case, async: false

  setup do
    keys = [:build_server_node, :build_agent_node, :role]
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

  test "no built-in build agent node" do
    Application.delete_env(:fusebox, :build_agent_node)
    assert Fusebox.Config.build_agent_node() == nil
  end

  test "forwarding without a configured build server is an error, not a guess" do
    Application.delete_env(:fusebox, :build_server_node)
    Application.put_env(:fusebox, :role, :worker)
    assert {:error, :build_server_not_configured} = Fusebox.BuildTrigger.trigger(%{})
  end

  test "dispatching without a configured build agent is an error" do
    Application.delete_env(:fusebox, :build_agent_node)
    Application.put_env(:fusebox, :role, :build_server)
    assert {:error, :build_agent_not_configured} = Fusebox.BuildTrigger.trigger(%{})
  end
end
