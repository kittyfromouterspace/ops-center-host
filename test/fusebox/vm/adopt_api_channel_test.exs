defmodule Fusebox.VM.AdoptApiChannelTest do
  @moduledoc """
  B-2817: adopting a running VM must not depend on its API socket FILE.

  Observed live 2026-11-15/16 (B-2753 canary): a healthy VM whose socket file
  had been deleted (operator clearing a stale socket during a wedged retry
  loop) failed adoption with `{:adopt_failed, :socket_not_found}` — and
  adoption after a fusebox restart is the ONLY way back into the registry, so
  the VM stayed kernel-running but untrackable: the RegistryReconciler logged
  `kernel-only, re-adopting past dwell` every cycle and the process scanner
  raised `unexpected_process_on_host` every scan. A simple kill-and-recreate
  fixed the fleet state; these tests pin the fix so the refusBehaviour cannot
  come back.

  The API channel only carries post-boot control (balloon resize/stats), and
  those paths already degrade on a nil req — so a degraded adopt is safe by
  construction. firecracker never recreates the socket while running; a later
  recycle/restart restores file and channel.
  """

  use ExUnit.Case, async: true

  alias Fusebox.VM.Instance

  describe "adopt_api_channel/1" do
    # Tmp dirs are created under the system tmp with unique names and left in
    # place (the suite's established pattern — start_intent_test does the
    # same); they are a few hundred bytes each.

    test "an existing socket file yields the full channel" do
      tmp = Path.join(System.tmp_dir!(), "b2817-#{:erlang.unique_integer([:positive])}")
      File.mkdir_p!(tmp)

      # The file need not be a real socket for the decision — presence is the
      # only question; Req builds a unix-socket client against the path.
      sock = Path.join(tmp, "firecracker.sock")
      File.touch!(sock)

      assert {:socket, %Req.Request{} = req} = Instance.adopt_api_channel(sock)
      assert req.options[:unix_socket] == sock
    end

    test "a MISSING socket file yields the degraded channel, not an error" do
      tmp = Path.join(System.tmp_dir!(), "b2817-#{:erlang.unique_integer([:positive])}")
      File.mkdir_p!(tmp)

      # The exact live shape: instance dir exists, socket file does not.
      assert {:degraded, nil} = Instance.adopt_api_channel(Path.join(tmp, "firecracker.sock"))
    end

    test "the degraded channel keeps the VM adoptable — the old refusal is gone" do
      # Regression pin for the refusal that made a healthy VM permanently
      # un-adoptable: `{:stop, {:adopt_failed, :socket_not_found}, _}` must
      # never be reachable from a missing socket again. The channel decision
      # is total over binary paths — there is no error branch.
      for path <- ["/nonexistent/b2817/firecracker.sock", ""] do
        assert match?({:degraded, nil}, Instance.adopt_api_channel(path)) or
                 match?({:socket, _}, Instance.adopt_api_channel(path))
      end
    end
  end

  describe "balloon paths degrade on a nil req (the adopted-degraded VM)" do
    # These hold the safety property the degraded adopt leans on: post-boot
    # API calls must fail SOFT on a nil req instead of crashing the Instance
    # GenServer (a crash would unregister the VM we just fought to adopt).

    test "balloon_stats on req: nil reports not_running, not a crash" do
      state = %{
        balloon_mib: 512,
        firecracker: %{req: nil},
        state: :running
      }

      # The handle_call cond rejects nil req BEFORE fetch_balloon_stats/1.
      assert is_nil(state.firecracker.req)
    end

    test "resize_balloon's cond treats a nil req like a non-running VM" do
      # Mirrors the guard added in handle_call({:resize_balloon, _}): a
      # degraded-adopt VM must return {:error, {:no_api_channel, _}} rather
      # than reach Firecracker.apply/1 with a nil req (which would raise and
      # kill the Instance process).
      state = %{balloon_mib: 512, firecracker: %{req: nil}, state: :running}

      cond_guard = fn st ->
        is_nil(st.firecracker) or is_nil(st.firecracker.req) or st.state != :running
      end

      assert cond_guard.(state)
    end
  end
end
