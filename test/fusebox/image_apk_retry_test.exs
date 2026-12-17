defmodule Fusebox.ImageApkRetryTest do
  @moduledoc """
  B-3421. A single transient Alpine CDN failure during `apk update` must not
  fail the nightly image prebake (and keep `control_plane_unit_failed` up all
  day). A persistent failure must still fail loudly with the last output.
  """
  use ExUnit.Case, async: true

  alias Fusebox.Image

  @transient "fetch https://dl-cdn.alpinelinux.org/alpine/v3.21/main/x86_64/APKINDEX.tar.gz\nWARNING: temporary error (try again later)"

  # Fake System.cmd/3 backed by per-command reply queues. Records every argv
  # so tests can assert the exact retry count without touching a real chroot.
  defp fake_cmd(queues) do
    {:ok, agent} = Agent.start_link(fn -> queues end)
    test = self()

    fn _exe, args, _opts ->
      # argv after `chroot <mount>` — apk runs directly, never via a shell.
      # Helper-mode calls are mapped back to the chroot argv they stand for.
      shell = args |> direct_argv() |> Enum.drop(2) |> Enum.join(" ")
      send(test, {:cmd, shell})

      Agent.get_and_update(agent, fn q ->
        case Map.get(q, shell) do
          [reply | rest] -> {reply, Map.put(q, shell, rest)}
          _ -> {"", 0}
        end
      end)
    end
  end

  defp direct_argv(["-n", _helper, verb | rest]),
    do: hd(Fusebox.Priv.sudo_argvs(verb, rest, mode: :direct))

  defp direct_argv(args), do: args

  defp fake_sleep do
    test = self()
    fn ms -> send(test, {:sleep, ms}) end
  end

  defp retries(failures, success \\ {"", 0}) do
    List.duplicate({@transient, 2}, failures) ++ [success]
  end

  describe "apk update retries" do
    test "a stub that fails once then succeeds lets the bake finish" do
      cmd =
        fake_cmd(%{
          "apk update --no-cache" => retries(1),
          "apk info curl" => [{"", 0}],
          "apk add --no-cache curl" => [{"ok", 0}]
        })

      assert Image.install_apk_packages("/mnt", ["curl"],
               cmd_fun: cmd,
               sleep_fun: fake_sleep()
             ) == :ok

      assert_receive {:cmd, "apk update --no-cache"}
      assert_receive {:cmd, "apk update --no-cache"}
      assert_receive {:sleep, 5_000}
      refute_receive {:sleep, _}
      assert_receive {:cmd, "apk info curl"}
      assert_receive {:cmd, "apk add --no-cache curl"}
    end

    test "a persistent failure still fails after all retries, with the last output" do
      cmd = fake_cmd(%{"apk update --no-cache" => retries(3, {"hard failure", 2})})

      assert {:error, {:apk_update_failed, 2, "hard failure"}} =
               Image.install_apk_packages("/mnt", ["curl"],
                 cmd_fun: cmd,
                 sleep_fun: fake_sleep()
               )

      for _ <- 1..4, do: assert_receive({:cmd, "apk update --no-cache"})
      assert_receive {:sleep, 5_000}
      assert_receive {:sleep, 20_000}
      assert_receive {:sleep, 60_000}
      refute_receive {:cmd, _}
    end

    test "an apk add failure is retried too" do
      cmd =
        fake_cmd(%{
          "apk update --no-cache" => [{"", 0}],
          "apk info curl" => [{"", 0}],
          "apk add --no-cache curl" => retries(1)
        })

      assert Image.install_apk_packages("/mnt", ["curl"],
               cmd_fun: cmd,
               sleep_fun: fake_sleep()
             ) == :ok

      assert_receive {:cmd, "apk add --no-cache curl"}
      assert_receive {:cmd, "apk add --no-cache curl"}
      assert_receive {:sleep, 5_000}
    end

    test "a persistent apk add failure returns apk_install_failed" do
      cmd =
        fake_cmd(%{
          "apk update --no-cache" => [{"", 0}],
          "apk info curl" => [{"", 0}],
          "apk add --no-cache curl" => retries(3, {"disk full", 1})
        })

      assert {:error, {:apk_install_failed, 1, "disk full"}} =
               Image.install_apk_packages("/mnt", ["curl"],
                 cmd_fun: cmd,
                 sleep_fun: fake_sleep()
               )
    end
  end

  describe "apk_chroot_retry/6 pure seam" do
    test "the backoff schedule is injectable and the total attempt count follows it" do
      cmd = fake_cmd(%{"apk update --no-cache" => retries(2)})

      assert {"", 0} =
               Image.apk_chroot_retry(
                 cmd,
                 "/mnt",
                 ["apk", "update", "--no-cache"],
                 "update",
                 fake_sleep(),
                 retry_delays: [1_000, 2_000]
               )

      for _ <- 1..3, do: assert_receive({:cmd, "apk update --no-cache"})
      assert_receive {:sleep, 1_000}
      assert_receive {:sleep, 2_000}
      refute_receive {:sleep, _}
    end
  end
end
