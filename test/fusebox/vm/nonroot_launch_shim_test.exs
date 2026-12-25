defmodule Fusebox.VM.NonrootLaunchShimTest do
  @moduledoc """
  B-367: the non-root launch shim must be a provable no-op when `$APP_RUN_USER`
  is empty (every project before the per-project opt-in), and must route through
  a privilege-drop wrapper when it is set. These run the *actual* emitted shell so
  the safety property is tested for real, not asserted against a substring.

  We can't actually `su-exec`/`su` to a real user in CI, so the "set" case is
  verified by forcing the busybox-`su` fallback to a stub on PATH and asserting
  `run_as` invokes it. The inert case is the load-bearing one: it guards every
  deploy of every not-yet-opted-in project.
  """
  use ExUnit.Case, async: true

  @shim Fusebox.VM.nonroot_launch_shim()

  defp run(script, env) do
    {out, code} = System.cmd("sh", ["-c", script], env: env, stderr_to_stdout: true)
    {String.trim(out), code}
  end

  # The shim defaults APP_ENV_FILE to the VM's real /etc/app.env. On a gate host
  # that IS a fusebox VM — non-root runner, live /etc/app.env setting
  # APP_RUN_USER, real su-exec on PATH — the "inert" tests would silently take
  # the ACTIVE path (su-exec cannot setuid as non-root → exit 1) and the
  # writable-paths loop's `stat -c %U` ownership guard would skip a scratch dir
  # already owned by the runner. Every test therefore pins APP_ENV_FILE to a
  # file it controls (the seam the shim documents) so inertness/activeness are
  # deterministic regardless of what the host itself is configured with.
  defp run_sealed(script, extra_env \\ []) do
    # If the caller supplies its own APP_ENV_FILE, that IS the seal — don't
    # prepend a duplicate key (list-env resolution could let the empty sealed
    # file shadow the caller's real one and silently invert the path).
    case List.keyfind(extra_env, "APP_ENV_FILE", 0) do
      {"APP_ENV_FILE", _} ->
        run(script, extra_env)

      nil ->
        env_file =
          Path.join(System.tmp_dir!(), "b367-env-#{:erlang.unique_integer([:positive])}")

        File.write!(env_file, "")
        run(script, [{"APP_ENV_FILE", env_file} | extra_env])
    end
  end

  describe "inert path (APP_RUN_USER unset — the fleet today)" do
    test "run_as executes the command verbatim with no privilege wrapper" do
      # Sealed env file is empty → APP_RUN_USER is empty.
      {out, code} = run_sealed(@shim <> "run_as echo hello-from-app")
      assert code == 0
      assert out == "hello-from-app"
    end

    test "run_as preserves the command's own exit code" do
      {_out, code} = run_sealed(@shim <> "run_as sh -c 'exit 7'")
      assert code == 7
    end

    test "no user is created and no chown runs when the var is empty" do
      # `id`/`chown`/`su-exec` must never be reached on the inert path. Put a
      # poisoned `chown` first on PATH that fails loudly if invoked.
      tmp = Path.join(System.tmp_dir!(), "b367-#{:erlang.unique_integer([:positive])}")
      File.mkdir_p!(tmp)

      File.write!(Path.join(tmp, "chown"), "#!/bin/sh\necho POISONED-CHOWN-RAN >&2\nexit 99\n")
      File.chmod!(Path.join(tmp, "chown"), 0o755)

      env = [{"PATH", tmp <> ":" <> System.get_env("PATH", "/usr/bin:/bin")}]
      {out, code} = run_sealed(@shim <> "run_as true", env)

      refute out =~ "POISONED-CHOWN-RAN"
      assert code == 0
    after
      :ok
    end
  end

  describe "active path (APP_RUN_USER set)" do
    test "run_as routes through su-exec when present on PATH" do
      tmp = Path.join(System.tmp_dir!(), "b367-#{:erlang.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      # Stub su-exec: print the user it was asked to drop to, then exec the rest.
      File.write!(
        Path.join(tmp, "su-exec"),
        "#!/bin/sh\nu=$1; shift\necho \"su-exec:$u\"\nexec \"$@\"\n"
      )

      File.chmod!(Path.join(tmp, "su-exec"), 0o755)
      # Stub id/addgroup/adduser/chown so the user-setup block is harmless.
      for noop <- ~w(id addgroup adduser chown) do
        File.write!(Path.join(tmp, noop), "#!/bin/sh\nexit 0\n")
        File.chmod!(Path.join(tmp, noop), 0o755)
      end

      env = [
        {"PATH", tmp <> ":" <> System.get_env("PATH", "/usr/bin:/bin")},
        {"APP_RUN_USER_FORCE", "app"}
      ]

      # Force the var directly: prepend an assignment that runs after the shim
      # reads (the empty) sealed env file.
      script = @shim <> "APP_RUN_USER=app; run_as echo dropped"
      {out, code} = run_sealed(script, env)

      assert code == 0
      assert out =~ "su-exec:app"
      assert out =~ "dropped"
    end

    # B-1456 regression (2026-09-11 worker_app outage): EnvBuilder renders
    # /etc/app.env in a literal single-quote codec. The old grep|cut|tr reader
    # kept the quotes (`'app'`), so adduser/addgroup rejected the username and
    # `su` looked up a user literally named 'app' — every non-root launch
    # failed. The shim must SOURCE the file so quoted values round-trip.
    for {rendered, label} <- [
          {"APP_RUN_USER='app'", "single-quoted (B-1456 codec)"},
          {"APP_RUN_USER=\"app\"", "legacy double-quoted"},
          {"APP_RUN_USER=app", "legacy bare"}
        ] do
      test "run_as drops to the exact user with a #{label} env file" do
        tmp = Path.join(System.tmp_dir!(), "b1456-#{:erlang.unique_integer([:positive])}")
        File.mkdir_p!(tmp)
        env_file = Path.join(tmp, "app.env")
        File.write!(env_file, unquote(rendered) <> "\nSIDECAR_MOUNT='/mnt/scratch'\n")

        # Stub su-exec: print the user it was asked to drop to, then exec the rest.
        File.write!(
          Path.join(tmp, "su-exec"),
          "#!/bin/sh\nu=$1; shift\necho \"su-exec:$u\"\nexec \"$@\"\n"
        )

        File.chmod!(Path.join(tmp, "su-exec"), 0o755)

        # Stub id/addgroup/adduser/chown so the user-setup block is harmless;
        # make them fail loudly if handed a quote-bearing username.
        for noop <- ~w(id addgroup adduser chown) do
          File.write!(
            Path.join(tmp, noop),
            "#!/bin/sh\ncase \" $* \" in *\"'\"*) echo QUOTED-ARG >&2; exit 42;; esac\nexit 0\n"
          )

          File.chmod!(Path.join(tmp, noop), 0o755)
        end

        env = [
          {"PATH", tmp <> ":" <> System.get_env("PATH", "/usr/bin:/bin")},
          {"APP_ENV_FILE", env_file}
        ]

        {out, code} = run_sealed(@shim <> "run_as echo dropped", env)

        assert code == 0
        refute out =~ "QUOTED-ARG"
        assert out =~ "su-exec:app"
        assert out =~ "dropped"
      end
    end

    test "SIDECAR_MOUNT / APP_WRITABLE_PATHS come back unquoted from a single-quoted env file" do
      tmp = Path.join(System.tmp_dir!(), "b1456-#{:erlang.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      scratch = Path.join(tmp, "scratch")
      File.mkdir_p!(scratch)
      env_file = Path.join(tmp, "app.env")

      File.write!(
        env_file,
        "APP_RUN_USER='app'\nSIDECAR_MOUNT='#{scratch}'\nAPP_WRITABLE_PATHS='#{tmp}/extra'\n"
      )

      # su-exec stub: drop-user echo, then exec.
      File.write!(
        Path.join(tmp, "su-exec"),
        "#!/bin/sh\nu=$1; shift\nexec \"$@\"\n"
      )

      File.chmod!(Path.join(tmp, "su-exec"), 0o755)

      # id: user exists (skip creation). chown: record its target paths.
      File.write!(Path.join(tmp, "id"), "#!/bin/sh\nexit 0\n")
      File.chmod!(Path.join(tmp, "id"), 0o755)

      # stat: always report paths as root-owned so the shim's "already owned by
      # the target user" ownership guard never skips the chown. On a gate host
      # that IS a fusebox VM the runner IS the app user, so the test-created
      # scratch dir would otherwise be (correctly) reported as already owned and
      # the assertion would miss its chown line.
      File.write!(Path.join(tmp, "stat"), "#!/bin/sh\necho root\n")
      File.chmod!(Path.join(tmp, "stat"), 0o755)

      File.write!(
        Path.join(tmp, "chown"),
        "#!/bin/sh\nfor a in \"$@\"; do case \"$a\" in -R|:*) ;; *) echo \"chown:$a\";; esac; done\nexit 0\n"
      )

      File.chmod!(Path.join(tmp, "chown"), 0o755)

      env = [
        {"PATH", tmp <> ":" <> System.get_env("PATH", "/usr/bin:/bin")},
        {"APP_ENV_FILE", env_file}
      ]

      {out, code} = run_sealed(@shim <> "run_as true", env)

      assert code == 0
      # The writable-paths loop must see the REAL path, never a quote-bearing one.
      assert out =~ "chown:#{scratch}"
      refute out =~ "'#{scratch}'"
    end

    # A sidecar mounted AT the app's HOME (/home/app): the shim chowns HOME
    # itself (non-recursively) before the writable-paths loop, so the mount
    # point is already app-owned and a stat-only guard skipped the recursive
    # chown, leaving what a root-run release wrote there (an agent's ~/.asdf)
    # root-owned for good. The guard must also look one level down.
    defp sidecar_at_home(top_owner, root_owned_child?) do
      tmp = Path.join(System.tmp_dir!(), "home-sidecar-#{:erlang.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      home = Path.join(tmp, "home")
      File.mkdir_p!(Path.join(home, ".asdf"))
      env_file = Path.join(tmp, "app.env")
      File.write!(env_file, "APP_RUN_USER='app'\nSIDECAR_MOUNT='#{home}'\n")

      stubs = %{
        "su-exec" => "#!/bin/sh\nu=$1; shift\nexec \"$@\"\n",
        "id" => "#!/bin/sh\nexit 0\n",
        "stat" => "#!/bin/sh\necho #{top_owner}\n",
        # find: report the root-owned child, or nothing when all is owned.
        "find" =>
          if(root_owned_child?,
            do: "#!/bin/sh\necho #{home}/.asdf\n",
            else: "#!/bin/sh\nexit 0\n"
          ),
        "chown" =>
          "#!/bin/sh\nr=; for a in \"$@\"; do case \"$a\" in -R) r=R;; :*|*:*) ;; *) echo \"chown$r:$a\";; esac; done\nexit 0\n"
      }

      for {name, body} <- stubs do
        File.write!(Path.join(tmp, name), body)
        File.chmod!(Path.join(tmp, name), 0o755)
      end

      on_exit(fn -> File.rm_rf!(tmp) end)

      env = [
        {"PATH", tmp <> ":" <> System.get_env("PATH", "/usr/bin:/bin")},
        {"APP_ENV_FILE", env_file}
      ]

      {out, code} = run_sealed(@shim <> "run_as true", env)
      assert code == 0
      {out, home}
    end

    test "an app-owned mount point with a root-owned child is chowned recursively" do
      {out, home} = sidecar_at_home("app", true)
      assert out =~ "chownR:#{home}"
    end

    test "a fully app-owned sidecar is not walked again" do
      {out, home} = sidecar_at_home("app", false)
      refute out =~ "chownR:#{home}"
    end
  end
end
