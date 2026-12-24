defmodule Fusebox.InternalTokenTest do
  @moduledoc "B-39: a host sends its own grant when it has one, else the shared bearer."
  use ExUnit.Case, async: false

  alias Fusebox.InternalToken

  @envs ~w(OPS_CENTER_HOST_GRANT OPS_CENTER_INTERNAL_TOKEN INTERNAL_API_TOKEN)

  setup do
    prev_app = Application.get_env(:fusebox, :internal_api_token)
    prev_env = Map.new(@envs, &{&1, System.get_env(&1)})
    Application.delete_env(:fusebox, :internal_api_token)
    Enum.each(@envs, &System.delete_env/1)

    on_exit(fn ->
      if prev_app, do: Application.put_env(:fusebox, :internal_api_token, prev_app)

      for {k, v} <- prev_env, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)
  end

  test "the host grant wins over the shared bearer" do
    System.put_env("OPS_CENTER_INTERNAL_TOKEN", "shared")
    System.put_env("OPS_CENTER_HOST_GRANT", "host-own")
    assert {:ok, "host-own"} = InternalToken.fetch("test")
  end

  test "a blank host grant falls back to the shared bearer" do
    System.put_env("OPS_CENTER_HOST_GRANT", "  ")
    System.put_env("OPS_CENTER_INTERNAL_TOKEN", "shared")
    assert {:ok, "shared"} = InternalToken.fetch("test")
  end

  test "without either it is missing" do
    InternalToken.reset_warning()
    assert :missing = InternalToken.fetch("test")
  end

  test "the pump token prefers the host grant" do
    System.put_env("OPS_CENTER_HOST_GRANT", "host-own")
    System.put_env("OPS_CENTER_INTERNAL_TOKEN", "shared")
    assert InternalToken.pump_token() == "host-own"

    System.delete_env("OPS_CENTER_HOST_GRANT")
    assert InternalToken.pump_token() == "shared"
  end
end
