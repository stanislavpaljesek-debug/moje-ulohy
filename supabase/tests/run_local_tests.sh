#!/usr/bin/env bash
# Spustí migrácie a testy na lokálnom PostgreSQL (nie Supabase). Použitie: PGHOST=... PGPORT=... ./run_local_tests.sh
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
DB="${TEST_DB:-moje_ulohy_test}"
psql -U "${PGUSER:-postgres}" -q -c "drop database if exists $DB" -c "create database $DB"
psql -U "${PGUSER:-postgres}" -d "$DB" -v ON_ERROR_STOP=1 -q -f "$DIR/00_local_supabase_shim.sql"
for f in "$DIR"/../migrations/*.sql; do
  psql -U "${PGUSER:-postgres}" -d "$DB" -v ON_ERROR_STOP=1 -q -f "$f"
done
for f in "$DIR"/[1-9]*_tests.sql; do
  psql -U "${PGUSER:-postgres}" -d "$DB" -v ON_ERROR_STOP=1 -q -t -f "$f" 2>&1 | sed -n 's/.*NOTICE:  //p; /ERROR/p; /PREŠLI/p'
  test "${PIPESTATUS[0]}" -eq 0 || { echo "TESTY ZLYHALI: $f"; exit 1; }
done
