#!/usr/bin/env bash
# Diego's page, as each node serves it, run in jsdom (its <script> unchanged)
# against three nodes of this code with the web on 4401..4403 and a private
# cookie. From documento/:
#
#   (cd scripts/navegador && npm install)   # once: jsdom
#   scripts/navegador/correr.sh
set -euo pipefail
DOC="$(cd "$(dirname "$0")/../.." && pwd)"
NAV="$DOC/scripts/navegador"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cpd-nav.XXXXXX")"
COOKIE="nav$RANDOM$RANDOM"
trap 'pkill -f "cookie $COOKIE" 2>/dev/null || true' EXIT
[ -d "$NAV/node_modules/jsdom" ] || { echo "first: (cd scripts/navegador && npm install)"; exit 1; }
for p in 4401 4402 4403; do lsof -nP -iTCP:$p -sTCP:LISTEN >/dev/null 2>&1 && { echo "port $p in use"; exit 1; }; done
cd "$DOC"
epmd -daemon
MIX_TARGET=host mix compile >/dev/null
for i in 1 2 3; do
  (env MIX_TARGET=host CPD_DOC_WEB=440$i CPD_DOC_DATOS="$WORK/b$i" elixir --name b$i@127.0.0.1 --cookie "$COOKIE" \
    --erl "-kernel inet_dist_listen_min 4218 inet_dist_listen_max 4228 prevent_overlapping_partitions false" \
    -S mix run --no-compile --no-halt > "$WORK/b$i.out" 2>&1 &)
done
for p in 4401 4402 4403; do
  for _ in $(seq 1 100); do curl -s -o /dev/null "http://127.0.0.1:$p/state" && break; sleep 0.2; done
done
elixir --name "ctl$$@127.0.0.1" --cookie "$COOKIE" --hidden -e '
  for {a, b} <- [{1, 2}, {1, 3}, {2, 3}], do: :erpc.call(:"b#{a}@127.0.0.1", CpdDoc, :conectar, ["b#{b}@127.0.0.1"])'
set +e
node "$NAV/prueba.cjs" "$NAV" "$COOKIE" 4401 4402 4403
rc=$?
for f in "$WORK"/*.out; do c=$(grep -ciE "\[error\]|terminating|\*\* \(" "$f"); echo "   $(basename "$f"): $c errores en el log del nodo"; done
rm -rf "$WORK"
exit $rc
