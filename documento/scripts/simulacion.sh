#!/usr/bin/env bash
# Six copies of this implementation; from documento/: scripts/simulacion.sh
# (KEEP=1 keeps the logs). See README.md, "Simulation".
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cpd-sim.XXXXXX")"
COOKIE="sim$RANDOM$RANDOM"
cd "$ROOT"

cleanup() {
  pkill -f "cookie $COOKIE" 2>/dev/null || true
  if [ "${KEEP:-0}" = 1 ] || [ "${RC:-1}" != 0 ]; then echo "work folder kept: $WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

epmd -daemon
for p in 4301 4302 4303 4304 4305 4306; do
  if lsof -nP -iTCP:$p -sTCP:LISTEN >/dev/null 2>&1; then echo "port $p (web of sim$((p - 4300))) is in use"; RC=1; exit 1; fi
done
echo "== compiling ($(git log -1 --format='%h' 2>/dev/null || echo 'no git')$(git diff --quiet 2>/dev/null || echo ' + uncommitted changes'))"
MIX_TARGET=host mix compile >/dev/null

set +e
elixir --name "ctl-$$@127.0.0.1" --cookie "$COOKIE" --hidden \
  --erl "-kernel inet_dist_listen_min 4218 inet_dist_listen_max 4228" \
  -pa "$ROOT/_build/dev/lib/jason/ebin" \
  scripts/simulacion.exs "$ROOT" "$WORK" "$COOKIE"
RC=$?
exit $RC
