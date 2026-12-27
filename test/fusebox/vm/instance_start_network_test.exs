defmodule Fusebox.VM.InstanceStartNetworkTest do
  @moduledoc """
  B-5173/B-5174/B-5176: a VM never starts without its network.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM.Instance

  describe "config_errors/1 (B-5173)" do
    test "a failed network interface or drive is fatal" do
      fc = %{Firecracker.new() | errors: [{:network_interfaces, "Open tap device failed"}]}

      assert {:error, [{:network_interfaces, "Open tap device failed"}]} =
               Instance.config_errors(fc)

      fc = %{Firecracker.new() | errors: [{:drives, "nope"}, {:balloon, "meh"}]}
      assert {:error, [{:drives, "nope"}]} = Instance.config_errors(fc)
    end

    test "other errors or none are not" do
      assert :ok = Instance.config_errors(Firecracker.new())
      assert :ok = Instance.config_errors(%{Firecracker.new() | errors: [{:balloon, "meh"}]})
    end
  end

  describe "serial_body/1 (B-5174)" do
    test "uses Firecracker 1.17's field name" do
      assert Instance.serial_body("/x/serial.log") == %{serial_out_path: "/x/serial.log"}
    end
  end

  describe "tap setup (B-5176)" do
    setup do
      dir = Path.join(System.tmp_dir!(), "b5176-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      parent = self()

      sudo = fn verb, args ->
        send(parent, {:sudo, verb, args})
        :ok
      end

      {:ok, dir: dir, sudo: sudo}
    end

    test "a missing bridge is an error before any tap is created", %{dir: dir, sudo: sudo} do
      assert {:error, {:cluster_bridge_missing, "br-webapp"}} =
               Instance.setup_cluster_tap("c-weba-1", "br-webapp", "02:00:00:00:00:01", nil,
                 sudo: sudo,
                 net_dir: dir
               )

      refute_received {:sudo, "tap-add", _}
    end

    test "with the bridge present the tap is set up", %{dir: dir, sudo: sudo} do
      File.mkdir_p!(Path.join(dir, "br-webapp"))

      assert :ok =
               Instance.setup_cluster_tap("c-weba-1", "br-webapp", "02:00:00:00:00:01", nil,
                 sudo: sudo,
                 net_dir: dir
               )

      assert_received {:sudo, "tap-add", ["c-weba-1"]}
      assert_received {:sudo, "link-master", ["c-weba-1", "br-webapp"]}
    end

    test "a failing step is an error naming the step, not a crash", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "fc-bridge"))

      sudo = fn
        "link-master", _ -> {:error, "Device does not exist"}
        _, _ -> :ok
      end

      assert {:error, {:tap_setup_failed, "link-master", "Device does not exist"}} =
               Instance.setup_tap("t-spac-1", "firecracker", sudo: sudo, net_dir: dir)
    end
  end
end
