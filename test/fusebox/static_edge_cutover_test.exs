defmodule Fusebox.StaticEdgeCutoverTest do
  @moduledoc """
  B-605 pre-seed transforms (`StaticEdgeCutover.build_state_file/3` + `slot_line/4`):
  make the first reload of the static edge come up serving by rewriting the
  server-state file with `srvN → live IP` (UP) slot lines cloned from a real UP
  line, while preserving every non-tenant backend's line untouched.
  """
  use ExUnit.Case, async: true

  alias Fusebox.StaticEdgeCutover, as: Cutover

  # A realistic HAProxy 2.8 `show servers state` v1 dump: version, comment header,
  # then two my_app servers, a certbot backend, and ops_center — all UP (op_state 2).
  @header_v "1"
  @header_c "# be_id be_name srv_id srv_name srv_addr srv_op_state srv_admin_state srv_uweight srv_iweight srv_time_since_last_change srv_check_status srv_check_result srv_check_health srv_check_state srv_agent_state bk_f_forced_id srv_f_forced_id srv_fqdn srv_port srvrecord"
  @dump """
  #{@header_v}
  #{@header_c}
  3 be_my_app 1 host4 10.1.4.42 2 0 1 1 15 6 3 4 6 0 0 0 - 4000 -
  3 be_my_app 2 host5 10.1.5.30 2 0 1 1 15 6 3 4 6 0 0 0 - 4000 -
  5 be_certbot 1 authority 10.0.4.1 2 0 1 1 99 6 3 4 6 0 0 0 - 8888 -
  7 be_ops_center 1 s4 10.1.4.49 2 0 1 1 20 6 3 4 6 0 0 0 - 4000 -
  """

  defp lines(s), do: s |> String.split("\n") |> Enum.reject(&(&1 == ""))

  test "slot_line rewrites only identity/address/state/port, cloning the rest" do
    fields =
      String.split("3 be_my_app 1 host4 10.1.4.42 2 0 1 1 15 6 3 4 6 0 0 0 - 4000 -")

    out = Cutover.slot_line(fields, "be_wiki", 3, "10.1.4.77") |> String.split()

    assert Enum.at(out, 1) == "be_wiki"
    assert Enum.at(out, 2) == "3"
    assert Enum.at(out, 3) == "srv3"
    assert Enum.at(out, 4) == "10.1.4.77"
    assert Enum.at(out, 5) == "2"
    assert Enum.at(out, 18) == "4000"
    # check/weight fields inherited verbatim from the UP template
    assert Enum.at(out, 10) == "6"
    assert Enum.at(out, 13) == "6"
  end

  test "build_state_file preserves header + non-tenant lines and replaces tenant lines with srvN slots" do
    cluster = %{
      "my_app" => ["10.1.4.42", "10.1.5.31"],
      "ops_center" => ["10.1.4.49"]
    }

    out = Cutover.build_state_file(@dump, ["my_app", "ops_center"], cluster) |> lines()

    # header intact
    assert Enum.take(out, 2) == [@header_v, @header_c]

    # non-tenant backend untouched, verbatim
    assert "5 be_certbot 1 authority 10.0.4.1 2 0 1 1 99 6 3 4 6 0 0 0 - 8888 -" in out

    # old concrete tenant server names are GONE (replaced by slots)
    refute Enum.any?(out, fn l -> Enum.at(String.split(l), 3) in ["host4", "host5", "s4"] end)

    # my_app got srv1 → .42, srv2 → .31 (UP)
    mm = for l <- out, String.split(l) |> Enum.at(1) == "be_my_app", do: String.split(l)
    assert length(mm) == 2

    assert Enum.any?(
             mm,
             &(Enum.at(&1, 3) == "srv1" and Enum.at(&1, 4) == "10.1.4.42" and
                 Enum.at(&1, 5) == "2")
           )

    assert Enum.any?(
             mm,
             &(Enum.at(&1, 3) == "srv2" and Enum.at(&1, 4) == "10.1.5.31" and
                 Enum.at(&1, 5) == "2")
           )

    # ops_center got a single srv1 → .49
    oc = for l <- out, String.split(l) |> Enum.at(1) == "be_ops_center", do: String.split(l)
    assert [row] = oc
    assert Enum.at(row, 3) == "srv1" and Enum.at(row, 4) == "10.1.4.49"
  end

  test "a tenant with no live web IPs contributes no slot lines (comes up disabled → fusebox fills it)" do
    out = Cutover.build_state_file(@dump, ["my_app"], %{"my_app" => []}) |> lines()
    refute Enum.any?(out, &(String.split(&1) |> Enum.at(1) == "be_my_app"))
    # non-tenant lines still preserved
    assert Enum.any?(out, &(String.split(&1) |> Enum.at(1) == "be_certbot"))
  end

  test "no UP template line → return the dump unchanged (safe: don't invent fields)" do
    down = @dump |> String.replace(" 2 0 1 1", " 0 0 1 1")

    assert Cutover.build_state_file(down, ["my_app"], %{"my_app" => ["10.1.4.42"]}) ==
             down
  end

  test "no header (malformed/empty dump) → return unchanged" do
    assert Cutover.build_state_file("", ["my_app"], %{"my_app" => ["192.0.2.4"]}) == ""
  end

  test "map_file_content renders `<domain> <backend>` lines under a header" do
    out =
      Cutover.map_file_content([
        {"myapp.com", "be_my_app"},
        {"api.myapp.com", "be_my_app"}
      ])

    ls = lines(out)
    assert String.starts_with?(hd(ls), "#")
    assert "myapp.com be_my_app" in ls
    assert "api.myapp.com be_my_app" in ls
  end

  test "map_file_content with no pairs → header only (matches the Ansible seed)" do
    assert Cutover.map_file_content([]) |> lines() == [
             "# domain -> backend (B-604: runtime-maintained by ops_center)"
           ]
  end
end
