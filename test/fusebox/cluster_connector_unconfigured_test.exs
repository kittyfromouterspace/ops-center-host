defmodule Fusebox.ClusterConnectorUnconfiguredTest do
  @moduledoc """
  B-1440: a peer missing from CLUSTER_NODES is invisible, not obviously absent.

  `connected_peers/0` is the INTERSECTION of the configured list with
  `Node.list/0`, so an unconfigured-but-connected node is indistinguishable from
  one that is down — anything iterating it to act on "the cluster" skips that
  node silently and reports success.

  host7 joined in B-659 and `/etc/fusebox/env` was never re-rendered on the
  hosts that already existed, so host4/5/6 never knew it was a peer. Every
  `distribute-prebaked` skipped it for seven weeks while exiting 0, and host7
  kept assembling VMs from a 2026-07-20 base image. The cluster was asymmetric:
  host7 saw everyone, nobody saw host7.

  `unconfigured/2` is the detector for exactly that shape.
  """
  use ExUnit.Case, async: true

  alias Fusebox.ClusterConnector

  @s4 :"fusebox@10.0.4.1"
  @s5 :"fusebox@10.0.5.1"
  @s6 :"fusebox@10.0.6.1"
  @s7 :"fusebox@10.0.7.1"

  test "the production shape: a connected node absent from CLUSTER_NODES is reported" do
    # host4's real state on 2026-09-08, before the repair.
    configured = [@s5, @s4, @s6]
    visible = [@s7, @s5, @s6]

    assert ClusterConnector.unconfigured(configured, visible) == [@s7]
  end

  test "a fully-configured cluster reports nothing" do
    assert ClusterConnector.unconfigured([@s5, @s4, @s6, @s7], [@s7, @s5, @s6]) == []
  end

  test "a configured peer that is DOWN is not reported — that is a different fault" do
    # Absent from Node.list() but present in config. connected_peers/0 already
    # handles that case; conflating the two would make this detector cry wolf on
    # every reboot.
    assert ClusterConnector.unconfigured([@s5, @s4, @s6, @s7], [@s5]) == []
  end

  test "non-fusebox nodes are ignored" do
    # ops_center guests, the `rpc-*` hidden node fusebox-ctl spawns for every
    # command, and remsh shells all show up in Node.list/0 and are never
    # distribution targets.
    visible = [
      @s7,
      :"ops_center_364e4741222c@10.10.1.216",
      :"rpc-1a2b@10.0.4.1",
      :remsh123@nohost
    ]

    assert ClusterConnector.unconfigured([@s5, @s4, @s6], visible) == [@s7]
  end

  test "an empty cluster is not an error" do
    assert ClusterConnector.unconfigured([], []) == []
    assert ClusterConnector.unconfigured([@s4], []) == []
  end
end
