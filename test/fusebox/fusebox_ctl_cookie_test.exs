defmodule Fusebox.FuseboxCtlCookieTest do
  @moduledoc """
  `fusebox-ctl` RPCs into the host agent with its Erlang cookie, which grants
  root-equivalent code execution. The cookie must never appear in the helper
  node's argv (readable by every local user via /proc/<pid>/cmdline): it goes
  through a 0600 args file that is removed afterwards.
  """
  use ExUnit.Case, async: true

  @ctl Path.expand("../../scripts/fusebox-ctl", __DIR__)
  @cookie "COOKIE-" <> String.duplicate("z", 40)

  setup do
    root = Path.join(System.tmp_dir!(), "fbctl-#{System.unique_integer([:positive])}")
    home = Path.join(root, "home")
    bin = Path.join(home, "erts-1.0/bin")
    File.mkdir_p!(bin)
    File.mkdir_p!(Path.join(home, "releases/1.0.0"))
    File.write!(Path.join(home, "releases/1.0.0/start_clean.boot"), "")

    record = Path.join(root, "record")

    # Stub erl: records argv, the args file's content and mode.
    File.write!(Path.join(bin, "erl"), """
    #!/usr/bin/env bash
    printf '%s\\n' "$@" > #{record}.argv
    prev=""
    for a in "$@"; do
      if [[ "$prev" == "-args_file" ]]; then
        cat "$a" > #{record}.args
        stat -c '%a' "$a" > #{record}.mode
        echo "$a" > #{record}.path
      fi
      prev="$a"
    done
    exit 0
    """)

    File.chmod!(Path.join(bin, "erl"), 0o755)

    env_file = Path.join(root, "env")
    File.write!(env_file, "RELEASE_COOKIE=#{@cookie}\nRELEASE_NODE=fusebox@10.9.8.7\n")

    on_exit(fn -> File.rm_rf!(root) end)
    %{home: home, env_file: env_file, record: record}
  end

  test "the cookie travels in a 0600 args file, never in argv", ctx do
    {_out, 0} =
      System.cmd("bash", [@ctl, "eval", ":ok"],
        env: [{"FUSEBOX_HOME", ctx.home}, {"FUSEBOX_ENV", ctx.env_file}],
        stderr_to_stdout: true
      )

    argv = File.read!(ctx.record <> ".argv")
    refute argv =~ @cookie
    refute argv =~ "-setcookie"
    assert argv =~ "-args_file"

    assert File.read!(ctx.record <> ".args") =~ "-setcookie #{@cookie}"
    assert String.trim(File.read!(ctx.record <> ".mode")) == "600"
    refute File.exists?(String.trim(File.read!(ctx.record <> ".path")))
  end

  test "the helper node uses TLS distribution when the env file enables it", ctx do
    File.write!(
      ctx.env_file,
      File.read!(ctx.env_file) <> "FUSEBOX_DIST_TLS_OPTFILE=/etc/fusebox/ssl_dist.conf\n"
    )

    {_out, 0} =
      System.cmd("bash", [@ctl, "eval", ":ok"],
        env: [{"FUSEBOX_HOME", ctx.home}, {"FUSEBOX_ENV", ctx.env_file}],
        stderr_to_stdout: true
      )

    assert File.read!(ctx.record <> ".args") =~
             "-proto_dist inet_tls -ssl_dist_optfile /etc/fusebox/ssl_dist.conf"
  end

  test "the helper node binds distribution to the target host's address", ctx do
    {_out, 0} =
      System.cmd("bash", [@ctl, "eval", ":ok"],
        env: [{"FUSEBOX_HOME", ctx.home}, {"FUSEBOX_ENV", ctx.env_file}],
        stderr_to_stdout: true
      )

    argv = File.read!(ctx.record <> ".argv") |> String.split("\n")
    i = Enum.find_index(argv, &(&1 == "inet_dist_use_interface"))
    assert i
    assert Enum.at(argv, i + 1) == "{10,9,8,7}"
  end
end
