defmodule Fusebox.VM.InstanceRedactTest do
  @moduledoc """
  B-5166: VM.Instance kept the RPC's `bundle_map` in `state.opts` for the
  VM's lifetime, and its crash report printed it.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM.Instance

  @canary "canary-s3cr3t-5166"

  test "format_status/1 hides secrets in state and message" do
    state = %Instance{name: "space-a", opts: [name: "space-a", bundle_map: %{"K" => @canary}]}

    status =
      Instance.format_status(%{
        state: state,
        message: {:configure, [boot_token: @canary]},
        reason: :normal,
        log: []
      })

    refute inspect(status) =~ @canary
    assert status.state.name == "space-a"
  end

  test "forget_secrets/1 drops the bundle once it is in the rootfs" do
    state = %Instance{name: "space-a", opts: [name: "space-a", bundle_map: %{"K" => @canary}]}

    forgotten = Instance.forget_secrets(state)

    refute Keyword.has_key?(forgotten.opts, :bundle_map)
    assert forgotten.opts[:name] == "space-a"
  end
end
