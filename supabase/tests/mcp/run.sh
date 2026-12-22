#!/usr/bin/env bash
# Pruebas del MCP contra un Postgres local desechable con las migraciones reales.
# Uso: supabase/tests/mcp/run.sh       (necesita Postgres 17 y Node; no usa red de Supabase)
set -euo pipefail
export LC_ALL=en_US.UTF-8
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
export PATH="${PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}:$PATH"
tmp="$(mktemp -d /tmp/mcp-pg.XXXXXX)"
trap 'pg_ctl -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT

initdb -D "$tmp/data" -U postgres -A trust --locale=C --encoding=UTF8 >/dev/null
port="${MCP_TEST_PORT:-54390}"
pg_ctl -D "$tmp/data" -w -l "$tmp/log" -o "-p $port -k $tmp -c listen_addresses=127.0.0.1 -c fsync=off" start >/dev/null || { cat "$tmp/log" >&2; exit 1; }
psql_() { psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$port" -U postgres "$@"; }
export PGOPTIONS='-c client_min_messages=warning'

# Una sola conexión para todas las migraciones, cada una en su transacción.
# pg_cron y supabase_vault no existen fuera de Supabase: los suple prelude.sql.
{
  cat "$here/prelude.sql"
  for f in "$root"/supabase/migrations/*.sql; do
    printf '\n\\echo %s\nset search_path = public, extensions;\nbegin;\n' "$(basename "$f")"
    sed -E '/create extension if not exists (pg_cron|pg_net|supabase_vault)/d' "$f"
    printf '\ncommit;\n'
  done
} | psql_ -f - >"$tmp/migrations.log" 2>&1 || { tail -5 "$tmp/migrations.log" >&2; exit 1; }
[ -n "${MIGRATIONS_ONLY:-}" ] && { echo "migraciones OK"; exit 0; }

unset PGOPTIONS
# Una base por archivo de pruebas, para correrlos a la vez.
psql_ -d template1 -c 'create database mcp_server template postgres' \
  -c 'alter database mcp_server set search_path = "$user", public, extensions'
cd "$here"
deno() { npx --yes deno@2.9.10 "$@"; }
run() { TEST_DATABASE_URL="postgres://postgres@127.0.0.1:$port/$1" \
  deno test --no-check --allow-env --allow-read --allow-sys --allow-net=127.0.0.1 "$2"; }
deno check ../../functions/mcp/index.ts ./*.test.ts >"$tmp/check" 2>&1 & c=$!
run postgres db.test.ts >"$tmp/db" 2>&1 & d=$!
run mcp_server server.test.ts >"$tmp/server" 2>&1 & s=$!
fail=0
wait $c || fail=1; wait $d || fail=1; wait $s || fail=1
cat "$tmp/check" "$tmp/db" "$tmp/server"
[ "$fail" = 0 ] && echo "TODO EN VERDE" || echo "HAY FALLOS"
exit "$fail"
