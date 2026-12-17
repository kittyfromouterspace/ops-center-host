defmodule Fusebox.VM.GuestSwapShimTest do
  @moduledoc """
  B-2295: the guest swap step runs the *actual* emitted shell. It must do
  nothing unless the project sets APP_SWAP_MB, create the file once on the
  sidecar, leave an active swap file alone, and never fail the launch.
  `dd`, `mkswap` and `swapon` are stubs on PATH that log their calls.
  """
  use ExUnit.Case, async: true

  @shim Fusebox.VM.guest_swap_shim()

  setup do
    tmp = Path.join(System.tmp_dir!(), "b2295-#{:erlang.unique_integer([:positive])}")
    bin = Path.join(tmp, "bin")
    sidecar = Path.join(tmp, "sidecar")
    File.mkdir_p!(bin)
    File.mkdir_p!(sidecar)
    calls = Path.join(tmp, "calls")

    # dd writes a file of count MiB (sparse, via truncate) so the size check is real.
    stub(bin, "dd", """
    echo "dd $*" >> #{calls}
    for a in "$@"; do case "$a" in of=*) of=${a#of=};; count=*) n=${a#count=};; esac; done
    truncate -s "${n}M" "$of"
    """)

    stub(bin, "mkswap", "echo \"mkswap $*\" >> #{calls}")
    stub(bin, "swapon", "echo \"swapon $*\" >> #{calls}; exit ${SWAPON_RC:-0}")

    swaps = Path.join(tmp, "swaps")
    File.write!(swaps, "Filename\tType\tSize\tUsed\tPriority\n")

    on_exit(fn -> File.rm_rf!(tmp) end)
    %{tmp: tmp, bin: bin, sidecar: sidecar, calls: calls, swaps: swaps}
  end

  defp stub(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
  end

  defp run(ctx, env_lines, extra_env \\ []) do
    env_file = Path.join(ctx.tmp, "app.env")
    File.write!(env_file, Enum.join(env_lines, "\n") <> "\n")

    env =
      [
        {"PATH", ctx.bin <> ":" <> System.get_env("PATH", "/usr/bin:/bin")},
        {"APP_ENV_FILE", env_file},
        {"SWAPS_FILE", ctx.swaps}
      ] ++ extra_env

    System.cmd("sh", ["-c", @shim <> "echo launched"], env: env, stderr_to_stdout: true)
  end

  defp calls(ctx), do: if(File.exists?(ctx.calls), do: File.read!(ctx.calls), else: "")

  test "does nothing without APP_SWAP_MB", ctx do
    {out, 0} = run(ctx, ["SIDECAR_MOUNT='#{ctx.sidecar}'"])

    assert out =~ "launched"
    assert calls(ctx) == ""
    refute File.exists?(Path.join(ctx.sidecar, ".swapfile"))
  end

  test "creates the file once on the sidecar and turns it on", ctx do
    lines = ["APP_SWAP_MB='2'", "SIDECAR_MOUNT='#{ctx.sidecar}'"]
    {out, 0} = run(ctx, lines)

    swapfile = Path.join(ctx.sidecar, ".swapfile")
    assert out =~ "swap 2MB on #{swapfile}"
    assert out =~ "launched"
    assert calls(ctx) =~ "mkswap #{swapfile}"
    assert calls(ctx) =~ "swapon #{swapfile}"
    assert File.stat!(swapfile).size == 2 * 1_048_576

    # Next boot: the file is the right size, so it is only turned on again.
    File.rm!(ctx.calls)
    {_out, 0} = run(ctx, lines)
    refute calls(ctx) =~ "dd "
    assert calls(ctx) =~ "swapon #{swapfile}"
  end

  test "an already-active swap file is left alone", ctx do
    swapfile = Path.join(ctx.sidecar, ".swapfile")
    File.write!(ctx.swaps, "Filename\tType\n#{swapfile}\tfile\t2048\t0\t-2\n")

    {out, 0} = run(ctx, ["APP_SWAP_MB='2'", "SIDECAR_MOUNT='#{ctx.sidecar}'"])

    assert out =~ "launched"
    assert calls(ctx) == ""
  end

  test "a failing swapon is logged and the launch goes on", ctx do
    {out, 0} =
      run(ctx, ["APP_SWAP_MB='2'", "SIDECAR_MOUNT='#{ctx.sidecar}'"], [{"SWAPON_RC", "1"}])

    assert out =~ "swapon"
    assert out =~ "failed"
    assert out =~ "launched"
  end

  test "no sidecar mount means no swap file", ctx do
    {out, 0} = run(ctx, ["APP_SWAP_MB='2'"])

    assert out =~ "launched"
    assert calls(ctx) == ""
  end
end
