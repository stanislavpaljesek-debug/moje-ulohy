#!/usr/bin/env bash
# Záloha databázy MOJE ÚLOHY: úplný pg_dump + CSV export hlavných tabuliek (otvoriteľné v Exceli).
# Použitie: SUPABASE_DB_URL='postgresql://postgres:<heslo>@db.<ref>.supabase.co:5432/postgres' bash scripts/backup.sh
# Heslo nezapisujte do súborov v repozitári.
set -euo pipefail
: "${SUPABASE_DB_URL:?Nastavte SUPABASE_DB_URL}"
OUT="backups/$(date +%Y-%m-%d_%H%M)"
mkdir -p "$OUT"
pg_dump "$SUPABASE_DB_URL" --format=custom --no-owner --file="$OUT/moje_ulohy.dump"
for t in tasks orders suppliers task_history; do
  psql "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -c "\copy (select * from public.$t) to '$OUT/$t.csv' with (format csv, header true, encoding 'UTF8')"
done
pg_restore --list "$OUT/moje_ulohy.dump" > /dev/null   # overenie, že záloha je čitateľná
echo "Záloha hotová: $OUT"
