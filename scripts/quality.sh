#!/usr/bin/env bash
set -euo pipefail

# fusebox's quality gate.
#
# The runner (phased parallel execution, per-step logs with
# latest-<step>.log symlinks, the compile-blocks rule, the skip-on-failure
# dependencies, the .tool-versions assertion) lives in ops_center_runtime:
# OpsCenter.Runtime.QualityGate. This repo owns the STEPS — which checks exist
# and how they run — in lib/fusebox/steps/.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

command="${1:-help}"

case "$command" in
  help|-h|--help)
    exec mix run --no-start -e 'IO.puts(Fusebox.QualityGate.help())'
    ;;
  gate)
    exec mix run --no-start -e '
      IO.puts("Running full quality gate...")
      result = Fusebox.QualityGate.gate()
      OpsCenter.Runtime.QualityGate.print_report(result)
      {report, attest} = Fusebox.QualityGate.publish(result)
      IO.puts("report: #{report}")
      IO.puts("attest: #{elem(attest, 0)} — #{elem(attest, 1)}")
      System.halt(if result.status == :ok, do: 0, else: 1)
    '
    ;;
  attest)
    exec mix run --no-start -e '
      {outcome, message} = Fusebox.QualityGate.attest()
      IO.puts("attest: #{outcome} — #{message}")
      System.halt(if outcome == :error, do: 1, else: 0)
    '
    ;;
  fix)
    exec mix run --no-start -e '
      result = Fusebox.QualityGate.fix()
      OpsCenter.Runtime.QualityGate.print_report(result)

      if result.changed != [] do
        IO.puts("\nCommit these changes, then re-run: scripts/quality.sh gate")
      end

      System.halt(if result.status == :ok, do: 0, else: 1)
    '
    ;;
  *)
    echo "Unknown command: $command. Known: gate | attest | fix | help"
    exit 1
    ;;
esac
