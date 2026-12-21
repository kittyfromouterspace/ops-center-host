defmodule Fusebox.InternalDnsTest do
  @moduledoc """
  B-5119: `<project>.internal` follows the project's running VMs, through the
  host's unbound control socket (via the privileged helper).
  """
  use ExUnit.Case, async: true

  alias Fusebox.InternalDns

  describe "name_for/1" do
    test "a project slug becomes one DNS label under .internal" do
      assert InternalDns.name_for("ops_center_agent") == "ops-center-agent.internal"
      assert InternalDns.name_for("blog") == "blog.internal"
    end

    test "a slug that cannot be a DNS label gets no name" do
      assert InternalDns.name_for("Bad Slug") == nil
      assert InternalDns.name_for("_leading") == nil
      assert InternalDns.name_for(String.duplicate("a", 64)) == nil
      assert InternalDns.name_for("") == nil
    end
  end

  test "desired/1: one name per project with running VMs, addresses sorted" do
    assert InternalDns.desired(%{
             "ops_center_agent" => ["172.20.2.44", "172.20.1.23"],
             "idle" => [],
             "Bad Slug" => ["172.20.1.9"]
           }) == %{"ops-center-agent.internal" => ["172.20.1.23", "172.20.2.44"]}
  end

  test "parse_list/1 keeps only the agent's own records: TTL-30 A records under .internal" do
    output = """
    ops-center-agent.internal.\t30\tIN\tA\t172.20.2.44
    ops-center-agent.internal.\t30\tIN\tA\t172.20.1.23
    build.internal.\t300\tIN\tA\t172.20.1.9
    ops.example.com.\t300\tIN\tA\t172.20.1.1
    blog.internal.\t30\tIN\tA\t172.20.1.30
    localhost.\t10800\tIN\tA\t127.0.0.1
    garbage line
    """

    assert InternalDns.parse_list(output) == %{
             "ops-center-agent.internal" => ["172.20.1.23", "172.20.2.44"],
             "blog.internal" => ["172.20.1.30"]
           }
  end

  describe "plan/3" do
    @current %{"a.internal" => ["172.20.1.5"], "gone.internal" => ["172.20.1.6"]}

    test "nothing to do when current matches desired" do
      assert InternalDns.plan(
               %{"a.internal" => ["172.20.1.5"]},
               %{"a.internal" => ["172.20.1.5"]},
               true
             ) ==
               []
    end

    test "a moved name is cleared and re-added; a new name is added; a gone name is cleared" do
      desired = %{"a.internal" => ["172.20.1.7", "172.20.2.8"], "new.internal" => ["172.20.2.9"]}

      assert InternalDns.plan(@current, desired, true) == [
               {:clear, "a.internal"},
               {:add, "a.internal", "172.20.1.7"},
               {:add, "a.internal", "172.20.2.8"},
               {:clear, "gone.internal"},
               {:add, "new.internal", "172.20.2.9"}
             ]
    end

    test "an incomplete scan never removes a name (a peer blip is not a deletion)" do
      assert InternalDns.plan(@current, %{"a.internal" => ["172.20.1.5"]}, false) == []
    end
  end

  describe "sync/1" do
    defp fake_priv(listing, codes \\ %{}) do
      test = self()

      fn verb, args ->
        send(test, {:priv, verb, args})
        if verb == "dns-list", do: {listing, 0}, else: {"ok", Map.get(codes, {verb, args}, 0)}
      end
    end

    test "applies the plan through the helper" do
      scan = fn -> %{ips: %{"ops_center_agent" => ["172.20.2.44"]}, complete?: true} end
      listing = "old.internal.\t30\tIN\tA\t172.20.1.5\n"

      assert {:ok, 2} = InternalDns.sync(scan: scan, priv: fake_priv(listing))

      assert_received {:priv, "dns-list", []}
      assert_received {:priv, "dns-add", ["ops-center-agent.internal", "172.20.2.44"]}
      assert_received {:priv, "dns-clear", ["old.internal"]}
    end

    test "a failed listing changes nothing" do
      scan = fn -> %{ips: %{"app" => ["172.20.1.5"]}, complete?: true} end
      priv = fn "dns-list", [] -> {"error: connect failed", 1} end

      assert {:error, {:list_failed, 1, _}} = InternalDns.sync(scan: scan, priv: priv)
    end

    test "a refused change is reported, and the rest still runs" do
      scan = fn -> %{ips: %{"a" => ["172.20.1.5"], "b" => ["172.20.1.6"]}, complete?: true} end
      priv = fake_priv("", %{{"dns-add", ["a.internal", "172.20.1.5"]} => 64})

      assert {:error, {:partial, 1, [{:add, "a.internal", "172.20.1.5"}]}} =
               InternalDns.sync(scan: scan, priv: priv)

      assert_received {:priv, "dns-add", ["b.internal", "172.20.1.6"]}
    end
  end
end
